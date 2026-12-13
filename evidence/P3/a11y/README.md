# Booking accessibility

The December 13 simulator run of `RequestScreenshotTests/testBookingAccessibilityAudit` checked the pending and confirmed cards with Apple's accessibility audit. It also checked that the booking reference exposes four individually spaced characters. The two reports retain 14 accepted Dynamic Type findings for scaled text and capped tab labels under the existing test policy. Repeat the audit after layout changes.

The automated test checks labels and layout. Hearing the announcements on an iPhone remains an open G3 check.

## Physical iPhone walkthrough

Use two test accounts on staging with live SMS disabled. Turn on VoiceOver on the customer phone. Run once with default text and again at the largest accessibility size.

1. Choose an offer. Read the pending heading, reference one character at a time, agreed price, start time and deadline. Leave focus on a price or time row during polling.
2. Confirm through the provider session. Check that VoiceOver announces confirmation once, keeps focus usable and reads the same reference and terms. Refresh again and check for repeated announcements.
3. Repeat with two offers. Release the first selection. Verify the message says nothing was booked, the alternate remains reachable and the withdrawn offer disappears.
4. Let a single offer time out. Verify the phone says nothing was booked and offers no stale selection. Check the cancellation path separately.

Record device model, OS, text size, build, actual speech, focus behavior, outcome and correlated server request IDs. Exclude account and contact details.
