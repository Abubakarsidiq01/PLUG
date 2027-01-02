#!/usr/bin/env bash
# db-restore-check.sh FILE.dump.age            restore into a throwaway container and check it
# db-restore-check.sh FILE.dump.age --target   restore into the PG* database, only if it has no tables
# Exit 3: refused because the target holds data. Needs docker and age.
set -euo pipefail
file="${1:?usage: db-restore-check.sh FILE.dump.age [--target]}"; mode="${2:-}"
: "${PLUG_BACKUP_AGE_IDENTITY:?path to the age key file}"
[ -f "$file" ] && [ -f "$PLUG_BACKUP_AGE_IDENTITY" ] || { echo "missing backup or key file" >&2; exit 2; }
command -v age >/dev/null || { echo "age is not installed (owner step: docs/runbooks/database-restore.md)" >&2; exit 2; }
image=postgis/postgis:16-3.5
case "$mode" in
  "")
    export POSTGRES_PASSWORD="throwaway-$$-$RANDOM"
    id=$(docker run -d --rm --platform linux/amd64 --network none --tmpfs /var/lib/postgresql/data -e POSTGRES_PASSWORD "$image")
    trap 'docker stop "$id" >/dev/null' EXIT
    ready=
    for _ in $(seq 120); do
      docker exec "$id" pg_isready -q -h 127.0.0.1 -U postgres && { ready=1; break; }; sleep 1
    done
    [ -n "$ready" ] || { echo "disposable database did not start" >&2; exit 1; }
    # template0: the image's default database already has PostGIS tables.
    docker exec "$id" createdb -U postgres -T template0 restored
    db=restored
    run() { docker exec -i "$id" "$@" -U postgres; } ;;
  --target)
    : "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${PGDATABASE:?}"
    export PGSSLMODE="${PGSSLMODE:-verify-full}"
    [ "$PGSSLMODE" != verify-full ] || export PGSSLROOTCERT="${PGSSLROOTCERT:-system}"
    db="$PGDATABASE"
    run() {
      docker run --rm -i --platform linux/amd64 --network "${PLUG_DOCKER_NETWORK:-bridge}" \
        -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD -e PGDATABASE -e PGSSLMODE -e PGSSLROOTCERT "$image" "$@"
    } ;;
  *) echo "unknown option: $mode" >&2; exit 2 ;;
esac
sql() { run psql -X -At -v ON_ERROR_STOP=1 -d "$db" -c "$1" </dev/null; }
tables=$(sql "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema','tiger','topology') AND tablename<>'spatial_ref_sys'")
[ "$tables" = 0 ] || { echo "REFUSED: target already has $tables tables. Restore only into a new empty database." >&2; exit 3; }
# One transaction: a wrong key, cut file or failed statement leaves the target empty.
age -d -i "$PLUG_BACKUP_AGE_IDENTITY" "$file" \
  | run pg_restore --exit-on-error --single-transaction --no-owner --no-privileges -d "$db"
failed=$(sql "SELECT count(*) FROM flyway_schema_history WHERE NOT success")
users=$(sql "SELECT count(*) FROM users")
[ "$failed" = 0 ] && [ "$users" -gt 0 ] || { echo "CHECK FAILED: failed_migrations=$failed users=$users" >&2; exit 1; }
sql "SELECT 'schema_version='||max(version::int) FROM flyway_schema_history WHERE version ~ '^[0-9]+$'"
sql "SELECT 'users='||(SELECT count(*) FROM users)||' requests='||(SELECT count(*) FROM requests)||' latest_audit='||coalesce((SELECT max(occurred_at) FROM audit_events)::text,'none')"
sql "SELECT 'erasures_overdue='||count(*) FROM users u WHERE status='deleted' AND to_jsonb(u)->>'erased_at' IS NULL AND (to_jsonb(u)->>'erase_after')::timestamptz<=now()"
[ "$mode" != --target ] || echo "next: the app role has no access yet. Run tools/db-grants.sql as this role."
echo "restore check ok"
