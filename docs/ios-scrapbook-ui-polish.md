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
