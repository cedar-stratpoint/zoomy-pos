# Changelog — ZoomyPOS

Notable changes to the POS app (`zoomy-pos`). The shared Coop dashboard has its
own changelog in `../zoomy-observability-dashboard/CHANGELOG.md`.

Conventions: work flows `feature → develop → staging` (never `main` without
sign-off); Conventional Commits; **no Claude co-author trailer**. POS schema
work is additive-only (`pos_*`) and developed against Staging Supabase
(`syxwixxzmytvhwhkwdvw`); the reviewed SQL is mirrored in `supabase/pos_schema.sql`.

Dates are local working dates (GMT+8). Newest first.

---

## 2026-12-15 — Ended events send leftover stock back to the Office at 6:00 AM — `feat`

Owner: "make done event stocks automatically move back to Office", with a trail of when each product came back.
Reverses per-event stock D2 ("nothing moves on its own"). Plan: `../docs/plans/2026-12-15-event-stock-auto-return.md`.

- `supabase/event_auto_return_2026-12-15.sql` (additive): `pos_events.keep_stock` ("Keep at event", default off),
  `set_pos_event_keep_stock(event_id, keep)` and `pos_auto_return_ended_events(today)` (service role only), and the
  pg_cron job `pos-event-auto-return` at 22:00 UTC (6:00 AM Manila).
- Ended = closed, or end date before today (per-event D9). Each ended, not-kept event's positive leftovers go back
  through the existing `return_event_stock`, by "Coop (automatic)"; short products stay short (D10). The movements
  (transfer-out / transfer-in, one transfer_id) are the trail; no new table.
- `upsert_pos_event` never touches `keep_stock`, so a POS edit of an event keeps the choice. No app change.
- Applied Dec 15 to old Staging (`syxwixxzmytvhwhkwdvw`) and Pro Staging (`aufeohbqrxpvylfdvsps`); scenario test
  `supabase/tests/event_auto_return_test.sql` green (rolled back). Prod not authorized.

## 2026-12-07 — Web builds clear the bundler cache — `build`

After the Supabase settings were fixed, the second GitLab staging deploy (job 204084) still shipped the same bundle (`entry-2c660e8d…`) with no Supabase URL. Expo inlines `EXPO_PUBLIC_*` when Metro transforms a file, and Metro keeps its transform cache in the runner's temp folder between jobs, so the Mac reused the first build's output, made without the URL. GitHub's runners started clean every time, which is why this never showed before.
- **`build:web`** now runs `expo export --platform web --clear`, so every web build reads the current environment. It costs nothing on a clean machine and a little time on the Mac.

## 2026-12-07 — GitLab deploys stop if the Supabase settings are missing — `ci`

The first GitLab staging deploy (job 204070) went live with sync off: the bundle had no Supabase URL. `EXPO_PUBLIC_SUPABASE_URL` was saved in Vercel as a **Sensitive** variable, and Sensitive values are write-only, so `vercel pull` returns them empty (Vercel's own builds could read them; a runner build cannot). Expo inlines `EXPO_PUBLIC_*` at build time, and `lib/supabase.ts` quietly turns sync off when either is missing, so nothing failed.
- **`.gitlab-ci.yml`**: after `vercel pull`, the deploy fails unless `EXPO_PUBLIC_SUPABASE_URL` and `EXPO_PUBLIC_SUPABASE_ANON_KEY` both have a value. A production build can no longer ship with sync off.
- **Vercel (zoomy-pos, Preview and Production)**: `EXPO_PUBLIC_SUPABASE_URL` re-added as a normal variable. The URL is not a secret: it ships in every POS bundle.

## 2026-12-07 — POS builds and deploys from GitLab, not GitHub — `ci`

GitHub is being retired. Until now every POS push deployed twice: Vercel's GitHub integration built our team's `zoomy-pos` project (Product Strategy, Pro; billed build time), and `.github/workflows/deploy.yml` deployed a co-worker's personal Vercel project (which owns `zoomy-pos-staging.vercel.app`). Owner decision: keep our team project only, and deploy only `main` and `staging`.
- **`.gitlab-ci.yml`**: every push runs `quality` (typecheck + tests). `staging` deploys a preview aliased to **https://zoomy-pos-cedar-staging.vercel.app** (new fixed staging URL; the old `zoomy-pos-staging` alias belongs to the co-worker's account). `main` deploys production at **https://zoomy-pos-cyan.vercel.app**. Builds run on Lance's Mac (`lance-macbook-stratty`) and upload `.vercel/output` only (`vercel deploy --prebuilt`), so Vercel bills no build time. A smoke check confirms the URL serves the bundle just built.
- **`vercel.json`**: `"git": { "deploymentEnabled": false }`, so Vercel no longer builds POS from GitHub pushes.
- **`.github/workflows/deploy.yml` removed**: the co-worker's project stops updating. `ci.yml` stays until GitHub goes.
- Checked on the Mac (Node 22): typecheck, 486 tests and `npm run build:web` (37 s) pass.
- **GitLab set up Dec 7** (Settings > CI/CD): variables `VERCEL_TOKEN` (masked), `VERCEL_ORG_ID`, `VERCEL_PROJECT_ID`, all protected; `main` and `staging` protected; runner #8105 (`lance-macbook-stratty`) enabled for this project.

## 2026-12-06 — Every event gets its own stock pool (database, Staging) — `feat(stock)`

Two booths can run on the same day, but stock sat in one shared Event pool, so
both booths sold from one count. `supabase/per_event_stock_2026-12-06.sql` gives
each event its own pool and routes every movement to the right one. Applied to
the **Pro Staging** branch `aufeohbqrxpvylfdvsps` only (recorded as migration
`per_event_stock`); the app and dashboard changes follow. Scenario test:
`supabase/tests/per_event_stock_test.sql` (rolls back, 21 checks passed).

**What changed.**
- One `pos_locations` row per event: code `event-<event_id>`, kind `event`,
  new `event_id` column. Made for every event at migration and by a trigger on
  `pos_events` (follows renames). The code is deterministic so the POS can work
  it out offline.
- The server picks the pool from the sale's event, so older POS builds sell
  into the right pool with no update: sales, edits, unvoids and prizes use the
  order's event pool, or **Office when the sale has no event**. Free tastes use
  the `event_id` sent, else the only event running that day, else Office.
- **Changing a sale's event moves its units.** `edit_pos_order` already undid
  and redrew; it now redraws from the new event's pool. `set_pos_order_event`
  (dashboard reassign) does the same for live sales; a voided sale only gets the
  new label.
- When a pool has no batch for a product, a placeholder batch takes the
  oversell, so the pool shows **"short N"** (a negative count) instead of the
  shortfall disappearing.
- `pos_inventory_event` is now the **total of all event pools**, so the
  stock-alert email, the digest and old POS builds stay correct.
  `pos_inventory_by_location` lists active locations only and gains `kind` and
  `event_id` columns.
- New `return_event_stock(event_id, to, by)` moves an event's leftovers to Office
  or another event in one go. Positive counts only; a short count stays for Edit
  stock.
- Dashboard stock tools (`add_pos_stock`, `set_product_stock`, `receive_lot`,
  `transfer_stock`) default to Office. A call naming the retired shared
  `'event'` goes to the only running event, else it is refused with "Pick which
  event this stock is for."
- `set_pos_order_event` and the new helpers are closed to the public key
  (service role only). Only the dashboard calls them.
- Cutover: the shared pool's batches moved to the one running event, or Office
  when none or several are running (on Pro Staging: none, so 890 units went to
  Office). The shared `event` location is retired (inactive, kind `legacy`) and
  kept for history. The stock-alert trigger is paused during the cutover so its
  bookkeeping rows send no emails.

**POS app (same day).** The tiles count the place this device sells from: the
picked event's own pool, or Office on a day with no event (the idle badge now
reads "Office stock · Set up event"). While two events wait for a pick, the tiles
show all events together. Catalog sync also pulls `pos_inventory_by_location`
into a new local `location_stock` table, so switching events works offline; a
pull from a database without event pools clears it and the tiles fall back to
the total. Sales, prizes and free tastes adjust that place locally, prizes on a
past sale use that sale's place, and free tastes now record and send their
`event_id`. Edit-sale stays online-only; the server moves the units and the
catalog re-pulls after the save. Checked on Pro Staging with two overlapping
TEST events: a product with stock at one event and none at the other reads
in stock at the first and "No Stock" at the second.

**Decisions (owner, Dec 5 to 6).** Every event always gets its own pool; Event
in Inventory is their total. An event has ended when it is closed or past its end
date (Manila). Leftovers wait for a person (Return to Office / Move to event).
Alerts read the all-events total. The POS keeps selling past 0 and shows the
shortfall. Build and test on Pro Staging first (apps run locally against it); the
shared staging sites stay on the old Staging until the Pro cutover.

## 2026-11-19 — Coop Supabase moves to the Pro projects (in progress) — `fix(alerts)`

The shared Coop Supabase is moving to new Pro-plan projects: Staging
`syxwixxzmytvhwhkwdvw` to `aufeohbqrxpvylfdvsps`, Production
`qkxbwzdxhwcbwgriwipi` to `sdwspafqbalwzwiutrow`. The `stock-alert` and
`stock-digest` edge functions now treat both staging refs as STAGING, so alert
emails from the new Staging project still carry the tag.

**Decisions.**
- **Values change, names don't.** The app keeps `EXPO_PUBLIC_SUPABASE_URL` and
  `EXPO_PUBLIC_SUPABASE_ANON_KEY`. Only their values move, then the web build is
  rebuilt, because Expo bakes these in at build time.
- **Staging first, old projects kept.** The old Staging stays live during the
  cutover as the rollback. Production moves only after an explicit go-ahead, in a
  quiet window with every device synced.
- **No `boxme-sync` edge function or cron on the new projects.** BoxMe rejects
  Supabase's egress IPs, so the GitHub workflow in `zoomy-observability` is the
  BoxMe scheduler.

## 2026-11-16 — Haptics only when something happens — `feat`

Native-feel pass 6b, the last item of the POS performance plan. The user's rule:
haptics only when something actually happens.

- Adds `expo-haptics` (~15.0.8, the SDK 54 version) behind one helper,
  `utils/haptics.ts` `hapticOutcome('success' | 'warning' | 'error')`, the
  app's only haptic, using the system notification patterns.
- **Where it fires:** success when a sale is recorded, when a photo scan's packs
  go into the cart, and when a void is undone. Warning when a sale is voided.
  Error when an action is blocked or didn't stick: a tile with no stock left, a
  product that's already in the cart as a prize, a wrong admin PIN, a listing
  toggle Coop rejected, and a note that couldn't be saved.
- **Never on an ordinary tap.** Buttons already give visual feedback on
  touch-down (6a). The legacy `/modals/scan` screen (no entry point) is left
  alone.
- **Platform reach:** on the PWA, expo-haptics uses `navigator.vibrate`, so
  Android Chrome vibrates and **iOS Safari does nothing** (it has no vibration
  API). iPhone cashiers get haptics only with a native build, which is parked
  (plan 6c).

---

## 2026-11-16 — 44pt tap targets and press-down feedback, measured in the PWA — `feat(a11y)`

Native-feel pass 6a. The user's rules: every button reacts when a finger lands,
and every button is at least 44pt.

- **Finding: `hitSlop` does nothing on the PWA.** react-native-web 0.21's
  `TouchableOpacity`/`Pressable` ignore it, so the 21 existing `hitSlop`s never
  enlarged anything for cashiers. Targets had to grow for real.
- **Measured, not guessed.** `scripts/tap-audit.mjs` (`npm run audit:taps`)
  opens each screen in headless Chrome at phone and tablet size and probes
  every button's real tap area with `elementFromPoint`. That catches what a box
  size can't (clipping by `overflow: hidden` and scroll rows, later siblings
  painting over an edge). Before: about 30 distinct targets under 44, e.g. the
  pet chips and pay buttons at 37, subcategory chips at 27, product row
  edit/delete at 30, switches at 20, "Sync now" at 15, tile −/× at 26 to 28.
  After: every target reaches 44 except three documented exceptions (below).
- **Decision (user): mixed fix.** Where there was room, the button grows
  visibly to 44: product row edit/delete, tablet header icons (42 → 44),
  Transactions Export and filters, free-taste inputs (42 → 44). Dense
  controls keep their look and get an invisible 44pt box (`components/HitArea`,
  a transparent child the touchable owns): category tabs, subcategory chips,
  pet chips, pay buttons, cart peek, tile −/×, cart and free-taste steppers,
  the event chip and "Sync now". Pixel diffs against the old build confirm
  those screens are unchanged, apart from a 1px nudge of the tile × (so the
  tile's clip doesn't cut its box).
- **What it took on web:** steppers dropped `overflow: hidden` (the pink + rounds
  its own corners now); quantity text passes taps through; the prize and
  remove icons got 10px apart so their boxes don't overlap; tab/chip scroll
  rows got enough vertical padding to hold the boxes, with a negative margin
  so the layout doesn't move; and the containers above product lists got
  `zIndex: 1`, because react-native-web gives every View `z-index: 0` and the
  list would otherwise take the taps in the overlap.
- **Switches:** `components/TapSwitch`. On web it draws the system Switch
  inside a 44pt pressable that owns the tap; on native it's the plain Switch
  (already about 51x31, keeps thumb dragging). Payment method rows stay as
  they are: the whole row is the target, and a tap was verified to toggle once.
- **Press-down feedback:** all 174 `TouchableOpacity`s already dimmed on
  touch-down. The three real `Pressable` buttons didn't (cart peek, toast
  dismiss, startup Retry) and now do; the other eight are backdrops, which
  shouldn't. Actions still fire on release, so scrolling the grid never adds
  a tile by accident.
- **Accepted exceptions:** the stack header's back arrow (30, system
  navigation); payment method switches (row is the target); category tabs
  measure 43 where a chip row sits right below (the rows' centers are 43.5px
  apart, so the two boxes share half a pixel).
- **Plan items 3 and 5 dropped after measuring.** Caching settings and the
  catalog: the home screen's five focus reads take 0.19 ms at 30 products
  (0.69 ms at 500), while a catalog cache would need invalidating at 30+ write
  sites including stock on every sale, risking stale stock at checkout.
  Image lazy-loading: the grid already virtualizes, tiles already have fixed
  sizes, and proof photos already load only in the open sale.

---

## 2026-11-15 — Listing toggles and notes update instantly, and undo if Coop says no — `feat`

Third PR of the POS performance plan.

- **Bug fixed: listing toggles could silently undo themselves.** Products →
  the listed switch (product or bundle) wrote SQLite, then fired the Coop push
  and ignored the result. If Coop never got it, the screen said "unlisted" but
  Coop still had it listed, and the next catalog pull quietly flipped it back.
  Now the switch flips at once, the push is awaited, and on failure the switch
  and the local row go back with a toast ("Beef Jerky is listed again. Check
  the connection and try again."). A product with no SKU, or a legacy bundle
  with no `bundle_uuid`, never syncs, so its toggle always sticks. A second tap
  while the first is still waiting on Coop is ignored, so two pushes can't race.
- **Notes (remarks) close instantly.** The sheet used to wait for Coop before
  closing, which stalls on bazaar Wi-Fi. Now the note shows at once and saves
  in the background (`utils/save-remarks.ts`). On a sale stored on this device
  the note is kept even if Coop is unreachable (toast: "Note saved on this
  device", and the outbox retries it). On a sale that only exists on Coop
  (made on another device) nothing can retry it, so a failed write puts the
  old note back and says so.
- `utils/optimistic.ts` (`runOptimistic`: show → persist → push → undo on
  failure) is the shared pattern for both toggles.
- **Decision: order edits and voids stay server-first.** They change money and
  stock, and Coop recomputes them. Rolling back a wrong total would be worse
  than a short wait.
- **Follow-up, not in this PR:** the product form's rename, reprice and emoji
  pushes are fire-and-forget the same way, so they can be silently undone
  by the next pull. They need their own pass, since a form save can partly fail.

---

## 2026-11-15 — Batch the N+1 reads and writes — `perf`

Second PR of the POS performance plan. Four places issued one query per row.

- **Sale line items** (`insertTransaction`, `importTransaction`,
  `replaceLocalTransactionContents`): one multi-row `INSERT` (chunked at 100
  rows to stay under SQLite's parameter cap) instead of one per line. This runs
  on every sale. A single statement is atomic, so a sale's items now land all
  at once. **Decision: no `withTransactionAsync` wrap** (the plan had one). The
  existing comment holds: on the shared expo-sqlite connection a wrap doesn't
  isolate concurrent reads. The outbox's 5s age gate stays as the guarantee.
- **Bundle sync** (`reconcileRemoteBundles`): one read of the local bundles up
  front instead of a `getBundleByUuid` per remote bundle, and one `DELETE … IN`
  for bundles Coop dropped. **Bug fixed along the way:** a same-value `UPDATE`
  still reports a change in SQLite, so every pull counted every bundle as
  "changed" and reloaded the catalog screen for nothing. The update now only
  matches rows where a field differs (`IS NOT`, so NULLs compare correctly;
  checked against real SQLite). `getBundleByUuid` had no other callers and was
  removed.
- **Product export** (native + web): one grouped variants query
  (`getActiveVariantsGroupedByProduct`) instead of one per product. The
  duplicated `gatherCatalog` from both platform files moved into
  `utils/export-products-catalog.ts`.
- **Edit-sale prefill** (`fetchRemoteOrderEntries`): one embedded PostgREST
  select (`pos_orders` + `pos_order_items`) instead of two round trips over
  bazaar Wi-Fi. Run against Staging REST with the anon key: same 9 lines back.

Not changed: the outbox still pushes one RPC per sale (deliberate, idempotent
on `client_uuid`), and catalog sync writes only the products that changed.

---

## 2026-11-15 — Lookup indexes on the local DB and `pos_orders.created_at` — `perf(db)`

First PR of the POS performance plan (indexes → N+1 batching → optimistic
listing toggles → settings/catalog cache → image tidy → press states, 44pt
targets, haptics). Until now the local SQLite DB had a single index
(`products.sku`), so every Transactions load scanned `transactions`, made
SQLite build a throwaway automatic index on `transaction_items` for the join,
and sorted the result in a temp B-tree. The same went for client_uuid lookups
(void, remarks, prune), the product grid, the variant picker, bundle sync
and prize lookups.

- **Local (`db/schema.ts`, `LOOKUP_INDEXES_SQL`):** seven `CREATE INDEX IF NOT
  EXISTS` on `transaction_items(transaction_id)`, `transactions(created_at)`,
  `transactions(client_uuid)` (partial), `product_variants(product_id)`,
  `products(is_active, name)`, `saved_bundles(bundle_uuid)` (partial) and
  `order_prizes(order_client_uuid)`. They run after every `ADD COLUMN`, so an
  upgraded device has each column before it gets indexed. `EXPLAIN QUERY PLAN`
  against the real schema confirms each query now uses its index, and the
  history query no longer sorts in a temp B-tree.
- **Decision: plain, not UNIQUE,** for `client_uuid` and `bundle_uuid`. The
  indexes are there for lookup speed. A UNIQUE build would fail outright on any
  device that already has a duplicate, and Coop enforces uniqueness anyway.
- **Coop Staging:** `pos_orders_created_at_idx` (the Transactions date-window
  pull filters `created_at` and the unbounded pull sorts `created_at DESC`; it
  had no index). Applied to Staging only; reviewed SQL in
  `supabase/pos_orders_created_at_index_2026-11-15.sql` and mirrored in
  `pos_schema.sql`. **Prod promotion pending.**

---

## 2026-11-05 — Stock emails no longer leak across tenants — `fix(notifications)`

A Goldline/Nichido user (Justin Velez) received the Zoomy "Stock digest" email.
Cause: the stock digest and immediate stock-alert both mailed *everyone* in
`pos_dashboard_users` (anyone who has signed into the Coop dashboard). Now that
the dashboard serves more than one tenant, a user who signs in only to work on
Goldline was still a dashboard sign-in, so they landed on the Zoomy recipient
list.

Fix: scope recipients to Zoomy company members. Both edge functions
(`stock-digest`, `stock-alert`) and the Node fallback
(`zoomy-observability` `loadRecipients`) now intersect the signed-in dashboard
users with `company_users` where `company_id = 'zoomy'`, so a user who belongs
only to another tenant (or is a data-blind `coop_admin`) is filtered out. The
`EMAIL_TO` env fallback is operator-controlled and still always honored; if the
membership read hiccups the Zoomy set is empty and we fall back to the env list
only, rather than risk mailing another tenant. This is the "vice versa" half too:
when Nichido gets its own notifications they will scope to `company_id='goldline'`
the same way.

Deploy note: the live senders are the Supabase edge functions fired by pg_cron.
This code change only takes effect once `stock-digest` and `stock-alert` are
redeployed to the Staging and Coop prod projects.

## 2026-11-03 — Picking an event in the picker no longer jumps to the edit form — `fix(events)`

The "Choose event" picker tagged a tap with a hidden side trip: if the chosen event
had no opening float recorded yet (the common case for a fresh same-day event), it
`router.replace`d straight to the Event day edit form instead of just marking the
pick. Cashiers had to back out to confirm the selection had taken. Now a tap only
selects and highlights the event and stays on the picker, so the checkmark is the
confirmation. Counting the opening float stays a separate, deliberate step from the
header event chip (which opens the setup form once an event is resolved), so nothing
is lost. `app/modals/event-picker.tsx` `choose()` drops the `opening_cash`-based
navigation and updates local state first for an instant highlight.

---

## 2026-10-28 — Drop the "All" date filter; drain the outbox on app foreground — `feat(transactions)` · `feat(sync)`

Two follow-ups to the date-range fix below.

**Removed the "All" date filter.** It was the one filter with no window to scope to,
so it still pulled only the newest 500 orders and under-reported all-time totals the
same way the old bug did (fixing it properly needs load-more-on-scroll). Coop (the
dashboard) is the right platform for all-time reporting, so the POS filter is now just
**Today / Week / Month / Custom**, all bounded, all loaded in full. Dropped `'all'`
from `DateFilter` and `getFilterRange`, and the filter from the Transactions dropdown
(`utils/date-range.ts`, `app/modals/transactions.tsx`). A `custom` filter before a
range is picked still falls back to the capped pull, so that path stays live.

**Outbox now drains when the app returns to the foreground.** Until now the native
app only pushed pending sales on launch, on a 30s timer, and via "Sync now" (the
"back online" event is web-only). So a cashier who sold offline, locked the phone,
and reopened near Wi-Fi had to wait out a timer tick before those sales reached Coop,
and until they did, each sale lived only on that one device. The app now also drains
(and re-pulls the catalog) on every real background to foreground transition
(`AppState`, `app/_layout.tsx`), shrinking that window to near-zero. `drainOutbox` is
single-flight and a no-op when nothing is pending or still offline, so the extra
trigger is free.

**Not included.** True network-reconnect detection while the app stays foregrounded
(needs a NetInfo native dependency); the 30s interval still covers that case. The
foreground drain covers the common "reopened the app" path without a new dependency.

## 2026-10-28 — Transactions: every bounded date filter loads its whole window, not the newest 500 — `fix(transactions)`

The Transactions screen under-reported any busy window. Two phones viewing the
same **Custom** range (e.g. "Sep 1 to 30") showed different totals (134 / ₱49,250 vs
156 / ₱60,860) while the real figures on Coop were **524 completed / ₱214,320**. Root
cause: the Coop pull (`utils/orders-remote.ts`) always fetched only the **500 newest**
`pos_orders`. Lifetime orders had grown to 896, so the newest-500 window only reached
back to **Sep 25**; every order older than that loaded only on the one device that
physically recorded it (local SQLite). Each device therefore showed "the slice still
inside the 500 window + whatever it rang up locally", and no device could reconstruct
a full past window. This bit **Custom** ranges most obviously, but the preset filters
shared the same latent bug: a single busy month can itself pass 500 orders (September
had 530), so **Month** viewed late in that month would have shown ~500, not 530.

**Fix.**
- **Date-scoped pull for every bounded filter.** `fetchRemoteOrders(range?)` pages the
  entire `[start, end]` window via `fetchAllPaged` (past PostgREST's 1000-row cap), so
  the window loads in full on every device. The screen now scopes the pull for **any
  filter with a start bound, Today / Week / Month / Custom**, gating on `range.start`
  rather than on "is Custom" (`app/modals/transactions.tsx`). It re-pulls, scoped,
  whenever the date filter changes.
- **"All" keeps the capped newest-500 pull.** It has no start/end to scope to, and
  paginating all-time over venue LTE is exactly what the cap exists to avoid. A proper
  "All" fix (load-more on scroll) is a follow-up, not this change.
- **Prune respects the scoped window.** `transactionsToPrune` gained a `windowEnd`
  upper bound so a date-scoped pull only prunes local rows Coop lacks *inside* the
  covered window, never ones outside it (`utils/merge-transactions.ts`).
- **Count and total now describe the same set.** The header counted all rows
  (including voided) while the peso total summed completed only. The count is now
  completed-only; any voided in range show as a separate "· N voided" note.

**Scope / notes.**
- Device screens are reliable for live sales; for historical reporting Coop (the
  dashboard / DB) remains authoritative. This closes the gap for all bounded filters.
- Not included: scoping for **All** (needs load-more-on-scroll); and a native reconnect
  / app-foreground outbox drain (a sale still owes Coop a push until the device next
  launches, ticks the timer, or taps Sync now). Both tracked separately.
- Tests: `__tests__/utils/orders-remote.test.ts` (scoped pagination past the cap,
  window bounds incl. an end-less preset range, capped "All" fallback, offline),
  `merge-transactions.test.ts` (windowEnd prune bounds). Typecheck + pagination guard
  green.

## 2026-10-21 — Photo scan: confirmed scans kept as training samples (staging) — `feat(scan)`

Every photo scan the cashier confirms with **Add to sale** is now saved: the photo
the scanner read, what the scanner said, and what the cashier actually added
(`utils/photo-scan/training-sample.ts`, `save-training-sample.ts`). It is written to
a local `scan_samples` table first, linked to its sale at checkout, and uploaded by
the outbox after every Coop write (`utils/scan-samples-sync.ts`). The upload puts the
photo in the private `pos-scan-samples` bucket and the row in `pos_scan_samples`
through `record_pos_scan_sample` (`supabase/scan_samples_2026-10-21.sql`, applied
to Staging). No UI change for the cashier.

**Decisions.**
- **The 1500px JPEG the scanner read, not the camera original.** It is exactly
  what the model saw, about 300 to 500 KB, and pack boxes refer to it.
- **Confirmed scans only.** Each sample carries a human-checked label. Cancelled
  scans are not kept.
- **Label = counts per SKU, not boxes.** The scanner only returns boxes for unsure
  packs, so a detector will need boxes drawn later. `edited` marks samples where
  the cashier changed anything, including picking other than the top guess for an
  unsure pack. Shape versioned by `label_version`.
- **Private, write-only from the POS.** anon can insert a photo at
  `YYYY-MM/<uuid>.jpg` and call the RPC. It cannot read, replace or delete either.
  Cashiers are told to frame only the products, since a photo may catch hands.
- **Never in the way of a sale.** Saving and linking are best-effort. The upload
  runs after sales, free tastes and prizes, and stays out of the "N pending" count.
  The local photo is deleted once Coop has the row.
- **Web keeps the photo in the row.** On web the scanned photo is a blob URL that
  dies on reload, so the base64 JPEG sent to the scanner is stored in
  `scan_samples.photo_base64` (the web database persists in OPFS). Native keeps a
  file in the document dir. Both are cleared once Coop has the sample.
- `scan-products` now returns `model`, stored with each sample. It needs a
  redeploy; until then samples record `model: null`.

---

## 2026-10-21 — Photo scan: bundles are no longer preselected — `feat(scan)`

The review sheet still lists every bundle the scanned packs could fill, but every
count now starts at 0. The cashier taps + on the bundles the customer asks for.

**Decision.** The auto-picked "cheapest saving mix" was often not what the customer
wanted, so cashiers spent taps undoing it. Starting from nothing makes the sheet show
what is available and leaves the choice to the cashier. If a quantity edit leaves the
chosen counts unfillable, the sheet now drops back to all singles (there is no
suggestion to fall back to). `suggestBundleCounts` and its search helpers were removed
from `utils/photo-scan/apply-bundles.ts` as they had no other callers.

---

## 2026-10-14 — Photo scan to cart with Claude, bundles auto-applied (staging) — `feat(scan)`

New **Scan products** bar above the category pills (`components/ScanProductsBar.tsx`,
opening `app/modals/photo-scan.tsx`). The cashier takes
a photo of the packs or uploads one; Claude reads which catalog products are in it
and how many; the review sheet (`components/PhotoScanResultsSheet.tsx`) lets the
cashier fix quantities, then adds everything to the sale. Payment is still confirmed
by hand, as before.

**Decisions.**
- **Claude Haiku 5.5 through a new `scan-products` edge function**, not an on-device
  model. The Anthropic key is the function secret `POS_ANTHROPIC_API_KEY` and never
  ships in the app bundle. Haiku was chosen for speed and cost (~4 to 7 s per scan on
  staging, including cold start); the cashier review screen catches misreads.
- **The catalog is read server-side** (active `pos_products`), and structured output
  limits Claude's answer to an enum of those SKUs. The client sends only the image, so
  no client text reaches the prompt and Claude cannot invent a product.
- **Matching is by SKU** (`products.sku`), not by name, so it fits the flat SKU
  catalog. Unknown SKUs and unpriced products are dropped and counted in a note.
- **The cashier sets how many of each bundle; the cheapest saving mix is preselected.**
  Customers can take several bundles at once (Buy Any 4 twice, or Buy Any 4 plus
  Buy Any 2), so each active "pick any N" bundle gets a stepper in the review sheet.
  `utils/photo-scan/apply-bundles.ts` fills the chosen counts with the most expensive
  eligible packs (`planBundles`), and + is disabled once the packs cannot fill another.
  `suggestBundleCounts` starts the sheet on the cheapest mix that beats paying for every
  pack as a single (ties prefer fewer bundles); if a quantity edit leaves the chosen
  counts unfillable, the sheet drops back to that suggestion. A running line shows
  "Bundles save ₱X" or "cost ₱X more".
  This replaced, the same day, first an auto-apply on/off switch and then a pick-one
  list. On staging the misconfigured "QA Buy Any 2" (pick 3 at ₱350) always undercut
  "Buy Any 4", so the auto-picked bundle was never the one cashiers expected; neither
  earlier version let a customer take more than one kind of bundle.
- **Only bundles the packs can fill are listed** (2026-10-19). Showing every active
  bundle, with unfillable ones greyed out and a "Needs 4 eligible packs" reason, read
  as confusing at the counter. A bundle is listed when the scanned packs could fill it
  on its own, judged per bundle and not against the current mix, so rows do not appear
  and disappear while the cashier taps; + is still disabled once its packs are used.
- **Scan products is a floating button that shrinks while the grid scrolls** (2026-10-21,
  option C of four mocked up; replaces the full-width scan bar, whose component is
  removed). `components/ScanFab.tsx` sits over the product grid's bottom-right corner,
  just above the cart bar (and inside the product pane in landscape). At rest it reads
  "Scan" so cashiers learn it (screen readers hear "Scan products"); once the grid scrolls past 24px the label tucks
  away and it becomes a round camera button, so it hides less of the tiles; it returns
  when the grid is back at the top or the category changes. The grid gets 72px of extra
  bottom padding so the last row scrolls clear of it; tile sizing ignores that padding.
  The morph is 180ms ease-out (`DURATION.fabMorph`), animating width on the JS thread
  because it changes layout; with Reduce Motion it switches instantly. Screen readers
  always hear "Scan products". Chosen over a short "Scan" pill (A), an icon-only button
  (B) and a button docked on the cart bar (D, which displaced its drag handle).
- **Unsure packs are asked about, not dropped** (2026-10-20, design A of four mocked up).
  `scan-products` (v4 on staging) now returns every pack in one of two lists: `items` when
  Claude is sure, `unsure` when it is not, with its 2 or 3 likeliest SKUs (most likely
  first), a quantity and the pack's box on a 0 to 1000 grid. The POS cuts the pack out of
  the scanned photo (`utils/photo-scan/crop.ts`, from the 1500px copy Claude saw, so the
  box lines up) and shows `components/UnsurePackCard.tsx` at the top of the review: "1 pack
  needs a check", the crop, the guesses (likeliest outlined), "Something else" (a searchable
  list of every sellable product, `components/ProductPicker.tsx`) and "Not a pack, skip".
  **Add to sale stays disabled until every unsure pack is answered**, so a pack cannot slip
  into the sale unchecked; the answer joins that product's line. Picked over a best guess
  the cashier could accept by accident (B), markers on the photo that depend on precise
  boxes (C) and a separate question step (D). A new amber "needs attention" token
  (`amber`, `amberDim`, `amberSubtle`) was added to both themes for it. Tested on staging:
  a blurred Super Duo Bites pack came back unsure with all three Super Duo flavors, the
  right one first, and an accurate box; a sharp Beef Liver pack came back sure.
- **Scanning shows a progress bar and what it is doing** (2026-10-19,
  `components/ScanProgress.tsx`). Three real steps replace the bare spinner: preparing
  the photo, reading the packs (the Claude call), then matching products and bundles,
  each with "Step N of 3", a label and a one-line detail. Claude reports no progress
  while it reads, so that step eases toward 90% over about 9 seconds and holds: the bar
  never claims to be finished before the answer arrives. Only `transform` animates;
  with Reduce Motion on, the bar jumps between steps instead of easing.
- **The whole scanned photo can be opened** (2026-10-19). The review sheet's preview is
  cropped to a 180px strip, so a "View photo" tag opens it full screen, uncropped, to
  check the scan against every pack in the shot.
- **Reference photos (2026-10-16).** `scan-products` (v3 on staging) sends a front-of-pack
  photo for each product that has one, from the private Storage bucket
  `product-references` (`<SKU>.jpg`, 400px JPEG at 80%, about 25 KB each; 17 of 29 active
  products so far). They come first in the prompt, sorted by SKU, followed by the
  instructions and catalog and a 1-hour `cache_control` marker; the customer's photo comes
  last. Measured on the 5-pack test photo: the first scan writes 6,570 tokens to the
  cache, later scans read them (about 1,960 uncached input tokens each), and both runs
  found all 5 packs, including the unlabeled Cat Grass pack an earlier version missed once.
  The 1-hour cache was chosen over the 5-minute default because bazaar scans can be
  minutes apart. If the photos cannot be loaded, the scan carries on by name.
  Each scan logs its token usage (`scan-products: usage`) so cost can be tracked.
- **The old YOLO scanner is kept, untouched and still hidden** (`app/modals/scan.tsx`,
  `utils/scan-to-cart/`). The new feature lives beside it in `utils/photo-scan/`.
- Photos are resized to 1500px JPEG before upload (`expo-image-manipulator`, new
  dependency). Works on web and native; no "mobile web only" restriction.
- **Take photo opens a live viewfinder** (`expo-camera` `CameraView`, already a
  dependency) instead of `ImagePicker.launchCameraAsync`. On desktop browsers the
  picker ignores the camera hint and just opens the file dialog, so both buttons
  ended up as upload. Upload still uses `expo-image-picker`.
- **Scan sits in a full-width bar above the category pills, not in the header menu.**
  On phones the header collapses into a menu, which hid the feature. Four placements
  were mocked up (header button, scan bar, cart-bar button, floating button); the bar
  won "for now" because it is the most visible and its subtitle teaches the feature
  while it is new. It costs about 70px of grid height. The likely later move is the
  cart-bar button: Scan as the main action while the sale is empty.
- Cart writes go through `useDemoGuard`, so the tutorial tour cannot add a scan.

**Staging only.** `scan-products` is deployed to Staging (v2: v1 used `minimum` on an
integer, which structured outputs reject). Not deployed to prod. Note: the staging
bundle "QA Buy Any 2" has `pick_count: 3`; fix it in Coop before testing the 2-pick path.

**Known limit.** When Claude cannot identify a pack it leaves it out rather than
guess, so that pack is missing from the list rather than flagged. The cashier sees the
photo on the review screen and adds it manually.

---

## 2026-10-13 — Motion polish: shared Sheet, motion tokens, reduced motion — `feat(motion)`

A motion audit of POS + Coop (`design-motion-principles` skill, Emil primary /
Jakub secondary) found the high-frequency taps already right (instant, opacity
dip only) but the surfaces around them unfinished. The user picked which
findings to fix; this is the POS half.

**Decisions.**
- **Shared `Sheet`** (`components/Sheet.tsx`) replaces `<Modal animationType="slide">`,
  which slides the whole modal so the dim layer rode up with the panel. The
  backdrop now fades in place, only the panel travels, and the sheet stays
  mounted through its exit while holding the last open content (callers clear
  `selected` / `editingTx` as they close). Used by the variant picker, the
  transaction detail sheet and Edit sale. Nested Modals inside those sheets
  stay nested, so their behavior is unchanged.
- **Header menu drops from the top** (`<Sheet from="top">`) instead of fading
  in place, matching where the panel lives.
- **Motion tokens** in `constants/motion.ts`: `EASE_OUT` (0.23,1,0.32,1) for
  small UI, `EASE_SHEET` (iOS 0.32,0.72,0,1) for travelling surfaces, and the
  durations. Core `Animated.timing` defaults to ease-in-out, which made the cart
  sheet start slow; it now runs 240ms in / 200ms out on the sheet curve.
- **Toast**: exit is opacity-only and quicker (140ms) than the 180ms enter, and
  a toast that replaces another ("Sale recorded" then "Not synced to Coop")
  fades the old one out first instead of hard-cutting.
- **Reduced motion**: new `useReducedMotion()` hook (live, so toggling the OS
  setting mid-shift applies). Sheets and the menu fade instead of sliding, the
  toast drops its 16px travel, the cart sheet jumps to place (a drag still
  follows the finger). TourOverlay now uses the same hook.
- **Press feedback**: the five `activeOpacity` literals become `PRESS_OPACITY`
  (0.7) and `PRESS_OPACITY_PRIMARY` (0.85, large solid buttons). The
  `activeOpacity={1}` backdrops are intentional and unchanged.
- **Kept as is (user call):** product tiles and steppers stay un-animated.

Verified: typecheck, 383 tests (3 new for `Sheet`), and in the browser at phone
width with and without `prefers-reduced-motion`.

## 2026-10-09 — Transactions loads in one request; capped pull no longer prunes old sales — `fix(transactions)`

A seller at an Oct 8 event reported Transactions sitting on its spinner. Coop's
logs showed every query finishing in under 0.5 s at origin, so the database was
not the cause. The screen made 4 to 6 sequential round trips per load, three of
them carrying all 500 order ids in a ~20 KB `in.(...)` query string, and the
whole chain ran twice in parallel (focus plus pull-to-refresh). On venue LTE
that came to about 8 s.

**Decisions.**
- `fetchRemoteOrders` is now one PostgREST embedded read: `pos_orders` with
  `pos_order_items(pos_products(name))` and non-voided `pos_order_prizes`. The
  request URL drops from ~20 KB to ~350 bytes. 500 parents stay under the
  1000-row cap and embedded rows are not capped, so no paging is needed.
  Trade-off accepted: a prize read failure now fails the whole pull (the screen
  falls back to the local list) instead of only hiding prize badges. Both
  Staging and prod have `pos_order_prizes`.
- The pull aborts after 15 s so a stalled connection cannot hold the spinner
  open; the local list stays on screen.
- Focus and pull-to-refresh share one in-flight load. Edit-save and import pass
  `fresh` so they wait out a running load and then read again.
- **Bug fixed along the way:** the pull is capped at the newest 500 orders, and
  prod passed 500. The deletion-prune treated any synced local sale absent from
  that capped list as "deleted on Coop" and removed it from the device, taking
  its local-only detail (cash tendered, proof photo) with it. The pull now
  reports `windowStart`, and `transactionsToPrune` only considers sales strictly
  newer than it. Sales already pruned this way are still on Coop and still show
  as remote rows when inside the window; their local-only detail is not
  recoverable.

Reviewed for regressions before merge (output equivalence, RLS, FK ambiguity,
row caps, dedupe races). 380 tests pass.

---

## 2026-10-05 — Playbook rewritten in Taglish, simpler layout — `feat(playbook)` `fix(tour)`

Replaced the translated English playbook with the seller's own Booth Playbook
script, and cut the screen down to what a seller needs mid-conversation.

**Decisions.** Content is the original Taglish, because that is how sellers
actually talk to customers. The Flow tab is one numbered list of eight steps;
chips remain only where the paths exclude each other (pet check, and
small/puppy/big recommendation). The Record a free taste shortcut stays, only
on "May dalang pet". The Products tab gets a **Quick product guide** (customer
to product lookup) above one card per product, and the Small/Big/Cats filter
and per-step hint lines are gone (six cards are short enough to scan). Content
moved to a block model (`actions` / `say` / `heading`) in `constants/playbook.ts`.
Em and en dashes in the source script were rewritten to commas, per the copy
rule the test enforces.

**Freeze dried expiry** now reads "30 days from now" with the source's reminder
to check the package, reversing the earlier "Check the batch label" choice. It
goes stale, so re-check it when `PLAYBOOK_AS_OF` is bumped.

**Tour.** The `playbook-filters` step became `playbook-guide` (spotlights the
quick guide), and the `playbook-step` copy now mentions chips.

---

## 2026-10-04 — Sales Playbook screen and guided Tutorial tour — `feat(playbook)` `feat(tour)`

Two new header actions: **Playbook** (booth script and product facts) and
**Tutorial** (a spotlight tour of the whole register).

**Playbook.** `app/modals/playbook.tsx` with Flow and Products tabs. The Flow tab
is the real sequence a seller follows (greet, pet check, recommend by size, say
the price, payment, after payment) with branch chips for the paths that
exclude each other and "Say this" blocks for spoken lines. Content is English,
static, in `constants/playbook.ts` (offline, no sync), and a test fails if any
string contains an em or en dash. Expiry: freeze dried says "Check the batch
label" (the source said "30 days from now", which goes stale); meaty treats is
a dated value with a `PLAYBOOK_AS_OF` marker. "Note cat, dog or both" points to
the existing Dog/Cat/Both chips in the cart, so no new order field.

**Tutorial tour.** `context/TourContext.tsx` drives the real app: each step
names a route, a target and a declarative *scene* (which sheet is open, which
pill is selected, which tab). Screens apply the scene they own, so a step never
has to undo the previous one. Targets are `TourTarget` wrappers measured with
`measureInWindow`; a target that never appears skips its step instead of
sticking. The overlay is a transparent `Modal` re-presented per scene so it
stays above native modals, with core `Animated` only (no new dependency).
Admin Settings, Change PIN, Payment Options and QR codes are excluded.

**Decision: the tour cannot write.** The overlay blocks all touches, so a user
cannot press a write button mid-tour. Instead of guarding every write handler,
only the money and stock paths (confirm payment, free taste submit and undo)
carry a `useDemoGuard()` as defense in depth. The cart holds one in-memory demo
line while the tour runs and clears it on exit; nothing is persisted.
`tour_seen` (settings table, `utils/tour-preference.ts`) offers the tour once on
a fresh install, and the Tutorial button always replays it.

**Refactor.** The header's destinations were written out twice (inline icons
and the compact drawer). They are now one `headerActions` list, and the drawer
rows and inline buttons register the same tour targets.

## 2026-10-02 — Transactions: move the event badge to the tile's bottom-right — `fix(events)`

The per-sale event chip (`TransactionRow`) moved out of the top badge row (where it
crowded QRPH / Proof / Bundle / Free item and wrapped tightly) down to the
bottom-right of the tile, under the price, so it reads as its own thing. The right
column now stretches full height with the price pinned top-right and the event
bottom-right.

## 2026-10-01 — Event picker sorts alphabetically by default — `fix(events)`

The "Choose event" picker (`app/modals/event-picker.tsx`) now orders today's events
A to Z by the label shown (venue, else name), case-insensitive, instead of newest
created first, so the list is predictable when a device is manning two events.

## 2026-10-01 — Multi-event in Transactions: filter, badge, detail row, edit-sale reassignment — `feat(events)`

Surfaces the multi-event model (above) in the Transactions screen now that sales
carry an `event_id`.

- **Event filter** (`app/modals/transactions.tsx`): a third dropdown next to
  Date/Method, shown only when the current date scope (Today by default, or a
  single picked Custom day) has 2+ events covering it (`pickableEventsForDate`).
  Options are All, each in-scope event, and Untagged. Defaults to the cashier's
  sticky pick (`getSelectedEventId`) when it's in scope, else All.
- **Tile badge** (`TransactionRow`): a neutral chip naming the sale's event
  (venue or name), display-only, rendered only when `event_id` resolves locally.
- **Detail sheet**: an "Event" row next to Payment; shows the event name or a
  muted "None".
- **Edit-sale event reassignment**: a new Event control in the edit sheet, shown
  only when 2+ events cover the sale's own local day. Unlike the list filter,
  this includes CLOSED events (`eventsCoveringDay`, new in `db/events.ts`) since
  a past sale's event is often closed by edit time. Saving pushes the new
  `event_id` to Coop and mirrors it locally (`replaceLocalTransactionContents`,
  extended with an `eventId` field).
  - **Syncs to Coop:** `edit_pos_order`'s `p_patch` now accepts an `event_id` key
    (DB migration `multi_event_edit_pos_order_event_id`; mirrored in
    `supabase/pos_schema.sql` + `supabase/multi_event_2026-10-01.sql`), so the POS
    reassignment rides the existing anon edit path and persists on Coop. The
    dedicated `set_pos_order_event(uuid, uuid)` RPC stays `service_role`-only for
    the dashboard; the POS reuses the edit path instead of getting that grant.
- Tests: new `eventsCoveringDay` units in `__tests__/db/events.test.ts`; updated
  `replaceLocalTransactionContents` tests for the new `eventId` field. Full suite
  green; `tsc` clean.

## 2026-10-01 — Multi-event: cashier declares which same-day event a sale belongs to — `feat(events)`

Same-day / overlapping events are now allowed, and the cashier declares which
event each sale is logged to. Before, one event per day was auto-detected by the
device date, silently picking the most-recently-created on a tie, with no picker.
No schema change: sales already carry `event_id` end to end.

- **Resolve + sticky pick** (`db/events.ts`): `pickableEventsForDate` returns every
  non-closed event covering today; `resolveActiveEvent` honors a persisted pick
  (`selected_event_id` in the `settings` kv), auto-selects when only one event is
  live, and reports `mustPick` when two or more are. A pick auto-clears when its
  event ends or is closed, so the POS re-resolves or re-gates.
- **Hard gate** (`app/index.tsx`): with two or more events today and no pick, Pay is
  blocked and opens the picker. Single-event days stay automatic; normal days are
  unchanged. No untagged event-day sales.
- **Picker** (`app/modals/event-picker.tsx`): lists today's open events, newest
  first. Picking one with no opening cash yet hands off to the setup form to count
  the float (once any device records it, it syncs and stops nudging).
- **Header chip** (`EventBadge`): three states, pick-required (red), active (names
  the event, with a caret when switchable), and idle.
- **Setup form** (`event-setup`): dropped the local overlap block (overlap is
  allowed now).

Staging-only (Staging Supabase `syxwixxzmytvhwhkwdvw`); the Coop-side RPC and UI
are in the dashboard changelog. Tests: new `pickableEventsForDate` /
`resolveFromCandidates` units; full suite green; `tsc` clean.

## 2026-10-01 — stock-digest edge fn: paginate the sale ledger — `fix(edge)`

Part of the workspace-wide pagination audit for the PostgREST `db-max-rows`
(1000) silent-truncation class. The `stock-digest` edge function read the
60-day sale ledger with `&limit=100000`, which does **not** override the server
cap (PostgREST returns `min(limit, db-max-rows)` = 1000), so the morning digest
was forecasting on a truncated set once `pos_stock_movements` passed 1,000 rows
(live prod is at 1,596; 1,175 in the window). Added a `restAll()` limit+offset
loop ordered by `id` and switched the movements read to it.

**Hardening (same pass):** extracted the module-private paginator from
`utils/orders-remote.ts` into a shared `utils/paginate.ts` (`fetchAllPaged`) and
reused it to paginate every remaining unbounded remote read — `catalog-sync.ts`
(`pos_products` + embedded `pos_prices`, `pos_inventory_event`), `bundles-sync.ts`
(`pos_bundles`, `pos_bundle_items`, `pos_products`), and `events-sync.ts`
(`pos_events`) — each with `.range()` + a stable unique `.order()` by the table
PK. These catalog tables are tiny today (25 products) but now can't silently
truncate if the catalog grows. Single-order-scoped reads are marked
`// pagination-ok`.

**Regression guard:** added `scripts/check-pagination.mjs` (+ `check:pagination`
script and an `__tests__/check-pagination.test.ts` so jest enforces it). It fails
on (A) any literal row limit > 1000 and (B) any `.from().select()` lacking a bound
marker, scanning `utils/`, `lib/`, `app/`, and `supabase/functions/`. Staging
only; not promoted to prod.

## 2026-09-27 — v1.3.1: free-taste Recent syncs across devices — `chore(release)`

**Version 1.3.0 → 1.3.1** (`package.json` + `app.json`). Code-only point release (no DB
change; reads the already-migrated prod schema). Ships the free-taste "Recent" cross-device
sync + the multi-device double-restore fix below.

## 2026-09-27 — Free taste Recent reflects Coop (all devices); no double-restore on undo — `feat(pos)`

- The Free Taste **Recent** tab now merges this device's local free tastes with a Coop
  fetch (`fetchRemoteFreeTastes`), deduped by `client_uuid` (local wins), so a logged
  free taste shows regardless of where it was recorded; Coop/other-device rows show as
  "Synced". Fail-soft: a failed remote read falls back to local-only.
- Undo handles remote-only rows (reverses on Coop via `void_free_taste`).
- **Fix (multi-device double-restore):** `void_free_taste`/`void_order_prize` now surface
  `idempotent` (true when already voided elsewhere); the free-taste undo and the prize
  remove skip the local restock in that case, so stock isn't over-restored. Added
  `voidFreeTaste` unit tests. Typecheck clean; 326 tests pass.

## 2026-09-27 — v1.3.0: ship to prod (locations, free taste, free item) — `chore(release)`

**Version 1.2.4 → 1.3.0** (`package.json` + `app.json`). Promotes the multi-location
inventory (Office/Event) + transfers, free taste (opened-stock sampling), spin-a-wheel
free item (prize) with backfill, the "Free item" badges + detail, and the bundle-badge
fixes to prod (`qkxbwzdxhwcbwgriwipi`). The three additive migrations
(`phase{1,2,3}_*.sql`) were applied and verified on prod: on-hand fingerprint
unchanged, all existing stock backfilled to **Event** (Office starts empty, so sellers
see full stock), one signature per intake RPC, self-aborting smoke test passed with zero
residue. The `stock-alert` edge function was redeployed to read `pos_inventory_event`.

## 2026-09-27 — Backfill "Free items won" onto a past sale from the edit sheet — `feat(pos)`

The edit-transaction sheet now has a "Free items won" section for backfilling
spin-a-wheel prizes onto a completed sale. It lists the order's prizes (each with a
Pending/Synced pill) and lets the cashier pick an Event-stocked product, set a qty,
add an optional note, and record. Prizes apply immediately through their own
offline-first path (durable local `order_prizes` row, `add_order_prize` push with
the outbox as retry), fully independent of the edit_pos_order Save. The picker only
offers products with Event on-hand (`sku && stock > 0`) and the qty stepper is
capped at that on-hand, so a backfill can never oversell. Remove mirrors the
free-taste undo: a pending prize is deleted (and stock restored) before it pushes; a
synced one is reversed on Coop via `void_order_prize` first, then deleted and
restocked (offline keeps the row and prompts to reconnect), with a ref guard so a
double-tap can't double-restore. Added `getOrderPrizesByOrder`,
`getOrderPrizeByClientUuid`, `deleteOrderPrize` (db/order-prizes.ts) and
`voidOrderPrize` (utils/order-prizes-sync.ts). Regular edit + sale flows unchanged;
typecheck clean, 319 tests pass.

## 2026-09-27 — Fix: editing a bundle order no longer drops its Bundle badge — `fix(pos)`

Saving an edit ran `replaceLocalTransactionContents`, which hardcoded `is_bundle = 0`,
so a bundle order lost its Bundle badge after any edit (surfaced when adding a free
item to a bundle-only sale: only "Free item" remained). It now sets `is_bundle` from
the edited entries (still a bundle if any entry is a bundle), so a bundle + free item
order keeps BOTH badges. Pairs with the remote-`is_bundle` fix. Added a test; 320 pass.

## 2026-09-27 — Fix: bundle badge missing on synced orders (esp. bundle + free item) — `fix(pos)`

`fetchRemoteOrders` hardcoded `is_bundle: false`, so any order shown from the remote
source lost its Bundle badge. It was most visible on a bundle that also won a free
item (only the "Free item" badge showed). The remote fetch now selects the item
bundle columns and derives `is_bundle` per order (any line with a bundle_id or
bundle_group), so a bundle + prize order shows BOTH badges. Typecheck clean, 319 tests.

## 2026-09-27 — Show the won free item(s) in the transaction detail — `feat(pos)`

The read-only transaction detail now lists which free item(s) were won ("1x Chicken",
gift icon, brand pink) in a "Free items won" section between the items and the Total.
Sourced like the tile badge: local `order_prizes` unioned with a defensive remote
`fetchRemoteOrderPrizes` (non-voided `pos_order_prizes`, product name embedded),
deduped by prize client_uuid, so a badged order always shows its item(s) here.
Fail-soft and offline-safe. Typecheck clean, 319 tests pass.

## 2026-09-27 — "Free item won" badge on transaction tiles — `feat(pos)`

Transaction tiles now show a "Free item" badge (gift icon, brand pink) when the order
has a won free item (spin-a-wheel prize), so staff can tell at a glance which sales
carried a prize. Sourced from local `order_prizes` (device-logged) unioned with a
non-voided `pos_order_prizes` flag added to the remote orders fetch (so Coop backfills
on synced orders show too). Read-only and fully guarded: any prize-read failure just
omits the badge, never blocking the orders load. Typecheck clean, 319 tests pass.

## 2026-09-27 — Long-press a product tile to log a free taste — `feat(pos)`

Delivers the single-product free-taste entry from the original spec. Long-pressing a
product tile now opens a quick Free Taste sheet for that product (packs stepper +
optional note); it records through the same offline-first path as the multi-line
modal (local row first, deducts the stock cache, pushes record_free_taste
best-effort with the outbox retry, warns on oversold). Long-press previously removed
the item from the cart; that stays available via the tile's existing x and minus
controls, so nothing is lost. New `components/FreeTasteQuickSheet.tsx`; typecheck
clean, 315 tests pass.

## 2026-09-26 — Header collapses to a menu + top drawer on narrow screens — `feat(pos)`

The header's action-icon row (theme, free taste, bundle, products, transactions,
settings) had grown to six and, on narrow phones (iPhone SE / 16), overlapped the
Zoomy brand, the sync marker, and the event chip. Below 520px wide the row now
collapses into a single menu button that opens an upper drawer listing the same
actions (icon + label). Wider screens (tablets, landscape) keep the inline icon
row unchanged. New `components/HeaderMenuDrawer.tsx`; typecheck clean, 315 tests pass.

## 2026-09-26 — Free taste filters, bundle-style prize tile, free-taste undo — `feat(pos)`

Three follow-on POS UX improvements to the giveaway flows. All additive; a sale
with no prize lines and no free tastes is still byte-identical.

- **Free Taste modal now filters by Product Line + subcategory.** `app/modals/free-taste.tsx`
  reuses the main grid's `CategoryTabs`, `SubcategoryFilter`, and
  `utils/catalog-filter` (`filterProducts`/`subcategoriesFor`/`defaultSelectionFor`/
  `initialSelection`) above the existing search, so a large catalog narrows the
  same way the grid does before adding pack counts. The qty steppers and one-batch
  Submit are unchanged.
- **Bundle-style prize tile (per-line gift toggle kept).** A new synthetic
  `Prize` category pill in `app/index.tsx` (modeled on `BUNDLES_CATEGORY`) surfaces
  a `PrizeTile` (`components/PrizeTile.tsx`) that opens `app/modals/prize-select.tsx`,
  a category/subcategory-filtered picker. Selecting a treat calls a new
  `addPrize` cart action (`context/CartContext.tsx` `ADD_PRIZE`): it only grows an
  existing prize line for that product/variant (a second win bumps its qty) or
  adds a fresh ₱0 prize line, and it NEVER converts a paid line (that would zero
  real revenue) so it no-ops on a paid match; `ADD_ITEM` likewise won't merge into
  a prize line. The picker guards up front: if the treat is already a paid cart
  line it tells staff to use that line's gift toggle instead. It also mirrors the
  free-taste oversold heads-up (non-blocking) when the picked prize is past stock.
  Prize lines are excluded from the total and recorded via
  `order_prizes`/`add_order_prize` exactly like the per-line gift toggle (which
  still works unchanged). Checkout recording is untouched.
- **Undo a logged free taste (misclick recovery).** A `Recent` tab in the
  Free Taste modal lists local rows (product, qty, time, synced/pending) each with
  Undo. Undo re-reads the row's current `synced_at` from SQLite first
  (`getFreeTasteByClientUuid`) so a background drain flipping it to synced between
  list load and tap can't skip the Coop reversal. Pending (`synced_at` null):
  delete the local row before it pushes and add the qty back to the local stock
  cache. Synced: call the new `void_free_taste` RPC (`voidFreeTaste` in
  `utils/free-tastes-sync.ts`), then delete locally and restore stock.
  Synced-but-offline: keep the row, prompt "Reconnect to undo a synced free
  taste." Idempotent: the in-flight guard is a synchronous `useRef` set (so a
  double-tap is a true no-op, no double-restore) plus the delete. New helpers:
  `incrementStock` (`db/products.ts`, inverse of `decrementStock`),
  `deleteFreeTaste` and `getFreeTasteByClientUuid` (`db/free-tastes.ts`); pending
  count refreshed on delete.

## 2026-09-26 — Free taste + spin-a-wheel prize, POS app layer (offline-first) — `feat(pos)`

Wires the two Phase 2 giveaway RPCs into the app, both offline-first on the same
outbox model as sales (durable local row, `synced_at` null until Coop confirms,
idempotent on `client_uuid`). Regular sales/voids/edits are untouched: a cart
with no prize lines and no free tastes produces a byte-identical sale.

- **Free taste (opened-stock sampling).** New local table `free_tastes`
  (`db/schema.ts`, `db/free-tastes.ts`) + `utils/free-tastes-sync.ts` calling
  `record_free_taste`. Entry point is a dedicated header button (nutrition icon)
  opening `app/modals/free-taste.tsx`, a cart-like multi-line form: pick packs per
  product, one shared note, Submit writes all lines as one `batch_id`, decrements
  the local stock cache, fires the push inline (outbox retries), and surfaces the
  RPC's `oversold` flag. **No single-product long-press quick path**: the grid
  tile's `onLongPress` is already bound to "remove from cart" (`app/index.tsx`), so
  hijacking it would collide; the dedicated section is the single entry point.
- **Spin-a-wheel prize (free item on a sale).** New local table `order_prizes`
  (`db/order-prizes.ts`) + `utils/order-prizes-sync.ts` calling `add_order_prize`.
  A per-line gift toggle in the cart (`components/CartPanel.tsx`, `CartContext`)
  marks a line as a prize: it shows ₱0, is excluded from the total, and is recorded
  separately (never sent to `apply_pos_order`). At checkout the paid lines take the
  unchanged path; each prize is written against the sale's `client_uuid`. A prize
  requires a billable sale (guarded with a friendly message on a prize-only cart).
- **Drain ordering.** `utils/outbox.ts` drains sales first, then free tastes, then
  prizes last, because `add_order_prize` resolves the order by `order_client_uuid`,
  so a prize can only land after its sale reaches Coop (an "order not found" leaves
  it pending for the next drain). All three feed the "N pending" marker.
- **Regression-reviewed.** Full suite green (303 tests) + typecheck clean. Two
  review findings fixed: the outbox single-flight test now mocks the new drains
  (it was silently broken), and `pushFreeTaste`/`pushOrderPrize` re-resolve the
  Coop SKU at push time (like the sale push) so a giveaway logged against a
  not-yet-synced local product self-heals instead of sticking pending forever.

## 2026-09-26 — Free taste (opened-stock sampling), DB layer (Phase 2, Staging) — `feat(inventory)`

Standalone sampling: you open sellable stock to let pets taste it. Deducts the
**Event** pool like a sale, logged distinctly so it never blends into sales or
shrinkage. Additive, **Staging only**; SQL in `supabase/phase2_free_taste_2026-09-26.sql`.
Distinct from the spin-a-wheel free ITEM (a prize on an order, still to build).

- **`pos_free_tastes`** entity: `client_uuid` (offline idempotency), `batch_id`
  (groups a multi-line entry), product, lot, `qty` (packs), `oversold`, note,
  who/device, `opened_at`, `voided_at`. Plus a `free_taste_id` column on
  `pos_stock_movements` linking the ledger rows (mirrors `order_id` for sales).
- **`record_free_taste(p jsonb)`** — deducts Event FEFO, writes
  `reason='free_taste'` ledger rows, idempotent on `client_uuid`, allow + flag
  oversell (mirrors `apply_pos_order`). **`void_free_taste(client_uuid)`** restores
  the exact lots and writes `free_taste-reverse` rows.
- **Decisions:** qty = sellable packs opened; capture product + qty + note +
  who/device (no event or pet link); undo supported.
- **Verified:** smoke-tested record + FEFO deduct + ledger link, idempotency,
  void/restore, and oversell flagging (self-aborting, zero residue); on-hand
  fingerprint unchanged from baseline.
- POS offline surfaces (long-press quick sheet + dedicated batch section + outbox)
  are the remaining Phase 2 work.

## 2026-09-26 — Multi-location inventory (Office + Event) + transfers (Phase 1, Staging) — `feat(inventory)`

Foundation for tracking where POS stock physically sits. Additive, applied to
**Staging only** (`syxwixxzmytvhwhkwdvw`); reviewed SQL in
`supabase/phase1_locations_2026-09-26.sql`. Not promoted to prod.

- **New location dimension.** `pos_locations` (Office, Event; BoxMe deferred until
  its API lands, so it is a future INSERT, not a schema change). `location` column
  added to `pos_inventory_lots` and `pos_stock_movements` (every existing row
  backfilled to `event`), plus `transfer_id` on movements.
- **Office is back-stock; Event is what the POS sells, and it draws from Office.**
  New `transfer_stock(product, qty, from, to)` RPC moves units FEFO, atomically,
  and refuses to over-transfer. New views `pos_inventory_by_location` and
  `pos_inventory_event` (both `security_invoker`).
- **Every stock RPC is location-aware, defaulting to `event`** so behavior is
  unchanged while Office is empty: sales / void / edit / unvoid deduct and restore
  only Event lots; `receive_lot` and `add_pos_stock` gained an optional location;
  `set_product_stock` and `void_last_stock_add` are scoped to Event.
- **POS `catalog-sync` reads sellable stock from `pos_inventory_event`** (identical
  to the old global `pos_inventory` sum today; diverges once Office holds stock).
- **Decision:** existing on-hand stays in **Event** so the POS keeps selling with
  zero setup; new stock is received into Office and transferred out as needed.
- **Regression review (agent):** post-migration on-hand, row counts, and the
  `pos_inventory` fingerprint were byte-identical to the pre-migration baseline.
  The review caught a function-overload trap (adding an optional param left the
  original `receive_lot`/`add_pos_stock` signatures in place, which would break
  PostgREST name resolution); fixed by dropping the old signatures. Also scoped
  `void_last_stock_add` to Event before the Office-intake flow ships.

## 2026-09-25 — v1.2.4: blank-line-items fix to prod — `chore(release)`

**Version bumped to 1.2.4** (`package.json` + Expo `app.json`; was 1.2.3). Ships the
paginated remote-order/item read below. Code-only, no schema change; promoted
`develop → staging → main`.

## 2026-09-25 — Transactions: fix blank line items on synced sales — `fix(transactions)`

The Transactions screen showed newer sales with a correct header (time, method,
total, proof badge) but a **blank item line**, while the same sales showed full
items in the Coop dashboard. Cause: `fetchRemoteOrders` (`utils/orders-remote.ts`)
read `pos_order_items` and `pos_products` each in a single unpaginated query.
PostgREST caps any response at ~1000 rows; `pos_order_items` crossed 1000 (1080
rows on prod), so the fetch silently returned only the first 1000 rows and every
order whose items fell past the cut rendered with an empty `items` array. The
boundary was exact and reproducible (last good sale = 5:11 PM local; everything
after blank). The old code also destructured `{data}` without checking the query
`error`, so a partial/failed sub-query masqueraded as a complete, empty result.

Fix, code-only (no schema/infra change), additive:

- **Paginate every unbounded read.** New `fetchAllPaged<T>()` helper loops
  `.range(from, from+999)` until a short page, so all rows come back regardless of
  table size. Applied to both `pos_order_items` and `pos_products` (the latter
  will hit the same cap as the catalog grows).
- **Fail closed instead of showing truncated data.** Both paged reads are now
  error-checked; either failing returns `{ok:false}`, so the screen falls back to
  the local list (per the documented failed-fetch contract) rather than rendering
  blank items. Strictly safer than before: the caller already bails at
  `if (!remote.ok) return;` before the deletion-prune, so an items/products fetch
  hiccup can never be mistaken for "Coop has zero orders" and prune local rows.
- **Stable paging.** `pos_order_items` is ordered by its append-monotonic `id` so
  concurrent inserts mid-pull can't shift a row across a page boundary.

Verified: `tsc --noEmit` clean; full suite 303/303; adversarial regression review
confirmed no data-loss path and no consumer other than `app/modals/transactions.tsx`.
Known non-blocking note: `pos_products` paging orders by the free-text `product_id`
(unique but not append-monotonic) — moot until that table exceeds 1000 rows.

## 2026-09-20 — Low-stock alerts: stop re-fire spam on coverage wobble — `fix(alerts)`

Follow-up to the coverage-aware band (Sep 19). Because coverage (stock ÷ sales-per-day)
is non-monotonic, an open low alert kept auto-resolving whenever velocity nudged cover
back over the early-warning line, then re-firing on the next sale — duplicate "just
dropped to low" emails for the same product (seen on Duck Strips). Fixes in `stock-alert`:

- **Resolve only on a genuine restock.** An open alert now clears only when live stock
  is strictly greater than the stock it fired at (real replenishment), never on velocity
  wobble. Result: one email per low episode; `out` still escalates exactly once; a fresh
  low after restock is a new episode. New `held` action for the wobble case.
- **Never fabricate an alert from a failed read.** A transient PostgREST hiccup returns a
  non-array error object; the code now skips (`skipped-transient-read`) instead of
  defaulting stock to 0 — which had briefly fabricated a false "out of stock". Empty
  arrays (genuinely no stock) still alert correctly. Movements degrade safely to [].

Verified on staging: held (wobble → no resolve), resolved (restock), already-alerted
(repeat low, no duplicate), escalation (low→out sends once). Deployed staging + prod.

## 2026-09-19 — Low-stock alert fixes: coverage band + digest render — `fix(alerts)`

RCA of missed prod immediate alerts found two bugs (deployed to staging + prod):

- **A. Immediate alert now matches the dashboard's "Low".** The `stock-alert` edge
  function only treated `stock <= threshold` as low, so coverage-low fast movers
  (e.g. Duck Strips, 26 on hand, ~1.5 selling-days cover) computed `noop` and never
  emailed. It now applies the same event-aware rule as the dashboard/digest
  (`stock <= threshold OR coverEventDays <= earlyWarningEvents`), reusing the sale
  movements it already fetches. Added a `?dry=1` mode (compute, no write/send) for
  safe verification. Verified on prod: Duck Strips now computes `level:"low"`.
- **C. Digest `&middot;` render bug.** The `stock-digest` headline and pills used the
  literal `&middot;` entity, which the HTML-escaper double-escaped to a visible
  "&middot;". Switched to a literal `·`. Verified by full local render (no `&amp;`).

Note (not code): the stray `=` on the prod sender was a malformed prod `EMAIL_FROM`
secret, fixed by re-setting the secret (see D in the session).

Known limitation: immediate alerts are still sale-triggered, so a product that goes
low with no further sales is caught by the daily digest rather than instantly (a
periodic sweep was scoped as optional "B" and deferred).

## 2026-09-18 — v1.2.3: pet-type editing to prod — `chore(release)`

**Version bumped to 1.2.3** (`package.json` + Expo `app.json`; was 1.2.2). Ships the
pet-type edit below; the shared `edit_pos_order` pet_type patch is applied to the Coop
prod DB. Paired with dashboard 1.2.5.

## 2026-09-18 — Edit an order's pet type — `feat(pos)`

The transactions edit form (online-only) gains the Dog/Cat/Both pet chips, seeded
from the sale and reused from the cart (tap the active chip to clear to untagged).
Saving threads `pet_type` through `editRemoteOrder` into the shared `edit_pos_order`
RPC (now patches `pet_type`) and mirrors it into the local SQLite row. Paired with
the Coop-side edit in `../zoomy-observability-dashboard`. Verified end-to-end on
Staging (set + clear, order total preserved).

## 2026-09-18 — Daily stock digest as an edge function (pg_cron) — `feat(alerts)`

New `stock-digest` Edge Function: the morning low-stock recap (full low/out state +
next-event surge), a faithful Deno port of the batch backend's forecast + email
builders so the numbers match the dashboard. Send-only (does not touch
pos_stock_alert_log; the event-driven stock-alert function owns that). Reads
recipients from pos_dashboard_users (+ EMAIL_TO fallback), tags staging (prod clean),
and supports `?dry=1` for safe verification. Scheduled via Supabase pg_cron
('pos-stock-digest-daily', 00:00 UTC = 08:00 Manila) on both projects, replacing the
unreliable GitHub Actions cron. Deployed to staging + prod; dry-runs verified the
counts match the previous GitHub job.

## 2026-09-17 — v1.2.2: lockstep release — `chore(release)`

**Version bumped to 1.2.2** (`package.json` + Expo `app.json`; was 1.2.0) in lockstep
with the Coop dashboard's 1.2.2 (compare-days event chart + low-stock email STAGING
tagging). No POS app runtime change in this bump beyond the staging alert-email tag.

## 2026-09-17 — Tag staging low-stock alert emails — `feat(alerts)`

The event-driven `stock-alert` Edge Function now marks non-prod alert emails so a
staging test is unmistakable: a `[STAGING]` subject prefix and a STAGING chip in the
email header. Prod stays clean. Self-configuring, no secret: the function reads its
own `SUPABASE_URL`, so the Staging project ref identifies staging (prod ref = no tag).
Deployed to the Staging project (v5); prod unchanged. The batch digest/immediate
emails (in `zoomy-observability`) carry the same tag, driven by the workflow ENVIRONMENT.

## 2026-09-17 — v1.2.0: prep prod promotion of the Sept-15→17 POS features — `chore(release)`

**Version bumped to 1.2.0** (`package.json` + Expo `app.json`; was 1.1.2) to mark
the prod cutover of the events/cash/pet-tag, stock-intake, forecast-config, order
edit/void, and low-stock-alert work. Dashboard bumped to 1.2.0 in lockstep.

Assembled the reviewed, additive SQL + edge-fn package to bring Coop **prod**
(`qkxbwzdxhwcbwgriwipi`) up to Staging parity. Prod was frozen at the 2026-09-09
baseline; a live object diff (prod's migration ledger is empty and Staging carries
untracked objects) showed the real delta, which is bigger than the tracked
migrations. **No product/stock/order data is copied. prod sales data is untouched.**

- **New files.** `supabase/prod_promotion_2026-09-17.sql` (one controlled pass) and
  `supabase/prod_promotion_2026-09-17_RUNBOOK.md` (apply order, edge-fn secrets,
  data-safety audit, verification).
- **Delta.** 4 tables (`pos_events`, `pos_settings`, `pos_stock_alert_log`,
  `pos_dashboard_users`); 4 columns (`pos_orders.event_id/pet_type/edited_at`,
  `pos_order_items.bundle_group`); 11 new functions; 3 replaced (drifted:
  `apply_pos_order`, `set_product_stock`, `void_pos_order`); the alert trigger;
  `pg_net`; the `stock-alert` edge fn; config seeds.
- **`pos_fire_stock_alert` made environment-aware.** Reads its endpoint + (public)
  anon key from per-database settings (`app.stock_alert_url/key`) instead of a
  hardcoded Staging ref, so the identical body promotes clean and can never
  cross-wire prod movements to the Staging function.
- **Left untouched (verified identical on prod):** `pos_inventory` view,
  `pos_products.emoji`, and 10 shared functions (byte-for-byte match).
- **Seeds.** `stock_forecast_config`, `next_event_plan`, and `daily_revenue_target`
  = ₱13,500 (confirmed for prod).
- **APPLIED to prod 2026-09-17.** Ran via MCP against `qkxbwzdxhwcbwgriwipi`:
  pg_net + 4 tables + 4 columns + 14 functions + trigger + seeds + grants + ledger.
  Verified: 4/4 tables, 4/4 columns, 14/14 functions, trigger live, ledger max =
  `20260916185642` (matches staging). Security advisors: no new findings (all
  warnings are the established anon-RPC/service-role-RLS posture staging shares).
- **Two runtime deviations from the written plan** (repo SQL updated to match):
  1. The env-aware endpoint config moved from `ALTER DATABASE … SET` (GUC) to a
     `pos_settings` row (`stock_alert_endpoint`) — the MCP role is not superuser on
     Supabase, so the GUC set was permission-denied. The `pos_settings` approach is
     actually better (always fresh, no connection-cycle lag). `pos_fire_stock_alert`
     reads `url`/`anon_key` from that row.
  2. Prod had no `supabase_migrations` schema at all (never used migrations), so the
     ledger table was created before backfilling it.
- **Remaining manual steps (not doable via MCP):** set the `stock-alert` edge-fn
  secrets on prod (`RESEND_API_KEY`, `INVENTORY_URL`=prod dashboard, confirm
  `EMAIL_FROM`); deploy dashboard `main` to prod Vercel (co-worker); cut the POS
  prod build. Alerts stay dormant (no email) until `RESEND_API_KEY` is set — by
  design the fn does not record the crossing while unconfigured, so the first real
  low-stock event still emails once the key lands.

CI's `quality` job (typecheck) had been failing since the `stock-alert` Supabase
Edge Function landed: the app `tsconfig.json` includes `**/*.ts`, so `tsc` tried to
typecheck the Deno function and errored on `Deno` globals. Added an `exclude` for
`supabase/functions/**` (and `node_modules`) so the app typecheck ignores Deno code
(it has its own runtime). `npm run typecheck` is green again; tests already passed.

## 2026-09-17 — POS event controls reach parity with Coop — `feat(pos)`

The event-setup sheet (opened from the header event chip) was a two-mode form:
edit today's event's opening cash, or spin up a today-only pop-up. It's now a full
create/edit form matching Coop's scheduling controls, still fully offline and
synced through `upsert_pos_event`.

- **Date range on create + edit.** Start/End date fields (validated `YYYY-MM-DD`)
  replace the hard-coded today-only event, so the POS can schedule ahead and
  multi-day bazaars, and edit a scheduled event's dates. A pure `overlappingEvent`
  guard (mirrors Coop's rule) blocks a clashing range locally before Coop would
  reject it, so a bad create can't get stuck unsynced.
- **Edit event details.** Name, venue, city, organizer, and dates are now editable
  on a detected event (were read-only) via `upsertLocalEvent`, not just opening cash.
- **Closing cash.** New `closing_cash` on the local `pos_events` (+ pull/push), and
  `upsert_pos_event` extended to carry it (partial upsert, never touches status, so
  recording closing cash never closes a multi-day event). Counted at close, on-site.
- A "Schedule another event" action lets the cashier create a future event even on
  an active event day. `db/events.ts` gained pure `overlappingEvent` + `isValidDateKey`
  (6 new tests, 303 total green). Schema mirrored in `supabase/pos_schema.sql`,
  applied to Staging; partial-upsert verified (closing cash set, other fields intact).
- **Always-reachable entry point.** The header event chip (`EventBadge`) used to
  render nothing on a normal day, so creating/scheduling had no door. It now shows a
  quiet "Set up event" pill when there's no event today (the active-day pink chip is
  unchanged), both opening the setup sheet. Without this, the create/schedule flow
  was unreachable except on an event day.

## 2026-09-16 — Stock Forecast schema + immediate low-stock alerts (Staging) — `feat(pos)`

The `pos_*` backend for the Coop Stock Forecast feature (UI + email job live in
`../zoomy-observability-dashboard` and `../zoomy-observability`). All additive,
Staging-only, mirrored in `supabase/pos_schema.sql`. Not yet on prod.

- **Settings + surge:** `stock_forecast_config` and `next_event_plan` in
  `pos_settings`, with `set_pos_stock_config` / `set_pos_next_event_plan` RPCs.
- **Add stock + history:** `add_pos_stock` (batch, all-or-nothing) and
  `void_last_stock_add` (offsetting reversal) RPCs; `pos_dashboard_users`
  (captured Coop sign-ins, for alert recipients).
- **Immediate low-stock alerts (event-driven):** `pos_stock_alert_log` (dedupe,
  unique one-open-per-product) + a fail-soft `AFTER INSERT` trigger on
  `pos_stock_movements` that calls the `stock-alert` Edge Function
  (`supabase/functions/stock-alert/`) via `pg_net`. The function recomputes the
  band, dedupes/escalates/resolves, and emails via Resend the instant a sale
  crosses a product into low/out. Trigger is async + fail-soft, so it can never
  block or slow a POS sale; the Resend key is a function secret, not in the DB.
- **Verified on Staging:** real POS sales fired low, then out (escalation), and
  auto-resolved on restock, emailing two recipients within seconds.

## 2026-09-15 — Event days, opening cash, and pet tagging (Staging) — `feat(events)`

Three features that all hang off one new idea: a bazaar **Event**. Planning +
mockups were reviewed as an artifact first; this is the build.

- **Open decisions settled (2026-09-15).** Closing-drawer count stays a
  fast-follow; pre-event sales keep a null `event_id` ("Unassigned"); opening
  cash never gates selling. Overlapping event dates are **blocked at creation**:
  `upsert_pos_event` rejects a range that intersects another event, and the POS
  pre-checks (an on-site event can't be created when today is already an event
  day, pointing the cashier to set that event's float instead).
- **Event auto-detection (no cashier step).** Coop schedules an event with a
  date range; the POS caches events locally (`pos_events`, pulled on every
  catalog sync) and resolves "today's event" by matching the **device date**
  against the cached ranges, fully offline. A sale made on an event day is
  stamped with that `event_id`; a normal day leaves it null. On overlapping
  ranges the most recently created wins, so a sale is never dropped. Pure logic
  in `db/events.ts` (`pickEventForDate`), unit-tested.
- **Inline event marker (no tile squeeze).** On an event day a small `🗓️`
  chip rides on the header's existing sync line (`EventBadge`, next to
  `SyncStatusBar`), so it costs zero extra header height and never pushes the
  product grid down. A small dot means the opening cash float isn't set yet.
  Tapping it opens the event setup sheet. Informational + a shortcut, never a
  gate on selling. No marker on a normal day.
- **Opening cash.** `pos_events.opening_cash` + `cash_note`, editable on-site
  from the setup sheet (`app/modals/event-setup.tsx`) or on Coop ahead of time;
  last write wins by `updated_at`. The sheet also creates an unplanned on-site
  event (name/venue/city/organizer) for pop-ups not scheduled on Coop.
- **Pet tag on the cart.** Dog / Cat / Both chips (`PetTypeChips`) sit on the
  cart next to the payment method (both the side panel and the sheet peek), so a
  sale can be tagged whether or not the confirm-payment guard is on; skippable,
  so no tap = untagged. Four reporting states. Stored as `pos_orders.pet_type`
  and shown on the Coop Offline Sales home as a "Pet mix" split. *(First shipped
  inside the confirm-payment sheet; moved to the cart the same day so it also
  works when "confirm before recording" is disabled.)*
- **Schema (additive, Staging).** New `pos_events` table + `pos_orders.event_id`
  / `pet_type` columns + `upsert_pos_event` / `close_pos_event` RPCs;
  `apply_pos_order` extended to carry `event_id` + `pet_type` (no signature
  change). Same `pos_*` RLS/RPC fence as everything else. Mirrored in
  `supabase/pos_schema.sql`.
- **Sync.** Events reuse the existing catalog-pull + outbox-drain paths (local
  creates/edits push via `upsert_pos_event`, idempotent on `event_id`), so no
  new sync machinery. `event_id` + `pet_type` thread through the sale payload
  (local insert, `sales-sync`, outbox retry) and are read back on remote-order
  pull. Typecheck clean; full suite green (292 tests, +6 new).

---

## 2026-09-14 — Bundles show pre-populated on edit; custom bundles saveable (Staging only) — `fix(transactions)`

- **The edit sheet shows the sale's real content on first load** — each bundle
  group reconstructs as its own bundle with its picks already filled (two bundles
  show as two, never merged, never an empty chooser). A group with no header is
  auto-identified by matching its pick quantity to a bundle's `pick_count`, with
  any unattributed premium defaulted onto the ₱0 bundles.
- **Custom (unlinked) bundles are valid + saveable**: a group that matches no
  bundle keeps its picks + editable price and doesn't force a selection; the RPC
  stores it as a custom-bundle premium line (constraint relaxed to allow a
  both-ids-null line tied to a bundle_group). The bundle chooser stays optional.
- **Sales always record a bundle header** now (`buildBundleOrderItems`): linked
  when the Coop bundle id resolves, else a custom premium line — so price +
  grouping are never lost to an orphan group. **Staging only.**

## 2026-09-14 — Legacy bundle sales edit as bundles (Staging only) — `fix(transactions)`

- **Pre-grouping bundle sales open as a bundle, not loose ₱0 items.** When a synced
  order carries a bundle premium (total exceeds the line sum) with ₱0 picks,
  `reconstructEntries` folds those picks into a bundle carrying the premium as its
  price (shows ₱570, not ₱0), auto-linked to the bundle whose `pick_count` matches.
  Saving self-heals the order into the grouped shape. Pick options stay restricted
  to the bundle's eligible categories; a bundle chooser lets you link/relink an
  unlinked bundle, and Save is blocked until it's linked. **Staging only.**

## 2026-09-14 — Bundle-aware transaction editing (Staging only) — `feat(transactions)`

- **Bundles are editable again, by their rules.** The edit sheet now shows an
  order as entries: individual items and bundle groups. A "Buy Any N" bundle
  shows N pick slots (restricted to the bundle's eligible categories) with a
  live `picked X / N` counter and an editable bundle price; a fixed bundle shows
  its components with an editable price. You can freely **add items or add a
  bundle** to any order (individual-only or bundle), and Save is blocked until
  every bundle satisfies its rule (e.g. exactly 4 picks in a 4-pick bundle).
- **Records the bundle link on sales so the rule survives to edit-time.** A sold
  bundle now tags its header + its ₱0 pick lines with a shared `bundle_group`
  (`buildInsertItems` + the sync push), so Coop can tell which picks form which
  bundle. `apply_pos_order` persists it. Older/offline-retried sales without the
  tag still open, as loose items.
- **Online-only, as before.** Opening the editor pulls the order's authoritative
  lines from Coop (the flat local copy has no grouping) and resolves bundle rules
  from local `saved_bundles` (by the shared `bundle_uuid`). Saving calls the
  reworked `edit_pos_order`, which takes structured entries, **enforces each
  bundle's pick_count + eligibility server-side**, re-derives stock FEFO, and
  recomputes the total (`Σ item totals + Σ bundle prices`).
- **Schema** (`supabase/pos_schema.sql`, Staging): added `pos_order_items.bundle_group`;
  `edit_pos_order` now takes `p_entries` (was `p_items`) — see the note in the
  function for the drop-before-promote caveat; `apply_pos_order` persists
  `bundle_group`.
- Verified live on Staging: a plain order edited into `1 item + a 3-pick bundle`
  lands total ₱800 with correct per-product stock and a header + 3 grouped ₱0
  pick lines; under-count and unknown-bundle edits reject with no mutation; the
  reverse path (bundle → items) restores stock exactly. **Staging only — not
  promoted to prod.**

## 2026-09-14 — Edit modal shows per-line subtotals (Staging only) — `fix(transactions)`

- **Each edit-sale line now shows its `qty × unit price` subtotal.** Previously a
  line only showed the editable unit price, so a ×2 line at ₱210 looked like it
  ignored the quantity (the order Total was already correct, but the row didn't
  reflect it). The ₱ field stays the unit price; the new right-aligned amount
  makes the line's contribution obvious.
- Bundle sales remain non-editable on the POS (unchanged) — the matching Coop fix
  now hides Edit for bundles there too, so the two ends behave consistently.
- **Staging only — not promoted to prod.**

## 2026-09-14 — Unvoid a voided transaction (Staging only) — `feat(transactions)`

- **A voided sale can now be restored.** The Transactions detail sheet shows an
  **Unvoid** action on voided, Coop-synced sales (behind the same admin PIN as
  Void). Unvoiding flips it back to completed and **re-applies its inventory
  footprint FEFO** on Coop, so its revenue and stock return exactly as they were
  before the void.
- **Online-only, and the inverse of Void.** Unlike a void (which queues offline
  and drains later), unvoid must land on Coop first — the PIN modal calls the new
  `unvoid_pos_order` RPC and only flips the local row to completed on success;
  if Coop is unreachable or rejects (order isn't voided), it stays voided and
  surfaces the error. The Unvoid button is hidden when Supabase is unconfigured or
  the sale hasn't reached Coop (`client_uuid`).
- **Schema** (`supabase/pos_schema.sql`, applied to Staging): added
  `unvoid_pos_order(text)` (+ anon grant), mirroring `edit_pos_order`'s
  state-based reverse-then-reapply so it's convergent and oversell-safe.
  **Redefined `void_pos_order`'s audit** to reverse the *entire* current net
  footprint (not just non-`void` movements) so repeated void↔unvoid cycles keep
  the per-product movement ledger netting to zero when voided. (Re-void is still
  a no-op via the status guard, so this never compounds.)
- Verified live on Staging: void → unvoid → void → unvoid on a real 2-unit sale
  lands stock at 36/38 each step with the order ledger at −2 (completed) / 0
  (voided) throughout; unvoid on a completed order is a safe no-op reject.
  **Staging only — not promoted to prod.**

## 2026-09-14 — Edit a completed transaction in place (Staging only) — `feat(transactions)`

- **You can now edit a synced sale from the Transactions screen** (long-press →
  Edit): change the payment method, IG handle, the products/quantities, and each
  line's unit price. Saving recomputes the total and reconciles Coop's inventory
  in one pass, so a changed method rolls into that method's totals and an
  added/removed item flows through revenue and stock.
- **How it stays correct:** the edit goes through a new `edit_pos_order` RPC that
  **reverses the order's entire inventory footprint, then re-applies FEFO** from
  the new lines (state-based, so re-running converges rather than double-counting).
  The total is recomputed server-side as `max(subtotal − discount, 0)`; every edit
  stamps `edited_at` and leaves `edit-reverse` / `edit-sale` audit movements.
- **Deliberate limits (agreed up front):**
  - **Online-only.** Edits require a live Coop connection; there's no offline
    queue for them (unlike sales). The Edit action is hidden when Supabase is
    unconfigured or the catalog hasn't loaded.
  - **Voided orders are terminal** and cannot be edited (`edit_pos_order` rejects
    them and the local guard hides Edit for them).
  - **Catalog products only.** Lines are picked from the product catalog with an
    auto-filled-but-editable unit price; **bundle orders aren't editable here**
    (the Edit action is hidden for `is_bundle` / component-only orders).
  - Only **locally-owned** rows are editable from this device (remote-sourced
    rows are read-only here).
- **Schema** (`supabase/pos_schema.sql`, applied to Staging): added
  `pos_orders.edited_at`; added `edit_pos_order(text, jsonb, jsonb)` (+ anon
  grant); **redefined `void_pos_order`** to restock the *full* net footprint
  (not just `reason='sale'`) so voiding an edited order restores the true
  baseline, with an unconditional audit insert covering oversell groups.
- Verified live on Staging: sale → edit (method/handle/items/price) → void
  restores baseline stock with a net-zero movement ledger; the voided-order guard
  and idempotent re-run both confirmed. **Staging only — not promoted to prod.**

## 2026-09-11 — Bundle sales push a bundle line so revenue is attributed (Staging only) — `feat(sync)`

- **Fixes bundle revenue vanishing from Coop's per-product reports.** Previously a
  "Buy Any N" sale was pushed to Coop as N component product lines at ₱0, with the
  bundle price only on the order header, so Coop's Top products counted the picked
  units but saw ₱0 revenue for them (RCA in `../COOP_INTEGRATION_PLAN.md`).
- **The inline online push now also emits a `bundle_id` line** carrying the bundle
  price (`buildBundleOrderItems` in `utils/sales-sync.ts`, wired from the cart in
  `app/index.tsx`; the Coop `bundle_id` is resolved from `saved_bundles.bundle_uuid`
  by preset). The ₱0 component picks still ride along, so `apply_pos_order` keeps
  decrementing their stock FEFO. Verified live on Staging: the bundle line inserts,
  each component decrements exactly once (no double-count), and Σ line_total equals
  the order total.
- **Online path only for now.** The offline outbox rebuilds the Coop payload from
  local SQLite, which doesn't persist a bundle's id/price, so an offline-then-
  retried bundle sale keeps the old header-only behavior. Accepted because bazaar
  venues usually have internet; the durable-offline version (a local schema
  migration + recording/outbox changes) is a documented follow-up. No local schema
  or receipt/display change in this pass.
- Verified: typecheck clean, full suite 276 tests pass (+3 for `buildBundleOrderItems`).

## 2026-09-11 — Products page: drop the "All" tab, default to Freeze Dried — `feat(products)`

- Removed the "All" pseudo-tab from the Products management page's category
  pills. The page now opens on the first real line (**Freeze Dried**,
  alphabetically first) with its subcategory chips, and re-anchors to the first
  line if the current one disappears. Bundles still live on their own pill.
  Purely a management-screen navigation change — no effect on the POS sales
  grid, the catalog, or sync.

## 2026-09-11 — Fix: Transactions screen showed only local sales, not other devices' — `fix(sync)`

- Reported: the Transactions screen showed only this device's own sales, not
  the ones synced from other devices (Coop had them — verified 49 orders read
  back fine via the anon key, and the merge keeps all of them). Cause was a
  regression from the deletion-sync work: `loadTransactions` ran the
  local-row prune *between* painting the local list and painting the merged
  cross-device list, unguarded. On a heavily-tested device (many synced-local
  rows Coop no longer has, after repeated order purges) the prune's
  `DELETE ... IN (?, ?, …)` could exceed SQLite's bound-parameter limit and
  throw, aborting `loadTransactions` before the merge — stranding the view on
  local-only. This matched "worked before the offline changes, broke after".
- Fix: paint the **merged cross-device list first**, then run the prune as a
  best-effort, try/catch-guarded cleanup that can never block the display; and
  **chunk `deleteTransactionsByClientUuids`** (batches of 200) so a large prune
  can't hit the parameter limit in the first place. Cross-device history now
  always shows even if the prune fails.
- Verified against Staging with the live data: read returns all 49 orders and
  the merge keeps every one (incl. the ₱13,534 and ₱6,767 sales). 273 tests,
  `tsc`, and the web export all pass.

## 2026-09-11 — Push the IG handle to Coop; voids now restock — `feat(sync)`

- The furbaby / IG handle (`customer_handle`) captured at checkout was
  local-only and never reached Coop. It's now pushed with the sale:
  `SaleForPush`/`pushSale` carry it into `apply_pos_order` (new
  `pos_orders.customer_handle` column), the quick-pay handler passes it, and
  the outbox rebuild includes it so a retried sale keeps its handle. Coop's
  Offline Sales list now shows it (see the dashboard changelog). Forward-only —
  past synced sales have no handle.
- `void_pos_order` (Staging + mirrored in `supabase/pos_schema.sql`) was
  redefined to **restock** on void: it reverses the sale's FEFO inventory
  decrements and logs compensating movements, idempotently (a re-void never
  double-restocks). Since the POS's own void button calls the same RPC, POS
  voids now restore stock too (previously no void restored stock anywhere). The
  restored count reaches the POS on the next catalog pull, as usual.
- Schema changes applied + verified on **Staging only**; the prod schema apply
  is pending explicit approval. Tests/tsc/expo-export all green (272 tests).

## 2026-09-11 — Hide the PWA "Install" button for now — `chore(ui)`

- Enabling the sync marker (below) also surfaced the PWA one-tap **Install**
  affordance in the header. Hidden it behind a `SHOW_INSTALL_BUTTON` flag
  (default off) to keep the header minimal. Purely cosmetic: the app is still
  installable via the browser's own Install menu, and the `beforeinstallprompt`
  capture + `navigator.storage.persist()` request (the offline-durability
  machinery) are untouched. Flip the flag to bring the button back.

## 2026-09-11 — Offline outbox: unsynced sales/voids/remarks retry automatically — `feat(sync)`

- Reported: on flaky office wifi, some of the PO's sales pushed to Coop and some
  didn't, with no recovery — the failed ones just sat unsynced. Cause: `pushSale`
  was one-shot, fire-and-forget; a failed push showed a toast and never retried.
- Added a self-healing **outbox drain** (`utils/outbox.ts`). The "outbox" is not
  a new store — it's the local `transactions` rows that still owe Coop a write.
  A drain reads them oldest-first and, per row: pushes the sale if Coop doesn't
  have it, then (only once the sale is on Coop) pushes a pending **void** and/or
  **remarks** edit. Every push is keyed on the sale's `client_uuid` (Coop
  enforces it UNIQUE), so a retry — even one racing the sale's own inline push —
  is always a safe no-op, never a double-count.
- **Triggers:** app launch, the browser `online` event, a 30s background
  interval while open, and a manual tap on the sync marker. All no-op instantly
  when nothing is pending or when offline.
- **New sync-tracking columns** on `transactions`: `synced_at` already gated the
  sale; added `void_synced_at` and `remarks_synced_at`, each nulled the moment
  that edit is made locally and set once its Coop push confirms. `voidTransaction`
  / `updateTransactionRemarks` null theirs; the inline void/remarks writes in
  Admin and the Transactions screen now mark them synced on success, and the
  drain retries any left null. A one-time migration seeds `remarks_synced_at` for
  pre-existing rows so the first drain doesn't re-push the whole history's notes;
  `void_synced_at` is left null so any voided-but-never-synced sale heals once.
- **`SyncStatusBar` is now live** in the header (was commented out), fed a real
  "N pending" count from the outbox and tappable to sync now. Fixed `pushSale`'s
  `created_at` handling so a delayed retry records in Coop's history at **sale
  time**, not retry time (matters for the Offline Sales reporting dashboard).
- **Half-written-read safety:** the drain only considers pending rows older than
  5s (`getPendingSyncTransactions` recency floor), so it can never read a sale
  that's still mid-write (row inserted, its items not all inserted yet) and push
  it partially. `insertTransaction` is otherwise unchanged — a transaction wrap
  was considered and rejected: reads on the shared expo-sqlite connection see the
  transaction's own uncommitted rows, so it wouldn't isolate the drain and it
  introduced a double-tap corruption path.
- **Double-tap guard:** a pre-existing gap (a fast double-tap on Pay could book
  the cart twice, since the cart clears only after the awaited insert) is now
  closed with an in-flight ref on the confirm handler.
- **Deliberately unchanged (no happy-path impact):** a sale is still recorded
  locally instantly and shown the same way; the immediate "Not synced to Coop"
  toast still fires on inline failure (reworded to note it will auto-sync);
  catalog/product edits and CSV import are untouched. Offline-disabling of
  catalog edits remains a separate future item.
- Reviewed by a regression agent against the "pure enhancement, nothing lost or
  double-counted" bar; its findings (the transaction-wrap risk, a first-launch
  "N pending" void spike, a spinner flicker) are all folded into the above.
- 15 new tests (drain ordering/idempotency/single-flight, the rebuild helper,
  the recency floor, the new db functions + pending predicate). `tsc`, full
  suite (272), and the web export all pass; new symbols verified in the bundle.

## 2026-09-10 — Transactions screen now pulls deletions from Coop — `feat(sync)`

- Reported: after purging test orders from Coop prod (`pos_orders`), the POS
  Transactions screen kept showing them no matter how many times it was
  refreshed. Root cause: `fetchRemoteOrders()` only ever **added** rows to the
  local view (fills in sales made on other devices) — it never removed one,
  and the local `transactions` table itself was never touched by a remote
  fetch. This was deliberate for offline-first safety, just incomplete: there
  was no way for the POS to learn "Coop no longer has this."
- Added a safe deletion-sync path, gated so it can never destroy an unsynced
  local sale:
  1. New `transactions.synced_at` column, set only once `pushSale()` confirms
     the sale actually landed on Coop (`markTransactionSynced`, called from
     `app/index.tsx`'s post-push success branch). A sale that's still offline,
     or whose push hasn't resolved, is never marked and is therefore never a
     pruning candidate — no matter what Coop's list says.
  2. `fetchRemoteOrders()` now returns a discriminated result
     (`{ok: true, orders}` vs `{ok: false}`) instead of collapsing "genuinely
     zero orders" and "network/query error" into the same `[]`. That
     distinction is load-bearing: pruning must only run on a *confirmed*
     empty/populated result, never on a failed fetch.
  3. New pure `transactionsToPrune(local, remoteUuids)` (unit tested) picks
     out local rows that are synced + absent from a successful fetch;
     `deleteTransactionsByClientUuids` removes them (and their items)
     permanently, per PO decision (not a soft hide — Coop is the source of
     truth for whether a sale still exists).
- The Transactions screen's `loadTransactions` now: reads local → fetches
  remote → on a successful fetch, prunes anything confirmed-synced-but-gone,
  re-reads local, then merges for display same as before. A failed fetch
  changes nothing (existing offline-first fallback, untouched).
- 8 new tests (`transactionsToPrune` safety cases + the two new
  `db/transactions.ts` functions); full suite (257 tests), `tsc`, and the web
  export all verified; confirmed the three new functions are present in the
  built bundle.

## 2026-09-10 — Retire the phantom local-only "Beef Blueberry" product — `fix(seed)`

- Reported on the live event device: a "Beef Blueberry" tile showed
  permanently "No Stock" even though it doesn't exist anywhere in Coop.
  Root cause: an older one-time migration (`syncCatalogNamesOnce`) used to
  auto-create a local "Beef Blueberry" row on any device that didn't have
  it yet, entirely independent of Coop. It has no row in the Master Plan
  spreadsheet (no real price/stock), so it was deliberately excluded from
  the real prod `pos_*` seed — leaving that local row a phantom with no
  Coop match, stuck at the schema-default `stock = 0` forever, which the
  recent hard-block feature correctly (if confusingly) read as "confirmed
  empty."
- Removed Beef Blueberry from the starter seed catalog (`SEED_PRODUCTS`)
  and deleted the auto-create block in `syncCatalogNamesOnce`, so no new
  install ever gets it again.
- Added a new one-time migration, `deactivateRetiredSeedProductsOnce`,
  that deactivates (not deletes, to match the app's unlist-not-delete
  lifecycle and avoid any FK issue with past transaction rows) any
  leftover local Beef Blueberry row on already-seeded devices — including
  the live event device — on next launch.

## 2026-09-10 — `pos_*` promoted to Coop prod — `chore(prod)`

- Applied `supabase/pos_schema.sql` (10 tables, `pos_inventory` view, 13 RPCs,
  RLS) directly to Coop prod (`qkxbwzdxhwcbwgriwipi`), byte-identical to what
  was already live and verified on Staging. Additive-only — the 4 pre-existing
  Coop analytics tables (and their row counts) are untouched.
- Seeded **25 real products** from the Zoomy Master Plan spreadsheet's
  `Inventory` sheet (Offline Event Price + Stratpoint OFFLINE EVENT STOCK
  columns), replacing Staging's uniform 50-unit placeholder approach with real
  per-SKU counts: **3,969 total units**, matching the spreadsheet's own total.
  Excluded `Freeze-Dried Beef Blueberry` (no spreadsheet row) and 4 Staging
  test-only products.
- Seeded 2 real "pick" bundles: **Buy Any 4** (₱570, Freeze Dried + Meaty
  Treats) and **Buy Any 2** (₱550, Super Duo Bites + Tasty Treats).
- Full plan, verification steps, and rollback notes: see
  `../COOP_INTEGRATION_PLAN.md` → "✅ PROD MIGRATION COMPLETE (2026-09-10)".
- **Not done:** no code changes in this pass (backend/Supabase seeding only);
  prod Vercel env vars compiled and handed off for manual paste.

## 2026-09-10 (develop only — not yet promoted to staging)

### Removed the full Payment page; quick tap is now the only checkout flow — `feat(payment)`
- Deleted `app/modals/payment.tsx` and its route entirely, along with the
  Charge button's long-press that opened it (`onMorePayment` removed from
  `CartPanel`/`CartSheet`). Every Pay action is now a single quick tap — there
  are no more secondary long-press affordances anywhere in the checkout flow.
- The Furbaby / IG handle field (previously only reachable via that removed
  page) moved into the quick `ConfirmPaymentModal`, as an optional field
  between the price summary and the Cancel/Paid buttons. It's wired straight
  into `insertTransaction`'s existing `customerHandle` column, same as before.
- This intentionally drops the Payment page's other features (GCash/Maya QR
  full-screen display, reference number entry, receipt photo capture, cash
  tendered/change calculator) — the quick flow already recorded the sale
  under whichever method was selected via the payment method tabs, just
  without those extras. Settings' QR upload (Admin) is untouched, since it's
  independent of this page.

### Out-of-stock tiles are greyed out, and overselling is now blocked — `feat(stock)`
- Per PO direction, this replaces the "warn but still allow" approach shipped
  earlier today: a depleted product's tile is now dimmed (in addition to
  keeping the "No Stock" tag for context), and the in-cart "Oversold" tag is
  removed entirely because overselling itself is no longer possible.
- Added a stock ceiling check (`canIncrementItem` in `app/index.tsx`, mirrored
  in `app/modals/payment.tsx`) at every place a cashier can add one more unit:
  tapping a tile, the cart panel's "+" stepper, and the full payment modal's
  "+" stepper. Once cart quantity reaches the cached stock, the control stops
  adding and (for the tile) shows a toast explaining why.
- The check only applies once a product has actually synced with Coop at
  least once (`sku` is set). An unsynced product's `stock` column defaults to
  `0` at the schema level (new products, catalog CSV import, dev seed) — that
  default doesn't mean "confirmed empty," so those rows stay unrestricted
  until a real catalog pull gives them a trustworthy stock value.
- Variant products remain entirely out of scope, as before: stock isn't
  tracked per variant, so neither the grey-out nor the block applies to them.
- Bundles are also out of scope for the hard block (no per-bundle stock
  tracking exists yet) — a known gap, not something this change addresses.

### Fix: local stock cache went stale immediately after a sale — `fix(stock)`
- Reported scenario: sell 5 (last stock), sell 1 more (oversold), tap Paid, then
  ring up 5 again — the tile still showed "Last stock" even though the real
  count was already 0/negative. Cause: a **local** sale never touched the
  **local** stock cache — only the periodic catalog pull did, and that pull
  hadn't run yet. Coop's own stock was already correct in real time (its
  `apply_pos_order` RPC decrements inventory atomically on every sale); the POS
  just wasn't reflecting that for its own just-completed sale.
- Considered querying Coop live per tile instead, but that would add a network
  round-trip to every render of a bazaar-speed, offline-first UI — the wrong
  tradeoff. Instead, `decrementStock` now updates the local cache immediately
  after a sale commits (either payment path), so the very next tap sees the
  correct count without any network call; the next catalog pull still
  reconciles fully against Coop (and corrects for sales made on *other*
  devices, which this local decrement can't know about).
- Added a **persistent "No Stock" tag** at the top of a tile whenever the
  cached stock is already ≤ 0 and nothing is in the cart yet — distinct from
  the existing bottom Last-stock/Oversold banner, which only shows once
  something's actually been tapped. The tile stays fully tappable either way;
  this is a heads-up for the cashier (and a future signal to restock in Coop),
  not a block.

### Product name/price/emoji/listing edits now sync across devices — `feat(sync)`
- POS-side product edits (name, price, emoji, and the list/unlist toggle) were
  local-only — a change on one device never reached Coop or any other device.
  Each edit now pushes to Coop (best-effort, fire-and-forget) via
  `rename_product` / `reprice_product` / `set_product_listing` (the same RPCs
  Coop's own dashboard uses) and a new `set_product_emoji` RPC. Only fires for
  products that already have a `sku` (i.e. have been through at least one sync).
- **Emoji now fully converges** across devices: the catalog pull always applies
  Coop's current emoji (when set), so whichever device — or the Coop dashboard —
  edited it most recently wins everywhere on the next sync. This replaces the
  earlier "POS keeps its own edit forever" rule; a device's emoji choice can now
  be overwritten by a later edit made elsewhere. Coop DB: new `set_product_emoji`
  RPC (granted anon), mirrored in `supabase/pos_schema.sql`; verified via anon
  round-trip alongside `rename_product`/`reprice_product`.

### Fix: web build crashed on load ("getEnabledPaymentMethods is not a function") — `fix(settings)`
- `db/settings.web.ts` is a platform override Metro prefers over `db/settings.ts`
  for web builds; the new payment-config functions (`getEnabledPaymentMethods`,
  `setEnabledPaymentMethods`, `getConfirmOnPay`, `setConfirmOnPay`) were only
  added to `settings.ts`, so the web build kept calling the old file and threw
  on launch. Mirrored the same functions into `settings.web.ts` (identical
  logic — no FileSystem involved, so no real web-specific behavior needed).
  Scanned the repo for every other `.web.ts` override; none of this session's
  other edited files have one, so this was an isolated miss.

### Bundles default tab (and first position) — `feat(pos)`
- The product grid now opens on the **Bundles** pill instead of the first
  product line whenever an active "Buy Any N" deal exists (falls back to the
  first line when there are none). Applies only when computing the default —
  a cashier's manual tab choice is still respected across catalog reloads.
- The **Bundles pill is also first in the tab row** (was last), so it reads as
  the featured tab, not an afterthought.

### Payment options: QRPH + configurable methods — `feat(payments)`
- Added **QRPH** as a payment method (a single generic QR tap, distinct from
  GCash/Maya) alongside the existing methods. Old GCash/Maya/Card/BPI records
  are untouched and still filter/display correctly — this only changes what's
  offered going forward.
- **New Settings screen** (there was previously no way to reach the existing
  PIN-gated admin settings at all — no icon led to it). Added a gear icon to
  the main header; Settings now includes a **Payment Options** page where you
  choose which methods appear on the cart Pay control (master list: Cash,
  QRPH, GCash, Maya, Card — at least one always stays enabled) and whether
  tapping Pay opens the confirm-before-recording modal. Default enabled set:
  **Cash + QRPH**. `db/settings.ts` persists both; `PaymentMethodTabs` now
  takes the enabled set as a prop instead of hard-coding all four/five.

### Edit Product: pinned Save + "Update Product" label — `fix(products)`
- Buttons now live in a footer pinned outside the ScrollView (mirroring the
  bundle builder), so Save is always visible regardless of how tall the emoji
  grid gets. Renamed the button to **"Update Product"** / **"Update Bundle"**.

### In-app confirm modal for delete — `fix(products)`
- Replaced the browser-native `window.confirm` / `Alert.alert` for deleting a
  product or bundle with a themed in-app `ConfirmModal`, consistent with the
  rest of the POS. Scoped to delete only; the Remove-QR and Import-Catalog
  confirms are unchanged for now.

### Chopsticks + ice cube added to the emoji palette — `feat(products)`
- Added 🥢 and 🧊 to the shared curated set (`constants/emoji.ts`), available
  for both products and bundles.

### Low-stock / oversold tile warning — `feat(pos)` / `feat(sync)`
- The catalog pull now also reads Coop's live stock (`pos_inventory`) into a
  new local `products.stock` column — Coop-authoritative, always overwritten
  on sync (unlike emoji, there's no "POS keeps its own" concept for a number
  that changes constantly). Verified anon can read the view directly.
- A product tile shows a **non-blocking warning** once the quantity already in
  the cart reaches or passes what's on hand: **"Last stock"** when the cart
  quantity exactly equals stock, **"Oversold"** when it exceeds it (including
  an already-negative stock from a prior oversell). The sale still goes
  through either way — it's a heads-up, not a block. Scoped to non-variant
  products (stock isn't tracked per variant); shows nothing until something is
  actually in the cart, so an untouched 0-stock tile doesn't falsely read
  "Last stock".

## 2026-09-09 (develop only — not yet promoted to staging)

### Fix: editing/toggling a product no longer wipes its category — `fix(products)`
- Saving a product edit (even just the emoji) or toggling its listing dropped it
  into Uncategorized: the save omitted category/subcategory and `updateProduct`
  wrote them unconditionally, nulling the tab. Fixed the call sites to preserve
  them, and hardened `updateProduct` so category/subcategory/image_uri now
  COALESCE-preserve when omitted (like emoji) — no future caller can wipe them.
  A catalog pull also restores an affected row from Coop's category.

### Fix: Edit Product form is scrollable — `fix(products)`
- The taller emoji palette pushed Display Name / Price / Save below the fold and
  the form couldn't scroll, so Save was unreachable. Made the edit form body a
  ScrollView (with bottom padding) so all fields and the Save button are always
  reachable. The bundle builder already scrolled with a pinned footer.

### Bundles sync across devices + editable bundle emoji — `feat(bundles)`
- Bundles were local-only, so a bundle created on one device was invisible to
  others. They now sync through Coop like products: each bundle gets a shared
  `bundle_uuid`, the POS pushes on create/edit/toggle/delete
  (`apply_pos_bundle` / `delete_pos_bundle` RPCs), and the catalog pull mirrors
  Coop's bundle set into every device (`reconcileRemoteBundles`). Coop is the
  shared source; legacy local bundles with no uuid are left untouched.
- **Bundle emoji is now editable** — a tap-only palette (up to 3) is built into
  the **Add/Edit Bundle screen** (set it while creating the bundle), and also on
  each bundle row in the Products page. The tile shows the custom emoji when set,
  else falls back to the line-derived emojis.
- Added 🍐 pear to the emoji palette.
- Coop DB (Staging): `pos_bundles` gained `bundle_type` / `pick_count` /
  `line_categories` / `emoji`, plus the two RPCs (granted anon). Mirrored in
  `supabase/pos_schema.sql`; verified via anon round-trip.

## 2026-09-09

### Align POS tile emojis with Coop — `fix(products)`
- The POS seed emojis had drifted from Coop's (e.g. Chicken 🍗 vs 🐔, Cat Grass
  🌱 vs 🌿, and Coop's richer accented set like Chicken Carrot 🐔🥕). Updated the
  seed to match Coop exactly and added a one-time boot migration
  (`syncCatalogEmojiOnce`) so existing installs adopt the aligned emojis. This is
  a deliberate one-shot override; the ongoing catalog pull still never overwrites
  emoji, so later POS emoji edits stick. (Coop `pos_products.emoji` was backfilled
  on Staging to the same values.)

### Emoji picker is tap-only (no typing) — `fix(products)`
- The emoji field required typing an emoji, which is awkward and impossible on a
  desktop keyboard. Replaced it with a **tap-only palette**: a selected preview
  with a backspace, and a grid of curated treat emojis you tap to add (up to 3).
  No text entry. Shared the curated set + helpers in `constants/emoji.ts`.

### Product emoji: up to 3, Coop-seeded + POS-editable — `feat(products)` / `feat(sync)`
- A tile emoji can now be **1 to 3 emoji** (like the bundle tiles), not just one.
  The POS edit field clamps to 3 (grapheme-aware) and the quick-picks append.
- **Coop now seeds the emoji.** `pos_products` gained an `emoji` column; the
  catalog pull carries it and uses it when **inserting** a new product. An
  existing product keeps its **local** emoji, so a POS emoji edit survives later
  syncs (per the agreed "Coop sets, POS can override" rule — unlike name/price/
  category which stay Coop-authoritative). Verified end-to-end via anon read.
- The product list still shows the emoji before the name; editing still works.

### Products page: emoji in list, editable emoji, pull-to-refresh — `feat(products)`
- The product list now shows each product's **emoji before its name**, so items
  are easier to tell apart at a glance (matches the POS tiles).
- **Editing a product can now change its emoji.** The edit form has an emoji
  field plus a one-tap quick-pick row of common treat emojis (freeform input
  covers anything else). Emoji stays **local-only** by design — `updateProduct`
  writes it via `emoji = COALESCE(?, emoji)`, so callers that only edit
  name/price/listing leave it untouched.
- **Pull-to-refresh** on the Products list (reuses the shared gesture) to re-read
  the local catalog after a Coop sync.

### Transactions: pull-to-refresh + modal nav fixes — `feat(transactions)` / `fix(nav)`
- **Pull-to-refresh** on the Transactions list (reuses the product-grid gesture):
  pull down to re-pull Coop + re-read local, so another device's sale/void shows
  without leaving the screen.
- **Back button gone after reload** (`fix(nav)`): reloading the PWA directly on a
  modal route (e.g. `/modals/transactions`) opened it with no screen beneath, so
  the header back button vanished. Anchored the stack to `index`
  (`unstable_settings.anchor`), so Back always returns to the POS. Fixes every
  modal, not just Transactions.
- **Void returned to the home screen** (`fix(nav)`): the void flow dismissed twice
  (popping the PIN modal *and* Transactions). It now dismisses once, returning to
  the Transactions screen, which reloads on focus and shows the sale voided.

### Void / Remarks any sale from any device — `feat(transactions)`
- Voiding and adding remarks now work on sales made on **another device**, not
  just the local one. Both write to Coop (by the shared `client_uuid`) so the
  change shows on every device; local sales also update locally.
- Merge overlays Coop's cross-device fields onto a matching local row: **void is
  monotonic** (voided on either side stays voided, never un-voided), and
  **remarks are Coop-authoritative** (an edit on another device wins, falling
  back to the local note when Coop has none).
- The void flow still goes through the Admin PIN gate; the "synced from another
  device — manage where rung up" read-only note is gone.
- Coop DB (Staging): added `status` / `remarks` / `voided_at` to `pos_orders`
  and `void_pos_order(client_uuid)` + `set_pos_order_remarks(client_uuid, text)`
  SECURITY DEFINER RPCs (granted to anon). Mirrored in `supabase/pos_schema.sql`;
  verified via anon round-trip. The Coop dashboard excludes voided sales from
  revenue and shows remarks (see the dashboard changelog).
- **Decisions:** void excludes voided from Coop revenue and shows struck-through;
  remarks visible on POS + the Coop dashboard.

### Hide the Import button on Transactions — `chore(transactions)`
- Hid the **Import** button on the Transactions screen, leaving **Export** only.
  The handler and state are kept (JSX commented out) for an easy restore.

### Admin PIN pad: landscape layout fix — `fix(admin)`
- The admin PIN screen (opened by the transaction **Void** flow) stacked
  header, dots, and keypad vertically. In a short landscape viewport that
  overflowed: the "Enter Admin PIN" header scrolled off the top and the keys
  ballooned. Landscape now lays the prompt and keypad **side by side** with a
  bounded keypad width so everything fits without scrolling. Portrait unchanged.
- **Decision:** kept the existing **Void** action (marks a sale voided, retains
  the record for audit, excludes it from totals). A hard "remove/delete
  transaction" was considered and **dropped** — void is the money-safe primitive.

### Transactions show all devices — `feat(transactions)`
- A sale rung up on one device didn't appear on another because the Transactions
  screen read only that device's local SQLite. It now **merges the local list
  with the sales pulled back from Coop** (`pos_orders`), so every device shows
  the same list regardless of platform.
  - Local rows stay the rich source (cash tendered, proof, remarks, void).
  - Other devices' sales render **read-only** (void/remarks hidden, with a
    "synced from another device" note). No device labels (per request).
- Added a shared `client_uuid` to each local sale (new column, sent as the
  `pos_orders` idempotency key) so a device's own synced sale isn't
  double-counted; legacy rows fall back to same-minute+total dedup.
- Remote read is best-effort, so the screen still works offline (local only).
- Fixed a latent bug: the full payment modal wasn't sending `payment_method`
  to Coop (only the quick Pay button did).
- Verified RLS allows `anon` `SELECT ... USING (true)` on `pos_orders` /
  `pos_order_items` via a real anon-key round-trip.

### Pull-to-refresh the product grid — `feat(catalog)`
- Pull down on the product/bundle grid to fetch Coop's latest catalog and
  re-read the local cache, so a Coop product edit shows without reloading the
  PWA. Toast reports the result (updated / up to date / couldn't reach Coop).
- **Decision:** custom `Animated` + `PanResponder` gesture, because
  `react-native-web`'s `RefreshControl` is a no-op. Captures only a downward
  drag at the top of the list (normal scroll and tile taps untouched), and
  suppresses the browser's own page-level pull-to-refresh while mounted.

## 2026-09-08

### Payment options — `feat(payments)`
- Added a segmented **Cash / GCash / Maya / Card** selector inside the cart Pay
  control (portrait peek bar + full cart panel), plus a **confirmation modal**
  gating the Pay action to avoid accidental clicks. Long-press still opens the
  full payment modal (ref # / proof).
- Limited the Transactions method filter to those four quick methods (dropped
  BPI/Bank chips; legacy rows still display correctly).
- **Decisions:** segmented control inside the Paid button; simple tap-to-record
  (no ref # on the quick flow); order is Cash | GCash | Maya | Card.

### Coop DB (Staging) — payment method persistence
- Added `payment_method text` to `pos_orders` and threaded it through the
  `apply_pos_order` RPC (`coalesce(..., 'cash')`). Mirrored into
  `supabase/pos_schema.sql`. Verified round-trip via the anon key. (Surfaced on
  the dashboard — see the dashboard changelog.)

### Boot reliability — `fix(boot)`
- Fixed a web PWA that hung on a spinner until repeated refreshes: the web
  SQLite (wa-sqlite / OPFS) exclusive-lock open rejected transiently on reload
  and the rejected promise was cached. `getDatabase()` now clears the cache on
  failure; bootstrap retries with backoff + timeout and shows a "Couldn't start
  / Retry" screen instead of an infinite spinner.
- **Decision (no code):** POS stays **single-instance-per-device** — deliberate
  for money-handling safety. Multi-device works (independent local stores that
  sync via Coop); only same-device multi-tab is prevented.

## 2026-09-07

### Catalog sync + product management — `feat(sync)` / `feat(pos)`
- Coop is authoritative for the POS category/subcategory (new
  `category`/`subcategory` columns on `pos_products`), fixing products landing
  in "Uncategorized" and the JRK Tasty-vs-Super-Duo ambiguity. Catalog pull now
  inserts new Coop products locally; added a `set_product_stock` RPC.
- Products page gains subcategory chips, a Bundles pill, simplified product
  edit, product-line pills, and fixed back navigation. New-product creation
  hidden in the POS (creation is Coop-only); transaction history shows live
  product names; Coop's product-line prefix is stripped from tile names.

---

_Earlier history predates this changelog; see the git log._
