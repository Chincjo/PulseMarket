-- ===========================================================================
-- Milestone 42 — B2 fee fix: foreign fee floor + new-user grace
--   period (three boxes). Richard's decisions, 2026-12-06.
--
--   (a) FEE FLOOR. For any currency whose converted threshold is
--       <= the price, the service fee was min(round(price x 0.05),
--       cap) — at $3–$9 round(price x 0.05) is 0, so the service
--       fee was $0 and only the $1 secure fee was charged, while
--       the label promised 5%. Richard: "we have to make money
--       here" — the percent branch is now floored at the flat fee,
--       just like naira (flat under the threshold, 5% above it,
--       and the percent never below the flat). fees.js changes in
--       the same way, so JS and SQL still agree exactly (the M1
--       lesson: a JS/SQL fee disagreement refuses every foreign
--       checkout). NGN is unchanged.
--
--   (b) THREE-BOX GRACE PERIOD. A new user picks one of three
--       boxes on Home — 2 days free, 3 days free, or 1 week free
--       but only after placing AND PAYING FOR an order over
--       ₦15,000 (the threshold is shown converted into the user's
--       own currency, rounded UP so the shown amount always
--       qualifies). While the window is open the SERVICE fee is
--       $0; the secure fee still applies. One choice per user,
--       ever — the choice is final, and the window starts when
--       the user PICKS, not at signup (a student who verifies
--       days later loses nothing).
--
--       TWO 24-HOUR CLOCKS (Richard, 2026-12-06):
--       (a) OFFER CLOCK — 24h from when the picker FIRST APPEARS
--           to a new user. The app records first appearance in
--           grace_offers (offered_at, server clock). Closing the
--           picker shrinks it to a small ball in the corner with
--           a LIVE countdown to the end of the 24h; after that
--           the ball is removed and the offer is gone — a pick
--           after 24h is refused by the §3 trigger.
--       (b) WEEK-BOX USE CLOCK — 24h from the PICK (chosen_at).
--           The user has 24h to place AND pay for the
--           qualifying order; a payment after that finds no live
--           pick and the pick is dead (the row stays, choice
--           spent, no free days). The 2/3-day boxes are
--           unaffected — their window starts at the pick.
--       The week window starts when the qualifying order is PAID
--       FOR (status becomes 'paid' — markPaid in the app, the
--       buyer confirming the transfer; held payments only, cash
--       orders never reach 'paid'). The qualifying order itself
--       pays the normal fee (its fee check ran at insert, with
--       the window still unstarted); the next order gets the
--       waiver. A qualifying order is the buyer's first order
--       whose ITEM PRICE (not the total paid) is worth >=
--       ₦15,000 at the rate table. Cancelling it afterwards
--       does not revoke the week.
--
--   §1 — grace_periods table (one row per user) + RLS: the user
--     may select and insert their own row only. No update / delete
--     policies — the choice is final; only the server-side
--     triggers below (which run as the table owner) may set
--     starts_at / ends_at / qualifying_order_id.
--   §1b — grace_offers table (one row per user) + RLS: the app
--     records when the picker first appeared (offered_at,
--     server clock). No update / delete policies.
--   §2 — pm_grace_active(buyer): true while the buyer's window
--     is open (starts_at <= now() < ends_at). Not granted to the
--     app roles — only the trigger calls it; the app reads the
--     row directly.
--   §3 — BEFORE INSERT trigger on grace_periods: the server clock
--     sets chosen_at, and starts/ends the window at once for the
--     2/3-day boxes. The week box keeps starts_at/ends_at null
--     until §4 fires. The app inserts (user_id, box) only. A
--     pick is refused when the 24h offer window has passed (no
--     live grace_offers row).
--   §4 — AFTER UPDATE OF status trigger on orders: when the buyer
--     PAYS FOR their first order worth >= ₦15,000 and their box
--     is the week, the 7-day window starts at payment time
--     (now(), server clock). Only the step into 'paid' counts;
--     the pick itself must be under 24h old. The qualifying
--     order itself pays the normal fee (its fee check already
--     ran, with the window still unstarted).
--   §5 — pm_fee_breakdown (M25 §3, carried forward): the floor.
--   §6 — pm_validate_order_insert (M40 §3, carried forward):
--     an active grace window zeroes the service fee before the
--     fee-mismatch check, so the app's waived fee is accepted.
--     The trigger is re-created, as in M40.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to
--      bottom, AFTER milestone-40.sql is live (M40 must run
--      first — §6 carries its trigger text, which reads
--      conversations.agreed_terms; running M42 before M40 would
--      install a trigger over a column that does not exist yet).
--      M41 ran live 2026-12-06 08:01. NEVER re-run M31–M41, and
--      NEVER re-run milestone-7.sql or milestone-10.sql …
--      milestone-17.sql after later milestones are live. NEVER
--      re-run milestone-33.sql after milestone-34.sql or
--      milestone-36.sql have run (it would downgrade
--      pm_validate_ledger_insert). This file itself is idempotent
--      (table if not exists; drop policy/trigger if exists;
--      create or replace — a re-run installs the same bodies
--      again), BUT NEVER re-run this file after milestone-43.sql
--      ran: M43 §1 raised the foreign flat fee in pm_fee_breakdown
--      from $1 to $2, and re-running M42 would install the $1
--      version and refuse every foreign checkout. Run it once and
--      check the verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1 and V2 are plain SELECTs — no signed-in user needed, run
--   them right after the run. V3–V6 need the two-account test (a
--   real buyer account picking a box, then real orders) — they
--   stay DEFERRED until the buyer account is verified and the
--   test runs. Do NOT run them raw: a raw grace row would spend
--   a real user's one choice, and a raw order would be real.
--   V1  Fee floor (read-only):
--         select * from public.pm_fee_breakdown(3, 'held', 'USD');
--         expect service 1, secure 1 (was 0, 1).
--         select * from public.pm_fee_breakdown(9, 'held', 'USD');
--         expect service 1, secure 1.
--         select * from public.pm_fee_breakdown(100, 'held', 'USD');
--         expect service 2, secure 3.
--         select * from public.pm_fee_breakdown(5000, 'held', 'NGN');
--         expect service 250, secure 175 (unchanged).
--   V2  Grace helper + tables (read-only):
--         select public.pm_grace_active('00000000-0000-0000-0000-000000000000');
--         expect false. select count(*) from public.grace_periods;
--         expect 0. select count(*) from public.grace_offers;
--         expect 0. Check the policies exist:
--         select policyname from pg_policies where tablename in
--         ('grace_periods', 'grace_offers'); expect
--         grace_periods_select_own, grace_periods_insert_own,
--         grace_offers_select_own, grace_offers_insert_own.
--   V3  Pick "2 days free" on Home as the buyer (rico76936):
--         select box, starts_at, ends_at from
--         public.grace_periods where user_id = '<buyer uuid>';
--         expect box '2days', starts_at ~ now, ends_at ~
--         starts_at + 2 days. Buy a $5 item (held): the order's
--         service_fee must be 0, secure_fee 1, total 6.
--   V4  Pick the week box (a second buyer account, or the same
--         buyer after V3's window ends): place a ₦15,000+ order
--         — it must pay the NORMAL fee. Then MARK IT PAID (the
--         buyer confirms the transfer): select starts_at,
--         ends_at, qualifying_order_id from public.grace_periods;
--         expect starts_at ~ now (payment time, NOT the order's
--         created_at) and ends_at = starts_at + 7 days. Place a
--         second order: its service_fee must be 0.
--   V5  48-hour… (grace expiry, needs the row aged by hand):
--         as the team move the row's ends_at back with
--           update public.grace_periods
--           set ends_at = now() - interval '1 hour'
--           where user_id = '<buyer uuid>';
--         the next order must pay the normal fee again.
--   V6  Choice final: as the buyer, try a second insert into
--         grace_periods — expect a primary-key error. Try a
--         direct update of the row — expect a permission error
--         (no update policy).
--   V7  Week pick expiry (needs the row aged by hand): pick the
--         week box, then as the team move the row's chosen_at
--         back with
--           update public.grace_periods
--           set chosen_at = now() - interval '25 hours'
--           where user_id = '<buyer uuid>';
--         place a ₦15,000+ order and MARK IT PAID: the week must
--         NOT start (starts_at stays null) — the pick is dead.
--   V8  Offer clock (needs a buyer account that has not picked
--         yet, and the offer row aged by hand): as the team move
--         the offer back with
--           update public.grace_offers
--           set offered_at = now() - interval '25 hours'
--           where user_id = '<buyer uuid>';
--         then as the buyer try to pick a box: expect an error
--         ("The grace offer has ended...") and no row is created.
--   V9  Ball (manual UI check, same test run): close the picker
--         on Home — a small ball with a live countdown appears
--         in the corner; tapping it re-opens the picker. After
--         the offer's 24h the ball is gone and the picker never
--         shows again.
-- ===========================================================================
-- ===========================================================================
-- §1) The grace_periods table. One row per user, ever.
--   Idempotent: table if not exists; policies are dropped
--   and re-created so a re-run changes nothing.
-- ===========================================================================
create table if not exists public.grace_periods (
  user_id uuid primary key references auth.users (id) on delete cascade,
  box text not null check (box in ('2days', '3days', 'week')),
  chosen_at timestamptz not null default now(),
  starts_at timestamptz,
  ends_at timestamptz,
  qualifying_order_id uuid references public.orders (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.grace_periods enable row level security;
drop policy if exists grace_periods_select_own on public.grace_periods;
create policy grace_periods_select_own on public.grace_periods
  for select to authenticated using (auth.uid() = user_id);
drop policy if exists grace_periods_insert_own on public.grace_periods;
create policy grace_periods_insert_own on public.grace_periods
  for insert to authenticated with check (auth.uid() = user_id);
-- No update / delete policies: the choice is final. Only
-- the server-side triggers (§3, §4), which run as the
-- table owner, may set starts_at / ends_at /
-- qualifying_order_id.

-- ===========================================================================
-- §1b) The grace_offers table. One row per user: when the
--   picker FIRST APPEARED to them (offered_at, server
--   clock). The 24-hour OFFER clock runs from here —
--   after 24h the ball is removed and the offer is gone
--   (the §3 trigger refuses a later pick). Idempotent:
--   table if not exists; policies are dropped and
--   re-created so a re-run changes nothing.
-- ===========================================================================
create table if not exists public.grace_offers (
  user_id uuid primary key references auth.users (id) on delete cascade,
  offered_at timestamptz not null default now()
);
alter table public.grace_offers enable row level security;
drop policy if exists grace_offers_select_own on public.grace_offers;
create policy grace_offers_select_own on public.grace_offers
  for select to authenticated using (auth.uid() = user_id);
drop policy if exists grace_offers_insert_own on public.grace_offers;
create policy grace_offers_insert_own on public.grace_offers
  for insert to authenticated with check (auth.uid() = user_id);
-- No update / delete policies: offered_at is set once, by
-- the server clock, at first appearance. The app records
-- it with an idempotent upsert (ignoreDuplicates), so a
-- second appearance changes nothing.

-- ===========================================================================
-- §2) pm_grace_active(): true while the buyer's grace window
--   is open. Not granted to the app roles — only the order
--   trigger (§6) calls it; the app reads the row directly.
-- ===========================================================================
create or replace function public.pm_grace_active(p_buyer_id uuid)
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1
    from public.grace_periods g
    where g.user_id = p_buyer_id
      and g.starts_at is not null
      and g.starts_at <= now()
      and now() < g.ends_at
  );
$$;
revoke execute on function public.pm_grace_active(uuid) from public;

-- ===========================================================================
-- §3) BEFORE INSERT trigger on grace_periods: the server
--   clock starts the window at pick time for the 2/3-day
--   boxes (never the phone clock, which may be wrong). The
--   week box keeps starts_at/ends_at null until its
--   qualifying order is PAID FOR (§4). The app inserts
--   (user_id, box) only and re-reads the row. A pick is
--   refused when the 24h offer window has passed — no
--   live grace_offers row (see §1b).
-- ===========================================================================
create or replace function public.pm_grace_period_set_window()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- (M42b) The grace offer lives 24 hours from when the
  -- picker first appeared (grace_offers.offered_at,
  -- server clock). A pick after that is refused — the
  -- ball is gone and the offer is over. A pick with no
  -- offer row at all (direct API, never shown the picker)
  -- is refused too. The app records first appearance
  -- before the pick (ensureGraceOffer), so a normal pick
  -- always has a live offer row. A determined caller
  -- could insert a fresh offer row first — the 24h offer
  -- clock is a guardrail for the normal flow, not a vault.
  if not exists (
    select 1 from public.grace_offers o
    where o.user_id = NEW.user_id
      and o.offered_at > now() - interval '24 hours'
  ) then
    raise exception 'The grace offer has ended — it was only open for 24 hours from when it first appeared.';
  end if;
  NEW.chosen_at := now();
  if NEW.box = '2days' then
    NEW.starts_at := now();
    NEW.ends_at := now() + interval '2 days';
  elsif NEW.box = '3days' then
    NEW.starts_at := now();
    NEW.ends_at := now() + interval '3 days';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_grace_period_set_window_trg on public.grace_periods;
create trigger pm_grace_period_set_window_trg
  before insert on public.grace_periods
  for each row execute function public.pm_grace_period_set_window();

-- ===========================================================================
-- §4) AFTER UPDATE OF status trigger on orders: the week
--   box starts when the buyer PAYS FOR their first order
--   worth >= ₦15,000 (ITEM PRICE, not the total paid —
--   the fee and shipping on top do not count). Only the
--   step INTO 'paid' counts (markPaid in the app:
--   reserved -> paid, held payments only — cash orders
--   never reach 'paid', and the backstop below refuses
--   them too). The 7-day window starts at payment time
--   (now(), server clock — NOT paid_at, which the app
--   sets from the phone clock). The qualifying order
--   itself pays the normal fee: its fee check already
--   ran at insert, with the window still unstarted. The
--   NEXT order gets the waiver. The pick itself lives
--   24 hours (chosen_at): a payment after that finds no
--   live pick and the pick is dead (the row stays,
--   choice spent, no window). Cancelling the qualifying
--   order afterwards does not revoke the week — the
--   order was paid for. A later order can never re-start
--   the window: starts_at is only ever set while it is
--   null.
-- ===========================================================================
create or replace function public.pm_grace_activate_week()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price_ngn numeric;
begin
  -- Only the step into 'paid' counts. Later updates
  -- (paid -> held, ...) must not re-fire.
  if NEW.status is distinct from 'paid'
    or OLD.status is not distinct from 'paid' then
    return NEW;
  end if;
  -- Cash orders never reach 'paid' through the app
  -- (markPaid refuses them); the check is a backstop
  -- for direct API writes.
  if coalesce(NEW.payment_method, '') = 'cash' then
    return NEW;
  end if;
  v_price_ngn := NEW.item_price * public.pm_currency_rate(coalesce(NEW.currency, 'NGN'));
  if v_price_ngn >= 15000 then
    update public.grace_periods
    set starts_at = now(),
        ends_at = now() + interval '7 days',
        qualifying_order_id = NEW.id
    where user_id = NEW.buyer_id
      and box = 'week'
      and starts_at is null
      and chosen_at > now() - interval '24 hours';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_grace_activate_week_trg on public.orders;
create trigger pm_grace_activate_week_trg
  after update of status on public.orders
  for each row execute function public.pm_grace_activate_week();

-- ===========================================================================
-- §5) M25 §3 — pm_fee_breakdown(), carried forward from
--   supabase/milestone-25.sql §3 (the latest definition)
--   with ONE change, marked (M42) and verified by diff:
--   the percent branch is floored at the flat fee.
-- ===========================================================================
create or replace function public.pm_fee_breakdown(
  p_price integer, p_method text, p_currency text
)
returns table (service_fee integer, secure_fee integer)
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_rate numeric;
  v_flat integer;
  v_threshold integer;
  v_cap integer;
  v_secure_flat integer;
  v_service integer;
  v_secure integer;
begin
  if coalesce(p_method, '') = 'cash' or coalesce(p_price, 0) = 0 then
    return query select 0, 0;
    return;
  end if;
  v_rate := public.pm_currency_rate(p_currency);
  v_flat := greatest(1, round(150 / v_rate)::integer);
  v_threshold := greatest(1, round(5000 / v_rate)::integer);
  v_cap := greatest(1, ceil(2000 / v_rate)::integer);
  v_secure_flat := greatest(1, round(100 / v_rate)::integer);
  if p_price < v_threshold then
    v_service := v_flat;
  else
    -- (M42) The percent branch never drops below the flat fee:
    -- $3–$9 foreign items paid a $0 service fee before this
    -- (round(price × 0.05) is 0 there) while the label promised
    -- 5%. NGN is unchanged: above its ₦5,000 threshold 5% is
    -- always ≥ ₦250, above the ₦150 flat. fees.js changes in the
    -- same way, so the two sides still agree exactly.
    v_service := greatest(v_flat, least(round(p_price * 0.05)::integer, v_cap));
  end if;
  v_secure := round(p_price * 0.015)::integer + v_secure_flat;
  return query select v_service, v_secure;
end;
$$;

revoke execute on function public.pm_fee_breakdown(integer, text, text) from public;
grant execute on function public.pm_fee_breakdown(integer, text, text) to authenticated;

-- ===========================================================================
-- §6) M40 §3 — pm_validate_order_insert(), carried forward
--   from supabase/milestone-40.sql §3 (the latest
--   definition, md5 d20f100c724cc58afc4023f89a4db26e)
--   with ONE change, marked (M42) and verified by diff:
--   an active grace window zeroes the service fee
--   before the fee-mismatch check. The trigger is
--   re-created, as in M40.
-- ===========================================================================
create or replace function public.pm_validate_order_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_listing public.listings%rowtype;
  v_service integer;
  v_secure integer;
  -- (M40) The agreed-terms snapshot for this buyer / seller /
  -- listing, when a deal was agreed. Read once below and reused by
  -- the delivery checks.
  v_terms jsonb;
  v_agreed_price integer;
  v_term_methods text[];
  v_term_ships_to text;
  v_term_courier text;
  -- (M40b) The accept time of the snapshot, for the 48-hour
  -- deal expiry below.
  v_accepted_at timestamptz;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.status is distinct from 'reserved' then
    raise exception 'A new order always starts as reserved.';
  end if;
  if NEW.buyer_id is distinct from auth.uid() then
    raise exception 'An order can only be placed as yourself.';
  end if;
  if NEW.buyer_id = NEW.seller_id then
    raise exception 'You cannot buy your own listing.';
  end if;
  if NEW.seller_code is not null then
    raise exception 'Seller codes are stored in the handoff table, not on the order.';
  end if;
  if NEW.delivery_pin is not null then
    raise exception 'A new order has no delivery PIN yet.';
  end if;
  if coalesce(NEW.frozen, false) then
    raise exception 'A new order is never frozen.';
  end if;
  if coalesce(NEW.code_attempts, 0) <> 0
    or coalesce(NEW.handoff_locked, false)
    or NEW.handoff_scanned_at is not null
    or NEW.handoff_photo_buyer is not null
    or NEW.handoff_photo_seller is not null
    or coalesce(NEW.buyer_confirmed, false)
    or coalesce(NEW.seller_confirmed, false)
    or coalesce(NEW.shipping_advance_released, false)
    or NEW.return_status is not null
    -- (M36) Shipping / rider / return history must also start
    -- empty: a new order cannot already carry a waybill, a
    -- receipt, a driver, a rider, shipping-proof time or a
    -- return reason. (delivery_pin is refused just above.)
    or NEW.waybill_number is not null
    or NEW.waybill_photo is not null
    or NEW.receipt_photo is not null
    or NEW.driver_phone is not null
    or NEW.shipping_proof_at is not null
    or NEW.rider_name is not null
    or NEW.rider_phone is not null
    or NEW.return_reason is not null
    or NEW.paid_at is not null
    or NEW.held_at is not null
    or NEW.delivered_at is not null
    or NEW.released_at is not null
  then
    raise exception 'A new order cannot already carry handoff, shipping or payment history.';
  end if;

  -- Lock the listing row: two buyers reserving the same item at the
  -- same time now queue here instead of both reading it 'active'.
  -- (The partial unique index in Milestone 15 section 5 is the
  -- backstop — it refuses a second open order for the listing even
  -- if the lock were ever bypassed.)
  select * into v_listing from public.listings where id = NEW.listing_id for update;
  if not found then
    raise exception 'That listing does not exist.';
  end if;
  if v_listing.status <> 'active' then
    raise exception 'This item is no longer available.';
  end if;
  if v_listing.seller_id <> NEW.seller_id then
    raise exception 'That listing belongs to a different seller.';
  end if;

  -- (DB-5) Only a verified, unflagged student can place an order.
  -- The app requires verification before checkout; a direct API
  -- call could otherwise order with no verification row at all.
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id
      and status = 'approved'
  ) then
    raise exception 'Only approved students can place an order — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id and coalesce(flagged, false)
  ) then
    raise exception 'This account is flagged and cannot place orders.';
  end if;

  -- (M26 M7) The seller must be approved and unflagged too, in
  -- the exact shape of the buyer check above. The listing
  -- insert/update checks only run when the listing itself is
  -- written, so without this a flagged or never-verified
  -- seller's listing could still be bought.
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id
      and status = 'approved'
  ) then
    raise exception 'Only approved sellers can sell — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id and coalesce(flagged, false)
  ) then
    raise exception 'This seller account is flagged and cannot sell.';
  end if;

  -- (A c6) Cash is paid face to face, so a cash order can never
  -- ship — shipping proof needs status 'held', which a cash order
  -- never reaches. The app refuses this too; the database is the
  -- backstop.
  if NEW.payment_method = 'cash' and NEW.delivery_method = 'shipping' then
    raise exception 'Cash is paid face to face — choose meet in person.';
  end if;
  -- (M20 M-23) The agreed price is honoured: an item_price
  -- equal to the conversation's agreed_price is accepted when a
  -- conversation exists for this buyer and listing with that
  -- price agreed (0 < agreed <= listing price — the conversation
  -- update trigger already guarantees an agreed price only ever
  -- comes from an accepted offer). Fees below are re-derived
  -- from NEW.item_price, so no fee change is needed.
  if NEW.item_price <> v_listing.price
    and not exists (
      select 1 from public.conversations c
      where c.buyer_id = NEW.buyer_id
        and c.seller_id = NEW.seller_id
        and c.listing_id = NEW.listing_id
        and c.agreed_price = NEW.item_price
        and c.agreed_price > 0
        and c.agreed_price <= v_listing.price
        -- (M40b) The deal lives 48 hours from acceptance: an
        -- agreed price with no snapshot has no accept time to
        -- measure, so it is honoured as before; a snapshot older
        -- than 48 hours no longer prices an order. (The regex only
        -- guards the cast — a timestamp respond_offer never
        -- writes cannot crash the check; the shape check below
        -- refuses it instead.)
        and (c.agreed_terms is null
          or (c.agreed_terms->>'accepted_at' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
            and (c.agreed_terms->>'accepted_at')::timestamptz > now() - interval '48 hours'))
    ) then
    raise exception 'The order price must match the listing price or the price you agreed with the seller.';
  end if;

  -- (M40) The agreed-terms snapshot: when this buyer and seller
  -- agreed a deal on this listing, the delivery details on record
  -- are the ones from accept time. A seller changing them
  -- afterwards cannot move the deal — the checks below run
  -- against the SNAPSHOT, not the live listing, when one exists.
  -- The snapshot's price must equal the agreed price: the snapshot
  -- is only ever written by respond_offer at accept time, from the
  -- same offer amount, so a price that disagrees is not a real
  -- snapshot (§5 revokes the column from the app roles, so a
  -- direct rewrite is refused before it reaches here — the tie to
  -- the accepted offer is the second check that it is genuine).
  -- The shape checks run
  -- in two steps so a garbage price can never reach the cast: the
  -- first refuses a non-object, a missing agreed price, a
  -- non-numeric price or a ships-to outside the two known values,
  -- and only then is the price compared. Each snapshot field
  -- applies only when present; a missing field falls back to the
  -- live listing, so an older listing with no courier never becomes
  -- un-orderable. (The unique index on (listing_id, buyer_id)
  -- means one conversation per buyer and listing, so this read is
  -- unambiguous.)
  select agreed_terms, agreed_price into v_terms, v_agreed_price
  from public.conversations
  where buyer_id = NEW.buyer_id
    and seller_id = NEW.seller_id
    and listing_id = NEW.listing_id
    and agreed_terms is not null
  order by created_at desc
  limit 1;
  -- (M40b) The deal lives 48 hours from acceptance (Richard,
  -- 2026-12-06): an older snapshot is treated as ABSENT, not
  -- refused — the buyer simply orders on the live listing, as the
  -- app does when the deal has lapsed. A snapshot with no usable
  -- accept time, or one dated in the future, is not a real deal
  -- at all: only respond_offer writes snapshots, with now(), so
  -- refuse those the way the shape check refuses a bad price.
  if v_terms is not null then
    begin
      v_accepted_at := (v_terms->>'accepted_at')::timestamptz;
    exception when others then
      v_accepted_at := null;
    end;
    if v_accepted_at is null
      or v_accepted_at > now() + interval '5 minutes' then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if now() - v_accepted_at > interval '48 hours' then
      v_terms := null;
    end if;
  end if;
  if v_terms is not null then
    if jsonb_typeof(v_terms) <> 'object'
      or v_agreed_price is null
      or jsonb_typeof(v_terms->'price') <> 'number'
      or (v_terms->>'ships_to' is not null
        and v_terms->>'ships_to' not in ('same_state', 'nationwide')) then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if (v_terms->>'price')::numeric <> v_agreed_price then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if jsonb_typeof(v_terms->'delivery_methods') = 'array'
      and jsonb_array_length(v_terms->'delivery_methods') > 0 then
      select array_agg(x) into v_term_methods
      from jsonb_array_elements_text(v_terms->'delivery_methods') x
      where x in ('meetup', 'shipping');
    end if;
    v_term_ships_to := nullif(v_terms->>'ships_to', '');
    v_term_courier := nullif(btrim(v_terms->>'courier'), '');
  end if;

  -- (F8) The delivery method must be one this listing offers, and a
  -- same_state listing never leaves the seller's state.
  -- (M40) When a snapshot exists, the agreed methods replace
  -- the live listing's: a seller who removed meetup after the
  -- agreement cannot force held payment, and a seller who narrowed
  -- ships-to cannot strand the deal.
  if coalesce(cardinality(v_term_methods), 0) > 0 then
    if not (NEW.delivery_method = any(v_term_methods)) then
      raise exception 'This seller does not offer that delivery method for this item.';
    end if;
  elsif cardinality(v_listing.delivery_methods) > 0
    and not (NEW.delivery_method = any(v_listing.delivery_methods)) then
    raise exception 'This seller does not offer that delivery method for this item.';
  end if;
  -- (M38) Regions are free text for ordinary sellers and
  -- international buyers, so "Greater Accra" vs "greater accra"
  -- is the same place — but the exact comparison above refused a
  -- buyer who WAS in the seller's region (and the app refused it
  -- too, before this fix). Compare trimmed and lowercased, like
  -- pm_shipping_fee (M37 §2) and the app's shippingZone already
  -- do. The country side is normalised the same way for safety,
  -- though both sides come from the country list today.
  -- (M40) The ships-to rule is the snapshot's when one exists
  -- (the state itself is still the live listing's — state is not
  -- a deal field).
  if coalesce(v_term_ships_to, v_listing.ships_to) = 'same_state'
    and NEW.delivery_method = 'shipping'
    and (lower(btrim(NEW.ship_to_state)) is distinct from lower(btrim(v_listing.state))
      or lower(btrim(coalesce(NEW.ship_to_country, v_listing.country))) is distinct from lower(btrim(v_listing.country))) then
    raise exception 'This item only ships within the seller''s state.';
  end if;

  -- (M40) When the deal has an agreed transport, the order must
  -- carry it: the seller changing the transport after the
  -- agreement cannot move the deal. A snapshot with no transport
  -- (older listing) leaves the courier to the app, which passes
  -- the live listing's.
  if NEW.delivery_method = 'shipping'
    and v_term_courier is not null
    and btrim(coalesce(NEW.courier, '')) is distinct from v_term_courier then
    raise exception 'The agreed transport for this item has changed — check the chat and reserve again.';
  end if;

  -- (M26 H2) The fees below are re-derived from NEW.currency,
  -- so the order currency must be the listing's currency:
  -- without this a buyer could pay NGN fees on a GHS-priced
  -- listing (or the reverse) and the total would mix two
  -- currencies. v_listing is already locked + loaded above.
  if coalesce(NEW.currency, 'NGN') is distinct from coalesce(v_listing.currency, 'NGN') then
    raise exception 'The order currency must match the listing currency.';
  end if;

  -- (M25) Fees, mirroring feeBreakdown: cash (or a free item) has
  -- no fees; a held order pays what pm_fee_breakdown() derives
  -- from the order currency (NGN constants flat 150, threshold
  -- 5000, cap 2000, secure flat 100, converted through the
  -- currency rate). NGN is unchanged. The fee-mismatch and
  -- total exceptions below are verbatim.
  select f.service_fee, f.secure_fee into v_service, v_secure
  from public.pm_fee_breakdown(
    NEW.item_price, NEW.payment_method, coalesce(NEW.currency, 'NGN')
  ) as f;
  -- (M42) New-user grace period: an active grace window waives
  -- the SERVICE fee only — the secure fee (the payment cost)
  -- still applies, and cash orders already have no service fee.
  -- The app sends the waived fee from the same grace_periods
  -- row (fees.js reads the cached row), so the two sides agree.
  -- pm_grace_active (§2) reads the buyer's own row; a missing
  -- row, or a window that has not started / has ended, changes
  -- nothing.
  if public.pm_grace_active(NEW.buyer_id) then
    v_service := 0;
  end if;
  if NEW.service_fee <> v_service or NEW.secure_fee <> v_secure then
    raise exception 'The fees on this order do not match the PulseMarket fee rules.';
  end if;
  if NEW.total <> NEW.item_price + NEW.service_fee + NEW.secure_fee + NEW.shipping_fee then
    raise exception 'The order total does not add up.';
  end if;

  if NEW.delivery_method = 'meetup' then
    if NEW.shipping_fee <> 0 then
      raise exception 'A meet-in-person order has no shipping fee.';
    end if;
    if NEW.meetup_spot is null or btrim(NEW.meetup_spot) = '' then
      raise exception 'Choose a safe meetup spot.';
    end if;
    -- (DB-5) The spot must be one of the app's safe meetup spots,
    -- not any string the caller invents. Students pick a campus
    -- spot (SAFE_MEETUP_SPOTS); ordinary users pick a generic
    -- spot (GENERIC_MEETUP_SPOTS) — both lists are allowed here.
    if NEW.meetup_spot not in ('University main gate', 'Student centre / SUG building', 'Campus library entrance', 'Faculty building lobby', 'Hostel common area (daytime)', 'Police station', 'Bank branch', 'Shopping mall', 'Busy public place (daytime only)') then
      raise exception 'Choose a safe meetup spot from the list.';
    end if;
    if NEW.courier is not null or NEW.transport_ref is not null then
      raise exception 'A meet-in-person order has no transport.';
    end if;
  elsif NEW.delivery_method = 'shipping' then
    -- The fee is priced from the ship-to state, not the buyer's
    -- university state: the parcel goes where ship_to_state says.
    if NEW.shipping_fee <> public.pm_shipping_fee(v_listing.state, NEW.ship_to_state, v_listing.country, NEW.ship_to_country, coalesce(NEW.currency, 'NGN')) then
      raise exception 'The shipping fee does not match the zone for the state to ship to.';
    end if;
    if NEW.ship_to_state is null or btrim(NEW.ship_to_state) = '' then
      raise exception 'Choose the state to ship to.';
    end if;
    -- (M25 shipping change) Free-text transport: orders.courier
    -- stores whatever transport name the seller types — any
    -- non-empty text is accepted, there is no allowlist, no
    -- tier and no per-transport rule. Only a missing name is
    -- refused. transport_ref (plate / flight number) is
    -- optional and is never checked here.
    if NEW.courier is null or btrim(NEW.courier) = '' then
      raise exception 'Type the name of the transport for this shipment.';
    end if;
  end if;

  return NEW;
end;
$$;
drop trigger if exists pm_validate_order_insert_trg on public.orders;
create trigger pm_validate_order_insert_trg
  before insert on public.orders
  for each row execute function public.pm_validate_order_insert();

-- End of milestone-42.sql. Verify with V1–V2 in the header
-- right after the run (plain SELECTs, no user needed),
-- and V3–V6 when the two-account test runs (deferred).
-- Then record the run (date + who ran it) in the
-- milestone log as usual.
