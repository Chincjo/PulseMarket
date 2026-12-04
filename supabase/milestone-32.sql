-- ===========================================================================
-- Milestone 32 — Morning deep check 2026-12-02 (fixes).
--   Source: the morning deep check 2026-12-02. All findings below were
--   re-verified claim by claim against the live files before building.
--   The app-code fixes for the same check ship in the working tree
--   with this change (App.jsx silent background re-checks + push-up
--   fail-closed + continue-offline + error boundary, auth 15s timeout
--   clobber fix, orders.js ledgerMoveExists fail-closed +
--   confirmReceipt re-read + wording, disputes.js PGRST116 unfreeze
--   + video-ready fail-closed, autoRelease cash 7-day window,
--   shipping.js checkpoint duplicate guard fail-closed, listings.js
--   listing-photo bucket check + boost-confirm checked read +
--   fetchListingsByIds chunking, chat.js blockUser 23505 +
--   respondOffer reason + pickup duplicate guard + last_message_at
--   logging, evidence.js dead-order + per-kind cap, ratings.js
--   failed-read wording, Dispute / EvidenceLocker / Handoff /
--   Tracking / OrderDetail / Dashboard / Notifications / ChatThread /
--   Verify / SignIn page fixes, README + index.html wording).
--
--   §1 — drop the dead 'disputed' value from the orders status
--     CHECK. Nothing in the system can ever put an order there:
--     pm_validate_order_update (milestone-28 §2, live) has no branch
--     into or out of 'disputed', and no app code or SQL references it
--     except the CHECK itself (milestone-6.sql:56) and one
--     milestone-10.sql comment. If an order ever did land there (only
--     possible via service-role / direct SQL), it would be a money
--     trap with no exit: no release / refund / cancel transition
--     accepts it as a from-state, and none of the "open order" lists
--     include it, so the listing, agreed-price clearing and
--     auto-release logic would all treat it as closed while held
--     money sits in it. Drop the value; do NOT add transitions for
--     it — nothing uses it.
--   §2 — LYD restatement, now fail-loud. M31 §3 re-stated 210 but a
--     missing LYD row silently affected 0 rows, unlike M30 §3 which
--     raises for a wrong value and notices a missing row. This
--     section repeats the M30 §3 check so a missing row is noticed
--     here too.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (the code in this same change does
--      not depend on this SQL, and this SQL does not depend on the
--      code — either order works, but code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-31.sql. This file
--      itself is idempotent (every section says how), so a re-run is
--      safe, but run it once and check the verification steps.
--   4) milestone-31.sql already ran ONCE on 2026-12-01 (~21:02 UTC,
--      verified live: LYD = 210 with a fresh updated_at, both M31
--      functions exist) — do NOT run it again. Only this file needs
--      running.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1  The orders status CHECK no longer allows 'disputed':
--         select conname, pg_get_constraintdef(oid) from pg_constraint
--         where conrelid = 'public.orders'::regclass and conname = 'orders_status_check';
--       — expect the list without 'disputed'.
--   V2  An order can still move through its normal lifecycle
--       (reserved -> paid -> held -> shipped -> delivered ->
--       released) — §1 changes no live transition.
--   V3  LYD rate: select ngn_per_unit from currency_rates where
--       currency = 'LYD' — expect 210 (and a notice, not an error,
--       if the row is missing entirely).
-- ===========================================================================

-- ===========================================================================
-- Milestone 32, §1: drop dead 'disputed' from the orders status CHECK.
--   The CHECK was created inline in milestone-6.sql:56, so Postgres
--   named it orders_status_check (orders + status column). No later
--   file renames or drops it. The block refuses to run if any row
--   still carries 'disputed' (there should be none — the status is
--   unreachable through the app — but a direct-SQL row must be
--   resolved by hand first, not silently locked out by the new
--   CHECK).
--   Verify: V1 + V2 above.
--   Idempotent: guarded by pg_constraint lookups — a re-run finds
--   the new CHECK already in place and does nothing.
-- ===========================================================================

do $$
begin
  if exists (select 1 from public.orders where status = 'disputed') then
    raise exception 'orders still has rows with status ''disputed'' — resolve them by hand (release, refund or cancel) before running this section.';
  end if;
  if exists (
    select 1 from pg_constraint
    where conname = 'orders_status_check'
      and conrelid = 'public.orders'::regclass
      and pg_get_constraintdef(oid) like '%disputed%'
  ) then
    alter table public.orders drop constraint orders_status_check;
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname = 'orders_status_check'
      and conrelid = 'public.orders'::regclass
  ) then
    alter table public.orders add constraint orders_status_check
      check (status in ('reserved', 'paid', 'held', 'shipped', 'delivered', 'released', 'cancelled', 'refunded'));
  end if;
end $$;

-- ===========================================================================
-- Milestone 32, §2: LYD rate restatement, fail-loud (M30 §3 pattern).
--   Re-states 210 (same value M30 §3 and M31 §3 set) and then checks
--   it: raise if a LYD row exists and is not 210 afterwards, notice
--   if no row exists at all. A missing row is only a notice — the
--   M25 seed never ran for LYD, which is a different problem.
--   Verify: V3 above.
--   Idempotent: the update sets 210 again on a re-run, and the
--   check then passes.
-- ===========================================================================

update public.currency_rates set ngn_per_unit = 210, updated_at = now() where currency = 'LYD';

do $$
declare
  v_lyd numeric;
begin
  select ngn_per_unit into v_lyd from public.currency_rates where currency = 'LYD' limit 1;
  if v_lyd is not null and v_lyd <> 210 then
    raise exception 'LYD rate is not 210 after correction — found %. Fix currency_rates before relying on LYD orders.', v_lyd;
  end if;
  if v_lyd is null then
    raise notice 'No LYD row in currency_rates — the M25 seed never ran for LYD. Add the row before relying on LYD orders.';
  end if;
end $$;
