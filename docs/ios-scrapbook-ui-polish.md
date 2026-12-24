# SwiftUI scrapbook polish

## Design constraints

Retain the existing scrapbook backgrounds, torn paper art, photography, paper
surfaces, score palette, navigation structure and iconography. This is a
usability and consistency pass rather than a visual redesign.

## Screen and component audit

- Discovery: search, sort, country cards, world map and score map previews.
- Country detail: visible labeled list actions, no floating icon overlap,
  consistent paper header and bottom safe space.
- Visited countries and bucket list: searchable lists, visible Add action,
  independent one-tap state controls, clear bulk-picker selection and save
  feedback. The same row presents an aligned score, flag and name, followed by
  bookmark and visited controls; long localized names can wrap.
- Seasonality: month selection, clear touch targets and preview list actions.
- Planner: common paper section surfaces, natural wrapping and aligned chevrons.
- Profile, social, friends and requests: readable settings, consistent
  controls, and floating-bar spacing.
- Shared components (including Media and More via the tab shell): paper
  contrast, warm ink, gentler shadows, touch target sizes, selected states, and
  safe spacing for content above the floating tab bar. Preserve score colors
  while darkening text for legibility.

This scope intentionally leaves artwork, photo content, detailed screen
layouts that already work, data schemas and app feature behavior unchanged.
A shared component adjustment may affect many screens; this does not mean
every leaf screen or localization received manual visual inspection.

## Behavior and reliability

Country list buttons request a particular state, not a blind toggle. Visited
and bucket state are independent. Repeated taps during a write are guarded;
failures revert the displayed selection and show an error. Bulk selection
applies only explicitly changed items, waits for save completion, and does
not close on a failed save. Local and remote membership state are reconciled
without overwriting unrelated countries. No migration or production data
rewrite is required.

## Validation

- Native simulator QA: Discovery country list and detail, Plan root, visited
  list, and reversible draft selection in the Add picker on iPhone 17.
- The aligned score/flag/name layout was visually verified on iPhone 17 (iOS 26.1) and vish (iOS 17.5). On vish, all five tab roots opened; country detail and the 52-country visited list were also checked, including a long name that wraps correctly.
- Isolated Swift membership test covers additions, removal, independent
  lists, idempotence, failures, concurrent refresh, account switch, and guests.
- Country catalog, page-refresh, performance, and trip-expense regression
  scripts pass; shared membership accessibility strings are localized in
  all 33 supported languages.
- No real visited-list or bucket-list membership was changed as part of QA.
  The simulated service tests do not establish live server behavior.

## Follow-up: restore Social and fix iOS 17 sheet crash

The original polish changed the Social action row from a fixed square height
to a minimum height while its child buttons still requested unlimited height.
This introduced an unwanted layout regression. Social now uses the original
screen implementation from the base commit, including the original shared
paper-card tint and shadows.

On vish (iOS 17.5), Xcode stopped in SwiftUI's type-metadata reflection
while constructing `PlanningCountryPickerView` (a null program counter
followed by a `nonisolated(nonsending)` function metadata accessor).
The picker save callback now explicitly uses `@MainActor` isolation, matching
the previously fixed notification sheet pattern. The regression script checks
that both the stored closure and initializer carry the annotation.

On the corrected vish build, Social's three square cards and populated activity
feed were visually inspected. Opening the visited picker no longer crashes:
selecting a temporary draft enabled Save, deselecting it disabled Save, and
closing the picker returned to the unchanged 52-country list. Xcode remained
in the running state after this interaction. No live membership was edited.

## Follow-up: app-wide page viewport and dock clearance

Friends previously subtracted the entire tab-bar height from a viewport
that iOS had already partially reserved. This left a large strip of unused
background above the dock while the notebook clipped remaining friends.
The new shared viewport measures the actual upper edge of the floating
dock in global coordinates and reserves only the necessary overlap plus
an 8-point gap (10 for map drawers). A dock-free modal uses its native
layout. Paper clipping is confined to the notebook's rounded border.

The source audit covers all tab roots and docked navigation routes:
Discovery, country lists/details, score and discovery maps and map drawers,
When To Go and its country detail sheet, Social, Friends, Requests, own and
other profiles, visited and bucket lists, trip planner/list/composer/detail,
basics/friends/availability/countries/itinerary editors, checklist, visas,
packing, app guides, expenses, trip score breakdown, Media, More, Feedback,
and Legal. Requests now has a single scrolling viewport for incoming,
search and sent sections instead of nested, hard-limited scroll areas.
Auth, full-screen settings, and dock-free sheets retain their independent
safe-area layouts. Short pages do not stretch cards to fill unused space.

### Simulator validation (this follow-up)

- iPhone 17 (iOS 26.1): Friends, Requests, own profile and settings sheet,
  Discovery country list and country detail, Plan, Trip Planner, New
  Zealand trip detail, Expenses and Add Expense sheet, Media, More, Legal.
- vish (iOS 17.5): Friends, another user's profile, Requests, When To Go
  including country drawer and full details sheet, world map, Plan, Visited,
  Bucket List, Add Countries sheet with a reversible draft selection and
  unchanged 52-country count, Trip Planner, New Zealand detail, checklist,
  Visas, Apps to download, What to pack, and Expenses. Xcode remained running.
- The Friends notebook ends just above the dock in both screenshots; the
  original background, paper texture, avatar rows, and navigation remain.
  The New Zealand expense total and outstanding balance match both devices.
- The new `scripts/test-swift-dock-layout.py` compiles the actual Swift
  clearance calculation and checks dock overlap, safe area already reserved,
  keyboard, nil modal geometry, invalid geometry, and route adoption.
  All six Swift regression scripts passed (dock, country membership,
  catalog, refresh, performance, expenses).
- Unknown: not every leaf route, locale, dynamic type setting, long-list
  scroll position, or keyboard/empty/loading combination was manually
  inspected. Simulator automation did not reliably reproduce a long swipe
  on Friends; no claim is made that the final row was reached manually.
  The source and viewport tests cover the common layout fix. No actual trip,
  membership, friend request or expense was edited in this validation.

## Final visual QA follow-up

- Trip Score now uses a six-cell eager grid with matched row heights and
  descriptions that can wrap without an arbitrary three-line cutoff.
- Visa checklist titles allow vertical wrapping for long traveler/country
  strings. The native text field respects mixed-script reading direction;
  no stored title or checklist completion state is changed.
- Both final layouts were inspected on vish (iOS 17.5) and iPhone 17
  (iOS 26.1). Score cards aligned in both rows and visa strings were fully
  visible. The final iPhone build succeeded and ran; no app crash was
  observed while navigating Trip Planner, New Zealand, Trip Score,
  Planning Checklist and Visas. The language metric showed N/A on both
  devices, independently of layout; source scoring logic was not changed.
- Additional visual coverage included trip basics, country and traveler
  editors, expense settlement/detail/editor, other profiles, packing,
  app guides, settings, feedback and legal routes. This is a broad
  representative review, not an exhaustive locale or state matrix.
- All six Swift regression scripts rerun successfully after the final edits.
