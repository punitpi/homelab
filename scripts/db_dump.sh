#!/bin/bash
set -euo pipefail

# Load environment variables: common, then secrets, then local (same loader as backup and restore)
STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
# shellcheck source=scripts/backup_lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/backup_lib.sh"
load_env "${STACKS_PATH}/env" || exit 1

# Ensure dump directory exists
mkdir -p "${DB_DUMP_PATH}"
chmod 700 "${DB_DUMP_PATH}"

echo "--- Starting database dump process ---"

# --- PostgreSQL Dump ---
echo "Dumping PostgreSQL databases..."
PG_DUMP_FILE="${DB_DUMP_PATH}/postgres-dump-$(date +%Y%m%d-%H%M%S).sql.gz"
docker exec postgres-base pg_dumpall -U "${POSTGRES_USER}" | gzip > "${PG_DUMP_FILE}"
echo "PostgreSQL dump complete: ${PG_DUMP_FILE}"

# --- MariaDB/MySQL Dump (Example, commented out) ---
# If you add a MariaDB container, you can use this section.
# echo "Dumping MariaDB databases..."
# MARIADB_DUMP_FILE="${DB_DUMP_PATH}/mariadb-dump-$(date +%Y%m%d-%H%M%S).sql.gz"
# docker exec mariadb-container sh -c 'exec mysqldump -u root -p"$MYSQL_ROOT_PASSWORD" --all-databases' | gzip > ${MARIADB_DUMP_FILE}
# echo "MariaDB dump complete: ${MARIADB_DUMP_FILE}"

echo "--- Database dump process finished ---"
