# App performance pass

## Scope
This branch starts from main and is intentionally separate from the Flight Paths and Media Guides work. It changes neither the design system's appearance nor the feature set, database schema, expense ledger, settlement rules, localized strings, notification dispatch, or user records. It focuses on avoidable work in the existing native iOS application, the React Native client, and their country data API. This is a source audit and regression-tested optimization pass, not a measured device FPS or latency benchmark.

## Repository coverage and decisions

| Surface | Findings and changes | Remaining measurement |
| --- | --- | --- |
| iOS root, tab stacks, navigation | Root no longer observes unused score data or profile updates intended for an individual route; tab switching no longer creates an extra run-loop lockout and invalidation. Repeated inset values are ignored. | Cold/warm launch, rapid tab changes, back-stack preservation, keyboard and sheet transitions on both simulators and a physical device. |
| Auth and onboarding | Keep the current sign-in flow and guest/onboarding semantics. RN reads local intro state and session in parallel; independent profile, bucket and visited reads overlap. | Measure account switching and initial-session refreshes; verify sign-in and sign-out on-device. |
| Discovery, country list, detail, search | Cache normalized localized search names and score calculations across search/sort operations; only rebuild for relevant data, weights, month or locale changes. Coalesce country reads across screens; re-use decoded country data after HTTP 304 instead of decoding and writing unchanged JSON again. | Profile date-sensitive and personalized score updates, slow/offline API, hundreds of results, filtering and opening details. |
| Discovery/score maps, seasonality | Compare actual rendering inputs before changing map overlays; use existing renderer paths for hit testing; decode each geometry dataset lazily once. Avoid duplicate seasonality recalculations; consume newly emitted preferences. RN defers loading full-detail GeoJSON until a selected country needs it. | Map pan, zoom, selection and deselection; memory after loading both map resolutions; inspect residual overlay rebuild costs with Instruments. |
| Profile, friends, social feed | Narrow root observation; lazy feed rows; expensive debug-message interpolation now opt-in; reduce portrait asset dimensions to fit display size. | Feed scrolling, profile image cache hits, friend requests, editing settings, long lists and account changes. |
| Bucket list, visited countries, My Travels | Shared score/list and account read work reduced; preserve existing writes and list state. Swift views already use lazy list patterns in key paths. | Large lists, toggle latency, offline writes, map overlays and refresh. |
| Group planner, checklist, expenses | Atomically coalesce concurrent trip fetches per user; invalidation cancels outdated reads so they cannot replace post-write results; no unconditional JSON encoding for diagnostic byte counts; reuse text link detector; lazy expense rows; decode resized avatars. | Larger group trips, simultaneous edits, settlement, CSV/PDF export, pull-to-refresh and existing mixed-currency expenses. |
| Shared design system, language, currency, dates | Downsample oversized title texture, portrait and small currency/sign-in artwork without changing layout or aspect ratio. Reuse bounded locale-keyed date and number formatters; resolve currency symbols lazily rather than scanning the complete catalog for each launch. | Visual quality at largest supported display scale; right-to-left layouts; switching system/app languages and region. |
| More, settings, feedback, legal, media | Shared assets, root navigation and formatters benefit these screens. Keep static/small pages as-is; no speculative changes to feedback submission or legal contents. Media is not the separate pending Media Guides branch. | Open/dismiss each screen, keyboard responsiveness, slow-network error paths. |
| React Native routes and shared hooks | Memory-only, bounded country cache scoped to account; coalesce loads and show warm results on navigation; guard unmounted requests. Prioritize light map data before detailed geometry. | Release-mode JS/UI thread frame times, map memory, navigation, tabs, list render cost; do not count development-mode timings as release performance. |
| Next.js country API and providers | One authenticated identity lookup per full request; parallel preference/profile queries and independent public data reads; lite requests skip unused personalized reads. Batch World Bank GDP into paginated latest-nonempty responses and coalesce simultaneous requests; short retry cooldown and prior data fallback during failures. Avoid FX fetch when there are no currency mappings. Reuse GDP extrema during facts scoring. | Compare cold/warm API p50/p95, response size, provider errors and authenticated vs anonymous payloads against production traces. |
| Other web routes and Supabase | Inventory remaining advisory, airport, country, seasonality, weights and health routes, migrations, functions and seeds. No speculative schema/index changes or production writes without workload evidence. Notification and feedback functions are not on most local interaction critical paths. | Review query plans and production timings for measured hot queries before considering indexes, RPCs or schema changes. |

## Deterministic measurements
- Seven existing PNG resources across iOS and RN: ~26.62 MiB → ~6.10 MiB on disk (20.52 MiB smaller, about 77% reduction in these assets; not an app bundle or runtime RSS measurement). The native repeated title texture goes from 4910×1554 to 2304×729, reducing a hypothetical 4-byte-per-pixel decoded buffer from ~29.1 MiB to ~6.4 MiB.
- The native trip cache and RN country cache tests each exercise 20 concurrent reads of one scope and observe one loader invocation. Test account scope isolation, warm reads, failure recovery and invalidation (as applicable).
- The World Bank fixture exercises a 200+ country lookup with 20 concurrent callers and one provider request when one page is returned. Pagination is supported; production latency and page counts depend on the provider.
- Existing money/settlement, locale and CSV/PDF export regression suite remains required.

## Run checks
From the repository root with Node dependencies installed and Swift available on macOS:
```sh
node scripts/test-app-performance.mjs
python3 scripts/test-swift-performance.py
python3 scripts/test-swift-trip-expenses.py --typecheck-ios
(cd apps/mobile && ./node_modules/.bin/tsc --noEmit --incremental false)
(cd apps/web && ./node_modules/.bin/tsc --noEmit --incremental false)
git diff --check
```

## Release validation / next iteration
Profile a release build on a physical iPhone plus the two project simulators. Use Instruments (App Launch, Time Profiler, Allocations, Animation Hitches and Network). Record before/after median and p95 tap-to-first-frame, launch-to-interactive, transition hitch rate, frame time, peak memory and bytes/request counts. Record device, iOS version and cold versus warm cache conditions. Test every major route above, authenticated and guest. Focus on main-thread stalls, dropped frames and slow network waits; avoid increasing animation durations merely to disguise stalls. Review device traces before making claims about responsiveness or shipping another performance change. Preserve original expense currencies, account separation, localization, and offline behavior throughout.
