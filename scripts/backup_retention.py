#!/usr/bin/env python3
"""Decide which backup sets to keep and which to prune. Pure planning: it lists, never deletes.

Called by backup_now.sh after a backup has completed successfully.

Input (stdin), one backup set per line, tab separated:
    <folder>  <record>  <protected>
      folder     dated folder name, YYYY-MM-DD_HH-MM-SS (node local time)
      record     "yes" if the set has a backup-status.json (written only by a completed run), else "no"
      protected  "yes" if the set holds a .protected marker, else "no"

Output (stdout), one line per set, tab separated:
    KEEP   <folder>  <why>
    PRUNE  <folder>  <why>
or a single line, when pruning must not happen at all:
    REFUSE <reason>

What counts as a successful backup
    - a set with a record is successful;
    - a set without a record that is OLDER than the oldest set with a record is "legacy" (made
      before records existed) and is treated as successful;
    - a set without a record that is newer than that was never completed. It never counts, and
      is pruned once older than the grace period (a younger one may be a run still in progress).

Policy (environment, defaults in brackets)
    RETENTION_MIN_KEEP [3]            newest N successful sets are always kept
    RETENTION_DAILY_DAYS [7]          keep the newest set of each calendar day this recent
    RETENTION_WEEKLY_WEEKS [4]        then the newest of each ISO week for this many weeks
    RETENTION_MONTHLY_MONTHS [6]      then the newest of each month for this many months (30 days each)
    RETENTION_INCOMPLETE_GRACE_HOURS [48]
    RETENTION_MIN_SIZE_PERCENT [50]   refuse to prune if the new set is smaller than this percent of
                                      the previous successful one
Always kept regardless of policy: the newest successful set, and every protected set.

Usage:
    backup_retention.py --now STAMP --new FOLDER --previous        # print the previous successful folder (or -)
    backup_retention.py --now STAMP --new FOLDER [--new-size N --previous-size N]
"""
import argparse
import os
import sys
from datetime import datetime, timedelta

FMT = "%Y-%m-%d_%H-%M-%S"


def env_int(name, default):
    return int(os.environ.get(name, default))


def parse(folder):
    return datetime.strptime(folder, FMT)


def classify(sets):
    """Return {folder: 'success'|'legacy'|'incomplete'} ."""
    recorded = [parse(f) for f, rec, _ in sets if rec]
    first_record = min(recorded) if recorded else None
    kinds = {}
    for folder, rec, _ in sets:
        if rec:
            kinds[folder] = "success"
        elif first_record is None or parse(folder) < first_record:
            kinds[folder] = "legacy"
        else:
            kinds[folder] = "incomplete"
    return kinds


def successful_newest_first(sets, kinds):
    ok = [f for f, _, _ in sets if kinds[f] in ("success", "legacy")]
    return sorted(ok, key=parse, reverse=True)


def plan(sets, now, new, new_size=None, previous_size=None):
    kinds = classify(sets)
    ok = successful_newest_first(sets, kinds)
    out = []

    if new_size is not None and previous_size is not None and previous_size > 0:
        percent = env_int("RETENTION_MIN_SIZE_PERCENT", 50)
        if new_size * 100 < previous_size * percent:
            return [(
                "REFUSE",
                "new backup is %d bytes, %d%% of the previous one (%d bytes), below the %d%% sanity threshold; nothing pruned"
                % (new_size, new_size * 100 // previous_size, previous_size, percent),
                "",
            )]

    keep = {}  # folder -> why

    def mark(folder, why):
        keep.setdefault(folder, why)

    if ok:
        mark(ok[0], "newest successful backup")
    for folder, _, protected in sets:
        if protected:
            mark(folder, "protected")
    for folder in ok[: env_int("RETENTION_MIN_KEEP", 3)]:
        mark(folder, "among the newest successful backups")

    daily = env_int("RETENTION_DAILY_DAYS", 7)
    weekly_end = daily + 7 * env_int("RETENTION_WEEKLY_WEEKS", 4)
    monthly_end = weekly_end + 30 * env_int("RETENTION_MONTHLY_MONTHS", 6)
    today = now.date()
    buckets = {}
    for folder in ok:  # newest first, so the first one seen in a bucket is its newest
        when = parse(folder)
        age_days = (today - when.date()).days
        if age_days < daily:
            key, label = ("d", when.date()), "daily"
        elif age_days < weekly_end:
            iso = when.isocalendar()
            key, label = ("w", iso[0], iso[1]), "weekly"
        elif age_days < monthly_end:
            key, label = ("m", when.year, when.month), "monthly"
        else:
            continue
        if key not in buckets:
            buckets[key] = folder
            mark(folder, label + " generation")

    grace = timedelta(hours=env_int("RETENTION_INCOMPLETE_GRACE_HOURS", 48))
    for folder, _, _ in sets:
        if folder in keep:
            out.append(("KEEP", folder, keep[folder]))
        elif kinds[folder] == "incomplete" and now - parse(folder) < grace:
            out.append(("KEEP", folder, "incomplete but younger than the grace period (a run may be in progress)"))
        elif kinds[folder] == "incomplete":
            out.append(("PRUNE", folder, "incomplete backup past the grace period"))
        else:
            out.append(("PRUNE", folder, "outside the retention policy"))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--now", required=True)
    ap.add_argument("--new", required=True)
    ap.add_argument("--previous", action="store_true")
    ap.add_argument("--new-size", type=int)
    ap.add_argument("--previous-size", type=int)
    args = ap.parse_args()

    sets = []
    for line in sys.stdin:
        parts = line.rstrip("\n").split("\t")
        if len(parts) != 3:
            continue
        try:
            parse(parts[0])
        except ValueError:
            continue
        sets.append((parts[0], parts[1] == "yes", parts[2] == "yes"))
    now = parse(args.now)

    if args.previous:
        kinds = classify(sets)
        older = [f for f in successful_newest_first(sets, kinds) if f != args.new]
        print(older[0] if older else "-")
        return
    for action, folder, why in plan(sets, now, args.new, args.new_size, args.previous_size):
        print("%s\t%s\t%s" % (action, folder, why) if action != "REFUSE" else "REFUSE\t%s" % folder)


if __name__ == "__main__":
    main()
