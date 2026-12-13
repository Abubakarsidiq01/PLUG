# Final iPhone verification

The owner moved physical iPhone verification to the end of development on December 13, 2026. Continue iOS implementation, simulator checks, API integration and accessibility audits during each phase. Keep device results pending until observed on hardware. This changes sequencing only. Retain earlier gate records and release protections.

## Before release

- [ ] Record the release candidate, iPhone model, iOS version, accounts, environment, date and tester. Verify clean install, update, session restore, guest upgrade, sign-out and enabled sign-in methods.
- [ ] Run service requests and place questions at default and largest text sizes. Check permission denial, connectivity loss, relaunch and retry.
- [ ] P3 on staging. Use separate customer and provider sessions. Capture a real match, notification sound and category, caps, decline, offer, selection, confirmation and recovery. Match device outcomes to sanitized server request IDs.
- [ ] Run the [booking VoiceOver walkthrough](../evidence/P3/a11y/README.md). Include both roles. Keep the live SMS decision separate. SMS stays off until funded and approved for a consenting test number.
- [ ] P4 on staging. Use two phones for a public place Live Check. Verify opt-in, privacy, notification limits, deep links, one credit per eligible answer, conflicts, expiry, Unknown and an unverified web fallback. Read the source strip and time changes with VoiceOver.
- [ ] P5 on staging. Use disposable accounts to verify account controls, notification choices, blocking, a completed-job rating, a dispute and confirmed deletion. Check session revocation on a second device. Verify Dynamic Type, VoiceOver and canceling destructive actions.
- [ ] Add the physical checks from each remaining phase as it lands. Repeat affected flows after fixes. Attach default and accessibility screenshots, recovery evidence and redacted traces under each phase.
- [ ] Review all outstanding checks and exceptions with a mitigation, owner and expiry. Record only decisions actually made by the owner. Do not release while required checks remain unresolved.
