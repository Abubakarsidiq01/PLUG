# Source from a local runner using set -eu. Callers own the EXIT trap.
start_disposable_postgis() {
    database=$(docker run --detach --rm --platform linux/amd64 --tmpfs /var/lib/postgresql/data \
        -e POSTGRES_DB=plug_test -e POSTGRES_USER=plug -e POSTGRES_PASSWORD=local-test-only \
        -p 127.0.0.1:${1:-}:5432 postgis/postgis:16-3.5)
    database_port=$(docker port "$database" 5432/tcp | cut -d: -f2)
    case "$database_port" in ''|*[!0-9]*) exit 1 ;; esac
    attempt=0
    until docker exec "$database" pg_isready -h 127.0.0.1 -U plug -d plug_test >/dev/null; do
        attempt=$((attempt + 1))
        [ "$attempt" -lt 60 ] || exit 1
        sleep 1
    done
}

stop_disposable_postgis() {
    if [ -n "${database:-}" ]; then docker stop "$database" >/dev/null; fi
}
