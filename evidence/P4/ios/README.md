# Phase 4 place answers

Run `tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testPlaceExpiryAndUnverifiedFallback` on the dedicated simulator. These screenshots use synthetic reports from a local fixture server. No person was contacted.

- [Current](place-current.png) shows the wait range, source initials and report ages.
- [Expired](place-expired.png) shows Unknown after the fixture deadline passes with the screen open.
- [Details](place-expired-details.png) confirms that the old value is also hidden in the sheet.
- [Web fallback](place-unverified.png) keeps Unknown above a separate Not verified result with source and age.

Physical iPhone checks and a two-device Live Check remain on the [final checklist](../../../docs/FINAL_DEVICE_CHECKS.md).

## Live Checks pilot

| Requester | Scout |
|---|---|
| [Read before inviting](live-ready.png) | [Opt in for ten minutes](live-scout.png) |
| [Check progress or stop](live-asking.png) | [Answer a parking question](live-task.png) |
| | [See a credit receipt](live-credit.png) |

Run `tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testLiveCheckStartAndStop` for the requester and `tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testScoutQuestionAndCredit` for the Scout. Run them sequentially. The latter uses an isolated loopback fixture that simulates a member session. Neither screenshot flow delivers a push notification or verifies a real identity.

## Ask to Live Check

Run `tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testAskDisambiguatesBeforeLiveCheck` to reproduce the [branch choice](live-branches.png) and [review before inviting](live-branch-review.png) with the synthetic UI fixture. The API integration tests independently check exact matching, unsupported places, duplicate labels, conflicting replies, repeat contributors, and previously collected evidence with zero new invitations.

The local database has one Market Square and two Riverside Market branches. Ask “Is parking easy at Riverside Market right now?” to see a choice, or “How busy is Market Square right now?” to review a single location. Sending either Ask leaves the Live Check quota untouched.

## Connected local checks

Start `tools/run-phase4-local.sh` with Docker running. It builds the local API, creates a disposable PostGIS database on port 55441 and adds five synthetic places, including two branches with the same base name. The API listens on loopback port 18089. Stopping the script discards the test database. Keep the release flag off.

For a Debug simulator launch, set `PLUG_API_URL=http://127.0.0.1:18089`, `PLUG_REQUESTS_V2_ENABLED=YES` and `PLUG_LIVE_CHECKS_ENABLED=YES`. Open Ask → Know before you go → Live Checks & Scout. Guest sessions can ask. Only signed-in members can enroll as Scouts.

Run the following in a second shell while the local pilot is running.

```sh
node tools/p4-local-admission.mjs
TEST_RUNNER_PLUG_P4_LOCAL_CHECKS=YES TEST_RUNNER_PLUG_P3_LOCAL_BOOKING=YES TEST_RUNNER_PLUG_INTEGRATION_API_URL=http://127.0.0.1:18089 tools/ios-test.sh unit
# Run destructive database tests separately from the pilot.
tools/test-postgis.sh
```

The concurrency check sends four simultaneous retries, then races four independent starts for the remaining three slots. The database suite uses separate accounts with a test-only member role. It covers owner access, eligibility, skipped invitations, the hourly cap, credit replay, one reward per place per hour, expiry and opt-out. Never run these tests against staging or a shared database.

## Web fallback and evidence details

The [closed-check screenshot](live-web.png) uses a synthetic web guide. The human result remains Unknown. The separate web card carries the source, age and Not verified label. The [default](place-sources-default.png) and [largest Dynamic Type](place-sources-largest.png) captures show how an answer counts each contributor. No external web provider or remote push was used.

The following simulator tests passed separately on December 13, 2026.

- `testAnsweredPlaceEvidence` opens the explanation at both sizes.
- `testPlaceExpiryAndUnverifiedFallback` waits for expiry, verifies removal from Details, and checks the legacy Ask fallback.
- `testLiveCheckUnknownBeforeWeb` checks ordering and refresh on a closed Live Check.

The database tests inject a time-stamped catalog entry. They verify that no pre-window web result appears, human answers take precedence, disagreement stays Unknown and a malformed feed clears the fallback. Six prohibited Ask cases returned 422 and recorded refusal reasons without creating an Ask or Live Check. These are targeted regression tests. The full staging abuse review remains pending.


## December 19, 2026 comparison pilot

The connected local run passed all 111 PlugTests with both integration flags enabled. In the simulator, `testComparePlacesWithoutInvitingScouts` showed Unknown for Market Square and Quiet for East Market. The primary place stayed identified on the Live Check action. Separate scenarios passed for start, recovery and stop, the unverified fallback, and Scout opt-in, credit and opt-out. To repeat the comparison, run `tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testComparePlacesWithoutInvitingScouts`. These are synthetic conditions. No real-world wait time was measured.

The isolated backend run with `PLUG_LOCAL_WEBHOOK_DRILL=YES tools/test-postgis.sh` passed 362 tests with zero skipped. The simulated retry drill processed 6,000 deliveries, recorded 60 transitions and recognized 5,940 duplicates. No external carrier was used.
