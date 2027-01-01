#!/usr/bin/env bash
# Usage: db-backup.sh [full|ledger]
# full: encrypted pg_dump. ledger: encrypted list of deleted account ids and deletion times, to re-apply after a restore.
# Connect as the migration role (the app role cannot read the migration history). Credentials come from
# PG* variables, reach the container by name only and are never printed. Needs docker and age.
set -euo pipefail
umask 077
: "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${PGDATABASE:?}" "${PLUG_BACKUP_DIR:?}" "${PLUG_BACKUP_AGE_RECIPIENT:?}"
command -v age >/dev/null || { echo "age is not installed (owner step: docs/runbooks/database-restore.md)" >&2; exit 2; }
export PGSSLMODE="${PGSSLMODE:-verify-full}"
[ "$PGSSLMODE" != verify-full ] || export PGSSLROOTCERT="${PGSSLROOTCERT:-system}"
image=postgis/postgis:16-3.5
pg() {
  docker run --rm -i --platform linux/amd64 --network "${PLUG_DOCKER_NETWORK:-bridge}" \
    -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD -e PGDATABASE -e PGSSLMODE -e PGSSLROOTCERT "$image" "$@" </dev/null
}
case "${1:-full}" in
  full)   kind=dump ;;
  ledger) kind=deletions ;;
  *) echo "usage: db-backup.sh [full|ledger]" >&2; exit 2 ;;
esac
out="$PLUG_BACKUP_DIR/plug-$(date -u +%Y%m%dT%H%M%SZ).$kind.age"
mkdir -p "$PLUG_BACKUP_DIR"
trap 'rm -f "$out.part"' EXIT
if [ "$kind" = dump ]; then
  pg pg_dump -Fc | age -r "$PLUG_BACKUP_AGE_RECIPIENT" > "$out.part"
else
  pg psql -X -At -v ON_ERROR_STOP=1 \
    -c "SELECT id || ',' || to_char(deleted_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') FROM users WHERE status='deleted' ORDER BY id" \
    | age -r "$PLUG_BACKUP_AGE_RECIPIENT" > "$out.part"
fi
mv "$out.part" "$out"
# Keep 30 days. Runs only after a successful backup, so failures never thin the old ones.
find "$PLUG_BACKUP_DIR" -maxdepth 1 -name 'plug-*.age' -mtime +30 -delete
echo "backup ok: $(basename "$out") $(wc -c < "$out" | tr -d ' ') bytes"
