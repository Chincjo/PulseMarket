-- ===========================================================================
-- Milestone 29 — Morning deep check 2026-11-30 (fixes + corrections).
--   Source: the morning deep check 2026-11-30, re-verified claim by
--   claim against the live files before building (see the M29
--   build record). Milestone 28 is LIVE (code commit dfd0ff9e,
--   SQL run 2026-11-30). This file fixes what M28 missed and
--   corrects two bad values M27/M28 left behind.
--
--   §1 closes the M28 §4 gap (the non-seller branch still let an
--   order participant rewrite a listing's country/currency).
--   §2 corrects the LYD seed rate to the live rate (210).
--   §3 corrects the M27 §3 backfill, which stamped boost_applied_at
--   on paid rows whose boost never applied.
--
--   The app fixes for the same check ship in the code with this
--   change (confirmBoostPurchase false "refund the buyer" error,
--   insertMessage failing open, respondOffer participant check,
--   blockUser caller-supplied blockerId, free-boost fallback,
--   bumpViews RPC, sold/reserved chat block, dispute unfreeze
--   race, legacy release 48h gate, autoRelease server-clock gate,
--   COP 380 → 0.38 and LYD 290 → 210 in data.js, dead
--   chat_verified_only toggle removed from Settings).
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (the code in this same change does
--      not depend on this SQL, and this SQL does not depend on the
--      code — either order works, but code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-28.sql. This file
--      itself is idempotent (every section says how), so a re-run is
--      safe, but run it once and check the verification steps.
--   4) Run milestone-28.sql FIRST if it has not run yet — §1 below
--      carries the M28 §4 function forward with one fix, so running
--      this file alone would also land M28 §4, but the milestones
--      must land in order.
--
-- RE-VERIFIED THIS RUN — reviewed and NOT changed (do not "fix"
--   these without re-checking):
--   * Listing delete HAS a server guard since milestone-16.sql
--     (pm_validate_listing_delete refuses a delete with any
--     non-cancelled order) — the morning check's claim otherwise
--     was a false alarm. No duplicate guard is added here.
--   * Evidence verified tick is ALREADY recomputed server-side by
--     the M26 §2 trigger (pm_verify_evidence_insert requires the
--     file to exist in the caller's own evidence-media folder).
--     Only duration-spoof within range remains, and that needs a
--     server-side video-measurement Edge Function — a separate
--     build, not attempted here.
--   * Flagged-seller ban is already enforced by the listing-insert
--     trigger (M25) — the app check is not the only gate.
--   * Caller-supplied userId params: every write call site passes
--     the signed-in user's id; RLS backstops the rest.
--   * Shipped-order ghost exit (buyer never confirms): known, still
--     DEFERRED pending Richard's decision — no team mark-delivered
--     step is built here (M27/M28 header deferred list).
--   * transport_ref mutability: DELIBERATE — courier correction
--     needs it. Not locked here.
--   * Search capped at newest 200 listings: latent (under 200
--     listings in production) — noted as a residual, not fixed.
--   * Fee-rate drift beyond COP/LYD: M26 §8 admits ~50 seed rates
--     drift from the app's. Only COP (app 380 → 0.38, fixed in
--     code this change) and LYD (seed 26 → 210, §2 below) were
--     verified against a live reference this run — the rest need a
--     rate-by-rate reconciliation, not a bulk copy.
--   * Fee formula (foreign-currency $0 service fee on $3–$9 items;
--     USD cap $2, about ₦2,900, vs the ₦2,000 schedule): a PRICING
--     change, needs Richard's decision — the app formula (fees.js)
--     and the DB formula (pm_fee_breakdown) must change together.
--     Not changed here.
--   * Camera-only evidence: the server cannot verify capture
--     source — UI-only by nature. Not changed here.
--   * M28 §5 premise: verifications.user_id is the PK (one row per
--     user), so §5's approved-row fix is a no-op in practice —
--     harmless, not reverted. M28 §8's NULL-rate worry cannot occur
--     (currency_rates.ngn_per_unit is NOT NULL) — harmless.
--
-- VALIDATION ORDER (M26 §5 lesson): this file has no statement
--   that validates existing rows, so no section needs to sit last.
--   §2 and §3 are guarded UPDATEs; a re-run is a no-op.
-- ===========================================================================

-- ===========================================================================

-- ===========================================================================
-- Milestone 29, §1: pm_validate_listing_update() — the non-seller
--   branch locks country + currency too.
--   Source: the M28 §4 copy (itself sourced from the LIVE copy in
--   supabase/milestone-24.sql §13), with the one change marked
--   (M29) inside. M28 fixed the seller branch and the views+1
--   branch but MISSED this branch: a buyer in an order flow could
--   smuggle a country/currency change along with a status flip
--   (e.g. marking a listing sold), and the order's currency is
--   anchored to the listing's (M26) — so future orders would price
--   in the wrong currency and country filtering would break.
--   Verify: as the buyer of an open order, UPDATE listings SET
--   currency = 'USD' (with a status flip) must fail; ordinary
--   status moves (reserved/sold/active) still pass.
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
      or NEW.country is distinct from OLD.country
      or NEW.currency is distinct from OLD.currency
    then
      raise exception 'A listing''s seller, university, state, country, currency and view count cannot be changed.';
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
    -- or team update, not only when the boost changed — so 24h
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
-- Milestone 29, §2: LYD rate correction — seed 26 → 210.
--   The database seed says 1 LYD is ₦26 and the app said ₦290 —
--   both wrong. The live rate is about ₦210 (Wise mid-market ~222,
--   crawled Nov 22–25, 2026; exchange-rates.org 208.52, Nov 30,
--   2026 03:00 UTC). The app moves to 210 in this same change
--   (src/lib/data.js), and the seed moves here — both sides to 210
--   together, never one side alone. Until they agree, held LYD
--   orders were refused by the fee-mismatch trigger: the app priced
--   fees at one rate and the trigger re-derived them at another.
--   Guarded on the known-bad 26, so a team-corrected rate is never
--   clobbered and a re-run is a no-op (M26 §5 lesson). No other
--   rate is touched here — the full 48-currency reconciliation is
--   a separate job.
--   Verify: select ngn_per_unit from public.currency_rates where currency = 'LYD'; -- expect 210.
-- ===========================================================================

update public.currency_rates
  set ngn_per_unit = 210, updated_at = now()
  where currency = 'LYD' and ngn_per_unit = 26;

-- ===========================================================================
-- Milestone 29, §3: correct the M27 §3 boost_applied_at backfill.
--   M27 §3 stamped boost_applied_at = updated_at on EVERY paid row
--   with NULL — including rows whose boost NEVER applied. Before
--   M26 the apply trigger failed silently (it updated 0 rows when
--   the listing was reserved/sold or already had a live boost, and
--   the team saw a success), so those paid rows carry a stamp for
--   a boost the seller never got. The M26 trigger
--   pm_apply_paid_boost() refuses to apply when boost_applied_at
--   is not null, so those paid-but-never-applied boosts can never
--   be applied now — the team would have to refund instead of
--   confirming again.
--   A genuinely applied boost ALWAYS leaves a trace on its listing
--   (boost_tier + boosted_until, set by the apply trigger), and no
--   app or SQL path ever clears those two columns on an existing
--   listing (duplicateListing sets them null only on the NEW copy;
--   updateListing refuses boost keys without allowBoost, and only
--   confirmBoostPurchase passes it). So a paid row whose listing
--   still exists and carries NO boost trace (both columns NULL)
--   cannot have had its boost applied: clear its stamp so the team
--   can confirm it again. Rows whose listing still carries a boost
--   trace keep their stamp (a boost was applied at some point — it
--   may have been this purchase's; do not risk a double-apply).
--   Rows whose listing is gone keep their stamp too (nothing to
--   apply to). Unpaid rows are untouched.
--   Residual: a boost applied and later cleared by a direct-API
--   call (the app cannot clear a boost) would look boost-less and
--   lose its stamp; re-apply then needs only a paid→pending→paid
--   flip, which also needs a direct-API call — the app has no such
--   path. Accepted.
--   Idempotent: the WHERE clause only matches stamped rows with no
--   boost trace, so a re-run changes nothing.
--   Pre-check (run before this file — the count this corrects):
--     select count(*) from public.boost_purchases bp
--       join public.listings l on l.id = bp.listing_id
--       where bp.status = 'paid' and bp.boost_applied_at is not null
--         and l.boost_tier is null and l.boosted_until is null;
--   Post-check (expect 0):
--     select count(*) from public.boost_purchases bp
--       join public.listings l on l.id = bp.listing_id
--       where bp.status = 'paid' and bp.boost_applied_at is not null
--         and l.boost_tier is null and l.boosted_until is null;
-- ===========================================================================

update public.boost_purchases bp
  set boost_applied_at = null
  from public.listings l
  where bp.listing_id = l.id
    and bp.status = 'paid'
    and bp.boost_applied_at is not null
    and l.boost_tier is null
    and l.boosted_until is null;
