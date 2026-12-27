# iOS screens to files

Screen names are what a user sees. Root and tabs are in `App/PlugApp.swift`
(`RootView.tabs`). Tabs: Ask, Places, Inbox, Activity, Profile. Places shows
only when live checks are on; Inbox only for an account with a provider profile.
Folders `Activity`, `Ask`, `Reservation`, `Results` and `Scout` are empty:
those screens live in the files below, not in their folder.

| Screen (as users see it) | Swift file(s) |
| --- | --- |
| Launch splash | `App/PlugApp.swift` (`LaunchSplash`) |
| Welcome and sign in | `Features/Authentication/WelcomeView.swift`, `AuthenticationModel.swift`, `AuthenticationState.swift` |
| Phone code entry | `Features/Authentication/CodeEntryView.swift` |
| Terms and Privacy notice and text | `Features/Authentication/ConsentNotice.swift` (`LegalDocumentView`) |
| Ask tab (type an ask, progress, results) | `Features/Requests/AskView.swift` (`AskView`), `RequestModel.swift` |
| Offers, offer details, compare offers | `AskView.swift` (`OfferDetailView`, `OfferComparisonSheet`) |
| Place answer, sources, web answer | `AskView.swift` (`PlaceDetails`, `PlaceSources`, `WebAnswerCard`) |
| Booking outcome, rate a job | `AskView.swift` (`BookingOutcomeCard`, `JobRatingForm`) |
| Search area picker | `AskView.swift` (`SearchAreaSheet`); `RequestLocationModel.swift` |
| Voice dictation | `AskView.swift` (`VoiceDictation`) |
| Places tab (know before you go) | `Features/Requests/KnowBeforeView.swift` (`KnowBeforeSheet`) |
| Place directory and trends | `Features/Now/PlaceDiscovery.swift` (`PlaceDirectory`, `PlaceTrends`) |
| Live checks, visit watch | `Features/Requests/LiveChecksView.swift` (`LiveChecksView`), `PlaceDiscovery.swift` (`VisitWatch`) |
| Scout | `LiveChecksView.swift` (`ScoutView`) |
| Inbox tab (provider requests, reply, booking) | `Features/Requests/InboxView.swift` (`InboxView`, `InboxItemView`, `BookingCoordinationCard`) |
| Provider ratings, dispute | `InboxView.swift` (`ProviderRatingsView`, `DisputeForm`) |
| Provider setup (business, skills) | `Features/Requests/ProviderView.swift` (`ProviderOnboardingView`) |
| New-match alerts (local notifications) | `Features/Requests/LocalMatchAlerts.swift` |
| Activity tab | `App/PlugApp.swift` (`ActivityView`) |
| Profile tab | `App/PlugApp.swift` (`ProfileView`) |
| Account settings, active sessions | `App/PlugApp.swift` (`AccountSettings`, `ActiveSessionsView`) |
| Privacy and safety controls, blocks | `Features/Profile/AccountControls.swift` |
| Server health (engineering) | `Features/Engineering/HealthView.swift` |

Shared, not screens: API calls in `Features/Requests/RequestService.swift`,
data types in `RequestModels.swift`, design tokens in `Core/DesignSystem/`.
