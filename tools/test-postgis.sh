#!/bin/sh
# Run against fresh, disposable data even when the shell points to a live database.
set -eu
cd "$(dirname "$0")/.."
. ./tools/disposable-postgis.sh
database=''
trap stop_disposable_postgis EXIT
trap 'exit 130' INT TERM
start_disposable_postgis
env -i HOME="$HOME" PATH="$PATH" PLUG_DATABASE_URL="jdbc:postgresql://127.0.0.1:$database_port/plug_test" \
    PLUG_DATABASE_USER=plug PLUG_DATABASE_PASSWORD=local-test-only \
    PLUG_IDENTITY_PEPPER=ci-only-identity-pepper-value-32chars \
    PLUG_LOCAL_WEBHOOK_DRILL="${PLUG_LOCAL_WEBHOOK_DRILL:-NO}" ./backend/dev databaseTest --rerun
