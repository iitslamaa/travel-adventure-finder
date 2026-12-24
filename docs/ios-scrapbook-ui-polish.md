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
