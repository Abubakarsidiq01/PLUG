# iOS screens to files

Screen names are what a user sees. Root and tabs are in `App/PlugApp.swift`
(`RootView.tabs`). Tabs: Ask, Places, Inbox, Activity, Profile. Places shows
only when live checks are on; Inbox only for an account with a provider profile.
Folders `Ask`, `Reservation`, `Results` and `Scout` are empty:
those screens live in the files below, not in their folder.

| Screen (as users see it) | Swift file(s) |
| --- | --- |
| Launch splash | `App/PlugApp.swift` (`LaunchSplash`) |
| Welcome and sign in | `Features/Authentication/WelcomeView.swift`, `AuthenticationModel.swift`, `AuthenticationState.swift` |
| Phone code entry | `Features/Authentication/CodeEntryView.swift` |
| Terms and Privacy notice and text | `Features/Authentication/ConsentNotice.swift` (`LegalDocumentView`) |
| Ask tab (type an ask, progress, results) | `Features/Requests/AskView.swift` (home), `AskView+Composer.swift` (composer, tiles, voice button, cancel), `AskView+Answer.swift` (answer page, progress, booking card), `AskView+Offers.swift` (offer list, place answer, actions), `RequestModel.swift` |
| Offers, offer details, compare offers | `OfferDetailView.swift`, `OfferComparisonSheet.swift`, `AskView+Offers.swift`; business portrait and links in `BusinessViews.swift` |
| Place answer, sources, web answer | `AskResultViews.swift` (`PlaceSources`, `WebAnswerCard`), `AskDetails.swift` (`PlaceDetails`, `RequestDetails`) |
| Booking outcome, rate a job | `BookingOutcomeCard.swift`, `JobRatingForm.swift` |
| Search area picker (Change on the location line, Change area on no coverage) | `SearchAreaSheet.swift`; `RequestLocationModel.swift` |
| Voice dictation | `VoiceDictation.swift` |
| Places tab (know before you go) | `Features/Requests/KnowBeforeView.swift` (`KnowBeforeSheet`) |
| Featured reports and trends | `Features/Now/PlaceDiscovery.swift` (`FeaturedReports`, `PlaceTrends`) |
| Live checks, visit watch | `Features/Requests/LiveChecksView.swift` (`LiveChecksView`), `PlaceDiscovery.swift` (`VisitWatch`) |
| Scout | `LiveChecksView.swift` (`ScoutView`) |
| Inbox tab (provider requests, reply, booking) | `Features/Requests/InboxView.swift` (`InboxModel`, `InboxView`), `InboxItemView.swift` (list row, one request, offer note), `BookingCoordinationCard.swift` |
| Provider ratings, dispute | `Features/Requests/ProviderRatingsView.swift` (`ProviderRatingsView`, `DisputeForm`) |
| Provider setup (business, skills) | `Features/Requests/ProviderView.swift` (`ProviderOnboardingView`) |
| New-match alerts (local notifications) | `Features/Requests/LocalMatchAlerts.swift` |
| Activity tab (bookings, recent asks) | `Features/Activity/ActivityView.swift` (`RecentAsks`, `ActivityView`) |
| Profile tab | `Features/Profile/ProfileView.swift` (`ProfileView`) |
| Account settings, active sessions | `Features/Profile/ProfileView.swift` (`AccountSettings`, `ActiveSessionsView`) |
| Privacy and safety controls, blocks | `Features/Profile/AccountControls.swift` |
| Server health (engineering) | `Features/Engineering/HealthView.swift` |

Shared, not screens: API calls in `Features/Requests/RequestService.swift`,
data types in `RequestModels.swift`, design tokens in `Core/DesignSystem/`.
