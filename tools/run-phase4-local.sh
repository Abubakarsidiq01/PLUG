#!/bin/sh
# Disposable, loopback-only pilot. Never load the developer's live credentials.
set -eu
cd "$(dirname "$0")/.."
./backend/dev bootJar
database=$(docker run --detach --rm --platform linux/amd64 --tmpfs /var/lib/postgresql/data \
    -e POSTGRES_DB=plug_test -e POSTGRES_USER=plug -e POSTGRES_PASSWORD=local-test-only \
    -p 127.0.0.1:55441:5432 postgis/postgis:16-3.5)
server=''
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; fi
    docker stop "$database" >/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM
attempt=0
until docker exec "$database" pg_isready -h 127.0.0.1 -U plug -d plug_test >/dev/null; do
    attempt=$((attempt + 1))
    [ "$attempt" -lt 60 ] || exit 1
    sleep 1
done
java=java
for binary in .tools/jdk-*/Contents/Home/bin/java; do
    if [ -x "$binary" ]; then java="$binary"; break; fi
done
env -i HOME="$HOME" PATH="$PATH" PLUG_DATABASE_URL=jdbc:postgresql://127.0.0.1:55441/plug_test \
    PLUG_DATABASE_USER=plug PLUG_DATABASE_PASSWORD=local-test-only \
    PLUG_IDENTITY_PEPPER=local-preview-only-identity-pepper-2026 \
    PLUG_REQUESTS_V2_ENABLED=true PLUG_PROVIDER_INBOX_ENABLED=true PLUG_LIVE_CHECKS_ENABLED=true \
    PLUG_SUPPLIER_MESSAGING_ENABLED=false PLUG_IDENTITY_PHONE_DELIVERY=none PLUG_BIND_ADDRESS=127.0.0.1 \
    "$java" -jar backend/build/libs/plug-api-0.0.1-SNAPSHOT.jar --spring.profiles.active=db --server.port=18089 &
server=$!
attempt=0
until curl --silent --fail --max-time 2 http://127.0.0.1:18089/health >/dev/null; do
    kill -0 "$server"
    attempt=$((attempt + 1))
    [ "$attempt" -lt 60 ] || exit 1
    sleep 1
done
docker exec "$database" psql -U plug -d plug_test -v ON_ERROR_STOP=1 -c "
    INSERT INTO places(id,name,address,category,location)
    VALUES('plc_pilot','Market Square','Demo','barber',ST_Point(-97,30,4326)::geography),
          ('plc_north','Riverside Market','Demo','barber',ST_Point(-97,30.01,4326)::geography),
          ('plc_south','Riverside Market','Demo','barber',ST_Point(-97,29.99,4326)::geography);
    INSERT INTO live_places(place_id,approved,branch_label)
    VALUES('plc_pilot',true,NULL),('plc_north',true,'North'),('plc_south',true,'South');"
echo 'Local Live Checks on http://127.0.0.1:18089. Stop with Ctrl-C.'
wait "$server"
