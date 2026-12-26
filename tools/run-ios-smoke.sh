#!/bin/sh
# Smoke tier of the iOS UI tests: eight core request and Live Check flows, run on every UI change.
# It runs 8 RequestScreenshotTests (offers, booking, Live Check, Scout, compare, reservations)
# in one xcodebuild test, so it stays under 10 minutes. The full screenshot suite is for before a PR only.
# Each run uninstalls the app first: Live Check state lives in UserDefaults (recoveryKey) and would leak.
#
#   tools/run-ios-smoke.sh <simulator-UDID>
#
# Starts the synthetic fixture server on port 18084 and stops it on exit. PLUG_PYTHON overrides the
# interpreter (default: the one uv resolves). Prints elapsed seconds at the end.
set -eu
cd "$(dirname "$0")/.."

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
    echo "Usage: $0 <simulator-UDID>" >&2
    echo "List UDIDs with: xcrun simctl list devices available" >&2
    exit 2
fi
udid="$1"
bundle=com.abubakarsidiq01.plug.app101
suite=PlugUITests/RequestScreenshotTests
start=$(date +%s)

xcrun simctl list devices available | grep -q "($udid)" || { echo "No available simulator with UDID $udid." >&2; exit 2; }
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl uninstall "$udid" "$bundle" 2>/dev/null || true
# The synthetic results sit in the Ruston demo zone; a simulator without a location takes the address path.
xcrun simctl location "$udid" set 32.528,-92.714

if [ -n "${PLUG_PYTHON:-}" ]; then
    py="$PLUG_PYTHON"
else
    py=$(uv run --no-project python -I -c 'import sys; print(sys.executable)')
fi

server=''
trap '[ -z "$server" ] || kill "$server" 2>/dev/null || true' EXIT
trap 'exit 130' INT TERM
if lsof -nP -iTCP:18084 -sTCP:LISTEN >/dev/null 2>&1; then
    echo 'Port 18084 is occupied; stop the old fixture server so current fixtures are served.' >&2
    exit 1
fi
"$py" ios/PlugUITests/Support/request_fixture_server.py 18084 >"${TMPDIR:-/tmp}/plug-smoke-fixture.log" 2>&1 &
server=$!
attempt=0
until curl --fail --silent --max-time 1 http://127.0.0.1:18084/health >/dev/null; do
    attempt=$((attempt + 1)); [ "$attempt" -lt 50 ] || { echo 'Fixture server did not start.' >&2; exit 1; }
    sleep 0.2
done
export TEST_RUNNER_PLUG_FIXTURE_URL=http://127.0.0.1:18084

status=0
xcodebuild test -project ios/Plug.xcodeproj -scheme Plug -destination "id=$udid" \
    -only-testing:"$suite/testProviderInboxSendsAnOfferAndConfirmsABooking" \
    -only-testing:"$suite/testProviderConfirmsWhileWithdrawingDoesNotCancel" \
    -only-testing:"$suite/testLiveCheckStartAndStop" \
    -only-testing:"$suite/testLiveCheckUnknownBeforeWeb" \
    -only-testing:"$suite/testScoutQuestionAndCredit" \
    -only-testing:"$suite/testComparePlacesWithoutInvitingScouts" \
    -only-testing:"$suite/testChoosingAnOfferWaitsForTheProviderThenConfirms" \
    -only-testing:"$suite/testReleasedReservationReturnsToTheOtherOffers" \
    CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
    || status=$?

echo "Smoke tier took $(($(date +%s) - start)) s (exit $status)."
exit "$status"
