-- ===========================================================================
-- MILESTONE 99 — DRAFT ONLY, DO NOT RUN until Richard approves the
-- code push first, then this SQL once separately (morning deep check
-- 2026-12-31). REQUIRES M82-M98 already live (M98 ran once
-- 2026-12-30 night). Idempotent; whole file one transaction.
-- Never re-run M31-M98. Fees do not change: buyer 6% service fee,
-- cash face-to-face free, GIG carrier estimate + 5% handling.
-- Run order: (1) Richard approves + pushes the matching app code,
-- (2) Richard approves this SQL, (3) run this whole file ONCE in
-- the Supabase SQL editor, (4) phone-test: item swap offerer
-- confirms second, handoff wrong-code lock, photo upload, dispute
-- re-file video, GIG correction while requested.
-- Biggest fixes: completed item swap can close its listing to sold
-- whoever confirms second; swap visibility + contact pidgin forms
-- enforced in DB; evidence cap no longer locks out dispute re-file;
-- relist debt gate; GIG route binding; order-insert presets refused.
-- ===========================================================================
begin;

-- ===========================================================================
-- MILESTONE 99 (PART 1) — DRAFT ONLY, DO NOT RUN until Richard approves
-- the code push first, then this SQL once separately (deep check
-- 2026-12-31). REQUIRES M82-M98 already live (M98 ran once
-- 2026-12-30 night). Idempotent; whole file one transaction.
-- Never re-run M31-M98. Money/fee % do not change (buyer 6%, cash free).
-- Run order: (1) Richard approves + pushes the matching app code
-- (evidence.js cap window, §3), (2) Richard approves this SQL,
-- (3) run this whole file ONCE in the Supabase SQL editor.
-- Fixes:
--  (1) HIGH: a completed item swap can close its listing to sold
--      (status-only), whoever confirms receipt second.
--  (2) Swap offers/accepts obey same-state/country visibility in
--      the DB, not only in the app.
--  (3) Evidence 10-per-kind cap counts since the last resolved
--      dispute, so a buyer can always record a fresh dispute video.
--  (4) Dispute reopen plain refusals; legacy outcome fill stamps
--      resolved_at when it was never recorded.
--  (5) 'New message' notices bind to a real recent message;
--      identical dispute notices dedupe for 24 hours.
-- ===========================================================================

-- ===========================================================================
-- §1) HIGH — completed swap close-out (base bodies: pm_validate_
-- listing_update from M60, the latest definition; pm_m77_accepted_
-- swap_freeze from M77, its only definition; M98 §7 trigger itself
-- is unchanged). Problem: M98 §7 flips active|reserved -> sold on
-- a completed swap, but pm_validate_listing_update refused it —
-- seller active -> sold is not allowed, and the offerer confirming
-- second is a non-seller with no delivered/released order — and
-- the M77 freeze exempted only reserved -> sold. The confirming
-- update rolled back, the swap stuck, any top-up stayed held.
-- Fix in both guards: a status-only active|reserved -> sold move
-- is allowed when swap_offers itself holds a completed accepted
-- swap for the listing (both receipt stamps set; each stamp only
-- its own side can set, M59), and in the validator the caller is
-- that swap's seller/offerer or the team. No transaction flag is
-- used, so there is nothing forgeable to set. Attack check: a
-- seller cannot mark sold without a real completed swap (the row
-- must exist and the offerer must have confirmed receipt); no
-- other field can ride along (whole-row jsonb compare, only
-- status and updated_at may differ — this also closes the old
-- freeze exemption letting ships_to/courier/etc. change during a
-- reserved -> sold close-out). Other listing triggers (type,
-- life, boost, values, fields, weight, meetup, contact) only
-- fire on their own fields changing, so a status-only move
-- passes them as before.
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

  -- M99 §1: completed-swap close-out. The M98 §7 trigger flips
  -- active|reserved -> sold when both sides confirmed receipt,
  -- but this guard refused it: a seller may not move active ->
  -- sold, and a non-seller (the offerer confirming second) needs
  -- a delivered/released ORDER. Allow ONLY a status-only move
  -- (every other column identical, updated_at aside) to 'sold'
  -- when a completed accepted swap for THIS listing exists in
  -- swap_offers itself and the caller is that swap's seller or
  -- offerer (or the team). No transaction flag is trusted: the
  -- swap row is the proof, and each receipt stamp can only be
  -- set by its own side (M59), so a seller alone cannot fake a
  -- completed swap to mark an item sold. Any other field moving
  -- in the same update falls through to the normal rules below.
  if OLD.status in ('active', 'reserved') and NEW.status = 'sold'
     and (to_jsonb(NEW) - 'status' - 'updated_at')
         = (to_jsonb(OLD) - 'status' - 'updated_at')
     and exists (
       select 1 from public.swap_offers so
       where so.listing_id = OLD.id
         and so.status = 'accepted'
         and so.owner_received_at is not null
         and so.offerer_received_at is not null
         and (auth.uid() = OLD.seller_id
              or auth.uid() = so.offerer_id
              or public.pm_is_owner())
     ) then
    return NEW;
  end if;

  -- (0) (M54) L10: a view count used to go up by exactly one, by
  -- anyone — any RLS-authorized updater could bump views with no
  -- rate limit. Views now move only through the bump_listing_view
  -- RPC (one counted view per user/listing/day): the RPC sets the
  -- transaction-local flag below before its UPDATE, and only a
  -- flagged update may take this branch. NOTE the branch is
  -- gated, not deleted outright — the trigger fires for SECURITY
  -- DEFINER updates too and auth.uid() is still the caller inside
  -- one, so deleting it would refuse the RPC's own update and
  -- freeze view counts. Same pattern as 'pulsemarket.handoff_rpc'.
  if coalesce(current_setting('pulsemarket.view_bump', true) = 'true', false)
    and NEW.views = OLD.views + 1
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
        and (NEW.boosted_until < now() or NEW.boosted_until > now() + interval '169 hours')
      then
        raise exception 'A boost can last at most 7 days from now.';
      end if;
      -- (F6) A boost is a tier AND an expiry, together — and the
      -- expiry must match the tier that was paid for.
      if (NEW.boost_tier is null) <> (NEW.boosted_until is null) then
        raise exception 'A boost needs both a tier and an expiry.';
      end if;
      if NEW.boost_tier = 500 and NEW.boosted_until > now() + interval '169 hours' then
        raise exception 'A 500 naira boost lasts 7 days.';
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
    -- (M53) H4: a SOLD listing's deal is done — the DB-13 freeze
    -- above only fires while an order is open, so once the order
    -- is released the seller could rewrite the price / title /
    -- photos a dispute team would then read. A sold listing's
    -- deal fields are frozen for the seller for good (the team
    -- can still fix a bad state by hand).
    if (NEW.photos is distinct from OLD.photos
        or NEW.title is distinct from OLD.title
        or NEW.price is distinct from OLD.price
        or NEW.delivery_methods is distinct from OLD.delivery_methods
        or NEW.courier is distinct from OLD.courier
        or NEW.meetup_spot is distinct from OLD.meetup_spot
        or NEW.ships_to is distinct from OLD.ships_to)
      and not public.pm_is_owner()
      and OLD.status = 'sold' then
      raise exception 'A sold listing''s photos, title, price and delivery details cannot be changed.';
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
revoke all on function public.pm_validate_listing_update() from public, anon, authenticated;

create or replace function public.pm_m77_accepted_swap_freeze()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.pm_is_owner() then return new; end if;
  -- Night check 2026-12-17: both received = swap done; allow the
  -- reserved->sold close-out instead of freezing forever.
  -- M99 §1: same close-out as pm_validate_listing_update, and
  -- tightened: the old exemption named only title/description/
  -- price/photos, so reserved -> sold could smuggle a ships_to /
  -- courier / condition change past the freeze. Now the move
  -- must be status-only (every other column identical,
  -- updated_at aside) from active OR reserved, with a completed
  -- accepted swap on this listing. The caller-party check lives
  -- in pm_validate_listing_update; this freeze only decides
  -- whether the accepted swap still locks the listing.
  if new.status = 'sold' and old.status in ('active', 'reserved')
     and (to_jsonb(new) - 'status' - 'updated_at')
         = (to_jsonb(old) - 'status' - 'updated_at')
     and exists (select 1 from public.swap_offers where listing_id = old.id
                  and status = 'accepted' and owner_received_at is not null
                  and offerer_received_at is not null) then
    return new;
  end if;
  if exists (select 1 from public.swap_offers
              where listing_id = old.id and status = 'accepted')
     -- Morning check 2026-12-18: accepting a swap reserves the
     -- listing via the M65 after-trigger AFTER the offer is already
     -- 'accepted' — freezing that active->reserved step rolled back
     -- every ordinary swap acceptance. Exempt the reserve step only;
     -- un-reserve/edit/sell-to-other stay frozen.
     and ((new.status is distinct from old.status
            and not (old.status = 'active' and new.status = 'reserved'))
       or new.title is distinct from old.title
       or new.description is distinct from old.description
       or new.price is distinct from old.price
       or new.photos is distinct from old.photos
       or new.condition is distinct from old.condition
       or new.category is distinct from old.category
       or new.swap_wants is distinct from old.swap_wants
       or new.delivery_methods is distinct from old.delivery_methods
       or new.courier is distinct from old.courier
       or new.meetup_spot is distinct from old.meetup_spot
       or new.ships_to is distinct from old.ships_to
       or new.currency is distinct from old.currency
       or new.state is distinct from old.state
       or new.country is distinct from old.country
       or new.university is distinct from old.university
       or new.swap_video_url is distinct from old.swap_video_url
       or new.swap_estimate is distinct from old.swap_estimate
       or new.seller_label is distinct from old.seller_label
       or new.expires_at is distinct from old.expires_at
       or new.boosted_until is distinct from old.boosted_until
       or new.boost_tier is distinct from old.boost_tier) then
    raise exception 'This item has an accepted swap — it cannot be changed or sold to someone else. Contact support if the swap has fallen through.';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m77_accepted_swap_freeze() from public, anon, authenticated;
drop trigger if exists pm_m77_accepted_swap_freeze on public.listings;
create trigger pm_m77_accepted_swap_freeze
  before update on public.listings
  for each row execute function public.pm_m77_accepted_swap_freeze();

-- ===========================================================================
-- §2) Swap visibility DB guard (NEW small trigger; no existing
-- body replaced — M59 offer guard, M65/M93 accept guards and M80
-- hardening stay as they are and run before this one by trigger-
-- name order). Problem: the app hides same-state-only listings
-- from other states/countries (listings.js visibleTo, Swap page),
-- but a direct API call could offer on, or accept an offer for, a
-- swap item the offerer should never have seen. This mirrors
-- visibleTo using the OFFERER's approved verification: a student
-- has the state of their university (map copied from src/lib/
-- data.js UNIVERSITIES — keep the two in step; an unknown
-- university gives no state, exactly like visibleTo) and country
-- Nigeria unless their row says otherwise; an ordinary user has
-- a country and no state, so a same-country listing is visible
-- to them whatever its state, again exactly like visibleTo.
-- Cross-country, only ships_to='nationwide' is visible; same
-- country, only same state or nationwide. Place names compare
-- trimmed/lowercased (ordinary regions are free text; M88 order
-- guard does the same) — the one deliberate loosening vs the
-- app's exact compare, so an honest same-place swap never dies
-- on capitalisation. Checked on offer INSERT and again on
-- pending -> accepted (ships_to may have narrowed since the
-- offer). Money buy-outright orders are untouched (orders table
-- is not involved). Service-role writes (auth.uid() null, team
-- fixing by hand) are exempt; there is deliberately NO owner
-- exemption — when the owner is the seller accepting, the check
-- is about the offerer, and an out-of-area offer should not
-- become acceptable because of who clicks accept. If the offerer
-- has no approved verification row this guard stays silent and
-- lets M59/M80 refuse with their own message.
-- ===========================================================================
create or replace function public.pm_m99_swap_visibility_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_listing public.listings%rowtype;
  v_verif public.verifications%rowtype;
  v_buyer_state text := '';
  v_buyer_country text;
  v_listing_country text;
  v_visible boolean;
begin
  if auth.uid() is null then return NEW; end if;
  if tg_op = 'UPDATE'
     and not (OLD.status = 'pending' and NEW.status = 'accepted') then
    return NEW;
  end if;
  select * into v_listing from public.listings where id = NEW.listing_id;
  if not found or coalesce(v_listing.listing_type, 'sell') <> 'swap' then
    return NEW; -- M59/M65/M93 refuse a missing/non-swap item themselves
  end if;
  select * into v_verif from public.verifications
   where user_id = NEW.offerer_id and status = 'approved'
     and coalesce(flagged, false) = false
   order by created_at desc
   limit 1;
  if not found then
    return NEW; -- M59 (insert) / M80 (accept) refuse unverified sides
  end if;
  if coalesce(v_verif.account_type, 'student') = 'ordinary' then
    v_buyer_state := '';
    v_buyer_country := nullif(btrim(coalesce(v_verif.country, '')), '');
  else
    v_buyer_state := case v_verif.university
      when 'University of Port Harcourt' then 'Rivers'
      when 'University of Lagos' then 'Lagos'
      when 'University of Ibadan' then 'Oyo'
      when 'Obafemi Awolowo University' then 'Osun'
      when 'University of Nigeria, Nsukka' then 'Enugu'
      when 'Ahmadu Bello University' then 'Kaduna'
      when 'University of Benin' then 'Edo'
      when 'University of Ilorin' then 'Kwara'
      when 'Lagos State University' then 'Lagos'
      when 'Federal University of Technology, Akure' then 'Ondo'
      when 'Federal University of Technology, Owerri' then 'Imo'
      when 'Federal University of Technology, Minna' then 'Niger'
      when 'Nnamdi Azikiwe University' then 'Anambra'
      when 'University of Calabar' then 'Cross River'
      when 'University of Jos' then 'Plateau'
      when 'Bayero University Kano' then 'Kano'
      when 'Rivers State University' then 'Rivers'
      when 'Delta State University' then 'Delta'
      when 'Enugu State University of Science and Technology' then 'Enugu'
      when 'Covenant University' then 'Ogun'
      else '' end;
    v_buyer_country := coalesce(nullif(btrim(coalesce(v_verif.country, '')), ''),
      case when nullif(btrim(coalesce(v_verif.university, '')), '') is not null
           then 'Nigeria' end);
  end if;
  -- visibleTo (listings.js): a listing with no country is Nigerian.
  v_listing_country := coalesce(nullif(btrim(coalesce(v_listing.country, '')), ''), 'Nigeria');
  if v_buyer_country is not null
     and lower(v_listing_country) <> lower(v_buyer_country) then
    v_visible := v_listing.ships_to = 'nationwide';
  elsif v_buyer_state = '' then
    v_visible := true;
  else
    v_visible := lower(btrim(coalesce(v_listing.state, ''))) = lower(v_buyer_state)
                 or v_listing.ships_to = 'nationwide';
  end if;
  if not v_visible then
    raise exception 'This swap item is only for people in the seller''s state — it cannot be offered on from yours.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m99_swap_visibility_guard() from public, anon, authenticated;
drop trigger if exists pm_m99_swap_visibility_guard on public.swap_offers;
create trigger pm_m99_swap_visibility_guard
  before insert or update on public.swap_offers
  for each row execute function public.pm_m99_swap_visibility_guard();

-- ===========================================================================
-- §3) Evidence cap lockout (base body: pm_validate_evidence_insert
-- from M79, the latest definition; only the count query changes,
-- marked M99 inside). Problem and choice are explained at the
-- change: count since the last resolved dispute (safer), not
-- unverified-only. APP CHANGE NEEDED with this: evidence.js
-- count query (~line 590) must count the same window — evidence
-- created after the last resolved dispute's resolved_at — or the
-- app keeps refusing the fresh dispute video this section exists
-- to allow. Until both land, the lockout stays in the app even
-- though the database would allow the upload.
-- ===========================================================================
create or replace function public.pm_validate_evidence_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_path text;
  v_kind_count integer;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  select * into v_order from public.orders where id = NEW.order_id for update;
  if not found then
    raise exception 'That order does not exist.';
  end if;
  if v_order.status not in ('reserved', 'paid', 'held', 'shipped', 'delivered') then
    raise exception 'This order is finished — evidence can no longer be added for it.';
  end if;
  -- M79 (2026-12-18): frozen no longer blocks evidence uploads —
  -- the seller must be able to answer an open dispute in-app.
  -- Deletes stay blocked by the evidence delete guards.
  -- Handoff photos are taken in the handover flow, not in the
  -- Evidence Locker (the app never inserts kind 'handoff').
  if NEW.kind = 'handoff' then
    raise exception 'Handoff photos are taken during handover, not in the Evidence Locker.';
  end if;
  -- Unboxing video only once the parcel has shipped (the app's
  -- unboxing rule, evidence.js); the other kinds are free while
  -- the order is live.
  if NEW.kind = 'unboxing' and v_order.status not in ('shipped', 'delivered') then
    raise exception 'The unboxing video can only be recorded once the parcel has shipped.';
  end if;
  -- The kind must match the caller's side of the order.
  if NEW.kind in ('unboxing', 'dispute', 'return') and NEW.user_id is distinct from v_order.buyer_id then
    raise exception 'Only the buyer can add this kind of evidence for this order.';
  end if;
  if NEW.kind in ('packing', 'waybill', 'receipt') and NEW.user_id is distinct from v_order.seller_id then
    raise exception 'Only the seller can add this kind of evidence for this order.';
  end if;
  if NEW.kind not in ('packing', 'unboxing', 'dispute', 'waybill', 'receipt', 'return') then
    raise exception 'Choose what kind of evidence this is.';
  end if;
  -- The URL must name a real file the caller uploaded for this
  -- order and kind. The app writes
  -- '<user-id>/evidence-<orderId>-<kind>-<timestamp>.<ext>' into
  -- evidence-media and stores its public URL, so the path is the
  -- part after '/evidence-media/' (a bare path is accepted too).
  if NEW.url is null or btrim(NEW.url) = '' then
    raise exception 'Evidence needs a file — upload it in the app first.';
  end if;
  v_path := split_part(NEW.url, '/evidence-media/', 2);
  if v_path = '' then
    v_path := NEW.url;
  end if;
  if v_path not like auth.uid()::text || '/evidence-' || NEW.order_id::text || '-' || NEW.kind || '-%' then
    raise exception 'That file was not uploaded for this order — upload it in the app first.';
  end if;
  if not exists (
    select 1 from storage.objects o
    where o.bucket_id = 'evidence-media'
      and o.name = v_path
  ) then
    raise exception 'That file is not in the evidence store — upload it in the app first.';
  end if;
  -- M99 §3: the 10-per-kind cap counts only evidence recorded
  -- since the last resolved dispute on this order, not all-time.
  -- A re-filed dispute needs a fresh video after resolved_at
  -- (disputes.js) and old dispute videos cannot be deleted, so
  -- an all-time cap of 10 locked the buyer out of disputing for
  -- good and the 48h auto-release paid the seller. Counting
  -- only unverified rows was rejected: verified rows would then
  -- be unlimited and the anti-flood cap would mean nothing.
  -- A new allowance of 10 opens only when the team resolves a
  -- dispute, so flooding stays bounded by a human decision.
  -- Legacy resolved rows with resolved_at null use created_at
  -- as the cut-off so they cannot keep the lockout alive.
  -- App twin needed: evidence.js must count the same window
  -- (created_at after the last resolved dispute), or the app
  -- will refuse uploads the database would now allow.
  select count(*) into v_kind_count
    from public.evidence e
    where e.order_id = NEW.order_id and e.kind = NEW.kind
      and e.created_at > coalesce(
        (select max(coalesce(d.resolved_at, d.created_at))
           from public.disputes d
          where d.order_id = NEW.order_id and d.status = 'resolved'),
        '-infinity'::timestamptz);
  if v_kind_count >= 10 then
    raise exception 'You already have 10 recordings of this kind for this order.';
  end if;
  return NEW;
end;
$$;
revoke all on function public.pm_validate_evidence_insert() from public, anon, authenticated;
drop trigger if exists pm_validate_evidence_insert_trg on public.evidence;
create trigger pm_validate_evidence_insert_trg
  before insert on public.evidence
  for each row execute function public.pm_validate_evidence_insert();

-- ===========================================================================
-- §4) Dispute reopen guards + legacy fill stamp (base body:
-- pm_validate_dispute_update from M98 §3, the latest definition;
-- changes marked M99 inside). Reopen now refuses plainly when a
-- return is opened, return shipping is booked/paid, the order is
-- cancelled/refunded, or another dispute is already open (was a
-- raw unique-index error). The legacy null-outcome fill stamps
-- resolved_at with the fill time only when filling and only when
-- no real resolved_at exists, so cross-leg ordering by
-- resolved_at cannot ignore a late fill. Note the §3 interplay:
-- a fresh dispute video recorded after the real resolution but
-- before a late fill is older than the stamped resolved_at, so
-- the buyer records one more — and §3's reset cap gives room.
-- ===========================================================================
create or replace function public.pm_validate_dispute_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  -- Identity never moves.
  if NEW.order_id is distinct from OLD.order_id
     or NEW.reporter_id is distinct from OLD.reporter_id
     or NEW.ticket_id is distinct from OLD.ticket_id
     or NEW.category is distinct from OLD.category
     or NEW.explanation is distinct from OLD.explanation
     or NEW.email is distinct from OLD.email
     or NEW.agreement_accepted_at is distinct from OLD.agreement_accepted_at
     or NEW.created_at is distinct from OLD.created_at then
    raise exception 'A dispute record cannot be re-pointed or rewritten.';
  end if;
  if NEW.status in ('open', 'under_review')
    and OLD.status in ('open', 'under_review')
    and (NEW.resolution_outcome is distinct from OLD.resolution_outcome
      or NEW.resolution_note is distinct from OLD.resolution_note
      or NEW.resolved_at is distinct from OLD.resolved_at) then
    raise exception 'A report has no outcome until the PulseMarket team resolves it.';
  end if;
  -- Resolving needs a real outcome and a note (app rule, now in DB).
  if NEW.status = 'resolved' and OLD.status is distinct from 'resolved' then
    if coalesce(NEW.resolution_outcome, '') not in
         ('refund_return', 'release_full', 'release_part', 'other')
       or char_length(btrim(coalesce(NEW.resolution_note, ''))) < 5 then
      raise exception 'Choose an outcome and write a short resolution note first.';
    end if;
    NEW.resolved_at := now();
  elsif NEW.status = 'resolved' and OLD.status = 'resolved' then
    -- M98: a legacy resolved dispute with NO outcome may be filled
    -- once (null -> a real outcome); a recorded outcome and the
    -- resolution note are locked after resolve.
    if OLD.resolution_outcome is not null
       and NEW.resolution_outcome is distinct from OLD.resolution_outcome then
      raise exception 'The outcome is already recorded — it cannot be rewritten.';
    end if;
    if OLD.resolution_outcome is null and NEW.resolution_outcome is not null
       and NEW.resolution_outcome not in
         ('refund_return', 'release_full', 'release_part', 'other') then
      raise exception 'Choose a real resolution outcome.';
    end if;
    if NEW.resolution_note is distinct from OLD.resolution_note then
      raise exception 'The resolution note is already recorded — it cannot be rewritten.';
    end if;
    -- M99 §4: filling a legacy null outcome stamps the fill time
    -- when resolved_at was never recorded, so guards that order
    -- disputes by resolved_at (cross-leg) see this decision as
    -- the latest. A real recorded resolved_at is never moved,
    -- and an update that fills nothing stamps nothing.
    if OLD.resolution_outcome is null and NEW.resolution_outcome is not null
       and OLD.resolved_at is null then
      NEW.resolved_at := now();
    else
      NEW.resolved_at := OLD.resolved_at;
    end if;
  elsif OLD.status = 'resolved' and NEW.status in ('open', 'under_review') then
    -- Reopen only before money moved; outcome/note clear so the
    -- money guards read the fresh state, not the old decision.
    -- M98: lock the order row, and a shipping advance counts as
    -- money moved too. Re-freezing runs in the AFTER trigger
    -- below (the dispute must read 'open' again before the owner
    -- freeze guard M97 §7 will allow frozen=true).
    if OLD.order_id is not null then
      perform 1 from public.orders where id = OLD.order_id for update;
    end if;
    -- M99 §4: plain refusals for reopen states that used to slip
    -- through or die on the one-open-dispute unique index with a
    -- raw database error. A return already opened, return
    -- shipping already booked/paid, a cancelled/refunded order,
    -- or another dispute already open on the order each mean
    -- this report must stay resolved; the team opens a fresh
    -- report or settles by hand instead.
    if OLD.order_id is not null then
      if exists (select 1 from public.orders o
                 where o.id = OLD.order_id
                   and coalesce(o.return_status, '') = 'opened') then
        raise exception 'A return is already open on this order — the dispute cannot be reopened.';
      end if;
      if exists (select 1 from public.return_shipping rs
                 where rs.order_id = OLD.order_id
                   and (rs.booked_at is not null
                     or rs.buyer_paid_at is not null
                     or rs.seller_paid_at is not null)) then
        raise exception 'Return shipping is already booked or paid on this order — the dispute cannot be reopened.';
      end if;
      if exists (select 1 from public.orders o
                 where o.id = OLD.order_id
                   and o.status in ('cancelled', 'refunded')) then
        raise exception 'This order is cancelled or refunded — the dispute cannot be reopened.';
      end if;
      if exists (select 1 from public.disputes d
                 where d.order_id = OLD.order_id
                   and d.id <> OLD.id
                   and d.status in ('open', 'under_review')) then
        raise exception 'Another report is already open on this order — the dispute cannot be reopened.';
      end if;
    end if;
    if exists (select 1 from public.wallet_ledger
               where order_id = OLD.order_id
                 and kind in ('release', 'refund', 'partial_release', 'shipping_advance')) then
      raise exception 'Money already moved on this order — the dispute cannot be reopened.';
    end if;
    NEW.resolution_outcome := null;
    NEW.resolution_note := null;
    NEW.resolved_at := null;
  end if;
  return NEW;
end $$;
drop trigger if exists trg_validate_dispute_update on public.disputes;
create trigger trg_validate_dispute_update
  before update on public.disputes
  for each row execute function public.pm_validate_dispute_update();
revoke all on function public.pm_validate_dispute_update() from public, anon, authenticated;

-- ===========================================================================
-- §5) Notification binding/dedupe (NEW small trigger; the huge
-- insert_notification body, latest M58, is NOT replaced — sender_id
-- is stamped auth.uid() by that RPC, there is no direct-insert
-- policy (M70), and sender_id null means a genuine system row, so
-- a BEFORE INSERT trigger sees everything it needs, mirroring the
-- M85/M93 offer-binding triggers). Team rows (pm_is_owner) and
-- system rows (sender_id null) are exempt, as in M86/M92/M93.
-- (a) 'New message' (kind 'message', chat.js sendMessage) was
-- bound to nothing: any party could push 120/hour fake message
-- notices with an arbitrary body (contact lure bypassing the chat
-- contact guard) to the other side. Now the link must name a
-- conversation between sender and recipient holding a real text
-- message from the sender in the last hour (the M93 offer window;
-- the app notifies immediately after sending), and the notice
-- body must be a prefix of that message (the app sends the first
-- 120 characters) — so nothing can be attached that was not
-- already said in the chat. A repeated genuine message still
-- notifies each time; nothing here dedupes chat.
-- (b) Dispute-kind notices bypass recipient prefs and the blocked
-- check (M86 exemption for a real open dispute/opened return), and
-- the exact-template bodies (M92) could be re-sent 120/hour to a
-- person who blocked the sender. Identical sender + recipient +
-- link + title + body now dedupes for 24 hours (advisory lock
-- serialises concurrent repeats, like M93). The first genuine
-- notice always lands; a different dispute (different order/link,
-- or a new dispute/return opened after the last identical notice
-- on the same order — same category gives the same body) is not
-- blocked. Varying the body to dodge the dedupe fails the M92
-- exact-template binding instead.
-- ===========================================================================
create or replace function public.pm_m99_notice_binding_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_conv uuid;
  v_order uuid;
  v_last timestamptz;
begin
  if new.sender_id is null or public.pm_is_owner() then return new; end if;

  if new.kind = 'message' and new.title = 'New message' then
    if coalesce(new.link, '') !~ '^/chat/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'That notification does not match a real message.';
    end if;
    v_conv := substring(new.link from 7)::uuid;
    if not exists (
      select 1 from public.messages m
      join public.conversations c on c.id = m.conversation_id
      where m.conversation_id = v_conv
        and m.sender_id = new.sender_id
        and m.kind = 'text'
        and m.created_at > now() - interval '1 hour'
        and m.created_at <= now() + interval '5 minutes'
        and ((c.buyer_id = new.sender_id and c.seller_id = new.user_id)
          or (c.seller_id = new.sender_id and c.buyer_id = new.user_id))
        and coalesce(new.body, '') <> ''
        and left(btrim(m.body), char_length(new.body)) = new.body
    ) then
      raise exception 'That notification does not match a real message.';
    end if;
    return new;
  end if;

  if new.kind = 'dispute' then
    perform pg_advisory_xact_lock(727099,
      hashtext(new.sender_id::text || ':' || new.user_id::text
               || ':' || coalesce(new.link, '') || ':' || new.title
               || ':' || coalesce(new.body, '')));
    select max(n.created_at) into v_last
      from public.notifications n
     where n.user_id = new.user_id
       and n.sender_id = new.sender_id
       and n.kind = 'dispute'
       and n.title = new.title
       and n.link is not distinct from new.link
       and n.body is not distinct from new.body
       and n.created_at > now() - interval '24 hours';
    if v_last is not null then
      -- A genuinely new dispute/return on the same order since
      -- that notice is a different event, not a repeat.
      v_order := case when coalesce(new.link, '') ~ '^/order/[0-9a-f-]{36}$'
                      then substring(new.link from 8)::uuid end;
      if v_order is null
         or not (
           (new.title = 'A problem was reported' and exists (
              select 1 from public.disputes d
              where d.order_id = v_order
                and d.status in ('open', 'under_review')
                and d.created_at > v_last))
           or (new.title = 'Return opened' and exists (
              select 1 from public.orders o
              where o.id = v_order
                and coalesce(o.return_status, '') = 'opened'
                and o.return_opened_at > v_last))
         ) then
        raise exception 'That notification was already sent.';
      end if;
    end if;
    return new;
  end if;

  return new;
end $$;
revoke all on function public.pm_m99_notice_binding_guard() from public, anon, authenticated;
drop trigger if exists pm_m99_notice_binding_guard on public.notifications;
create trigger pm_m99_notice_binding_guard
  before insert on public.notifications
  for each row execute function public.pm_m99_notice_binding_guard();

-- ===========================================================================
-- MILESTONE 99 PART 2 — DRAFT ONLY, DO NOT RUN until Richard approves
-- the matching app code push first, then this SQL once separately
-- (deep check 2026-12-31). REQUIRES M82-M98 already live (M98 ran
-- once 2026-12-30 night). Never re-run M31-M98. Idempotent; whole
-- file one transaction. Money/fee % do not change (buyer 6%, cash
-- face-to-face free, service fee cap unchanged).
-- Run order: (1) Richard approves + pushes the matching app code,
-- (2) Richard approves this SQL, (3) run this whole file ONCE in
-- the Supabase SQL editor. Never re-run it.
-- Fixes:
--  (1) Contact guard: pidgin na/dey connectors, fidelity/wema/
--      sterling/ecobank bare handles, youtube/yt/twitch/linkedin/
--      github + channel pointers; honest neighbours (gtb junction,
--      opay pos, sewing threads, from imo) pass again.
--  (2) Seller @ID: @r1chardshop-style leet lookalikes and
--      @therealrichardshop blocked; exact @richardshop allowed.
--  (3) First verification insert validated like the form (school
--      list, student ID/email, name/country, country-currency).
--  (4) Referral code first-fill only while pending; referral
--      count only approved + unflagged.
--  (5) Seller @ID reservation cannot be renewed for ever by an
--      unverified account; claim-vs-reserve race locked.
--  (6) Reg-number squat release no longer deletes a REJECTED
--      student's signup profile / pending welcome bonus.
-- Each re-issued function below is the LATEST live body copied
-- verbatim, with only the M99-marked changes; the base milestone
-- is named in each section header.
-- ===========================================================================


-- ---------------------------------------------------------------------------
-- 1) Contact guard DB mirror.
-- Base: pm_m95_contact_extra = M98 section 6 body verbatim + M99
-- patterns; pm_m93_contact_extra = M93 body verbatim + M99 honest-
-- neighbour strips (the exemptions for opay pos / sewing threads /
-- from imo live in that older trigger, so it must change too or
-- the honest strings still block there).
-- Bypass strings that must BLOCK (app twin: contactGuard.js):
--   my ig na richard123 / handle na richardshop /
--   username na richard.opene / my number dey my bio /
--   contact dey bio / details dey for my profile /
--   number dey the photo / gmail na richard123 /
--   my mail na richardopene / carry am outside e go cheap /
--   move am outside, cheaper / fidelity richard123 /
--   wema richardopene / sterling richard123 / ecobank richard123 /
--   youtube richard123 / yt richard123 / yt: richardopene /
--   twitch richard123 / linkedin richardopene / github richard123 /
--   channel: richard123 / my channel is richardopene /
--   youtube channel: richard123 / channel na richard123
-- Honest strings that must PASS:
--   na new phone, e dey work well / battery dey last well /
--   my handle na leather, strong one / username na printed /
--   details dey here for description / gmail app dey my phone /
--   mail na new one / carry am outside school gate /
--   fidelity bank branch / sterling silver necklace /
--   high fidelity speaker / wema bank area / ecobank themed bag /
--   youtube video tutorial / youtube premium account /
--   twitch stream setup / linkedin profile picture frame /
--   github repo for school project / channel: news on the tv /
--   my channel is new / gtb area / meet for gtb junction /
--   gtb gate / gtb road / gtb street / opay pos available /
--   palmpay agent near gate / moniepoint pos /
--   threads for sewing / sewing threads available /
--   threads and needle set / seller from imo / imo, owerri based
-- ---------------------------------------------------------------------------

create or replace function public.pm_m95_contact_extra()
returns trigger language plpgsql security definer set search_path = public as $$
declare v text; h text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if tg_table_name = 'listings' then
    if tg_op = 'UPDATE'
       and NEW.title is not distinct from OLD.title
       and NEW.description is not distinct from OLD.description
       and NEW.swap_wants is not distinct from OLD.swap_wants
       and NEW.courier is not distinct from OLD.courier
       and NEW.state is not distinct from OLD.state
       and NEW.seller_label is not distinct from OLD.seller_label then
      return NEW;
    end if;
    v := coalesce(NEW.title,'') || ' ' || coalesce(NEW.description,'') || ' '
      || coalesce(NEW.swap_wants,'') || ' ' || coalesce(NEW.courier,'') || ' '
      || coalesce(NEW.state,'') || ' ' || coalesce(NEW.seller_label,'');
  elsif tg_table_name = 'swap_offers' then
    if tg_op = 'UPDATE'
       and NEW.offer_title is not distinct from OLD.offer_title
       and NEW.offer_description is not distinct from OLD.offer_description then
      return NEW;
    end if;
    v := coalesce(NEW.offer_title,'') || ' ' || coalesce(NEW.offer_description,'');
  elsif tg_table_name = 'ratings' then
    if tg_op = 'UPDATE' and NEW.comment is not distinct from OLD.comment then
      return NEW;
    end if;
    v := coalesce(NEW.comment,'');
  elsif tg_table_name = 'shipping_checkpoints' then
    if tg_op = 'UPDATE'
       and NEW.location is not distinct from OLD.location
       and NEW.note is not distinct from OLD.note then
      return NEW;
    end if;
    v := coalesce(NEW.location,'') || ' ' || coalesce(NEW.note,'');
  else
    return NEW;
  end if;
  v := lower(v);
  -- M99: honest place after GTB ('meet for gtb junction') is not
  -- an account name. Strip only that phrase; 'gtb <name>' below
  -- still blocks.
  v := regexp_replace(v, '\mgtb\s+(area|junction|gate|road|street)\M', ' ', 'g');
  for h in select (regexp_matches(v, '@[\w.]{4,}', 'g'))[1] loop
    if h <> '@pulsemarket' then
      raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
    end if;
  end loop;
  -- M97 mirror of app contactGuard: 'name dot shop', asking for
  -- the number/bank details without writing them.
  if v ~ '[\w-]+\s+dot\s+(shop|store|online|app)\M'
     or v ~ '(ask|dm|message|text|call)\s+(me\s+)?for\s+(my\s+)?(number|phone|bank details|account details|account number)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  if v ~ '[0-9][0-9 \-]{8,}[0-9]\s+(first ?bank|gtbank|gtb|gt|access( bank)?|union( bank)?|opay|palmpay|moniepoint|uba|zenith|kuda|fidelity|wema|sterling|ecobank)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  -- M98 mirror of app contactGuard additions (2026-12-30).
  -- Digit-bearing handles for new platforms so honest words pass
  -- ('messenger bag', 'icloud storage'); pointers need no digit.
  if v ~ '\m(messenger|proton|icloud)\s+(is\s+)?@?[\w.]*[0-9][\w.]*'
     or v ~ '[\w-]+\s*(\[\.\]|\(\.\)|\{\.\})\s*(com|net|org|ng|io|co|me|shop|store|online|app)\M'
     or v ~ '\me\s+mail\s+(is\s+)?@?[\w.]*[0-9]'
     or v ~ '\mbank transfer\s+(is\s+)?@?[\w.]*[0-9]'
     or v ~ '\m(bio|profile)( link)? has (my )?(number|phone|contact|details)\M'
     or v ~ '\m(see|check)\s+(my\s+)?page\s+for\s+(my\s+)?(number|phone|contact|handle|whatsapp)\M'
     or v ~ '\mdiscord\s*\.?\s*gg\M'
     or v ~ '\m([a-z]\s+){3,}[a-z]?\s*on\s+(instagram|ig|tiktok|telegram|discord|snapchat|facebook|twitter)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  -- 'account name <name>' / 'gtb <name>' / '<name> gtb', with the
  -- honest neighbours the app allows kept out by exclusion.
  if (v ~ '\maccount name\s+(is\s+)?[a-z][\w.]{2,}'
      and v !~ '\maccount name\s+(is\s+)?(printed|wrong|invalid|missing|here|on|in)\M')
     or (v ~ '\mgtb\s+(is\s+)?@?[a-z][\w.]{2,}'
      and v !~ '\mgtb\s+(is\s+)?@?(app|account|login|bank|themed|style|shirt|dress|bag|cap|hoodie|book|top)\M')
     or (v ~ '\m[a-z][\w.]{2,}\s+gtb\M'
      and v !~ '\m(transfer|pay|paid|send|sent|bank|my|the|to|via|using)\s+gtb\M') then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  -- M99 mirror additions: pidgin connectors (na/dey), more banks
  -- in the bare-handle rule, more platforms, channel pointers.
  -- na/dey are common words, so every pattern is anchored on a
  -- contact word on one side and a handle/place word on the
  -- other; honest pidgin ('na new phone', 'e dey work well',
  -- 'battery dey last') matches none of them. Honest neighbours
  -- are stripped first (same trick as gtb place above) so a
  -- listing holding both an honest phrase and a real bypass
  -- still blocks on the bypass.
  -- Channel pointers first: stripping 'youtube channel' as an
  -- honest neighbour below must not hide 'youtube channel: x'.
  v := regexp_replace(v, '\mchannel\s*[:@-]\s*@?(news|sport|sports|music|movie|movies|themed|style)\M', ' ', 'g');
  v := regexp_replace(v, '\m(my\s+)?channel\s+(is|na)\s+@?(news|sport|sports|music|movie|movies|themed|style|new|the|this)\M', ' ', 'g');
  if v ~ '\mchannel\s*[:@-]\s*@?[\w.]{2,}'
     or v ~ '\m(my\s+)?channel\s+(is|na)\s+@?[\w.]{3,}' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  v := regexp_replace(v, '\m(my\s+)?(handle|username|user name|ig|instagram)\s+na\s+@?(leather|strong|wooden|metal|plastic|broken|printed|print|new|the|this|that|for|very|here)\M', ' ', 'g');
  v := regexp_replace(v, '\m(my\s+)?(gmail|e-?mail|mail)\s+na\s+@?(app|account|login|broken|new|here|sent|received|the|this)\M', ' ', 'g');
  v := regexp_replace(v, '\m(fidelity|wema|sterling|ecobank)\s+(is\s+)?@?(app|account|login|bank|branch|themed|style|shirt|dress|bag|cap|hoodie|book|top|silver|speaker|audio|sound|area|junction|gate|road|street|pos|agent)\M', ' ', 'g');
  v := regexp_replace(v, '\m(youtube|yt|twitch|linkedin|github)\s*[:@-]\s*@?(tutorial|guide|themed|style|video|videos|channel|app|premium|music|stream|profile|job|jobs|repo|code|project|large|small|medium)\M', ' ', 'g');
  v := regexp_replace(v, '\m(youtube|twitch|linkedin|github)\s+(is\s+)?@?(video|videos|tutorial|guide|channel|app|premium|music|shorts|live|stream|themed|style|profile|job|jobs|page|repo|repository|code|project|actions|learning|prime|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|account|login)\M', ' ', 'g');
  if v ~ '\m(my\s+)?(handle|username|user name|ig|instagram)\s+na\s+@?[\w.]{3,}'
     or v ~ '\m(my\s+)?(number|phone|contact|details|handle)\s+dey\s+(for\s+)?(my\s+|the\s+)?(bio|profile|photo|picture)\M'
     or v ~ '\m(my\s+)?(gmail|e-?mail|mail)\s+na\s+@?[\w.+-]{3,}'
     or v ~ '\m(move|carry)\s+(am|it|this)\s+(go\s+)?outside\M[^.]{0,30}\m(cheap|cheaper|less|save|no fee|no fees|discount)\M'
     or v ~ '\m(fidelity|wema|sterling|ecobank)\s+(is\s+)?@?[a-z][\w.]{2,}'
     or v ~ '\m(youtube|yt|twitch|linkedin|github)\s*[:@-]\s*@?[\w.]{2,}'
     or v ~ '\m(youtube|twitch|linkedin|github)\s+(is\s+)?@?[a-z][\w.]{2,}'
     or v ~ '\myt\s+(is\s+)?@?[\w.]*[0-9][\w.]*' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_contact_extra() from public, anon, authenticated;

create or replace function public.pm_m93_contact_extra()
returns trigger language plpgsql security definer set search_path = public as $$
declare v text; v_handle text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if tg_table_name = 'listings' then
    if tg_op = 'UPDATE'
       and NEW.title is not distinct from OLD.title
       and NEW.description is not distinct from OLD.description
       and NEW.swap_wants is not distinct from OLD.swap_wants
       and NEW.courier is not distinct from OLD.courier
       and NEW.state is not distinct from OLD.state
       and NEW.seller_label is not distinct from OLD.seller_label then
      return NEW;
    end if;
    v := coalesce(NEW.title,'') || ' ' || coalesce(NEW.description,'') || ' '
      || coalesce(NEW.swap_wants,'') || ' ' || coalesce(NEW.courier,'') || ' '
      || coalesce(NEW.state,'') || ' ' || coalesce(NEW.seller_label,'');
  elsif tg_table_name = 'swap_offers' then
    if tg_op = 'UPDATE'
       and NEW.offer_title is not distinct from OLD.offer_title
       and NEW.offer_description is not distinct from OLD.offer_description then
      return NEW;
    end if;
    v := coalesce(NEW.offer_title,'') || ' ' || coalesce(NEW.offer_description,'');
  elsif tg_table_name = 'ratings' then
    v := coalesce(NEW.comment,'');
  elsif tg_table_name = 'shipping_checkpoints' then
    v := coalesce(NEW.location,'') || ' ' || coalesce(NEW.note,'');
  else
    return NEW;
  end if;
  v := lower(v);
  v := regexp_replace(v, '\m(check|see|view) (my )?bio for (size|measurements|sizes)\M', ' ', 'g');
  -- M99 honest neighbours stripped before the checks below:
  -- POS/agent talk, sewing threads, and Imo the place (from imo /
  -- imo, <place>). The app forms (imo <handle>, <handle> imo,
  -- threads <handle>, opay <handle>) still block below.
  v := regexp_replace(v, '\m(handle is leather|leather handle|bag handle|handle is broken|discord server|imo state|opay app|(opay|palmpay|moniepoint) (pos|agent)|threads for sewing|sewing threads|threads and needle|from imo)\M', ' ', 'g');
  v := regexp_replace(v, '\mimo,\s*', ' ', 'g');
  if v ~ '@[\w.]{4,}' and v !~ '@pulsemarket\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  if v ~ '\m(link|links) in (my )?(bio|profile)\M'
     or v ~ '\m(see|check) (my )?(bio|profile)\M'
     or v ~ '\m(bank|acct|account|transfer to|pay into|transfer)\M[^.]{0,20}[0-9][0-9 \-]{8,}[0-9]'
     or v ~ '\m(access|firstbank|first bank|gtbank|uba|zenith|opay|palmpay|moniepoint|kuda)\s*:?\s*[0-9][0-9 \-]{7,}[0-9]'
     or v ~ '\mwhatsappme\M'
     or v ~ '\mthreads\s*(is\s+|[:@-]\s*)?[a-z][\w.]{2,}'
     or v ~ '\m(my\s+)?handle\s+(at|is at)\s+@?[\w.]{3,}'
     or v ~ '\mfind\s+@?[\w.]{3,}\s+everywhere\M'
     or v ~ '\m(details|contact|number|phone|handle)\s+(is\s+)?in\s+(the\s+|my\s+)?(photo|picture|image)\M'
     or v ~ '\m(see|check)\s+(the\s+|my\s+)?(photo|picture|image)\s+for\s+(my\s+)?(details|contact|number|phone|handle)\M'
     or v ~ '\mpay\s+(me\s+)?direct\M[^.]{0,30}\m(save|cheaper|no fee|no fees|less|discount)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  for v_handle in
    select m[2] from regexp_matches(v,
      '\m(ig|instagram|insta|telegram|tiktok|snapchat|snap|whatsapp|whats app|tg|tt|wa|facebook|fb|twitter|discord|signal|imo|opay|palmpay|moniepoint|kuda|green one|chat app|bank app)\s+(?:is\s+)?@?([\w.]{3,})', 'g') as m
  loop
    if v_handle not in ('phone','case','cover','ring','light','themed','style','worthy',
        'dress','shirt','shoes','bag','watch','filter','print','green','blue','photo',
        'picture','video','song','music','dance','trend','challenge','account','page',
        'shop','seller','buyer','only','please','me','us','here','bird','logo','app',
        'tutorial','server','hoodie','cap','book','leggings','top','skirt','gown',
        'sneakers','login','guide','icon','frame') then
      raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
    end if;
  end loop;
  for v_handle in
    select m[1] from regexp_matches(v,
      '\mthreads\s*(?:is\s+|[:@-]\s*)?([a-z][\w.]{2,})', 'g') as m
  loop
    if v_handle not in ('sewing','kit','dress','shirt','bag','cap','top','skirt','gown') then
      raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
    end if;
  end loop;
  -- name-before-platform, product words after it still pass
  for v_handle in
    select m[3] from regexp_matches(v,
      '\m[\w.]{3,}\s+(discord|imo|opay)(\s+([\w.]{3,}))?', 'g') as m
  loop
    if coalesce(v_handle,'') not in ('server','state','app','hoodie','shirt','dress',
        'bag','cap','top','skirt','sneakers','themed','style') then
      raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
    end if;
  end loop;
  if v ~ '\msearch\s+@?[\w.]{3,}\s+everywhere\M'
     and v !~ '\msearch\s+(everywhere|for)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m93_contact_extra() from public, anon, authenticated;
drop trigger if exists pm_m93_contact_extra_listings on public.listings;
create trigger pm_m93_contact_extra_listings before insert or update on public.listings
  for each row execute function public.pm_m93_contact_extra();
drop trigger if exists pm_m93_contact_extra_swap on public.swap_offers;
create trigger pm_m93_contact_extra_swap before insert or update on public.swap_offers
  for each row execute function public.pm_m93_contact_extra();
drop trigger if exists pm_m93_contact_extra_ratings on public.ratings;
create trigger pm_m93_contact_extra_ratings before insert or update of comment on public.ratings
  for each row execute function public.pm_m93_contact_extra();
drop trigger if exists pm_m93_contact_extra_checkpoints on public.shipping_checkpoints;
create trigger pm_m93_contact_extra_checkpoints before insert on public.shipping_checkpoints
  for each row execute function public.pm_m93_contact_extra();


-- ---------------------------------------------------------------------------
-- 2) Seller @ID leet lookalikes of @richardshop.
-- Base: pm_m92_handle_reserved = M98 section 5 body verbatim;
-- pm_seller_handle_problem = M92 body verbatim (latest definition
-- of that function; M93-M98 only re-issued the reserved test).
-- The richardshop exemption used to compare the FOLDED handle, so
-- @r1chardshop and @richardsh0p folded to richardshop and passed.
-- Now the exemption is the exact raw handle only, checked before
-- the folds, and any ID containing richardshop
-- (@therealrichardshop, @richardshop1, @my_richardshop) blocks.
-- Exact @richardshop stays allowed, as in the app.
-- ---------------------------------------------------------------------------

create or replace function public.pm_m92_handle_reserved(p_handle text)
returns boolean language plpgsql immutable set search_path = public as $$
declare v_squashed text; v_notrail text;
begin
  v_squashed := replace(p_handle, '_', '');
  v_notrail := regexp_replace(v_squashed, '[0-9]+$', '');
  return v_squashed ~ '(^admin|admin$)|escrow|wallet|security|moderator|administrator|helpdesk|helpcenter|customerservice|supportdesk'
     or v_squashed ~ '[0-9]{10,}'
     -- M96: 10+ digits anywhere, even split by a letter (@0803a1234567).
     or length(regexp_replace(v_squashed, '[^0-9]', '', 'g')) >= 10
     -- M96: staff/team impersonation (@theteamshop, @realstaff, @mystaff).
     or (v_notrail ~ '^(the|real|my|official)?(team|staff|admin|support|help|owner|system|mod|rio|richard)(shop|store|ng|pm|official|team|support)?$') -- M99: exact @richardshop is exempted in pm_seller_handle_problem by RAW handle only, so a leet fold landing here still blocks
     or v_notrail in ('pulse','pmteam','marketpulse','securewallet','seller','buyer','root','moderator','administrator')
     or p_handle in (
      'admin','administrator','support','official','pulsemarket','pulsehub',
      'pulse_market','pulse_hub','team','staff','moderator','mod','help',
      'verified','trusted','topseller','top_seller','seller','buyer','system',
      'security','payments','payment','wallet','escrow','refund','whatsapp',
      'telegram','instagram','tiktok','facebook','gmail','yahoo','outlook',
      'hotmail','root','owner','rio','richard')
     or v_squashed in ('admin','team','staff','owner','system','security','escrow','wallet','payment','payments','refund','help','mod','rio','richard','facebook')
     or v_squashed ~ 'pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|facebook|gmail|yahoo|outlook|hotmail'
     or v_squashed ~ '^(theadmin|admin[0-9]+|theteam|thestaff|theowner)$'
     or p_handle ~ '(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|rio|richard)(ng|s|official|team|support)?[0-9]*($|_)'
     or v_notrail ~ '^(team|staff|owner|system|help|payment|payments|refund|mod)(pm|rio|richard|only|me|ng|official|team|support|desk|center|centre)$'
     or v_notrail ~ '^pm(team|staff|owner|system|help|payment|payments|refund|mod|rio|richard)$'
     or v_notrail ~ '^(rio|richard)(pm|team|staff|owner|official|support)$'
     or v_notrail ~ '^pm(team|staff|owner|support|official|help)(ng|s)?$'
     or v_notrail ~ '^(pulse|pm)(ng|team|staff|owner|support|official|help|shop|store)$'
     or v_notrail ~ '^(team|staff|rio|payment|payments|escrow|wallet|refund|support|official)(shop|store|ng)$'
     or v_notrail ~ '^(help|team|seller|support|official|real|the)?(market|pm)(help|team|support|official|real)?$'
     or v_notrail ~ '^(seller|help|support)(team|desk)$'
     or v_notrail ~ '^(the)?(richard|rio)(real|official)?$'
     -- M98 mirror of app fix: @richardshop lookalikes and
     -- team-sounding IDs blocked; exact @richardshop stays allowed
     -- (callers also test the digit-stripped base, so the exact
     -- handle is exempted by name here, not by v_notrail).
     or v_notrail ~ '^richard(shop(ng|s|team)?|help)$'
     -- M99: any ID containing richardshop (@therealrichardshop,
     -- @richardshop1, @my_richardshop) is a lookalike; the exact
     -- @richardshop never reaches here (raw-exact exemption in
     -- pm_seller_handle_problem).
     or v_squashed like '%richardshop%'
     or v_notrail in ('pmshopng','careteam','customercare','servicecenter',
        'servicecentre','servicedesk','trustandsafety','fraudteam',
        'disputeteam','resolutionteam');
end $$;
revoke all on function public.pm_m92_handle_reserved(text) from public;
grant execute on function public.pm_m92_handle_reserved(text) to anon, authenticated;

create or replace function public.pm_seller_handle_problem(p_handle text)
returns text language plpgsql immutable set search_path = public as $$
declare v_handle text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if v_handle !~ '^[a-z0-9_]{3,24}$' then
    return 'Use 3 to 24 letters, numbers or _ only.';
  end if;
  -- M99: the example ID @richardshop stays allowed, but ONLY the
  -- exact raw handle. Before, the exemption compared the folded
  -- handle, so @r1chardshop / @richardsh0p folded to richardshop
  -- and walked past. Every other handle runs the full reserved
  -- test on raw + both leet folds below.
  if v_handle = 'richardshop' then
    return null;
  end if;
  if v_handle ~ '^[0-9_]+$'
     or replace(v_handle,'_','') ~ '((0|234)[789][01][0-9]{8}|[789][01][0-9]{8})' then
    return 'Seller ID cannot look like a phone number.';
  end if;
  -- M92 leet folds: 0->o 3->e 4->a 5->s 6->g 7->t 8->b, 1->i/l;
  -- also on the trailing-digit-stripped base (@r1chard1, @adm1n1).
  if public.pm_m92_handle_reserved(v_handle)
     or public.pm_m92_handle_reserved(regexp_replace(v_handle, '[0-9]+$', ''))
     or public.pm_m92_handle_reserved(translate(v_handle, '01345678', 'oieastgb'))
     or public.pm_m92_handle_reserved(translate(v_handle, '01345678', 'oleastgb'))
     or public.pm_m92_handle_reserved(translate(regexp_replace(v_handle, '[0-9]+$', ''), '01345678', 'oieastgb'))
     or public.pm_m92_handle_reserved(translate(regexp_replace(v_handle, '[0-9]+$', ''), '01345678', 'oleastgb')) then
    return 'That Seller ID is reserved or looks like PulseMarket.';
  end if;
  return null;
end $$;


-- ---------------------------------------------------------------------------
-- 3) First verification insert validated like the form.
-- New small trigger (the M25 insert trigger is left untouched).
-- Rules mirror the app first submit exactly, never stricter:
-- Verify.jsx (student ID 2-50, university from the list, student
-- email optional + format + 120 max; ordinary name 2-100, country
-- from the list) and listings.js saveVerificationRow (student =
-- Nigeria/NGN, ordinary currency = the country's currency).
-- The university list (20) and country-to-currency list (199) live
-- only in the app (src/lib/data.js), so both are embedded here
-- verbatim; if the app lists change, this file must change too.
-- Control characters are refused in every text field (an honest
-- form entry never carries them). The resubmit-only extra rules
-- (a letter in the name, 2+ letters/digits in the student ID) are
-- NOT copied: the first-submit form does not ask them, so adding
-- them here would break honest signups the form accepted.
-- ---------------------------------------------------------------------------
create or replace function public.pm_m99_country_currency(p_country text)
returns text language sql immutable set search_path = public as $$
  select currency from (values
      ('Afghanistan','AFN'), ('Albania','ALL'), ('Algeria','DZD'), ('Andorra','EUR'),
      ('Angola','AOA'), ('Antigua and Barbuda','XCD'), ('Argentina','ARS'), ('Armenia','AMD'),
      ('Aruba','AWG'), ('Australia','AUD'), ('Austria','EUR'), ('Azerbaijan','AZN'),
      ('Bahamas','BSD'), ('Bahrain','BHD'), ('Bangladesh','BDT'), ('Barbados','BBD'),
      ('Belarus','BYN'), ('Belgium','EUR'), ('Belize','BZD'), ('Benin','XOF'),
      ('Bhutan','BTN'), ('Bolivia','BOB'), ('Bosnia and Herzegovina','BAM'), ('Botswana','BWP'),
      ('Brazil','BRL'), ('Brunei','BND'), ('Bulgaria','BGN'), ('Burkina Faso','XOF'),
      ('Burundi','BIF'), ('Cabo Verde','CVE'), ('Cambodia','KHR'), ('Cameroon','XAF'),
      ('Canada','CAD'), ('Cayman Islands','KYD'), ('Central African Republic','XAF'), ('Chad','XAF'),
      ('Chile','CLP'), ('China','CNY'), ('Colombia','COP'), ('Comoros','KMF'),
      ('Congo','XAF'), ('Costa Rica','CRC'), ('Croatia','EUR'), ('Cuba','CUP'),
      ('Cyprus','EUR'), ('Czech Republic','CZK'), ('Côte d''Ivoire','XOF'), ('DR Congo','CDF'),
      ('Denmark','DKK'), ('Djibouti','DJF'), ('Dominica','XCD'), ('Dominican Republic','DOP'),
      ('Ecuador','USD'), ('Egypt','EGP'), ('El Salvador','USD'), ('Equatorial Guinea','XAF'),
      ('Eritrea','ERN'), ('Estonia','EUR'), ('Eswatini','SZL'), ('Ethiopia','ETB'),
      ('Fiji','FJD'), ('Finland','EUR'), ('France','EUR'), ('Gabon','XAF'),
      ('Gambia','GMD'), ('Georgia','GEL'), ('Germany','EUR'), ('Ghana','GHS'),
      ('Greece','EUR'), ('Grenada','XCD'), ('Guinea','GNF'), ('Guinea-Bissau','XOF'),
      ('Guyana','GYD'), ('Haiti','HTG'), ('Honduras','HNL'), ('Hong Kong','HKD'),
      ('Hungary','HUF'), ('Iceland','ISK'), ('India','INR'), ('Indonesia','IDR'),
      ('Iran','IRR'), ('Iraq','IQD'), ('Ireland','EUR'), ('Israel','ILS'),
      ('Italy','EUR'), ('Jamaica','JMD'), ('Japan','JPY'), ('Jordan','JOD'),
      ('Kazakhstan','KZT'), ('Kenya','KES'), ('Kiribati','AUD'), ('Kosovo','EUR'),
      ('Kuwait','KWD'), ('Kyrgyzstan','KGS'), ('Laos','LAK'), ('Latvia','EUR'),
      ('Lebanon','LBP'), ('Lesotho','LSL'), ('Liberia','LRD'), ('Libya','LYD'),
      ('Liechtenstein','CHF'), ('Lithuania','EUR'), ('Luxembourg','EUR'), ('Macau','MOP'),
      ('Madagascar','MGA'), ('Malawi','MWK'), ('Malaysia','MYR'), ('Maldives','MVR'),
      ('Mali','XOF'), ('Malta','EUR'), ('Marshall Islands','USD'), ('Mauritania','MRU'),
      ('Mauritius','MUR'), ('Mexico','MXN'), ('Micronesia','USD'), ('Moldova','MDL'),
      ('Monaco','EUR'), ('Mongolia','MNT'), ('Montenegro','EUR'), ('Morocco','MAD'),
      ('Mozambique','MZN'), ('Myanmar','MMK'), ('Namibia','NAD'), ('Nauru','AUD'),
      ('Nepal','NPR'), ('Netherlands','EUR'), ('New Zealand','NZD'), ('Nicaragua','NIO'),
      ('Niger','XOF'), ('Nigeria','NGN'), ('North Macedonia','MKD'), ('Norway','NOK'),
      ('Oman','OMR'), ('Pakistan','PKR'), ('Palau','USD'), ('Palestine','ILS'),
      ('Panama','PAB'), ('Papua New Guinea','PGK'), ('Paraguay','PYG'), ('Peru','PEN'),
      ('Philippines','PHP'), ('Poland','PLN'), ('Portugal','EUR'), ('Qatar','QAR'),
      ('Romania','RON'), ('Russia','RUB'), ('Rwanda','RWF'), ('Saint Kitts and Nevis','XCD'),
      ('Saint Lucia','XCD'), ('Saint Vincent and the Grenadines','XCD'), ('Samoa','WST'), ('San Marino','EUR'),
      ('Saudi Arabia','SAR'), ('Senegal','XOF'), ('Serbia','RSD'), ('Seychelles','SCR'),
      ('Sierra Leone','SLE'), ('Singapore','SGD'), ('Slovakia','EUR'), ('Slovenia','EUR'),
      ('Solomon Islands','SBD'), ('Somalia','SOS'), ('South Africa','ZAR'), ('South Korea','KRW'),
      ('South Sudan','SSP'), ('Spain','EUR'), ('Sri Lanka','LKR'), ('Sudan','SDG'),
      ('Suriname','SRD'), ('Sweden','SEK'), ('Switzerland','CHF'), ('Syria','SYP'),
      ('São Tomé and Príncipe','STN'), ('Taiwan','TWD'), ('Tajikistan','TJS'), ('Tanzania','TZS'),
      ('Thailand','THB'), ('Timor-Leste','USD'), ('Togo','XOF'), ('Tonga','TOP'),
      ('Trinidad and Tobago','TTD'), ('Tunisia','TND'), ('Turkmenistan','TMT'), ('Tuvalu','AUD'),
      ('Türkiye','TRY'), ('Uganda','UGX'), ('Ukraine','UAH'), ('United Arab Emirates','AED'),
      ('United Kingdom','GBP'), ('United States','USD'), ('Uruguay','UYU'), ('Uzbekistan','UZS'),
      ('Vanuatu','VUV'), ('Vatican City','EUR'), ('Venezuela','VES'), ('Vietnam','VND'),
      ('Yemen','YER'), ('Zambia','ZMW'), ('Zimbabwe','ZWL')
  ) as t(country, currency) where country = p_country;
$$;
revoke all on function public.pm_m99_country_currency(text) from public, anon, authenticated;

create or replace function public.pm_m99_verification_insert_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_currency text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  -- Control characters in any identity field.
  if coalesce(NEW.university,'') ~ '[[:cntrl:]]'
     or coalesce(NEW.student_id,'') ~ '[[:cntrl:]]'
     or coalesce(NEW.student_email,'') ~ '[[:cntrl:]]'
     or coalesce(NEW.full_name,'') ~ '[[:cntrl:]]'
     or coalesce(NEW.country,'') ~ '[[:cntrl:]]' then
    raise exception 'Check your details and try again.';
  end if;
  -- Student email, when given, must look like an email (both types:
  -- the app only sends it for students, null for ordinary).
  if nullif(btrim(coalesce(NEW.student_email,'')),'') is not null
     and (char_length(btrim(NEW.student_email)) > 120
          or btrim(NEW.student_email) !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$') then
    raise exception 'That student email does not look right — check it and try again.';
  end if;
  -- Full name, when given, 2-100 characters (ordinary requires it;
  -- the M25 insert trigger already refuses a blank ordinary name).
  if NEW.full_name is not null
     and char_length(btrim(NEW.full_name)) not between 2 and 100 then
    raise exception 'Enter your full name (2-100 characters).';
  end if;
  if coalesce(NEW.account_type, 'student') = 'ordinary' then
    -- Country from the app list, currency the country's own.
    v_currency := public.pm_m99_country_currency(btrim(coalesce(NEW.country,'')));
    if v_currency is null then
      raise exception 'Choose your country from the list.';
    end if;
    if coalesce(NEW.currency,'') <> v_currency then
      raise exception 'That currency does not match your country.';
    end if;
  else
    -- Student: university from the app list, student ID 2-50,
    -- Nigeria + NGN (country may be null on an old client; the
    -- app always sends Nigeria).
    if btrim(coalesce(NEW.university,'')) not in (
        'University of Port Harcourt',
        'University of Lagos',
        'University of Ibadan',
        'Obafemi Awolowo University',
        'University of Nigeria, Nsukka',
        'Ahmadu Bello University',
        'University of Benin',
        'University of Ilorin',
        'Lagos State University',
        'Federal University of Technology, Akure',
        'Federal University of Technology, Owerri',
        'Federal University of Technology, Minna',
        'Nnamdi Azikiwe University',
        'University of Calabar',
        'University of Jos',
        'Bayero University Kano',
        'Rivers State University',
        'Delta State University',
        'Enugu State University of Science and Technology',
        'Covenant University') then
      raise exception 'Choose your university from the list.';
    end if;
    if char_length(btrim(coalesce(NEW.student_id,''))) not between 2 and 50 then
      raise exception 'Enter your student ID / matric number (2-50 characters).';
    end if;
    if coalesce(nullif(btrim(coalesce(NEW.country,'')),''), 'Nigeria') <> 'Nigeria'
       or coalesce(NEW.currency,'NGN') <> 'NGN' then
      raise exception 'Student verification is Nigeria / NGN.';
    end if;
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m99_verification_insert_check() from public, anon, authenticated;
drop trigger if exists pm_m99_verification_insert_check on public.verifications;
create trigger pm_m99_verification_insert_check
  before insert on public.verifications
  for each row execute function public.pm_m99_verification_insert_check();


-- ---------------------------------------------------------------------------
-- 4) Referrals: first-fill only while pending + honest count.
-- Base: count_referrals = M20 section 7 body verbatim (latest
-- definition) + the approved/unflagged filter. The first-fill
-- gate is a new small trigger; the M98 update validator (format,
-- self-referral, no-change-after-fill) is left untouched. The app
-- sets referred_by in a separate update right after the insert,
-- while the row is 'pending review', so the honest flow passes.
-- Verification statuses are exactly 'pending review' / 'approved'
-- / 'rejected' (M25 insert + review RPC).
-- ---------------------------------------------------------------------------

create or replace function public.count_referrals(p_code text)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_own text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to see your referrals.';
  end if;
  select invite_code into v_own
    from public.verifications
    where user_id = auth.uid();
  if v_own is null then
    return 0;
  end if;
  if p_code is not null and p_code <> v_own then
    raise exception 'You can only count referrals for your own invite code.';
  end if;
  return (
    select count(*)::integer
    from public.verifications
    where referred_by = v_own
      -- M99: only approved, unflagged referrals count. A pending
      -- or rejected row (or a flagged account) must not inflate
      -- the count the inviter sees.
      and status = 'approved'
      and not coalesce(flagged, false)
  );
end;
$$;
revoke all on function public.count_referrals(text) from public;
grant execute on function public.count_referrals(text) to authenticated;

create or replace function public.pm_m99_referred_by_pending_only()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  -- First fill of referred_by (empty -> a code) only while the
  -- verification is still pending review. After approval or
  -- rejection the referral can no longer be attached, so an
  -- approved account cannot be claimed as someone's referral
  -- after the fact.
  if nullif(btrim(coalesce(OLD.referred_by,'')),'') is null
     and nullif(btrim(coalesce(NEW.referred_by,'')),'') is not null
     and OLD.status <> 'pending review' then
    raise exception 'A referral can only be recorded while verification is pending review.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m99_referred_by_pending_only() from public, anon, authenticated;
drop trigger if exists pm_m99_referred_by_pending_only on public.verifications;
create trigger pm_m99_referred_by_pending_only
  before update on public.verifications
  for each row execute function public.pm_m99_referred_by_pending_only();


-- ---------------------------------------------------------------------------
-- 5) Seller @ID reservation renewal cap + claim/reserve race.
-- Base: both validators = M90 bodies verbatim (latest definitions)
-- + M99 changes. Renewal: see the marked block in the request
-- validator (60-day total cap while unverified, fresh 30 days
-- once verification is pending/approved, never an exception).
-- Race: both validators take the same advisory lock on the handle
-- before their cross-table checks, so a claim and a reservation
-- for one handle serialise and the second one sees the first
-- one's committed row and is refused. The lock is transaction-
-- scoped and re-entrant, so the activation path (reserve, then
-- the after-trigger inserts the claim in the same transaction)
-- does not deadlock against itself.
-- ---------------------------------------------------------------------------

create or replace function public.pm_validate_seller_handle()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_problem text;
  v_status text;
  v_flagged boolean;
begin
  NEW.handle := lower(regexp_replace(btrim(coalesce(NEW.handle, '')), '^@+', ''));
  v_problem := public.pm_seller_handle_problem(NEW.handle);
  if v_problem is not null then raise exception '%', v_problem; end if;
  -- M99: serialise claim vs reserve on the same handle. Without
  -- this, a claim and a reservation for one handle could both
  -- pass their cross-table checks on stale reads and both commit.
  perform pg_advisory_xact_lock(hashtextextended('pm_handle:' || NEW.handle, 0));

  -- Only an approved, unflagged verified account can claim/change.
  select status, flagged into v_status, v_flagged
    from public.verifications where user_id = NEW.user_id;
  if v_status is distinct from 'approved' or coalesce(v_flagged, false) then
    raise exception 'Only verified sellers can claim a Seller ID.';
  end if;

  -- M90: pending reservation cannot be stolen; freed handle cools down.
  if exists (select 1 from public.seller_handle_requests r
             where r.handle = NEW.handle and r.user_id <> NEW.user_id
               and r.expires_at > now()) then
    raise exception 'That Seller ID is reserved for another seller.';
  end if;
  if exists (select 1 from public.seller_handle_cooldown c
             where c.handle = NEW.handle and c.user_id <> NEW.user_id
               and c.freed_at > now() - interval '30 days') then
    raise exception 'That Seller ID was recently used — choose another for now.';
  end if;
  if tg_op = 'INSERT' then
    NEW.created_at := now();
    NEW.updated_at := now();
  else
    if NEW.user_id is distinct from OLD.user_id then
      raise exception 'Seller ID cannot move to another account.';
    end if;
    -- Slow impersonation churn: one change every 7 days.
    if NEW.handle is distinct from OLD.handle
       and OLD.updated_at > now() - interval '7 days' then
      raise exception 'You can change your Seller ID again after 7 days.';
    end if;
    if NEW.handle is distinct from OLD.handle then
      insert into public.seller_handle_cooldown(handle, user_id, freed_at)
      values (OLD.handle, OLD.user_id, now())
      on conflict (handle) do update set user_id=excluded.user_id, freed_at=now();
    end if;
    NEW.created_at := OLD.created_at;
    NEW.updated_at := case when NEW.handle is distinct from OLD.handle
      then now() else OLD.updated_at end;
  end if;
  return NEW;
end $$;

create or replace function public.pm_validate_seller_handle_request()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_problem text;
begin
  NEW.handle := lower(regexp_replace(btrim(coalesce(NEW.handle, '')), '^@+', ''));
  v_problem := public.pm_seller_handle_problem(NEW.handle);
  if v_problem is not null then raise exception '%', v_problem; end if;
  -- M99: same handle lock as the claim validator (see there).
  perform pg_advisory_xact_lock(hashtextextended('pm_handle:' || NEW.handle, 0));
  if tg_op = 'UPDATE' and NEW.user_id is distinct from OLD.user_id then
    raise exception 'Seller ID cannot move to another account.';
  end if;
  if exists (select 1 from public.seller_handles
             where handle = NEW.handle and user_id <> NEW.user_id) then
    raise exception 'That Seller ID is already taken.';
  end if;
  if exists (select 1 from public.seller_handles where user_id = NEW.user_id) then
    raise exception 'You already have a Seller ID — change it from your profile instead of reserving another.';
  end if;
  if exists (select 1 from public.seller_handle_cooldown c
             where c.handle = NEW.handle and c.user_id <> NEW.user_id
               and c.freed_at > now() - interval '30 days') then
    raise exception 'That Seller ID was recently used — choose another for now.';
  end if;
  delete from public.seller_handle_requests
   where handle = NEW.handle and user_id <> NEW.user_id and expires_at <= now();
  if exists (select 1 from public.seller_handle_requests
             where handle = NEW.handle and user_id <> NEW.user_id
               and expires_at > now()) then
    raise exception 'That Seller ID is already reserved.';
  end if;
  if tg_op = 'INSERT' then
    NEW.created_at := now();
    NEW.expires_at := now() + interval '30 days';
  elsif OLD.expires_at <= now() then
    -- 2026-12-24: re-request after expiry is a FRESH reservation
    -- (was: told "reserved" with expiry already past, anyone could
    -- take it and verification activation never fired).
    -- M99: but an account with no verification in flight must not
    -- renew for ever, 30 days at a time, squatting the ID with no
    -- intention to verify. With a pending/approved verification
    -- the fresh 30 days stands (the ID activates on approval).
    -- Without one, total life stays capped at 60 days from the
    -- FIRST reservation: created_at is kept, and once the cap has
    -- passed the expiry stays in the past, so the handle is free
    -- for others. No exception is raised, so the honest verify /
    -- resubmit flow (which reserves before submitting) is never
    -- blocked by this; the seller can claim the ID from Profile
    -- after approval if it is still free.
    if exists (select 1 from public.verifications
               where user_id = NEW.user_id
                 and status in ('pending review', 'approved')) then
      NEW.created_at := now();
      NEW.expires_at := now() + interval '30 days';
    else
      NEW.created_at := OLD.created_at;
      NEW.expires_at := least(now() + interval '30 days',
                              OLD.created_at + interval '60 days');
    end if;
  else
    NEW.created_at := OLD.created_at;
    -- Toggling handles must not squat forever: total reservation
    -- life is capped at 60 days from the first reservation.
    NEW.expires_at := case when NEW.handle is distinct from OLD.handle
      then least(now() + interval '30 days', OLD.created_at + interval '60 days')
      else OLD.expires_at end;
  end if;
  NEW.updated_at := now();
  return NEW;
end $$;


-- ---------------------------------------------------------------------------
-- 6) Reg-number squat release protects rejected students.
-- Base: save_signup_profile = M93 body verbatim + M99 change in
-- the two release deletes. Before, a student whose verification
-- was REJECTED counted as a squatter: another account claiming
-- the same university + reg number after 7 days deleted the
-- rejected student's signup profile and pending welcome bonus,
-- breaking their resubmit. Now any verification row at all
-- (pending, approved or rejected) protects both. The release
-- still works against an account that never submitted
-- verification, which is the squat it was built for.
-- ---------------------------------------------------------------------------

create or replace function public.save_signup_profile(
  p_full_name text, p_university text, p_age int, p_level text, p_university_id text, p_department text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  -- M93: mirror the app checks server-side. Table checks alone let
  -- punctuation-only university/reg values (normalising to empty)
  -- squat the unique reg slot and returned raw check errors.
  if char_length(btrim(coalesce(p_full_name,''))) not between 2 and 100
     or btrim(coalesce(p_full_name,'')) !~ '[[:alpha:]]'
     or char_length(btrim(coalesce(p_university,''))) not between 2 and 160
     or char_length(regexp_replace(lower(coalesce(p_university,'')), '[^a-z0-9]', '', 'g')) < 2
     or p_age is null or p_age not between 16 and 100
     or coalesce(p_level,'') not in ('100 level','200 level','300 level','400 level','500 level','600 level','Postgraduate','Other')
     or char_length(btrim(coalesce(p_university_id,''))) not between 3 and 60
     or char_length(regexp_replace(lower(coalesce(p_university_id,'')), '[^a-z0-9]', '', 'g')) < 3
     or char_length(btrim(coalesce(p_department,''))) not between 2 and 120
     or btrim(coalesce(p_department,'')) !~ '[[:alpha:]]'
     or coalesce(p_full_name,'') ~ '[[:cntrl:]]'
     or coalesce(p_university,'') ~ '[[:cntrl:]]'
     or coalesce(p_university_id,'') ~ '[[:cntrl:]]'
     or coalesce(p_department,'') ~ '[[:cntrl:]]' then
    raise exception 'Check your student details and try again.';
  end if;
  -- Night check 2026-12-17: serialise vs approval grant trigger —
  -- without this lock both could miss and strand bonus pending.
  perform 1 from public.verifications where user_id = auth.uid() for update;
  -- Approved with no profile on file: no backwards claim (reg squat /
  -- later re-approve grant). Profile must predate approval.
  if exists (select 1 from public.verifications
              where user_id = auth.uid() and status = 'approved')
     and not exists (select 1 from public.student_signup_profiles where user_id = auth.uid()) then
    -- Night check 2026-12-18: was silent return; app then deleted
    -- the saved answers from auth metadata believing they stored.
    raise exception 'Signup profile not saved: account already approved.';
  end if;
  -- Frozen once verification is submitted (pending or approved) and a
  -- profile exists: attested answers cannot be rewritten mid-review.
  if exists (select 1 from public.verifications
              where user_id = auth.uid() and status in ('approved','pending review'))
     and exists (select 1 from public.student_signup_profiles where user_id = auth.uid()) then
    raise exception 'Signup profile not saved: answers are frozen once verification is submitted.';
  end if;
  -- Morning check 2026-12-18: a reg number squatted by an account
  -- that never submitted verification (7+ days, no pending/approved
  -- row) is released so the real student is not locked out forever.
  delete from public.welcome_bonuses b
   using public.student_signup_profiles e
   where b.user_id = e.user_id and b.boost_status = 'pending'
     and e.user_id <> auth.uid()
     and regexp_replace(lower(e.university), '[^a-z0-9]', '', 'g')
           = regexp_replace(lower(btrim(p_university)), '[^a-z0-9]', '', 'g')
     and regexp_replace(lower(e.university_id), '[^a-z0-9]', '', 'g')
           = regexp_replace(lower(btrim(p_university_id)), '[^a-z0-9]', '', 'g')
     and e.created_at < now() - interval '7 days'
     -- M99: ANY verification row protects the profile/bonus, not
     -- only pending/approved. A rejected student keeps their
     -- signup answers and pending bonus for the resubmit; before,
     -- another account claiming the same reg number after 7 days
     -- deleted both.
     and not exists (select 1 from public.verifications v
                      where v.user_id = e.user_id);
  delete from public.student_signup_profiles e
   where e.user_id <> auth.uid()
     and regexp_replace(lower(e.university), '[^a-z0-9]', '', 'g')
           = regexp_replace(lower(btrim(p_university)), '[^a-z0-9]', '', 'g')
     and regexp_replace(lower(e.university_id), '[^a-z0-9]', '', 'g')
           = regexp_replace(lower(btrim(p_university_id)), '[^a-z0-9]', '', 'g')
     and e.created_at < now() - interval '7 days'
     -- M99: ANY verification row protects the profile/bonus, not
     -- only pending/approved. A rejected student keeps their
     -- signup answers and pending bonus for the resubmit; before,
     -- another account claiming the same reg number after 7 days
     -- deleted both.
     and not exists (select 1 from public.verifications v
                      where v.user_id = e.user_id);
  begin
  insert into public.student_signup_profiles
    (user_id, full_name, university, age, level, university_id, department)
  values (auth.uid(), btrim(p_full_name), btrim(p_university), p_age, p_level,
          btrim(p_university_id), btrim(p_department))
  on conflict (user_id) do update set
    full_name = excluded.full_name, university = excluded.university,
    age = excluded.age, level = excluded.level,
    university_id = excluded.university_id, department = excluded.department,
    age_attested_at = now(), updated_at = now();
  exception when unique_violation then
    raise exception 'That reg number is already in use at that university — contact support if it is yours.';
  end;
  if exists (select 1 from public.verifications
              where user_id = auth.uid() and status = 'approved'
                and coalesce(account_type,'student') = 'student') then
    -- Approval raced this save: a pending bonus means the profile was
    -- promised before approval, so grant it; no row = no claim.
    update public.welcome_bonuses set boost_status = 'available', granted_at = now()
     where user_id = auth.uid() and boost_status = 'pending';
  else
    insert into public.welcome_bonuses (user_id) values (auth.uid())
    on conflict (user_id) do nothing;
  end if;
end $$;
revoke execute on function public.save_signup_profile(text,text,int,text,text,text) from public, anon;
grant execute on function public.save_signup_profile(text,text,int,text,text,text) to authenticated;

-- ===========================================================================
-- MILESTONE 99, PART 3 — DRAFT ONLY, DO NOT RUN. Richard approves the
-- code push first, then this SQL once separately. REQUIRES M82-M98
-- already live (M98 ran 2026-12-30 night). Never re-run M31-M98.
-- Idempotent; whole file one transaction.
-- Run order: (1) Richard approves + pushes any matching app code,
-- (2) Richard approves this SQL, (3) run this whole file ONCE in the
-- Supabase SQL editor. Never re-run it.
-- Money/fee % do NOT change: buyer 6% service fee, cash face-to-face
-- free, GIG carrier + 5% handling. Section 7 only makes the known-
-- route shipping fee EXACTLY carrier + round(carrier*0.05) at insert
-- (was >=, so a buyer could overpay shipping into the carrier pot);
-- the team re-price RPC (set_confirmed_shipping_fee, M90) is an
-- UPDATE before hold and is untouched, so the team can still adjust.
-- Every re-issued function below is the LATEST live definition copied
-- verbatim with only the marked M99 change; base milestone cited per
-- section. New small triggers are preferred where safer.
-- Richard's calls NOT taken here: no handoff-code expiry (section 8),
-- no deadline invented for unpriced-shipping reservations (section 10
-- note only).
-- ===========================================================================

-- 1) clear_gig_direct_pay: refuse while frozen / dispute open.
-- Base: milestone-91.sql section 2 (latest). One added check.
create or replace function public.clear_gig_direct_pay(p_order_id uuid)
returns public.orders language plpgsql security definer set search_path=public as $$
declare o public.orders;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null then raise exception 'Order not found.'; end if;
  if not (public.pm_is_owner() or o.seller_id = auth.uid()) then
    raise exception 'Only the seller or the PulseMarket team can undo a GIG drop-off.'; end if;
  if not coalesce(o.gig_direct_pay,false) then return o; end if;
  if o.status not in ('held','paid','reserved') then
    raise exception 'GIG direct-pay can only be undone before the parcel ships.'; end if;
  -- M99: frozen / open dispute refuses for seller AND team. Sibling
  -- GIG functions give the owner no exemption here (request_gig_dropoff
  -- and mark_gig_dropped refuse frozen/dispute; assign_gig_dropoff
  -- p_paid and assign_gig_delivery M92 refuse even the owner), so
  -- undoing direct-pay mid-dispute must wait for the resolution.
  if coalesce(o.frozen,false)
     or exists (select 1 from public.disputes d
                where d.order_id=o.id and d.status in ('open','under_review')) then
    raise exception 'This order is frozen — a dispute is open. Resolve it before undoing GIG direct-pay.'; end if;
  if exists (select 1 from public.gig_dropoffs g where g.order_id=o.id
             and (g.paid_at is not null or g.dropped_at is not null)) then
    raise exception 'GIG was already paid or the parcel dropped — this cannot be undone.'; end if;
  if not public.pm_is_owner() and exists (
       select 1 from public.gig_dropoffs g where g.order_id=o.id
        and g.status not in ('requested','cancelled')) then
    raise exception 'Your GIG park is already assigned — ask the PulseMarket team if this needs undoing.'; end if;
  update public.gig_dropoffs set status='cancelled', updated_at=now() where order_id=o.id;
  perform set_config('pulsemarket.gig_direct_rpc','1',true);
  update public.orders set gig_direct_pay=false, updated_at=now() where id=o.id returning * into o;
  return o;
end $$;
revoke all on function public.clear_gig_direct_pay(uuid) from public, anon;
grant execute on function public.clear_gig_direct_pay(uuid) to authenticated;

-- 2) Seller-debt gate on relist (reserved -> active by the seller).
-- Base math: milestone-98.sql section 1 (pm_guard_listing_insert_m70)
-- copied exactly, per currency hole-cap. New small trigger; the
-- insert gate is not re-issued.
-- Scope, checked against app flows: ONLY a seller-initiated flip of
-- their own listing reserved -> active is gated (Dashboard/ListingDetail
-- "Back to active" via reactivateListing, and a seller cancelling
-- their own order, whose listing flip then refuses with this plain
-- message after the order itself is already cancelled). NOT gated:
-- team/admin reactivate (pm_is_owner), expiry cron and any system
-- flip (auth.uid() null), buyer-cancel flip (caller is not the
-- seller), refund reactivation by the team (owner), expiry renewal
-- (renew_listing only moves expires_at, status stays active) and
-- boost life-extension (status already active, no flip). Sold ->
-- active stays refused by the older status trigger, so reserved is
-- the only seller relist path. Residual, stated plainly: a listing
-- flipped back by a buyer cancel / expiry / team can be live again
-- while the seller owes money — those are system flows, not the
-- seller relisting; closing them would strand honest cancels.
create or replace function public.pm_m99_relist_debt_gate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if OLD.status is distinct from 'reserved' or NEW.status is distinct from 'active'
     or auth.uid() is distinct from OLD.seller_id then
    return NEW;
  end if;
  perform pg_advisory_xact_lock(hashtext('pm_listing:' || OLD.seller_id::text));
  -- M99: exact M98 section 1 math. Per currency owed =
  -- min(debt - repayment, max(0, -available)), available summed
  -- over EVERY available-bucket row.
  if exists (
    select 1 from public.wallet_ledger
    where user_id = OLD.seller_id
    group by coalesce(currency, 'NGN')
    having least(
      sum(case when kind = 'debt' then abs(amount)
               when kind = 'repayment' then -amount else 0 end),
      greatest(0, -sum(case when bucket = 'available' then amount else 0 end))
    ) > 0
  ) then
    raise exception 'You owe PulseMarket money from an earlier order — settle it with the team first, then list again.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m99_relist_debt_gate() from public, anon, authenticated;
drop trigger if exists pm_m99_relist_debt_gate on public.listings;
create trigger pm_m99_relist_debt_gate
  before update of status on public.listings
  for each row execute function public.pm_m99_relist_debt_gate();

-- 3) GIG route binding. City -> state mapping: the only mapping in
-- SQL is pm_gig_station (M88), which maps some cities AND states to
-- station codes. Station equality alone would false-refuse honest
-- pairs (Aba is in Abia but stations ABA vs UHA; Onitsha/Nnewi in
-- Anambra vs AWK; Zaria in Kaduna vs KAD; Auchi/Ekpoma in Edo vs
-- BNI; Ile-Ife in Osun vs OSO), so this helper maps each city the
-- station table knows to its real state, plus state names typed as
-- a city. Any other city returns null = unknown, and unknown never
-- refuses: state-level binding only where the state is known.
create or replace function public.pm_m99_city_state(p_city text)
returns text language sql immutable set search_path = public as $$
  select case regexp_replace(lower(btrim(coalesce(p_city,''))), '\s+', ' ', 'g')
    when 'aba' then 'abia' when 'umuahia' then 'abia'
    when 'uyo' then 'akwa ibom'
    when 'awka' then 'anambra' when 'nnewi' then 'anambra'
    when 'onitsha' then 'anambra'
    when 'yenagoa' then 'bayelsa'
    when 'calabar' then 'cross river'
    when 'asaba' then 'delta' when 'warri' then 'delta'
    when 'benin' then 'edo' when 'benin city' then 'edo'
    when 'auchi' then 'edo' when 'ekpoma' then 'edo'
    when 'enugu' then 'enugu'
    when 'abuja' then 'fct - abuja'
    when 'owerri' then 'imo'
    when 'kaduna' then 'kaduna' when 'zaria' then 'kaduna'
    when 'kano' then 'kano' when 'ilorin' then 'kwara'
    when 'lagos' then 'lagos' when 'akure' then 'ondo'
    when 'osogbo' then 'osun' when 'ife' then 'osun'
    when 'ile-ife' then 'osun'
    when 'ibadan' then 'oyo' when 'jos' then 'plateau'
    when 'port harcourt' then 'rivers'
    -- State names typed into a city box bind to themselves.
    when 'abia' then 'abia' when 'adamawa' then 'adamawa'
    when 'akwa ibom' then 'akwa ibom' when 'anambra' then 'anambra'
    when 'bauchi' then 'bauchi' when 'bayelsa' then 'bayelsa'
    when 'benue' then 'benue' when 'borno' then 'borno'
    when 'cross river' then 'cross river' when 'delta' then 'delta'
    when 'ebonyi' then 'ebonyi' when 'edo' then 'edo'
    when 'ekiti' then 'ekiti' when 'fct - abuja' then 'fct - abuja'
    when 'gombe' then 'gombe' when 'imo' then 'imo'
    when 'jigawa' then 'jigawa' when 'katsina' then 'katsina'
    when 'kebbi' then 'kebbi' when 'kogi' then 'kogi'
    when 'kwara' then 'kwara' when 'nasarawa' then 'nasarawa'
    when 'niger' then 'niger' when 'ogun' then 'ogun'
    when 'ondo' then 'ondo' when 'osun' then 'osun'
    when 'oyo' then 'oyo' when 'plateau' then 'plateau'
    when 'rivers' then 'rivers' when 'sokoto' then 'sokoto'
    when 'taraba' then 'taraba' when 'yobe' then 'yobe'
    when 'zamfara' then 'zamfara'
    else null end;
$$;
revoke all on function public.pm_m99_city_state(text) from public, anon, authenticated;

-- 3a) save_gig_delivery: buyer city must sit in ship_to_state when
-- both are known. Base: milestone-92.sql (latest). One added check.
create or replace function public.save_gig_delivery(p_order_id uuid,p_city text,p_area text,p_address text,p_phone text,p_preference text)
returns public.gig_deliveries language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_deliveries;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.buyer_id <> auth.uid() then raise exception 'Only the buyer can save the delivery place for this order.'; end if;
  -- 2026-12-24: a FIRST save is always allowed on a live shipping
  -- order (checkout save is best-effort; seller+team may move first,
  -- and a parcel booked with no delivery place was a dead end).
  -- Changing an existing row still closes once GIG is paid/shipped.
  if o.delivery_method <> 'shipping' or o.status in ('cancelled','refunded','released') then
    raise exception 'Delivery place can only be saved on a live shipping order.'; end if;
  if exists (select 1 from public.gig_deliveries where order_id=o.id)
     and (o.status in ('shipped','delivered')
       or exists (select 1 from public.gig_dropoffs g where g.order_id=o.id and g.paid_at is not null)) then
    raise exception 'GIG is already booked for this order — message the PulseMarket team to change the delivery place.'; end if;
  if coalesce(p_preference,'pickup') not in ('pickup','home') then raise exception 'Choose GIG park pickup or home delivery.'; end if;
  -- M92: mirror client validBuyerDelivery() — a direct-API save with
  -- a blank address / unusable phone left GIG shipping blind.
  if char_length(btrim(coalesce(p_city,''))) < 2
     or char_length(btrim(coalesce(p_area,''))) < 2
     or char_length(btrim(coalesce(p_address,''))) < 2
     or regexp_replace(coalesce(p_phone,''), '[\s-]', '', 'g') !~ '^\+?[0-9]{7,15}$' then
    raise exception 'Add your city, area, full delivery address and a valid phone number.';
  end if;
  -- M99: route binding. The buyer paid shipping to ship_to_state;
  -- a delivery city known to sit in a different state would send
  -- the parcel to a park the fee never priced. Unknown cities
  -- (most towns) pass — only a known mismatch refuses.
  if nullif(btrim(coalesce(o.ship_to_state,'')),'') is not null
     and public.pm_m99_city_state(p_city) is not null
     and public.pm_m99_city_state(p_city) <> lower(btrim(o.ship_to_state)) then
    raise exception 'Your delivery city is not in the state this order ships to (%) — fix the city, or message the PulseMarket team if you have moved.', o.ship_to_state;
  end if;
  insert into public.gig_deliveries(order_id,buyer_id,buyer_city,buyer_area,buyer_address,buyer_phone,preference)
  values(o.id,o.buyer_id,btrim(p_city),btrim(p_area),btrim(p_address),btrim(p_phone),coalesce(p_preference,'pickup'))
  on conflict(order_id) do update set buyer_city=excluded.buyer_city,buyer_area=excluded.buyer_area,
    buyer_address=excluded.buyer_address,buyer_phone=excluded.buyer_phone,preference=excluded.preference,
    updated_at=now() where public.gig_deliveries.status='requested'
  returning * into r;
  if r.order_id is null then
    raise exception 'Your delivery place is already assigned — message the PulseMarket team to change it.'; -- M90 no silent no-op
  end if;
  return r;
end $$;
revoke all on function public.save_gig_delivery(uuid,text,text,text,text,text) from public, anon;
grant execute on function public.save_gig_delivery(uuid,text,text,text,text,text) to authenticated;

-- 3b) request_gig_dropoff: seller state/city bound to listing.state
-- when known; country check case-insensitive.
-- Base: milestone-90.sql second definition (latest).
create or replace function public.request_gig_dropoff(p_order_id uuid,p_area text,p_city text,p_state text)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_dropoffs; v_country text; v_listing_state text; -- M99
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.seller_id <> auth.uid() then raise exception 'Only the seller can request a GIG park for this order.'; end if;
  if nullif(btrim(coalesce(p_area,'')),'') is null
     or nullif(btrim(coalesce(p_city,'')),'') is null
     or nullif(btrim(coalesce(p_state,'')),'') is null then
    raise exception 'Add your area, city and state so the team can find your nearest GIG park.'; end if;
  select country, state into v_country, v_listing_state from public.listings where id=o.listing_id; -- M99
  -- M99: country compare is case/space-insensitive ('nigeria ',
  -- 'NIGERIA' are Nigeria, not a foreign order).
  if coalesce(o.currency,'NGN') <> 'NGN'
     or lower(btrim(coalesce(nullif(btrim(coalesce(o.ship_to_country,'')),''),'Nigeria'))) <> 'nigeria'
     or lower(btrim(coalesce(nullif(btrim(coalesce(v_country,'')),''),'Nigeria'))) <> 'nigeria' then
    raise exception 'GIG drop-off is for Nigeria orders paid in naira — message the PulseMarket team for this order''s shipping.'; end if;
  -- M99: route binding. Shipping was priced from the listing state;
  -- a drop-off state (or a known city) in a different state is a
  -- different route. A seller who has genuinely moved messages
  -- the team instead of silently re-routing a paid order.
  if nullif(btrim(coalesce(v_listing_state,'')),'') is not null
     and (lower(btrim(p_state)) <> lower(btrim(v_listing_state))
       or (public.pm_m99_city_state(p_city) is not null
           and public.pm_m99_city_state(p_city) <> lower(btrim(v_listing_state)))) then
    raise exception 'Your drop-off must be in the state on your listing (%) — message the PulseMarket team if you have moved.', v_listing_state;
  end if;
  if o.delivery_method <> 'shipping' or o.status <> 'held' or coalesce(o.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=o.id and d.status in ('open','under_review')) then
    raise exception 'GIG drop-off opens once buyer money is held and no dispute is open.'; end if;
  if public.pm_m90_latest_outcome(o.id) = 'refund_return' then
    raise exception 'The team decided refund-and-return on this order — do not send the parcel to GIG.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind in ('refund','release')) then
    raise exception 'Money already moved on this order — GIG drop-off is closed.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='shipping_advance') then
    raise exception 'Shipping advance already paid — this order cannot switch to GIG direct-pay.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='partial_release') then
    raise exception 'Part of the held money was already released — this order cannot switch to GIG direct-pay.'; end if;
  insert into public.gig_dropoffs(order_id,seller_id,seller_area,seller_city,seller_state,estimate_carrier)
  values(o.id,o.seller_id,btrim(p_area),btrim(p_city),btrim(p_state),greatest(coalesce(o.shipping_fee,0)-coalesce(o.handling_fee,0),0))
  on conflict(order_id) do update set seller_area=excluded.seller_area,seller_city=excluded.seller_city,
    seller_state=excluded.seller_state,status='requested',park_name=null,park_address=null,park_city=null,
    booking_ref=null,actual_carrier_cost=null,difference=null,payment_status='unpaid',
    estimate_carrier=excluded.estimate_carrier,
    assigned_at=null,dropped_at=null,updated_at=now()
    where public.gig_dropoffs.status in ('requested','cancelled') and public.gig_dropoffs.paid_at is null
  returning * into r;
  if r.order_id is null then
    select * into r from public.gig_dropoffs where order_id=o.id;
    if r.status='cancelled' then raise exception 'This GIG drop-off was cancelled after payment — ask the PulseMarket team.'; end if;
    raise exception 'Your GIG park is already assigned — message the PulseMarket team to change your area.';
  end if;
  perform set_config('pulsemarket.gig_direct_rpc','1',true);
  update public.orders set gig_direct_pay=true, updated_at=now() where id=o.id;
  return r;
end $$;
revoke all on function public.request_gig_dropoff(uuid,text,text,text) from public, anon;
grant execute on function public.request_gig_dropoff(uuid,text,text,text) to authenticated;

-- 3c) assign_gig_dropoff(p_paid=true): a gig_deliveries row must
-- exist. Base: milestone-90.sql second definition (latest).
create or replace function public.assign_gig_dropoff(p_order_id uuid,p_park_name text,p_park_address text,p_park_city text,p_booking_ref text,p_actual_cost integer,p_paid boolean)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare r public.gig_dropoffs; v_diff integer; v_order public.orders;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can assign a GIG park.'; end if;
  p_paid := coalesce(p_paid,false);
  if p_actual_cost is not null and (p_actual_cost < 0 or p_actual_cost > 10000000) then
    raise exception 'Actual GIG cost must be a whole naira amount under 10,000,000.'; end if;
  if nullif(btrim(coalesce(p_park_name,'')),'') is null
     or nullif(btrim(coalesce(p_park_address,'')),'') is null
     or nullif(btrim(coalesce(p_park_city,'')),'') is null then
    raise exception 'Add the GIG park name, address and city.'; end if;
  select * into v_order from public.orders where id=p_order_id for update;
  if v_order.id is null then raise exception 'Order not found.'; end if;
  if coalesce(v_order.currency,'NGN') <> 'NGN' then
    raise exception 'GIG direct-pay is naira-only — this order is not in naira, do not pay GIG from its carrier pot.'; end if;
  if not coalesce(v_order.gig_direct_pay,false) then
    raise exception 'This order is not a GIG direct-pay order — its carrier money goes to the seller, so PulseMarket must not pay GIG too.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=v_order.id and kind in ('refund','release')) then
    raise exception 'Money already moved on this order — GIG assignment is closed.'; end if;
  select * into r from public.gig_dropoffs where order_id=p_order_id for update;
  if r.order_id is null then raise exception 'No GIG drop-off request for this order.'; end if;
  if r.status in ('dropped','cancelled') then raise exception 'This GIG drop-off is already finished — its cost cannot change.'; end if;
  if v_order.status in ('cancelled','refunded','released') then
    raise exception 'This order has ended — GIG assignment is closed.'; end if;
  if p_paid and r.paid_at is null and (v_order.status <> 'held' or coalesce(v_order.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=v_order.id and d.status in ('open','under_review'))
     or public.pm_m90_latest_outcome(v_order.id) = 'refund_return') then
    raise exception 'Pay GIG only while buyer money is held, no dispute is open and no refund was decided.'; end if;
  if r.paid_at is not null and p_actual_cost is distinct from r.actual_carrier_cost then
    raise exception 'GIG was already paid at the recorded cost — settle any difference openly, do not rewrite it.'; end if;
  if p_paid and coalesce(p_actual_cost,0) <= 0 then raise exception 'Enter the actual GIG cost paid (over ₦0).'; end if;
  -- M99: never pay GIG with no buyer delivery place on file (the
  -- app checks this in assignGigDropoff; direct RPC did not).
  -- Assigning a park unpaid stays allowed so the team can prepare.
  if p_paid and not exists (select 1 from public.gig_deliveries
                            where order_id = p_order_id) then
    raise exception 'No buyer delivery place on file for this order — ask the buyer to add it before paying GIG.';
  end if;
  v_diff := case when p_actual_cost is null then null else p_actual_cost - coalesce(r.estimate_carrier,0) end;
  update public.gig_dropoffs set park_name=btrim(p_park_name),park_address=btrim(p_park_address),park_city=btrim(p_park_city),
    booking_ref=nullif(btrim(coalesce(p_booking_ref,'')),''),actual_carrier_cost=p_actual_cost,difference=v_diff,
    status=case when p_paid or paid_at is not null then 'paid' else 'assigned' end,assigned_at=now(),
    paid_at=case when p_paid then coalesce(paid_at,now()) else paid_at end,
    payment_status=case when not p_paid and paid_at is null then 'unpaid' when v_diff>0 then 'top_up_due' when v_diff<0 then 'refund_due' else 'paid' end,
    updated_at=now() where order_id=p_order_id returning * into r;
  return r;
end $$;
revoke all on function public.assign_gig_dropoff(uuid,text,text,text,text,integer,boolean) from public, anon;
grant execute on function public.assign_gig_dropoff(uuid,text,text,text,text,integer,boolean) to authenticated;

-- 4a) redeem_plan_boost: refuse while a paid boost is pending.
-- Base: milestone-83.sql section 1a (latest).
create or replace function public.redeem_plan_boost(p_listing_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_listing public.listings%rowtype; v_plan_id uuid;
begin
  select * into v_listing from public.listings where id = p_listing_id for update;
  if not found then raise exception 'That listing was not found.'; end if;
  if v_listing.seller_id <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
  end if;
  -- M83: boosted feeds exclude swap listings, so a boost on one
  -- buys nothing — refuse it plainly instead of taking the credit.
  if v_listing.listing_type = 'swap' then
    raise exception 'Swap items cannot be boosted — boosts only work on items for sale.';
  end if;
  if v_listing.status <> 'active'
     or (v_listing.expires_at is not null and v_listing.expires_at <= now()) then
    raise exception 'Only a live, unexpired listing can be boosted.';
  end if;
  if v_listing.boosted_until is not null and v_listing.boosted_until > now() then
    raise exception 'This listing is already boosted.';
  end if;
  -- M99: a pending paid boost is already queued for this listing.
  -- Redeeming a free/plan boost now would burn the credit and then
  -- the paid confirmation would fail on the live boost (money taken,
  -- no boost) or double-boost. Refuse before any credit is spent.
  if exists (select 1 from public.boost_purchases
             where listing_id = p_listing_id and status = 'pending_payment') then
    raise exception 'This listing already has a boost waiting for payment — pay for that one or ask the team to cancel it first.';
  end if;
  select id into v_plan_id from public.seller_plans
   where user_id = auth.uid() and status = 'active'
     and starts_at <= now() and expires_at > now()
     and boosts_used < boosts_total
     -- M72: 1 included boost per month, not a lump pool:
     -- month 1 unlocks 1, each later month one more.
     and boosts_used < least(boosts_total,
           floor(extract(epoch from (now() - starts_at))
                 / (30.44 * 86400))::integer + 1)
   order by expires_at asc limit 1
   for update;
  if v_plan_id is null then
    raise exception 'No included plan boosts left this month — boost for ₦500 or wait for next month.';
  end if;
  update public.seller_plans set boosts_used = boosts_used + 1, updated_at = now()
   where id = v_plan_id;
  perform set_config('pulsemarket.plan_boost', 'true', true);
  -- M83: the boost also extends listing life to at least the
  -- boost end (a listing expiring mid-boost wasted paid days).
  -- The listing_life flag is what pm_guard_listing_life (M60)
  -- requires before expires_at may move.
  perform set_config('pulsemarket.listing_life', 'true', true);
  update public.listings
     set boost_tier = 500, boosted_until = now() + interval '7 days',
         expires_at = case when expires_at is not null
                             and expires_at < now() + interval '7 days'
                           then now() + interval '7 days'
                           else expires_at end
   where id = p_listing_id;
end $$;
revoke execute on function public.redeem_plan_boost(uuid) from public;
grant execute on function public.redeem_plan_boost(uuid) to authenticated;

-- 4b) redeem_welcome_boost: refuse while a paid boost is pending
-- (the one free boost must not burn against a queued paid one).
-- Base: milestone-83.sql section 1d (latest).
create or replace function public.redeem_welcome_boost(p_listing_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_listing public.listings%rowtype; v_user uuid;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  if not exists (select 1 from public.verifications
                  where user_id = auth.uid() and status = 'approved'
                    and coalesce(account_type,'student') = 'student')
     or not exists (select 1 from public.student_signup_profiles
                     where user_id = auth.uid()) then
    raise exception 'Your free boost unlocks after verification approval.';
  end if;
  select * into v_listing from public.listings where id = p_listing_id for update;
  if not found then raise exception 'That listing was not found.'; end if;
  if v_listing.seller_id <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
  end if;
  -- M83: boosted feeds exclude swap listings — do not burn the
  -- one free welcome boost on a listing it can never lift.
  if v_listing.listing_type = 'swap' then
    raise exception 'Swap items cannot be boosted — boosts only work on items for sale.';
  end if;
  if v_listing.status <> 'active'
     or (v_listing.expires_at is not null and v_listing.expires_at <= now()) then
    raise exception 'Only a live, unexpired listing can be boosted.';
  end if;
  if v_listing.boosted_until is not null and v_listing.boosted_until > now() then
    raise exception 'This listing is already boosted.';
  end if;
  -- M99: a pending paid boost is already queued for this listing.
  -- Redeeming a free/plan boost now would burn the credit and then
  -- the paid confirmation would fail on the live boost (money taken,
  -- no boost) or double-boost. Refuse before any credit is spent.
  if exists (select 1 from public.boost_purchases
             where listing_id = p_listing_id and status = 'pending_payment') then
    raise exception 'This listing already has a boost waiting for payment — pay for that one or ask the team to cancel it first.';
  end if;
  update public.welcome_bonuses
     set boost_status = 'redeemed', listing_id = p_listing_id, redeemed_at = now()
   where user_id = auth.uid() and boost_status = 'available'
  returning user_id into v_user;
  if v_user is null then
    raise exception 'No free welcome boost available on this account.';
  end if;
  perform set_config('pulsemarket.plan_boost', 'true', true);
  -- M83: extend listing life to at least the boost end (see
  -- redeem_plan_boost above for the listing_life flag).
  perform set_config('pulsemarket.listing_life', 'true', true);
  update public.listings
     set boost_tier = 500, boosted_until = now() + interval '7 days',
         expires_at = case when expires_at is not null
                             and expires_at < now() + interval '7 days'
                           then now() + interval '7 days'
                           else expires_at end
   where id = p_listing_id;
end $$;
revoke execute on function public.redeem_welcome_boost(uuid) from public, anon;
grant execute on function public.redeem_welcome_boost(uuid) to authenticated;

-- 4c) purchase_boost: lock the listing row.
-- Base: milestone-83.sql section 1b (latest). Confirm-apply flow
-- (pm_apply_paid_boost, M83 section 1c) is untouched: it already
-- locks the listing and refuses a second live boost.
create or replace function public.purchase_boost(p_listing_id uuid, p_tier integer)
returns void language plpgsql security definer set search_path = public as $$
declare v_seller uuid; v_status text; v_boosted_until timestamptz; v_expires timestamptz; v_type text; -- M83
begin
  if auth.uid() is null then raise exception 'Sign in first to boost a listing.'; end if;
  if p_listing_id is null then raise exception 'A boost needs a listing.'; end if;
  if p_tier is null or p_tier <> 500 then
    raise exception 'A boost is ₦500 for 7 days.';
  end if;
  select seller_id, status, boosted_until, expires_at, listing_type
    into v_seller, v_status, v_boosted_until, v_expires, v_type
    from public.listings where id = p_listing_id for update; -- M99: lock, so purchase vs redeem serialise on the listing row (redeem already locks); the loser then sees the pending row / live boost
  if not found then raise exception 'That listing does not exist.'; end if;
  if v_seller <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
  end if;
  -- M83: boosted feeds exclude swap listings — never take ₦500
  -- for a boost that can never show.
  if v_type = 'swap' then
    raise exception 'Swap items cannot be boosted — boosts only work on items for sale.';
  end if;
  if v_status <> 'active' or (v_expires is not null and v_expires <= now()) then
    raise exception 'Only a live, unexpired listing can be boosted — renew it first.';
  end if;
  if exists (select 1 from public.boost_purchases
              where listing_id = p_listing_id and status = 'pending_payment') then
    raise exception 'This listing already has a boost waiting for payment — pay for that one or ask the team to cancel it first.';
  end if;
  if v_boosted_until is not null and v_boosted_until > now() then
    raise exception 'This listing is already boosted.';
  end if;
  insert into public.boost_purchases (listing_id, seller_id, tier)
  values (p_listing_id, auth.uid(), 500);
end $$;
revoke execute on function public.purchase_boost(uuid, integer) from public;
grant execute on function public.purchase_boost(uuid, integer) to authenticated;

-- 4d) Direct boost insert guard: same listing lock, so a direct-API
-- pending row cannot slip in beside a redeem in flight.
-- Base: milestone-84.sql section 4 (latest).
create or replace function public.pm_guard_boost_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare v public.listings%rowtype;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.seller_id <> auth.uid() or NEW.status <> 'pending_payment'
     or NEW.tier <> 500 or NEW.boost_applied_at is not null then
    raise exception 'A boost purchase starts pending, at the flat boost price, in your own name.';
  end if;
  select * into v from public.listings where id = NEW.listing_id for update; -- M99: direct insert serialises with redeem/purchase on the listing row
  if not found or v.seller_id <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
  end if;
  -- M84: boosted feeds exclude swap listings — refuse the queue.
  if v.listing_type = 'swap' then
    raise exception 'Swap items cannot be boosted — boosts only work on items for sale.';
  end if;
  if v.status <> 'active' or (v.expires_at is not null and v.expires_at <= now()) then
    raise exception 'Only a live, unexpired listing can be boosted — renew it first.';
  end if;
  if v.boosted_until is not null and v.boosted_until > now() then
    raise exception 'This listing is already boosted.';
  end if;
  if exists (select 1 from public.boost_purchases
             where listing_id = NEW.listing_id and status = 'pending_payment') then
    raise exception 'This listing already has a boost waiting for payment.';
  end if;
  NEW.created_at := now();
  NEW.updated_at := now();
  return NEW;
end $$;
drop trigger if exists pm_guard_boost_insert_trg on public.boost_purchases;
create trigger pm_guard_boost_insert_trg before insert on public.boost_purchases
  for each row execute function public.pm_guard_boost_insert();

-- 5a) respond_offer: blocked-pair + verification gates on accept
-- only, never on decline. Base: milestone-83.sql section 6 (latest).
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
  v_listing_expires timestamptz; -- M83
  -- (M40) The deal fields read at accept time, for the agreed-terms
  -- snapshot written below.
  v_listing_price numeric;
  v_listing_methods text[];
  v_listing_ships_to text;
  v_listing_courier text;
  v_listing_meetup_spot text;
  -- (M45) Read by the already-agreed check below, to tell a
  -- live deal from one that lapsed 48 hours after acceptance.
  v_agreed_price integer;
  v_agreed_terms jsonb;
  v_accepted_at timestamptz;
  v_deal_lapsed boolean;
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
  -- (M36, moved from above the participant check — M35 put it
  -- first) Authorisation errors come first: a stranger, or the
  -- offer's own sender, gets their own error, not the stale-offer
  -- one. The check itself is unchanged: a stale offer must never
  -- be accepted — the app refuses offers over 7 days old (chat.js
  -- respondOffer), but a phone clock set back, or a direct RPC
  -- call, could accept a 3-week-old offer on a repriced item and
  -- set agreed_price to the stale discount. Server now() is the
  -- clock here, never the caller's. Declines skip this check
  -- entirely — withdrawing your own offer must always work (the
  -- self-decline early return above runs before this check). A
  -- missing created_at fails open (the comparison is NULL), same
  -- as the app rule.
  if p_status = 'accepted'
    and v_msg.created_at is not null
    and v_msg.created_at < now() - interval '7 days' then
    raise exception 'This offer is over 7 days old — ask for a fresh offer.';
  end if;
  -- Blocked students cannot ACCEPT offers (M18 §10, same rule as
  -- the message-update trigger). M99: declines skip both gates —
  -- a seller must always be able to decline, even in a blocked or
  -- unverified chat; declining only removes a pending offer.
  if p_status = 'accepted' and exists (
    select 1 from public.blocked_users b
    where (b.blocker_id = v_buyer and b.blocked_id = v_seller)
       or (b.blocker_id = v_seller and b.blocked_id = v_buyer)
  ) then
    raise exception 'You cannot answer an offer in a chat with a blocked student.';
  end if;
  -- Offer answers stay gated even when the chat has an open order
  -- (D-1 exempts plain messages only).
  if p_status = 'accepted' and not public.pm_chat_verification_ok(v_buyer, v_seller) then -- M99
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
  -- (M45) A price already agreed cannot be overwritten by
  -- accepting a later offer — EXCEPT when the deal has
  -- LAPSED. A deal lives 48 hours from acceptance (M40b):
  -- after that the app treats it as dead (agreedPriceLive,
  -- sendOffer lets a fresh offer through) but this check
  -- only tested agreed_price is not null, so the fresh
  -- offer could be sent and never accepted — the chat
  -- deadlocked with no way to agree a new price short of
  -- placing an order first. A lapsed deal is now treated
  -- as absent here, the same way the order-insert trigger
  -- treats it (M40 §3). A deal with no snapshot (agreed
  -- before snapshots existed) has no accept time to
  -- measure, so it is honoured forever, as the app does;
  -- a snapshot with no usable accept time, or one dated
  -- in the future, is fail-closed (treated as live). The
  -- conversation row is already locked FOR UPDATE above,
  -- so this read sees the same row the accept will write.
  if p_status = 'accepted' then
    select agreed_price, agreed_terms into v_agreed_price, v_agreed_terms
    from public.conversations
    where id = v_conv_id;
    if v_agreed_price is not null then
      v_deal_lapsed := false;
      if v_agreed_terms is not null then
        begin
          v_accepted_at := (v_agreed_terms->>'accepted_at')::timestamptz;
        exception when others then
          v_accepted_at := null;
        end;
        if v_accepted_at is not null
          and v_accepted_at <= now()
          and now() - v_accepted_at > interval '48 hours' then
          v_deal_lapsed := true;
        end if;
      end if;
      if not v_deal_lapsed then
        raise exception 'A price was already agreed for this item — no more offers can be accepted.';
      end if;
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
    -- (M40) Read the deal fields with the same locked read, so the
    -- snapshot below is the listing as it stands at accept time.
    select status, price, delivery_methods, ships_to, courier, meetup_spot, expires_at
      into v_listing_status, v_listing_price, v_listing_methods, v_listing_ships_to, v_listing_courier, v_listing_meetup_spot, v_listing_expires
    from public.listings where id = v_listing_id for update;
    if v_listing_status is null then
      raise exception 'That item no longer exists.';
    end if;
    if v_listing_status <> 'active' then
      raise exception 'This item is no longer available — the offer cannot be accepted.';
    end if;
    -- M83: an expired listing is still 'active' until renewed,
    -- so a bargain could be confirmed on a dead listing and set
    -- an agreed price nobody can order at. Declines skip this
    -- whole block, so withdrawing still always works.
    if v_listing_expires is not null and v_listing_expires <= now() then
      raise exception 'This item has expired — the offer cannot be accepted. Ask the seller to renew it first.';
    end if;
    if exists (
      select 1 from public.orders o
      where o.listing_id = v_listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      raise exception 'This item already has an open order — the offer cannot be accepted.';
    end if;
  end if;

  -- (M46) Mark this transaction as the respond_offer RPC, so
  -- the message-update trigger (M46 §1) lets THIS flip
  -- accept an offer. A direct UPDATE has no such flag and
  -- is refused. The flag is transaction-local (third
  -- argument true) and dies with the transaction; it is
  -- set for both accepts and declines, and the trigger
  -- only gates accepts.
  perform set_config('pulsemarket.respond_offer_rpc', 'true', true);
  -- Flip the offer first: the conversation-update trigger requires
  -- a matching accepted offer before it lets the agreed price move.
  update public.messages
  set offer_status = p_status
  where id = v_msg.id;

  if p_status = 'accepted' then
    -- (M40) Snapshot the deal as agreed: the offer amount (the
    -- agreed price), the delivery methods, ships-to, courier and
    -- meetup spot, as they stand right now. Checkout and
    -- createOrder read this snapshot, not the live listing, so a
    -- seller changing the delivery details after the agreement
    -- cannot move the deal. A field the listing has nothing to say
    -- about (no courier, no methods) is stored null, and the app
    -- falls back to the live listing for it. The price stored is
    -- the OFFER amount, not the listing price — the two differ
    -- whenever the offer is below asking, and the snapshot must
    -- match the agreed price it sits beside.
    update public.conversations
    set agreed_price = v_msg.offer_amount,
        agreed_terms = jsonb_build_object(
          'price', v_msg.offer_amount,
          'delivery_methods', to_jsonb(v_listing_methods),
          'ships_to', v_listing_ships_to,
          'courier', v_listing_courier,
          'meetup_spot', v_listing_meetup_spot,
          'accepted_at', now()
        )
    where id = v_msg.conversation_id;
    -- (M22) Answer ALL other pending offers in this conversation,
    -- including ones this caller sent, so only one offer can stand
    -- accepted at a time. (M21 declined only the other student's:
    -- your own pending offers stayed open and the other student
    -- could still accept one, leaving two 'accepted' offers. The
    -- message-update trigger now lets a sender decline — withdraw —
    -- their own offer, so this no longer rolls the accept back.)
    -- (M46) Also decline the other ACCEPTED offers, not only
    -- the pending ones: a lapsed deal's old accepted row
    -- stayed accepted for ever, so after the deal lapsed
    -- and a fresh offer was accepted, two "Confirmed"
    -- cards stood at two prices. Safe here because the
    -- live-deal check above guarantees no live deal exists
    -- at accept time, so any other accepted row belongs
    -- to a lapsed deal.
    update public.messages
    set offer_status = 'declined'
    where conversation_id = v_msg.conversation_id
      and kind = 'offer'
      and coalesce(offer_status, '') in ('pending', 'accepted')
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
revoke execute on function public.respond_offer(uuid, text) from public;
grant execute on function public.respond_offer(uuid, text) to authenticated;

-- 5b) Message-update trigger: same accept-only gates, otherwise 5a
-- alone would not free a decline. Base: milestone-46.sql section 1
-- (latest definition of pm_validate_message_update).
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
    -- (M46, corrected 2026-12-08) The respond_offer RPC declines
    -- lapsed ACCEPTED offers when a fresh offer is accepted
    -- (the mass-decline in §2): that accepted → declined flip
    -- is the RPC's own work, flagged by the transaction-local
    -- flag it sets before its flips, and must not trip the
    -- pending-only rule below — as first written it did, so the
    -- whole fresh accept rolled back and the chat stayed
    -- deadlocked. A direct UPDATE has no flag and still cannot
    -- touch an accepted offer. The flag can only be set inside
    -- respond_offer (set_config is not exposed through the API),
    -- and the RPC already passed the blocked / verification
    -- gates for this conversation seconds earlier in the same
    -- transaction with the conversation locked, so the gates
    -- below still run on this flip exactly as they do on the
    -- fresh accept itself.
    if not (
      coalesce(current_setting('pulsemarket.respond_offer_rpc', true) = 'true', false)
      and coalesce(OLD.offer_status, '') = 'accepted'
      and coalesce(NEW.offer_status, '') = 'declined'
    ) then
      if coalesce(OLD.offer_status, '') <> 'pending'
        or coalesce(NEW.offer_status, '') not in ('accepted', 'declined') then
        raise exception 'Only a pending offer can be accepted or declined.';
      end if;
    end if;
    -- (M46) An offer can only be ACCEPTED through the
    -- respond_offer RPC. The app always answers offers
    -- through the RPC, but a direct UPDATE could flip any
    -- pending offer to accepted and the other side's chat
    -- renders it as "Confirmed — this is now the agreed
    -- price" from the row alone, even though no price was
    -- ever agreed (no 7-day staleness, listing-active,
    -- open-order or already-agreed-deal check, and no
    -- agreed_price is set). Money paid through the app is
    -- safe (Checkout charges conversations.agreed_price,
    -- which only respond_offer writes), but the victim
    -- could be tricked into paying CASH face-to-face at
    -- the fake price. The RPC sets the transaction-local
    -- flag below before its own flip (precedent:
    -- pulsemarket.handoff_rpc, milestone-14.sql); a direct
    -- call has no such flag and is refused. Declines via
    -- UPDATE stay open to any participant — withdrawing an
    -- offer must always work.
    if NEW.offer_status = 'accepted'
      and not coalesce(current_setting('pulsemarket.respond_offer_rpc', true) = 'true', false) then
      raise exception 'An offer can only be accepted through the answer flow.';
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
    -- M99: both gates below are accept-only (was: everyone except a
    -- sender withdrawing). Without this the RPC decline in 5a still
    -- rolled back here. The mass-decline accepted -> declined flip
    -- needs no gate: the fresh accept in the same transaction is
    -- gated on its own flip.
    if NEW.offer_status = 'accepted' then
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

-- 6) Waybill reuse: punctuation-only waybill ('---') normalises to
-- empty in the app (shipping.js strips spaces/hyphens, min length 4)
-- and defeats the raw-text unique index, so one fake waybill could
-- ship many orders. New small trigger; the M90 order validator is
-- not re-issued. Scope: only the move into 'shipped' (where M90
-- already requires a waybill number + photo + PIN, so a waybill is
-- required there) and later waybill edits on a shipped/delivered/
-- released order (team correction to '---' must not reopen reuse).
-- Meetup/cash orders never enter 'shipped' and carry no waybill, so
-- they are untouched. transport_ref does not substitute: app and
-- M90 both require the waybill itself. Old rows are grandfathered
-- until their waybill changes. No owner exemption: a team correction
-- still needs a real number. Cron (auth null) never sets waybills.
create or replace function public.pm_m99_waybill_real()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if (NEW.status = 'shipped' and OLD.status is distinct from 'shipped')
     or (NEW.waybill_number is distinct from OLD.waybill_number
         and NEW.waybill_number is not null
         and NEW.status in ('shipped','delivered','released')) then
    if length(regexp_replace(coalesce(NEW.waybill_number,''), '[^A-Za-z0-9]', '', 'g')) < 4 then
      raise exception 'Type the full waybill number from the paper waybill — at least 4 letters or numbers.';
    end if;
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m99_waybill_real() from public, anon, authenticated;
drop trigger if exists pm_m99_waybill_real on public.orders;
create trigger pm_m99_waybill_real
  before update on public.orders
  for each row execute function public.pm_m99_waybill_real();

-- 7) Order-insert presets: courier / transport_ref / code /
-- ship_to_state, plus exact known-route shipping. New small trigger
-- beside the M88 insert validator (not re-issued). Checked against
-- src/lib/orders.js createOrder + Checkout.jsx: code is
-- PM-ORD- + 6 chars from ABCDEFGHJKLMNPQRSTUVWXYZ23456789
-- (generateOrderCode); transportRef is always passed null at insert
-- (seller adds the plate/flight number at shipping proof), so it is
-- forced null here; meetup sends ship_to_state/country null;
-- Nigerian ship-to comes from the NIGERIAN_STATES select in
-- src/lib/data.js (36 states + FCT), foreign ship-to is free-text
-- region capped at 120 chars in Checkout. Courier contact patterns
-- mirror the M96 courier guard. Exact shipping: known GIG route
-- (pm_gig_carrier_fee not null, M88) must be carrier +
-- round(carrier*0.05) exactly, not merely at least — overpaying
-- shipping parked buyer money in the carrier pot. Unknown routes
-- still start at 0 and the team re-price RPC (an UPDATE, before
-- hold) still adjusts freely above its GIG floor. Trigger name
-- sorts before pm_stamp_handling_fee_trg / pm_validate_order_insert
-- so the handling split stamps from the exact fee.
create or replace function public.pm_m99_order_insert_preset()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_listing public.listings%rowtype;
  v_carrier integer;
  v_ship_c text;
begin
  if auth.uid() is null then return NEW; end if;
  if coalesce(NEW.code,'') !~ '^PM-ORD-[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$' then
    raise exception 'That order code is not a PulseMarket order code.';
  end if;
  -- The seller adds the transport reference at shipping proof time;
  -- a preset one at insert is fake tracking shown to the buyer.
  NEW.transport_ref := null;
  if NEW.courier is not null
     and (lower(NEW.courier) ~ '@[\w.]{4,}'
       or lower(NEW.courier) ~ '(whatsapp|telegram|instagram|tiktok|facebook)\M'
       or NEW.courier ~ '[0-9][0-9 +\-]{8,}[0-9]') then
    raise exception 'Do not put contact details in the transport name — chat inside PulseMarket instead.';
  end if;
  if NEW.delivery_method = 'meetup' then
    NEW.ship_to_state := null;
    NEW.ship_to_country := null;
    return NEW;
  end if;
  if NEW.delivery_method = 'shipping' then
    v_ship_c := lower(btrim(coalesce(nullif(btrim(coalesce(NEW.ship_to_country,'')),''),'Nigeria')));
    if v_ship_c = 'nigeria' then
      if lower(btrim(coalesce(NEW.ship_to_state,''))) not in (
        'abia','adamawa','akwa ibom','anambra','bauchi','bayelsa','benue',
        'borno','cross river','delta','ebonyi','edo','ekiti','enugu',
        'fct - abuja','gombe','imo','jigawa','kaduna','kano','katsina',
        'kebbi','kogi','kwara','lagos','nasarawa','niger','ogun','ondo',
        'osun','oyo','plateau','rivers','sokoto','taraba','yobe','zamfara') then
        raise exception 'Choose the state to ship to from the list.';
      end if;
    else
      if char_length(btrim(coalesce(NEW.ship_to_state,''))) > 120
         or lower(coalesce(NEW.ship_to_state,'')) ~ '@[\w.]{4,}'
         or coalesce(NEW.ship_to_state,'') ~ '[0-9][0-9 +\-]{8,}[0-9]' then
        raise exception 'Choose the state or region to ship to.';
      end if;
    end if;
    select * into v_listing from public.listings where id = NEW.listing_id;
    if found then
      v_carrier := public.pm_gig_carrier_fee(v_listing.state, NEW.ship_to_state,
        v_listing.country, NEW.ship_to_country, coalesce(NEW.currency,'NGN'),
        v_listing.parcel_weight_kg);
      if v_carrier is not null
         and coalesce(NEW.shipping_fee,0) <> v_carrier + round(v_carrier * 0.05)::integer then
        raise exception 'The shipping fee must be the exact GIG carrier fee plus 5% handling for this parcel.';
      end if;
    end if;
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m99_order_insert_preset() from public, anon, authenticated;
drop trigger if exists pm_m99_order_insert_preset on public.orders;
create trigger pm_m99_order_insert_preset
  before insert on public.orders
  for each row execute function public.pm_m99_order_insert_preset();

-- 8) verify_seller_code: money-in check mirroring the app.
-- Base: milestone-56.sql section 12 (latest). One added check,
-- placed before the code read so unpaid scans burn no attempts.
create or replace function public.verify_seller_code(p_order_id uuid, p_code text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_code text;
  v_attempts integer;
  v_typed text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to scan the seller code.';
  end if;
  v_typed := upper(btrim(coalesce(p_code, '')));
  if v_typed = '' then
    raise exception 'Type the seller code shown on the seller''s phone.';
  end if;

  -- Lock the order row first: concurrent scans for this order queue
  -- here, so each one sees the fresh attempt count (Milestone 14
  -- read the count without a lock, and parallel wrong guesses all
  -- wrote back the same number).
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'Order not found.';
  end if;
  if v_order.delivery_method <> 'meetup' then
    raise exception 'This handoff is only for meet-in-person orders.';
  end if;
  if v_order.status in ('cancelled', 'refunded', 'released') then
    raise exception 'This order is closed — there is no handoff to scan.';
  end if;
  -- (Milestone 23) A frozen order (open dispute) must not be
  -- scanned: the code check is the first handoff step, and letting
  -- it through would let a seller get the buyer to scan after a
  -- "never received it" dispute was filed. The app refuses it too
  -- (handoff.js), and the handoff-fields trigger (§13) is the
  -- backstop for direct updates.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;
  if v_order.buyer_id <> auth.uid() then
    raise exception 'Only the buyer can scan the seller code.';
  end if;
  if v_order.handoff_locked then
    raise exception 'This handoff is locked — contact support.';
  end if;
  if v_order.handoff_scanned_at is not null then
    raise exception 'This handoff has already been scanned.';
  end if;

  -- M99: money-in check, mirroring app moneyInForHandoff
  -- (src/lib/handoff.js): cash is paid face to face so any
  -- non-closed status is fine (closed refused above); a held
  -- payment counts only at 'held' — 'paid' is just the buyer
  -- tapping "I have transferred", team has confirmed nothing.
  -- The seller-code INSERT already had this rule (M91); the scan
  -- did not, so a code opened while held could be scanned after
  -- the order fell back, or a pre-M91 code scanned unpaid.
  -- No code expiry added — that is Richard's call.
  if v_order.payment_method <> 'cash' and v_order.status <> 'held' then
    raise exception 'The money has not been held yet — the handoff code can be scanned once the team confirms the transfer arrived.';
  end if;

  select code into v_code from public.handoff_codes where order_id = p_order_id;
  if v_code is null then
    raise exception 'This handoff has no seller code yet — the seller opens the handoff first.';
  end if;

  -- From here on the orders trigger would refuse these writes from
  -- an app user, so the flag below tells it this change came from
  -- the code check itself. The flag is transaction-local
  -- (set_config ... true) and cannot be set through the API.
  perform set_config('pulsemarket.handoff_rpc', 'true', true);

  if v_typed = v_code then
    update public.orders
    set handoff_scanned_at = now(), updated_at = now()
    where id = p_order_id;
    return true;
  end if;

  -- Wrong code: count it atomically, log it and lock at 5 — then
  -- return false (never raise here: an exception would undo the
  -- counting). (Milestone 24) The old code also flagged the
  -- caller's verification row — but only the BUYER can call this
  -- function, so it flagged the honest buyer and locked them out
  -- of the marketplace (a flagged buyer fails
  -- pm_chat_verification_ok and cannot send/answer offers or sell)
  -- while the 5-attempt lock already stops the guessing. The flag
  -- is no longer set here; unlocking a handoff never unflagged,
  -- so accounts flagged by the old code stay flagged until the
  -- team clears them (see the pre-run check).
  -- (2026-12-12 morning check) coalesce: a null count + 1 stays
  -- null and the lock would never trip.
  update public.orders
  set code_attempts = coalesce(code_attempts, 0) + 1, updated_at = now()
  where id = p_order_id
  returning code_attempts into v_attempts;

  if v_attempts >= 5 then
    update public.orders
    set handoff_locked = true, updated_at = now()
    where id = p_order_id;
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'wrong_code',
            'Wrong seller code attempt ' || v_attempts || ' of 5 for order ' || v_order.code || '.');
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'handoff_locked',
            'Handoff locked after ' || v_attempts || ' wrong seller codes for order ' || v_order.code || '.');
  else
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'wrong_code',
            'Wrong seller code attempt ' || v_attempts || ' of 5 for order ' || v_order.code || '.');
  end if;
  return false;
end;
$$;
revoke execute on function public.verify_seller_code(uuid, text) from public;
grant execute on function public.verify_seller_code(uuid, text) to authenticated;

-- 9) Security-log markers: release_notified bound to buyer + released
-- + once; delivery_blocked/release_blocked capped.
-- Base: milestone-94.sql section 2 (latest).
create or replace function public.pm_guard_security_log()
returns trigger language plpgsql security definer set search_path = public as $$
declare v public.orders%rowtype;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  NEW.user_id := auth.uid();
  NEW.created_at := now();
  select * into v from public.orders where id = NEW.order_id;
  if not found or auth.uid() not in (v.buyer_id, v.seller_id) then
    raise exception 'You can only log events on your own orders.';
  end if;
  if NEW.action = 'dispute_filed' then
    if auth.uid() <> v.buyer_id or not exists (
      select 1 from public.disputes
      where order_id = v.id and reporter_id = auth.uid()
        and status in ('open', 'under_review')) then
      raise exception 'That log entry needs a real open report by you.';
    end if;
  elsif NEW.action = 'handoff_confirmed' then
    if not ((auth.uid() = v.buyer_id and coalesce(v.buyer_confirmed, false))
         or (auth.uid() = v.seller_id and coalesce(v.seller_confirmed, false))) then
      raise exception 'That log entry needs your real handoff confirmation first.';
    end if;
  elsif NEW.action in ('paid_order_cancelled', 'reserved_order_cancelled',
                       'reserved_order_expired') then
    if v.status <> 'cancelled' then
      raise exception 'That log entry needs a cancelled order.';
    end if;
  elsif NEW.action in ('delivery_blocked', 'release_blocked') then
    -- M99: cap repeats. App logs one per blocked tap (buyer
    -- confirm / buyer-or-owner release; logSecurityEvent swallows
    -- errors, so a capped log never breaks the honest flow).
    -- 5 per user per order per action per day is plenty of signal;
    -- beyond that it is log spam burying real events.
    if (select count(*) from public.security_log
        where order_id = v.id and user_id = auth.uid()
          and action = NEW.action
          and created_at > now() - interval '1 day') >= 5 then
      raise exception 'That event is already logged for this order.';
    end if;
  elsif NEW.action = 'paid_notified' then
    if auth.uid() <> v.buyer_id or v.status not in ('paid','held','shipped','delivered','released') then
      raise exception 'That log entry needs your real paid order first.';
    end if;
  elsif NEW.action = 'delivery_notified' then
    if auth.uid() <> v.buyer_id or v.status not in ('delivered','released') then
      raise exception 'That log entry needs your real delivered order first.';
    end if;
  elsif NEW.action = 'release_notified' then
    -- M99: bind the marker to the role the app uses. App logs it in
    -- finishRelease (orders.js), reached only by the buyer or the
    -- team (releaseOrder allows buyer/owner; owner and cron are
    -- exempt above) AFTER the release lands and notices go out.
    -- The old rule let either participant log it once a release
    -- leg existed, so a seller could pre-log it in the window
    -- before notices and suppress both app notices (the app dedups
    -- on this marker). Buyer-only + status released + once only.
    if auth.uid() <> v.buyer_id or v.status <> 'released' then
      raise exception 'That log entry needs your real released order first.';
    end if;
    if exists (select 1 from public.security_log
               where order_id = v.id and action = 'release_notified') then
      raise exception 'That log entry is already recorded for this order.';
    end if;
  elsif NEW.action in ('wrong_code', 'handoff_locked') then
    if auth.uid() <> v.buyer_id
       or coalesce(current_setting('pulsemarket.handoff_rpc', true), '') <> 'true' then
      raise exception 'Only the PulseMarket team can log that action.';
    end if;
  elsif NEW.action in ('wrong_pin', 'pin_locked') then
    if auth.uid() <> v.buyer_id
       or coalesce(current_setting('pulsemarket.pin_rpc', true), '') <> 'true' then
      raise exception 'Only the PulseMarket team can log that action.';
    end if;
  else
    raise exception 'Only the PulseMarket team can log that action.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_security_log_trg on public.security_log;
create trigger pm_guard_security_log_trg before insert on public.security_log
  for each row execute function public.pm_guard_security_log();
revoke all on function public.pm_guard_security_log() from public, anon, authenticated;

-- 10) expire_stale_reservations: hold-leg warning logged once.
-- Base: milestone-96.sql section 2 (latest).
-- NOTE for Richard (no code change): a reserved shipping order whose
-- shipping fee is still unpriced (shipping_fee = 0, team to confirm)
-- never expires under M96 — by design, since the buyer cannot pay an
-- exact total yet. If the team never prices it, the listing stays
-- reserved for ever. Any deadline for that case is Richard's call;
-- none is invented here.
create or replace function public.expire_stale_reservations()
returns setof text
language plpgsql
security definer
set search_path = public
as $$
declare
  o record;
  v_is_cash boolean;
begin
  for o in
    select * from public.orders ord
    where ord.status = 'reserved'
      and not coalesce(ord.frozen, false)
      and ord.handoff_scanned_at is null
      and not coalesce(ord.buyer_confirmed, false)
      and not coalesce(ord.seller_confirmed, false)
      -- M96: shipping not priced yet (team must set the fee first);
      -- the buyer cannot pay an exact total, so never expire these.
      and not (coalesce(ord.delivery_method, '') = 'shipping'
               and coalesce(ord.shipping_fee, 0) = 0)
      and ord.created_at <= now() - case
            when ord.payment_method = 'cash' then interval '7 days'
            else interval '48 hours' end
    order by ord.created_at asc
    for update skip locked
  loop
    begin
      v_is_cash := o.payment_method = 'cash';
      if exists (select 1 from public.wallet_ledger
                 where order_id = o.id and kind = 'hold'
                   and bucket = 'held') then
        -- M99: log once per order. This branch never cancels, so
        -- without the dedupe every cron run added the same row for
        -- ever. A hold-leg order is never cancelled by this cron,
        -- so any earlier reserved_order_expired row for it is this
        -- same warning.
        if not exists (select 1 from public.security_log
                       where order_id = o.id
                         and action = 'reserved_order_expired') then
          insert into public.security_log (user_id, order_id, action, detail)
          values (null, o.id, 'reserved_order_expired',
                  'Reserved order ' || o.code || ' is past its expiry window but carries a hold leg — NOT auto-cancelled. Team: check whether the buyer transferred off-app.');
        end if;
        continue;
      end if;
      update public.orders
         set status = 'cancelled', updated_at = now()
       where id = o.id and status = 'reserved';
      if not found then continue; end if;
      update public.listings
         set status = 'active'
       where id = o.listing_id and status = 'reserved';
      insert into public.security_log (user_id, order_id, action, detail)
      values (null, o.id, 'reserved_order_expired',
              case when v_is_cash
                then 'Reserved order ' || o.code || ' expired after 7 days without the meetup happening and was cancelled.'
                else 'Reserved order ' || o.code || ' expired after 48 hours without payment and was cancelled. Check whether the buyer transferred off-app before treating it as unpaid.' end);
      insert into public.notifications (user_id, kind, title, body, link)
      values
        (o.buyer_id, 'order', 'Order cancelled',
         'Order ' || o.code || ' was cancelled because the reservation expired. The item is listed again.',
         '/order/' || o.id::text),
        (o.seller_id, 'order', 'Order cancelled',
         'Order ' || o.code || ' was cancelled because the reservation expired. The item is listed again.',
         '/order/' || o.id::text);
      return next o.code;
    exception when others then
      raise notice 'Reservation expiry skipped order %: %', o.code, sqlerrm;
    end;
  end loop;
  return;
end;
$$;
revoke execute on function public.expire_stale_reservations() from public, anon, authenticated;


-- Verify after running (read-only):
--   select tgname from pg_trigger where tgname like 'pm_m99%' order by 1;
--     -- expect pm_m99_order_insert_preset, pm_m99_relist_debt_gate,
--     --        pm_m99_waybill_real
--   select public.pm_m99_city_state('Aba'), public.pm_m99_city_state('Port Harcourt'),
--          public.pm_m99_city_state('Choba');
--     -- expect abia / rivers / null (unknown never refuses)
-- Manual tests after approval (test accounts, small amounts):
--   1. Frozen order: seller and team both refused clear_gig_direct_pay.
--   2. Seller owing money: "Back to active" refused; team reactivate
--      and buyer-cancel flip still work; renewal/boost unaffected.
--   3. Buyer city in wrong state refused; unknown town accepted.
--      Seller drop-off state <> listing state refused; 'nigeria'
--      lowercase country accepted. Pay GIG with no delivery row
--      refused; assign unpaid still works.
--   4. Pending paid boost: plan/welcome redeem refused, credit not
--      spent; team confirm-apply still applies the paid boost.
--   5. Blocked/unverified chat: decline works, accept still refused.
--   6. Waybill '---' and 'AB1' refused at shipped; real waybill ok;
--      meetup/cash completion unaffected.
--   7. Order insert: fake code refused, preset transport_ref stored
--      null, courier with phone refused, ship-to 'Atlantis' (Nigeria)
--      refused, known-route shipping overpay refused, exact fee ok,
--      team re-price before hold still works.
--   8. Held-payment meetup at 'paid': scan refused, attempts not
--      burned; at 'held' scan works; cash scan works.
--   9. Seller release_notified refused; buyer marker after release
--      ok once; 6th delivery_blocked in a day refused quietly.
--  10. Hold-leg reserved order: one security_log row across two
--      cron runs.

commit;
