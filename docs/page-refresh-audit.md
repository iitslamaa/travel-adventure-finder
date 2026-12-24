# Native iOS page refresh policy

## Behavior

The app uses a cache-first, revalidate-on-entry strategy for remote-backed
screens. The native pull-to-refresh gesture and the view's appearance/active
scene lifecycle share one awaited operation per page identity. The user can
keep reading the cached content during a revalidation. Only the visible
screen starts its lifecycle task; there is no application-wide polling loop.
The map has an accessible explicit refresh control instead of intercepting
its pan gesture. Country data uses the existing conditional HTTP and shared
in-flight request path. Friend and trip refreshes bypass their read caches
without changing their normal cache-first behavior in other contexts.

Remote updates to the currently viewed trip are consumed from the shared
planner store. The expense screen keeps its local baseline while a composer
or settlement is open, and applies only changed/deleted expense IDs to the
latest snapshot on save. Existing currency/receipt data and other members'
new expense rows are preserved. Checklist and settings editors keep dirty
drafts; picker refreshes update choices rather than resetting selections.
The existing trip sync and optimistic-write policy is retained, including
retention of local-only/offline trips.

## Scope and screen audit

| Screen | Refresh |
| --- | --- |
| Discovery home, country list, country details | Revalidate catalog; detail also reloads engagement, visa context and language context |
| World maps | Revalidate scores on entry/foreground, explicit refresh button |
| When to Go | Revalidate country catalog instead of recomputing the same cached list |
| Social activity | Revalidate friends and feed; keep last successful feed on error |
| Profile, friends, friend requests | Refresh account data, requests and friends using network reads |
| Visited and bucket lists | Revalidate personal lists and country catalog; pull works even with no items |
| Trip Planner list and notification center | Refresh trip and inbox data on entry/foreground, shared in-flight trip read |
| Trip detail | Update from latest shared trip snapshot and refresh country/traveler context |
| Expenses and outstanding balances | Refresh the trip and exchange-rate cache; preserve expense/settlement drafts |
| Trip checklist and trip stats | Refresh shared trip data; keep unsaved checklist drafts |
| Create trip, edit travelers, edit destinations | Revalidate available country/friend choices; keep selections |
| Account settings | Refresh only clean settings drafts; do not overwrite edits made during fetch |

The Media and More landing cards, legal copy, feedback/auth forms and local
settings/draft-only editors do not have a remote collection to refresh. They
are deliberately not given a fake spinner or a reload that deletes current
input. Packing/visa checklist sub-editors use their parent's editable draft.
This PR targets Swift iOS; no React Native or web behavior is changed.

## Validation

- `python3 scripts/test-swift-page-refresh.py` — coalescing, revisits,
  scope isolation, three-way expense updates, and localization.
- `python3 scripts/test-swift-performance.py` — trip cache invalidation,
  request sharing, and localized formatters.
- `python3 scripts/test-swift-trip-expenses.py` — original currencies,
  locked rates, settlement, and PDF/CSV export regressions.
- Swift production source typecheck for iOS 17 with the project's
  MainActor isolation and cached package modules (preview macros excluded).

Manual simulator acceptance checklist (two test accounts, no production data
changes): enter every remote-backed page, swipe down, leave and re-enter,
foreground the app, and verify that a test-account change is visible without
a manual swipe. Test network failure, empty lists, the map refresh control,
and an open unsaved expense/checklist/settings draft. Confirm that normal
navigation, scroll position, and expense exports remain intact.

### Native simulator findings

Actual Xcode debug builds ran on iPhone 17 (iOS 26.1) and vish (iOS
17.5). Testing used the signed-in accounts and existing trip data without
changing expenses or saving editor drafts. The first build caught a missing
Combine import under the project's Swift import-visibility settings.
Runtime testing caught and fixed a missing live-trip store dependency, an
unsafe checklist localization format, and an async callback metadata crash
on the older SwiftUI runtime. The fixed screens were subsequently opened
again on both simulators and their revalidation traces completed. All 21
reachable refresh call sites produced completed appearance traces across the
iterative native test runs on each simulator; the world-map refresh button
produced completed manual-button traces on each simulator. An iPhone 17
Home/reopen test preserved the Expenses screen and completed a fresh
foreground revalidation.

The debug-only page trace distinguishes appearance/foreground, pull, and
explicit-button requests. A start/finish trace verifies that the refresh
operation was invoked and returned; it does not prove that a remote mutation
was propagated, nor that a fetch succeeded when the network is unavailable.
The computer controller could not reliably produce touch gestures, so the
tester performed native pulls on both simulators. Xcode recorded the start
and finish of a pull on iPhone 17's trip detail. A controlled round-trip sync
check used the existing notification test trip with the same signed-in
account on both devices: a temporary title change saved on vish appeared
after reopening the planner on iPhone 17; the original title was then
restored on iPhone 17. The tester confirmed a pull on vish retrieved the
restored title. No real-trip expense records were changed.

The two-device pull and round-trip sync acceptance gates passed. This is
not exhaustive gesture testing on every screen, testing across distinct
accounts, or offline/network-failure acceptance testing. Static/draft-only
screens and the unused ScoreWorldMapView (no navigation references) are
excluded from the currently reachable server-backed screen count.
