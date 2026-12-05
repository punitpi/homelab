#!/usr/bin/env python3
"""Build a Mosquitto password file, keeping every line that is still correct.

Run by the home role on the management machine (pure computation, no files touched). Reads JSON on
stdin, so no password is ever on a command line:

    {"existing": "<current file content, or empty>",
     "users": ["homeassistant", ...], "passwords": ["<homeassistant's password>", ...]}

and prints the new file: one "name:hash" line per declared user, in the declared order. Users not
declared are dropped. A user's existing line is kept byte for byte when it still verifies against
the declared password, so a second run produces the same file (Mosquitto salts every hash, so
rehashing would change the file on every run). Otherwise a new hash is made.

Hash format ($7$), from Mosquitto 2.1.4 libcommon/password_common.c:
    $7$<iterations>$<base64 salt>$<base64 PBKDF2-HMAC-SHA512(password, salt, iterations, 64 bytes)>
with a 64-byte random salt and 20000 iterations (its PW_DEFAULT_ITERATIONS). Lines in other
formats ($6$, argon2id) are not verified here and are replaced.
"""

import base64
import hashlib
import hmac
import json
import os
import sys

ITERATIONS = 20000
SALT_BYTES = 64
HASH_BYTES = 64


def pbkdf2(password, salt, iterations):
    return hashlib.pbkdf2_hmac("sha512", password.encode("utf-8"), salt, iterations, HASH_BYTES)


def verifies(encoded, password):
    parts = encoded.split("$")
    if len(parts) != 5 or parts[0] != "" or parts[1] != "7":
        return False
    try:
        iterations = int(parts[2])
        salt = base64.b64decode(parts[3], validate=True)
        digest = base64.b64decode(parts[4], validate=True)
    except ValueError:
        return False
    if iterations < 1 or len(digest) != HASH_BYTES:
        return False
    return hmac.compare_digest(pbkdf2(password, salt, iterations), digest)


def new_hash(password):
    salt = os.urandom(SALT_BYTES)
    return "$7${}${}${}".format(
        ITERATIONS,
        base64.b64encode(salt).decode("ascii"),
        base64.b64encode(pbkdf2(password, salt, ITERATIONS)).decode("ascii"),
    )


def build(existing, users, passwords):
    if len(users) != len(passwords):
        raise ValueError("one password per user is needed")
    current = {}
    for line in existing.splitlines():
        name, sep, encoded = line.partition(":")
        if sep:
            current[name] = encoded
    lines = []
    for name, password in zip(users, passwords):
        if not name or ":" in name or not password:
            raise ValueError("invalid user entry for {!r}".format(name))
        encoded = current.get(name, "")
        if not verifies(encoded, password):
            encoded = new_hash(password)
        lines.append("{}:{}".format(name, encoded))
    return "".join(line + "\n" for line in lines)


def main():
    try:
        request = json.load(sys.stdin)
        sys.stdout.write(build(request.get("existing") or "", request["users"], request["passwords"]))
    except (ValueError, KeyError, TypeError) as err:
        print("mosquitto_passwd.py: {}".format(err), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
