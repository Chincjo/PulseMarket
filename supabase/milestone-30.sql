-- ===========================================================================
-- Milestone 30 — Morning deep check 2026-12-01 (fixes).
--   Source: the morning deep check 2026-12-01 (four parallel section
--   sweeps: core/auth/fees, order-money libs, pages, SQL). All findings
--   below were re-verified claim by claim against the live files
--   before building. The app-code fixes for the same check ship in
--   the working tree with this change (ChatThread/Admin/ListingDetail
--   double-tap ref guards, respondOffer stale-accept app check,
--   notification caller checks, cancelOrder hold bucket filter,
--   load-failed states on ListingDetail/Search/OrderDetail/
--   Notifications, Checkout/Sell/Tracking/Wallet/Verify/SignIn/
--   Settings/EvidenceLocker/Handoff/Dashboard/Home/Invite/Dispute/
--   Profile fixes, App.jsx online re-check, wallet lenient readers
--   deleted).
--
--   §1 (SQL F1) — a sender could not WITHDRAW their own offer in a
--     blocked or unverified chat: respond_offer() returns early for
--     a sender-decline, but the UPDATE still fires
--     pm_validate_message_update, which applied the blocked-student
--     and verification gates to EVERY offer_status change. The offer
--     stayed pending for ever. Exempts a sender-decline from those
--     two gates only; answering someone else's offer is unchanged.
--   §2 (SQL F2) — the team could not correct a wrong listing
--     country/currency from the app: the seller/owner branch of
--     pm_validate_listing_update() lists them as always immutable,
--     with no team bypass (unlike the status allowlist and the
--     DB-13 freeze in the same function, which explicitly let the
--     team fix a bad state by hand). Country/currency are now
--     immutable for everyone EXCEPT the team.
--   §3 (SQL F3) — M29 §2's LYD correction silently no-ops if the
--     live rate is not 26 (e.g. someone already "fixed" it to 290):
--     the file still reports success while app (210) and DB still
--     disagree and every LYD order keeps failing the fee-mismatch
--     trigger. Fails loudly now: raises if a LYD row exists and is
--     not 210 after the correction.
--   §4 (libs finding) — respond_offer() never checked whether the
--     listing is still on the market: a second conversation could
--     accept its offer after buyer A had reserved the item, and the
--     stale agreed price became usable if buyer A's order was later
--     cancelled. Accept now requires the listing to be 'active'
--     with no open order (the app refuses it first in chat.js;
--     this is the server backstop, including for direct RPC calls).
--     The listing row is locked FOR UPDATE so a concurrent accept
--     and reservation serialise. Declines are untouched — a
--     withdrawal must always work.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (the code in this same change does
--      not depend on this SQL, and this SQL does not depend on the
--      code — either order works, but code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-29.sql. This file
--      itself is idempotent (every section says how), so a re-run is
--      safe, but run it once and check the verification steps.
--   4) Run milestone-29.sql FIRST if it has not run yet — §2 below
--      carries the M29 §1 function forward, and §4 carries the
--      M28 §6 function forward, so the milestones must land in
--      order.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1  Sender-decline in a blocked chat: as the sender, call
--       respond_offer(<pending offer id>, 'declined') in a chat
--       where the pair is blocked — it must succeed, and the
--       offer must read 'declined'. Answering the OTHER student's
--       offer in the same chat must still fail.
--   V2  Sender-decline when a side lost verification: same call in
--       a chat where one side is no longer approved — must succeed.
--   V3  Team country fix: as the owner, UPDATE listings SET
--       country = 'Ghana' on a test listing — must succeed; as the
--       seller, the same UPDATE must still fail.
--   V4  LYD rate: select ngn_per_unit from currency_rates where
--       currency = 'LYD' — expect 210.
--   V5  Stale accept: as the buyer of a SECOND conversation on a
--       listing that already has an open (reserved) order, call
--       respond_offer(<its pending offer id>, 'accepted') — must
--       fail; declining the same offer must still succeed.
--   V6  Normal accept still works: on an active listing with no
--       open order, accepting a pending offer must still set
--       agreed_price and decline the other pending offers.
--
-- RE-VERIFIED THIS RUN — reviewed and NOT changed (do not "fix"
-- these without re-checking):
--   * Evidence verified tick: already recomputed server-side by
--     the M26 §2 trigger (pm_verify_evidence_insert requires the
--     file to exist in the caller's own evidence-media folder).
--     Only duration-spoof within range remains, and that needs a
--     server-side video-measurement Edge Function — a separate
--     build, not attempted here.
--   * Delivery PIN: the buyer types a PIN they can already see on
--     the tracking page, so it proves nothing about handover. That
--     is a product-ritual decision for Richard (Chowdeck model:
--     the rider enters the PIN the customer shows), not a SQL fix.
--   * Fee bookkeeping: service + secure fees leave the held bucket
--     with no platform credit row, so the ledger cannot reconcile
--     against the Moniepoint balance. Needs Richard's decision on
--     a platform-retained ledger entry — no row is invented here.
--   * Owner email: the task text names pulsemarket.support@gmail
--     .com, but every SQL file and the app consistently use
--     pulsemarketsupport@gmail.com (no dot). Treated as a typo in
--     the task text, not a code bug — Richard to confirm which
--     spelling his Supabase Auth account carries.
--   * Shipped-order ghost exit (buyer never confirms): known,
--     still DEFERRED pending Richard's decision — no team
--     mark-delivered step is built here.
--   * Search capped at newest 200 listings: latent (under 200
--     listings in production) — noted as a residual, not fixed.
--   * Foreign-currency fee formula ($0 service fee on $3–$9 USD
--     items): identical in app and DB — a pricing decision, needs
--     Richard's call.
-- ===========================================================================

-- ===========================================================================
-- Milestone 30, §1: pm_validate_message_update() — a sender-decline
--   (withdrawing your own offer) is exempt from the blocked-student
--   and verification gates.
--   Source: the LIVE copy in supabase/milestone-22.sql §2, with the
--   one change marked (M30) inside. The M28 §6 respond_offer()
--   early-returns for a sender-decline "before the blocked /
--   verification gates below (which are for answering someone else's
--   offer)" — but the withdrawal itself is a messages UPDATE, and
--   this trigger applied both gates to EVERY offer_status change,
--   including a sender's own decline. In a chat where the pair is
--   blocked, or either side lost approval / got flagged, the sender
--   could not withdraw their own pending offer — it stayed pending
--   for ever. No money moves (a pending offer sets no agreed
--   price), so this is a stuck state, not a money hole.
--   The exemption is narrow: only when the caller IS the sender
--   AND the new status is 'declined'. Accepting your own offer
--   stays refused, the participant check still runs for everyone,
--   and answering someone else's offer keeps both gates.
--   Verify: V1 + V2 above.
--   Idempotent: create or replace function + drop/create trigger.
-- ===========================================================================

create or replace function public.pm_validate_message_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  -- Nothing about a message can be edited — only an offer's status.
  if NEW.id is distinct from OLD.id
    or NEW.conversation_id is distinct from OLD.conversation_id
    or NEW.sender_id is distinct from OLD.sender_id
    or NEW.body is distinct from OLD.body
    or NEW.kind is distinct from OLD.kind
    or NEW.offer_amount is distinct from OLD.offer_amount
    or NEW.created_at is distinct from OLD.created_at
  then
    raise exception 'A message cannot be edited — only an offer can be accepted or declined.';
  end if;
  if NEW.offer_status is distinct from OLD.offer_status then
    if coalesce(OLD.offer_status, '') <> 'pending'
      or coalesce(NEW.offer_status, '') not in ('accepted', 'declined') then
      raise exception 'Only a pending offer can be accepted or declined.';
    end if;
    -- (Milestone 22) The sender may DECLINE their own offer — that
    -- is withdrawing it, and it can only remove a pending offer,
    -- never set an agreed price. Accepting your own offer is still
    -- refused. The distinction matters because respond_offer()
    -- declines the acceptor's own pending offers when a deal is
    -- struck (acceptance is terminal); the old blanket refusal made
    -- that whole accept roll back.
    if auth.uid() = OLD.sender_id and NEW.offer_status = 'accepted' then
      raise exception 'You cannot accept your own offer.';
    end if;
    if not exists (
      select 1 from public.conversations c
      where c.id = OLD.conversation_id
        and (c.buyer_id = auth.uid() or c.seller_id = auth.uid())
    ) then
      raise exception 'Only a participant of this chat can answer an offer.';
    end if;
    -- (M30) A sender withdrawing their own offer is exempt from
    -- the two gates below: withdrawing only ever removes a pending
    -- offer, never sets an agreed price, so a blocked pair or a
    -- lost verification must not strand it as pending for ever.
    -- Answering someone else's offer keeps both gates.
    if not (auth.uid() = OLD.sender_id and NEW.offer_status = 'declined') then
      -- (M18) A blocked student cannot answer an offer. The app-side
      -- check was the only guard here and it failed open on a query
      -- error — the database is the backstop now.
      if exists (
        select 1 from public.conversations c
        where c.id = OLD.conversation_id
          and exists (
            select 1 from public.blocked_users b
            where (b.blocker_id = c.buyer_id and b.blocked_id = c.seller_id)
               or (b.blocker_id = c.seller_id and b.blocked_id = c.buyer_id)
          )
      ) then
        raise exception 'You cannot answer an offer in a chat with a blocked student.';
      end if;
      -- (M19) Later-rejected / flagged: an offer cannot be answered
      -- in a chat where either side is no longer an approved,
      -- unflagged student.
      if not exists (
        select 1 from public.conversations c
        where c.id = OLD.conversation_id
          and public.pm_chat_verification_ok(c.buyer_id, c.seller_id)
      ) then
        raise exception 'You cannot answer this offer — one of the students in this chat is no longer verified.';
      end if;
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_message_update_trg on public.messages;
create trigger pm_validate_message_update_trg
  before update on public.messages
  for each row execute function public.pm_validate_message_update();

-- ===========================================================================
-- Milestone 30, §2: pm_validate_listing_update() — the team can now
--   correct a listing's country/currency from the app.
--   Source: the LIVE copy in supabase/milestone-29.sql §1, with the
--   one change marked (M30) inside. The seller/owner branch listed
--   country and currency as always immutable, with no team bypass —
--   unlike the status allowlist and the DB-13 open-order freeze in
--   the same function, which explicitly say "the team bypasses
--   this, so a bad state can always be fixed by hand". A listing
--   created with the wrong country/currency (e.g. a pre-lock row)
--   could therefore only be fixed via the SQL Editor, not from
--   /admin. Country/currency are now immutable for everyone
--   EXCEPT the team. The views+1 branch and the non-seller branch
--   keep locking them (a view bump or an order participant must
--   never smuggle either change).
--   Verify: V3 above.
--   Idempotent: create or replace function + drop/create trigger.
-- ===========================================================================

create or replace function public.pm_validate_listing_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;

  -- (0) A view count may only ever go up by exactly one, by anyone.
  if NEW.views = OLD.views + 1
    and NEW.id is not distinct from OLD.id
    and NEW.seller_id is not distinct from OLD.seller_id
    and NEW.seller_label is not distinct from OLD.seller_label
    and NEW.title is not distinct from OLD.title
    and NEW.description is not distinct from OLD.description
    and NEW.price is not distinct from OLD.price
    and NEW.condition is not distinct from OLD.condition
    and NEW.category is not distinct from OLD.category
    and NEW.university is not distinct from OLD.university
    and NEW.state is not distinct from OLD.state
    and NEW.ships_to is not distinct from OLD.ships_to
    and NEW.delivery_methods is not distinct from OLD.delivery_methods
    and NEW.courier is not distinct from OLD.courier
    and NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.photos is not distinct from OLD.photos
    and NEW.boost_tier is not distinct from OLD.boost_tier
    and NEW.boosted_until is not distinct from OLD.boosted_until
    and NEW.created_at is not distinct from OLD.created_at
    and NEW.status is not distinct from OLD.status
    -- (M28) country and currency were missing here: a views+1
    -- update could smuggle a country / currency change with it.
    and NEW.country is not distinct from OLD.country
    and NEW.currency is not distinct from OLD.currency
  then
    return NEW;
  end if;

  if auth.uid() = OLD.seller_id or public.pm_is_owner() then
    if NEW.id is distinct from OLD.id
      or NEW.seller_id is distinct from OLD.seller_id
      or NEW.seller_label is distinct from OLD.seller_label
      or NEW.university is distinct from OLD.university
      or NEW.state is distinct from OLD.state
      or NEW.views is distinct from OLD.views
      or NEW.created_at is distinct from OLD.created_at
      -- (M28) country and currency were missing here too: the
      -- seller could rewrite them freely, including mid-order —
      -- breaking country filtering, the same-city rider rule and
      -- the currency of future orders (M26 anchors an order's
      -- currency to its listing's). The DB-13 open-order freeze
      -- list below does not mention them either, so this lock is
      -- the one that covers them.
      -- (M30) country and currency are NO LONGER in this list:
      -- they have their own check just below, which the team
      -- bypasses (see there). A seller still cannot change them.
    then
      raise exception 'A listing''s seller, university, state and view count cannot be changed.';
    end if;
    -- (M30) Country and currency are immutable for the seller, but
    -- the TEAM may correct a wrong value from the app (a listing
    -- created with the wrong country/currency could otherwise only
    -- be fixed via the SQL Editor). Same shape as the status
    -- allowlist and the DB-13 freeze below, which the team also
    -- bypasses so a bad state can always be fixed by hand.
    if not public.pm_is_owner()
      and (NEW.country is distinct from OLD.country
        or NEW.currency is distinct from OLD.currency)
    then
      raise exception 'A listing''s country and currency cannot be changed.';
    end if;
    if NEW.status not in ('active', 'reserved', 'sold') then
      raise exception 'A listing status can only be active, reserved or sold.';
    end if;
    -- (M20 SQL-13) Status moves follow the allowlist: 'sold' is
    -- terminal; an active listing can only be reserved; a reserved
    -- listing can only go back to active or be marked sold. The
    -- team bypasses this so a bad state can always be fixed by
    -- hand. ('delisted' is not a storable status — the listings
    -- table CHECK only allows active / reserved / sold — so no
    -- delisted transition is listed here.) This only fires when the
    -- status actually moves, so ordinary edits to a sold listing's
    -- description are unaffected.
    if NEW.status is distinct from OLD.status and not public.pm_is_owner() then
      if OLD.status = 'sold' then
        raise exception 'A sold listing cannot change status.';
      end if;
      if OLD.status = 'active' and NEW.status <> 'reserved' then
        raise exception 'An active listing can only be reserved.';
      end if;
      if OLD.status = 'reserved' and NEW.status not in ('active', 'sold') then
        raise exception 'A reserved listing can only go back to active or be marked sold.';
      end if;
    end if;
    -- (Milestone 23) A status move by the seller is refused while an
    -- order is open on the listing — the order flows move the status
    -- themselves. The app guards this in ListingDetail and Dashboard
    -- (Milestone 22), but this trigger's seller branch never
    -- checked it, so a direct call could mark a listing Sold while
    -- the buyer's order and held money were still live (and a later
    -- cancel would silently flip it back to active). The team
    -- bypasses this, so a bad state can always be fixed by hand.
    -- 'Open' is reserved/paid/held/shipped/delivered. A delivered
    -- order still has held money live (the release has not happened
    -- yet), so it counts as open here — release_order() flips the
    -- listing to 'sold' itself when the money moves. A released
    -- order is not open at all, so marking sold after a release
    -- still works.
    if not public.pm_is_owner()
      and NEW.status is distinct from OLD.status
      and exists (
        select 1 from public.orders o
        where o.listing_id = OLD.id
          and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
      ) then
      raise exception 'This listing has an open order — its status moves with the order, not by hand.';
    end if;
    -- (Milestone 23) These four checks used to run on EVERY seller
    -- or team update, not only when a boost changed — so 24h
    -- after a boost expired, the seller could not edit their own
    -- listing at all (every update hit "A boost can last at most
    -- 72 hours"). They now run only when a boost column actually
    -- changes. An expired boost left on the row is harmless: the
    -- app treats it as not-live, and buying a new boost overwrites
    -- it. (Same rule pm_validate_listing_values already uses: only
    -- validate a column that actually changed, so an old row with
    -- a stale value is never blocked from an unrelated edit.)
    if NEW.boost_tier is distinct from OLD.boost_tier
      or NEW.boosted_until is distinct from OLD.boosted_until then
      if NEW.boost_tier is not null and NEW.boost_tier not in (500, 1000) then
        raise exception 'Unknown boost tier.';
      end if;
      if NEW.boosted_until is not null
        and (NEW.boosted_until < now() or NEW.boosted_until > now() + interval '72 hours')
      then
        raise exception 'A boost can last at most 72 hours from now.';
      end if;
      -- (F6) A boost is a tier AND an expiry, together — and the
      -- expiry must match the tier that was paid for.
      if (NEW.boost_tier is null) <> (NEW.boosted_until is null) then
        raise exception 'A boost needs both a tier and an expiry.';
      end if;
      if NEW.boost_tier = 500 and NEW.boosted_until > now() + interval '25 hours' then
        raise exception 'A 500 naira boost lasts 24 hours.';
      end if;
      if NEW.boost_tier = 1000 and NEW.boosted_until > now() + interval '73 hours' then
        raise exception 'A 1,000 naira boost lasts 72 hours.';
      end if;
    end if;
    -- (DB-13) While an order is open on this listing, its photos,
    -- title, price and delivery details are frozen — the buyer
    -- bought on what they saw. Status flips and description /
    -- condition edits stay allowed.
    -- (M21) 'Open' means a live order. A released or refunded order
    -- used to freeze the listing for ever; it no longer does.
    -- (Milestone 24) The team bypasses this freeze: before this,
    -- the team could not fix a listing's photos, title or price
    -- while an order was open on it, so a bad state could only be
    -- fixed outside the app.
    if (NEW.photos is distinct from OLD.photos
        or NEW.title is distinct from OLD.title
        or NEW.price is distinct from OLD.price
        or NEW.delivery_methods is distinct from OLD.delivery_methods
        or NEW.courier is distinct from OLD.courier
        or NEW.meetup_spot is distinct from OLD.meetup_spot
        or NEW.ships_to is distinct from OLD.ships_to)
      and not public.pm_is_owner()
      and exists (
        select 1 from public.orders o
        where o.listing_id = OLD.id
          and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
      ) then
      raise exception 'This listing has an open order — its photos, title, price and delivery details cannot be changed.';
    end if;
    return NEW;
  end if;

  if NEW.id is distinct from OLD.id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.seller_label is distinct from OLD.seller_label
    or NEW.title is distinct from OLD.title
    or NEW.description is distinct from OLD.description
    or NEW.price is distinct from OLD.price
    or NEW.condition is distinct from OLD.condition
    or NEW.category is distinct from OLD.category
    or NEW.university is distinct from OLD.university
    or NEW.state is distinct from OLD.state
    or NEW.ships_to is distinct from OLD.ships_to
    or NEW.delivery_methods is distinct from OLD.delivery_methods
    or NEW.courier is distinct from OLD.courier
    or NEW.meetup_spot is distinct from OLD.meetup_spot
    or NEW.photos is distinct from OLD.photos
    or NEW.boost_tier is distinct from OLD.boost_tier
    or NEW.boosted_until is distinct from OLD.boosted_until
    or NEW.views is distinct from OLD.views
    or NEW.created_at is distinct from OLD.created_at
    -- (M29) country and currency were missing here: the seller
    -- branch and the views branch were locked in M28, but this
    -- non-seller branch was not — an order participant could
    -- smuggle either change along with a status flip.
    or NEW.country is distinct from OLD.country
    or NEW.currency is distinct from OLD.currency
  then
    raise exception 'Only the seller can edit this listing — an order participant may only change its status.';
  end if;
  if NEW.status not in ('active', 'reserved', 'sold') then
    raise exception 'A listing status can only be active, reserved or sold.';
  end if;
  -- (Milestone 22) A non-seller may only move the status as part of
  -- an order flow, and the move must match their own order's state:
  -- 'reserved' while their order is reserved/paid (placing it),
  -- 'sold' once it is delivered/released (delivery / release), and
  -- 'active' once it is cancelled/refunded and no other order is
  -- still open. The old check only asked for SOME order linking the
  -- caller to the listing — any status, any age — so a buyer from a
  -- cancelled order months ago could flip a live listing to 'sold'
  -- or free a reserved one mid-order. The app enforces the same
  -- mapping in updateListing().
  if NEW.status = 'reserved' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id and o.buyer_id = auth.uid()
        and o.status in ('reserved', 'paid')
    ) then
      raise exception 'Only the buyer of a reserved or paid order for this listing can mark it reserved.';
    end if;
  elsif NEW.status = 'sold' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id and o.buyer_id = auth.uid()
        and o.status in ('delivered', 'released')
    ) then
      raise exception 'Only the buyer of a delivered or released order for this listing can mark it sold.';
    end if;
  elsif NEW.status = 'active' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id and o.buyer_id = auth.uid()
        and o.status in ('cancelled', 'refunded')
    ) then
      raise exception 'Only the buyer of a cancelled or refunded order for this listing can put it back to active.';
    end if;
    if exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      raise exception 'This listing still has an open order — it cannot go back to active yet.';
    end if;
  end if;
  -- (M20 SQL-13) Same status allowlist for order participants.
  if NEW.status is distinct from OLD.status then
    if OLD.status = 'sold' then
      raise exception 'A sold listing cannot change status.';
    end if;
    if OLD.status = 'active' and NEW.status <> 'reserved' then
      raise exception 'An active listing can only be reserved.';
    end if;
    if OLD.status = 'reserved' and NEW.status not in ('active', 'sold') then
      raise exception 'A reserved listing can only go back to active or be marked sold.';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_listing_update_trg on public.listings;
create trigger pm_validate_listing_update_trg
  before update on public.listings
  for each row execute function public.pm_validate_listing_update();

-- ===========================================================================
-- Milestone 30, §3: LYD rate correction, now fail-loud.
--   M29 §2 set the LYD rate to 210 only where it was still 26 —
--   if the live row had ever been touched (e.g. someone already
--   "fixed" it to the old app value 290), the file still reported
--   success while app (210) and DB still disagreed and every LYD
--   order kept failing the fee-mismatch trigger in
--   pm_validate_order_insert(). Set it unconditionally now, then
--   RAISE if a LYD row exists and is not 210 afterwards, so a bad
--   rate stops the run loudly instead of passing silently (same
--   pattern as M26 §5). A missing LYD row is only a notice — the
--   M25 seed never ran for LYD, which is a different problem.
--   Verify: V4 above.
--   Idempotent: the update sets 210 again on a re-run, and the
--   check then passes.
-- ===========================================================================

update public.currency_rates set ngn_per_unit = 210 where currency = 'LYD';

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

-- ===========================================================================
-- Milestone 30, §4: respond_offer() — an offer can only be ACCEPTED
--   while the listing is still on the market.
--   Source: the LIVE copy in supabase/milestone-28.sql §6, with the
--   one change marked (M30) inside. The RPC checked pending,
--   amount > 0 and "no price already agreed", but never the
--   listing: a second conversation could accept its offer after
--   buyer A had already reserved the item, and the stale agreed
--   price became usable if buyer A's order was later cancelled.
--   The app refuses it first (chat.js respondOffer); this is the
--   server backstop, including for direct RPC calls. The listing
--   row is locked FOR UPDATE so a concurrent accept and a
--   reservation serialise (the order-insert trigger locks the same
--   row). Declines are untouched — a withdrawal must always work,
--   including in a blocked chat (see §1).
--   Verify: V5 + V6 above.
--   Idempotent: create or replace function (no trigger to recreate).
-- ===========================================================================

create or replace function public.respond_offer(p_message_id uuid, p_status text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller uuid := auth.uid();
  v_msg public.messages%rowtype;
  v_buyer uuid;
  v_seller uuid;
  v_conv_id uuid;
  v_listing_id uuid;
  v_listing_status text;
begin
  if p_message_id is null then
    raise exception 'An answer needs an offer.';
  end if;
  if p_status not in ('accepted', 'declined') then
    raise exception 'An offer can only be accepted or declined.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to answer this offer.';
  end if;

  -- (Milestone 23) Lock the conversation row FIRST, then the
  -- message row. The old order (message first, conversation
  -- second) could deadlock on two opposite accepts: each locked a
  -- different message row, then each waited on the other's lock
  -- (one on the conversation row, one on the message row in the
  -- mass-decline below). Locking the conversation first
  -- serialises all answers in one conversation. The message is
  -- still re-checked after its lock below, because another answer
  -- could have landed between the unlocked read here and the
  -- message lock.
  select conversation_id into v_conv_id
  from public.messages
  where id = p_message_id;
  if v_conv_id is null then
    raise exception 'Offer not found.';
  end if;
  select buyer_id, seller_id, listing_id into v_buyer, v_seller, v_listing_id
  from public.conversations
  where id = v_conv_id
  for update;
  if v_buyer is null then
    raise exception 'That offer has no conversation.';
  end if;

  -- Lock the message row: concurrent answers queue here, so
  -- only the first one sees 'pending'.
  select * into v_msg
  from public.messages
  where id = p_message_id
  for update;

  if not found then
    raise exception 'Offer not found.';
  end if;
  if v_msg.kind <> 'offer' then
    raise exception 'Only an offer can be accepted or declined.';
  end if;
  if coalesce(v_msg.offer_status, '') <> 'pending' then
    raise exception 'This offer was already answered.';
  end if;
  if v_msg.offer_amount is null then
    raise exception 'This offer has no amount to accept or decline.';
  end if;
  -- (M21) A ₦0 offer must never be accepted: it would set
  -- agreed_price = 0, which the order insert then refuses, leaving
  -- a stuck agreed price. Declining it is still allowed.
  if p_status = 'accepted' and v_msg.offer_amount <= 0 then
    raise exception 'An offer must be more than ₦0 to accept.';
  end if;
  -- (M28) The above-asking refusal at ACCEPT time is removed. The
  -- app still refuses an above-asking offer when it is SENT
  -- (chat.js sendOffer), and the offer amount is the buyer's own
  -- committed number — but if the seller lowers the price AFTER
  -- the offer, the honest accept was refused even though the offer
  -- was valid when sent. The buyer can never be overcharged by
  -- this: createOrder charges min(agreed price, listing price).
  -- (Milestone 23) The conversation row is already locked above
  -- (before the message row) — see the lock-order note there.
  if v_caller <> v_buyer and v_caller <> v_seller then
    raise exception 'Only a participant of this chat can answer an offer.';
  end if;
  -- (M28) A sender may decline (withdraw) their own offer — the
  -- message-update trigger already allows it, but this RPC refused
  -- both accept and decline, so withdrawing your own offer through
  -- the RPC was impossible. Withdrawal only ever removes an offer,
  -- so it returns early here, before the blocked / verification
  -- gates below (which are for answering someone else's offer).
  -- Accepting your own offer stays refused.
  if v_caller = v_msg.sender_id then
    if p_status = 'accepted' then
      raise exception 'You cannot accept your own offer.';
    end if;
    update public.messages
    set offer_status = 'declined'
    where id = v_msg.id;
    return;
  end if;
  -- Blocked students cannot answer offers (M18 §10, same rule as
  -- the message-update trigger).
  if exists (
    select 1 from public.blocked_users b
    where (b.blocker_id = v_buyer and b.blocked_id = v_seller)
       or (b.blocker_id = v_seller and b.blocked_id = v_buyer)
  ) then
    raise exception 'You cannot answer an offer in a chat with a blocked student.';
  end if;
  -- Offer answers stay gated even when the chat has an open order
  -- (D-1 exempts plain messages only).
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'You cannot answer this offer — one of the students in this chat is no longer verified.';
  end if;

  -- (Milestone 24) A price already agreed cannot be overwritten
  -- by accepting a later offer: the mass-decline below only
  -- declines offers pending AT accept time, so an offer sent after
  -- the agreement (a direct API call — the app refuses them in
  -- sendOffer) could otherwise move the agreed price. The earlier
  -- accepted offer stands; decline the new one instead. (An
  -- already-accepted offer can never reach here: it is not
  -- 'pending', so the check above refuses it.)
  if p_status = 'accepted' then
    if exists (
      select 1 from public.conversations
      where id = v_conv_id and agreed_price is not null
    ) then
      raise exception 'A price was already agreed for this item — no more offers can be accepted.';
    end if;
  end if;

  -- (M30) An offer can only be ACCEPTED while the listing is still
  -- on the market. A second conversation could accept its offer
  -- after buyer A had already reserved the item, and the stale
  -- agreed price became usable if buyer A's order was later
  -- cancelled. The app refuses it first (chat.js respondOffer);
  -- this is the server backstop, including for direct RPC calls.
  -- The listing row is locked FOR UPDATE so a concurrent accept
  -- and a reservation serialise (the order-insert trigger locks
  -- the same row). Declines skip this check entirely — a
  -- withdrawal must always work.
  if p_status = 'accepted' then
    select status into v_listing_status
    from public.listings where id = v_listing_id for update;
    if v_listing_status is null then
      raise exception 'That item no longer exists.';
    end if;
    if v_listing_status <> 'active' then
      raise exception 'This item is no longer available — the offer cannot be accepted.';
    end if;
    if exists (
      select 1 from public.orders o
      where o.listing_id = v_listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      raise exception 'This item already has an open order — the offer cannot be accepted.';
    end if;
  end if;

  -- Flip the offer first: the conversation-update trigger requires
  -- a matching accepted offer before it lets the agreed price move.
  update public.messages
  set offer_status = p_status
  where id = v_msg.id;

  if p_status = 'accepted' then
    update public.conversations
    set agreed_price = v_msg.offer_amount
    where id = v_msg.conversation_id;
    -- (M22) Answer ALL other pending offers in this conversation,
    -- including ones this caller sent, so only one offer can stand
    -- accepted at a time. (M21 declined only the other student's:
    -- your own pending offers stayed open and the other student
    -- could still accept one, leaving two 'accepted' offers. The
    -- message-update trigger now lets a sender decline — withdraw —
    -- their own offer, so this no longer rolls the accept back.)
    update public.messages
    set offer_status = 'declined'
    where conversation_id = v_msg.conversation_id
      and kind = 'offer'
      and coalesce(offer_status, '') = 'pending'
      and id <> v_msg.id;
  end if;
  -- A decline flips the message only (above). A pending offer never
  -- set the agreed price, so nothing is cleared: an agreed price
  -- equal to this amount belongs to a different, still-valid accepted
  -- offer and must stay. Clearing it here would raise 'An agreed
  -- price cannot be removed.' from the conversation trigger and roll
  -- the whole answer back, stranding the offer as pending forever.
end;
$$;

-- End of milestone-30.sql. Verify with V1–V6 in the header, then
-- record the run (date + who ran it) in the milestone log as usual.
