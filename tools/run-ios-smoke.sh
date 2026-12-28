#!/bin/sh
# Smoke tier of the iOS UI tests: eight core request and Live Check flows, run on every UI change.
# Builds once (build-for-testing), then runs the 8 RequestScreenshotTests with test-without-building.
# The full screenshot suite is for before a PR only (tools/run-phase2-ui-evidence.sh).
# Each run uninstalls the app first: Live Check state lives in UserDefaults (recoveryKey) and would leak.
#
#   tools/run-ios-smoke.sh <simulator-UDID>
#
# PLUG_SMOKE_SHARDS=2  split the tests over the simulator and one clone of it, each with its own
#                      fixture server (ports 18084, 18085): /__test/latest-request is global per server.
# PLUG_SKIP_BUILD=1    reuse the last build-for-testing output (no source change since).
# PLUG_PYTHON overrides the interpreter (default: the one uv resolves). Prints elapsed seconds at the end.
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
sign='CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER='
start=$(date +%s)

line=$(xcrun simctl list devices available | grep "($udid)") || { echo "No available simulator with UDID $udid." >&2; exit 2; }
name=$(printf '%s\n' "$line" | sed -E 's/^ +(.*) \([0-9A-F-]+\).*/\1/')
sims="$udid"
if [ "${PLUG_SMOKE_SHARDS:-2}" = 2 ]; then
    second=$(xcrun simctl list devices available | sed -nE "s/^ +$name PLUG UI 2 \(([0-9A-F-]+)\).*/\1/p" | head -n 1)
    if [ -z "$second" ]; then
        xcrun simctl shutdown "$udid" 2>/dev/null || true
        second=$(xcrun simctl clone "$udid" "$name PLUG UI 2")
    fi
    sims="$udid $second"
fi

if [ -n "${PLUG_PYTHON:-}" ]; then
    py="$PLUG_PYTHON"
else
    py=$(uv run --no-project python -I -c 'import sys; print(sys.executable)')
fi

pids=''
trap 'for p in $pids; do kill "$p" 2>/dev/null || true; done' EXIT
trap 'exit 130' INT TERM
port=18083
for sim in $sims; do
    port=$((port + 1))
    xcrun simctl boot "$sim" 2>/dev/null || true
    xcrun simctl bootstatus "$sim" -b >/dev/null
    xcrun simctl uninstall "$sim" "$bundle" 2>/dev/null || true
    # XCTest sometimes denies the location prompt on a fresh install; grant it up front.
    xcrun simctl privacy "$sim" grant location-always "$bundle"
    # The synthetic results sit in the Ruston demo zone; a simulator without a location takes the address path.
    xcrun simctl location "$sim" set 32.528,-92.714
    if lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1; then
        echo "Port $port is occupied; stop the old fixture server so current fixtures are served." >&2
        exit 1
    fi
    "$py" ios/PlugUITests/Support/request_fixture_server.py $port >"${TMPDIR:-/tmp}/plug-smoke-fixture-$port.log" 2>&1 &
    pids="$pids $!"
    attempt=0
    until curl --fail --silent --max-time 1 http://127.0.0.1:$port/health >/dev/null; do
        attempt=$((attempt + 1)); [ "$attempt" -lt 50 ] || { echo 'Fixture server did not start.' >&2; exit 1; }
        sleep 0.2
    done
done

if [ "${PLUG_SKIP_BUILD:-}" != 1 ]; then
    # shellcheck disable=SC2086
    xcodebuild build-for-testing -project ios/Plug.xcodeproj -scheme Plug -destination "id=$udid" $sign >"${TMPDIR:-/tmp}/plug-smoke-build.log" 2>&1 \
        || { grep -E 'error:' "${TMPDIR:-/tmp}/plug-smoke-build.log" | head -8 >&2; echo 'Build failed.' >&2; exit 1; }
fi

tests='testProviderInboxSendsAnOfferAndConfirmsABooking testRunningCheckIsSetAsideFromAskAndResumedFromPlaces testScoutQuestionAndCredit testChoosingAnOfferWaitsForTheProviderThenConfirms
testProviderConfirmsWhileWithdrawingDoesNotCancel testLiveCheckUnknownBeforeWeb testComparePlacesWithoutInvitingScouts testReleasedReservationReturnsToTheOtherOffers'
[ "$(echo "$sims" | wc -w | tr -d ' ')" = 2 ] || tests=$(echo "$tests" | tr '\n' ' ')
index=0
runs=''
for sim in $sims; do
    index=$((index + 1))
    rm -rf "${TMPDIR:-/tmp}/plug-smoke-$index.xcresult"
    only=$(printf '%s\n' "$tests" | sed -n "${index}p" | tr ' ' '\n' | sed "s|^.|-only-testing:$suite/&|" | tr '\n' ' ')
    # shellcheck disable=SC2086
    TEST_RUNNER_PLUG_FIXTURE_URL=http://127.0.0.1:$((18083 + index)) xcodebuild test-without-building \
        -project ios/Plug.xcodeproj -scheme Plug -destination "id=$sim" $only $sign -resultBundlePath "${TMPDIR:-/tmp}/plug-smoke-$index.xcresult" \
        >"${TMPDIR:-/tmp}/plug-smoke-test-$index.log" 2>&1 &
    runs="$runs $!"
done
status=0
index=0
for run in $runs; do
    index=$((index + 1))
    wait "$run" || { status=1; grep -E 'error:|Test Case.*failed|Executed [0-9]+ tests' "${TMPDIR:-/tmp}/plug-smoke-test-$index.log" | tail -8 >&2; }
done

echo "Smoke tier took $(($(date +%s) - start)) s (exit $status). Logs: ${TMPDIR:-/tmp}/plug-smoke-test-*.log Results: ${TMPDIR:-/tmp}/plug-smoke-[0-9].xcresult"
exit "$status"
