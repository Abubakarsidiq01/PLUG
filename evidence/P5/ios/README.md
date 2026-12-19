# Phase 5 simulator evidence

The screenshots use a loopback fixture and synthetic users. The values illustrate the interface. Separate database tests exercise real score calculations.

- [Submit a rating](rating.png) and [receive a receipt](receipt.png) after a completed booking.
- [Read an approved review](provider-rating.png), [explain a dispute](dispute-reason.png) and [see the hold](dispute-held.png) under Inbox → Ratings and reviews.

Run the UI scenarios on the dedicated simulator.

```sh
tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testCompletedBookingAcceptsOneRating
tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testProviderDisputesRatingAndSeesHold
```

Run TrustScoreTest on a fresh disposable PostGIS database with no separate request worker. Its test clock advances independently. The review lifecycle test uses an in-memory mailbox. The Playwright staff console test uses synthetic server responses. No real email delivery or physical iPhone was tested.

The [verified provider preview](verified-provider.png) uses synthetic verification evidence. The separate trust database tests check grant, incident removal and re-earning after the full clean period and hold.

## Profile → Settings and help

[Default](settings-default.png) and [largest Dynamic Type](settings-largest.png) show a synthetic guest on the simulator. Run `tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testAccountSettings` to verify the mute switch survives reopening the sheet and the privacy notice opens. LocalMatchAlertsTests checks account isolation and suppression of previously processed matches. The switch affects local provider alerts on this installation only. Physical-device delivery, the iPhone Settings handoff and server preferences remain unverified.

## Account safety

The [report and block screen](report-and-block.png) and [notification choices](notification-choices.png) use the loopback fixture server. The interaction scenario submits a report, cancels a block, confirms it, then reopens the reference from Settings and unblocks. The preferences scenario saves and reopens the server choices. Reproduce with the following commands.

```sh
tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testInteractionSafety
tools/ios-test.sh ui PlugUITests/RequestScreenshotTests/testSafetyPreferences
```

The separate TrustScoreTest suite uses real PostGIS and MockMvc. It covers ownership, privacy, revision conflicts, retries, audit minimization, two-way exclusion and reservation behavior. This evidence does not cover APNs, real moderation decisions on submitted reports, or a connected iPhone.
