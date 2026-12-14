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
