#!/bin/bash
# Creates (or repairs) the application roles and databases in the base stack's Postgres.
#
# The Postgres image runs its init scripts only on an EMPTY data directory, so after a
# restore (data directory already present) nothing creates the app roles. This script is
# safe to run any time: it creates a missing role or database, and re-sets the role's
# password and the database owner to the intended values, which also repairs a role that
# was created with a wrong or empty password.
#
# Passwords come from the merged env file that compose itself reads for the base stack,
# so the script and the container agree. They are handed to psql through its environment,
# never on a command line, and never written into the SQL text.
#
# An empty, missing or placeholder password aborts before anything is sent to Postgres.
#
# To add an app: append "name:PASSWORD_VARIABLE" to DB_APPS (role and database are both `name`).
set -euo pipefail

STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
ENV_FILE="${ENV_FILE:-${STACKS_PATH}/base/.env}"
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-postgres-base}"
DB_APPS=(
    "paperless:PAPERLESS_DB_PASSWORD"
)

# env_value NAME: the last NAME=value in the env file (later files win in the merged
# file), surrounding quotes removed. Parsed, not sourced, so any character is safe.
env_value() {
    local line
    line="$(grep -E "^$1=" "${ENV_FILE}" | tail -n 1 || true)"
    line="${line#*=}"
    line="${line%$'\r'}"
    if [[ "${line}" =~ ^\"(.*)\"$ || "${line}" =~ ^\'(.*)\'$ ]]; then
        line="${BASH_REMATCH[1]}"
    fi
    printf '%s' "${line}"
}

[[ -f "${ENV_FILE}" ]] || {
    echo "ERROR: ${ENV_FILE} not found. Deploy the base stack first (make deploy-base)." >&2
    exit 1
}

PG_USER="$(env_value POSTGRES_USER)"
PG_USER="${PG_USER:-postgres}"
PG_DB="$(env_value POSTGRES_DB)"
PG_DB="${PG_DB:-postgres}"

# Validate every password before touching Postgres, so a bad one changes nothing.
declare -A PASSWORDS=()
for entry in "${DB_APPS[@]}"; do
    app="${entry%%:*}"
    var="${entry#*:}"
    value="$(env_value "${var}")"
    if [[ -z "${value}" ]]; then
        echo "ERROR: ${var} is empty or missing in ${ENV_FILE}; refusing to create role '${app}' without a password." >&2
        exit 1
    fi
    if [[ "${value}" == your-* ]]; then
        echo "ERROR: ${var} still has the example placeholder value; set a real password in env/secrets.env." >&2
        exit 1
    fi
    PASSWORDS[${app}]="${value}"
done

echo "Waiting for Postgres in ${POSTGRES_CONTAINER}..."
for _ in $(seq 1 30); do
    docker exec "${POSTGRES_CONTAINER}" pg_isready -q -U "${PG_USER}" && break
    sleep 2
done
docker exec "${POSTGRES_CONTAINER}" pg_isready -q -U "${PG_USER}" || {
    echo "ERROR: Postgres in ${POSTGRES_CONTAINER} is not ready." >&2
    exit 1
}

for entry in "${DB_APPS[@]}"; do
    app="${entry%%:*}"
    echo "Ensuring role and database '${app}'..."
    # \getenv (psql 15+) reads the password from the environment variable that
    # `docker exec -e BOOTSTRAP_PW` copies from this process, so it is on no command line.
    BOOTSTRAP_PW="${PASSWORDS[${app}]}" docker exec -i -e BOOTSTRAP_PW "${POSTGRES_CONTAINER}" \
        psql -X -q -v ON_ERROR_STOP=1 -U "${PG_USER}" -d "${PG_DB}" -v app="${app}" <<'SQL'
\getenv pw BOOTSTRAP_PW
SELECT format('CREATE ROLE %I LOGIN', :'app')
  WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'app') \gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'app', :'pw') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'app', :'app')
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'app') \gexec
SELECT format('ALTER DATABASE %I OWNER TO %I', :'app', :'app') \gexec
SQL
done
echo "Database bootstrap complete."
