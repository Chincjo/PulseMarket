-- =====================================================================
-- Milestone 60 — Listing expiry + renew + ₦500 boost + paid plans
-- (Richard, 2026-12-13). DO NOT RUN until Richard approves in chat.
-- Code first, then SQL. Run ONCE, after M58 and M59. Idempotent.
-- NEVER re-run M31-M59 or pin-lock.sql after this.
--
-- Free listings (sell AND swap) live 30 days from posting, then
-- expire: hidden from feeds, owner sees Expired + Renew free
-- (+30 days). Status stays 'active' in the DB — expiry is the
-- expires_at timestamp, so order/status flows are untouched.
-- Boost: flat ₦500 = 7 days at the top (old ₦1,000 tier retired;
-- a legacy pending ₦1,000 request still applies at 72 hours).
-- Paid plans keep listings live for the whole plan + 1 included
-- boost/month: 2mo ₦1,500, 4mo ₦2,500, 6mo ₦3,500, 8mo ₦4,500,
-- 1yr ₦6,000. NO automatic payment: seller pays by hand into the
-- PulseMarket account, team activates in /admin.
-- Expiry warnings at 7/3/1 days: in-app notification + an email
-- QUEUED for the team to send by hand (no server email service
-- exists in this repo). Once per threshold per expiry cycle.
-- =====================================================================

-- §1) Listing life timestamp. Existing live listings get a fresh
-- 30 days from this run (never instant-expired by the backfill).
alter table public.listings
  add column if not exists expires_at timestamptz;

update public.listings
   set expires_at = greatest(created_at + interval '30 days',
                             now() + interval '30 days')
 where expires_at is null and status <> 'sold';

create index if not exists listings_expires_idx
  on public.listings (status, expires_at);

-- §2) Seller plans. One row per request; team activation stamps
-- starts/expires + included boosts (1/month). Users read only
-- their own; writes only through the RPCs below.
create table if not exists public.seller_plans (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  plan_months integer not null check (plan_months in (2, 4, 6, 8, 12)),
  amount integer not null check (amount > 0),
  status text not null default 'pending_payment'
    check (status in ('pending_payment', 'active', 'cancelled', 'expired')),
  boosts_total integer not null default 0 check (boosts_total >= 0),
  boosts_used integer not null default 0
    check (boosts_used >= 0 and boosts_used <= boosts_total),
  starts_at timestamptz,
  expires_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists seller_plans_user_idx
  on public.seller_plans (user_id, created_at desc);
create unique index if not exists seller_plans_one_pending_idx
  on public.seller_plans (user_id) where status = 'pending_payment';
alter table public.seller_plans enable row level security;
drop policy if exists "Users read their own plans" on public.seller_plans;
create policy "Users read their own plans" on public.seller_plans
  for select using (auth.uid() = user_id or public.pm_is_owner());

-- §3) Listing-life guard: expires_at is server-stamped at insert
-- (30 days, or the seller's active plan end if later) and only
-- the renew/plan RPCs (transaction flag) or the team may move it.
create or replace function public.pm_guard_listing_life()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_plan_end timestamptz;
begin
  if tg_op = 'INSERT' then
    if auth.uid() is not null and not public.pm_is_owner() then
      select max(expires_at) into v_plan_end from public.seller_plans
       where user_id = NEW.seller_id and status = 'active'
         and expires_at > now();
      NEW.expires_at := greatest(now() + interval '30 days',
                                 coalesce(v_plan_end, now()));
    elsif NEW.expires_at is null then
      NEW.expires_at := now() + interval '30 days';
    end if;
    return NEW;
  end if;
  if NEW.expires_at is distinct from OLD.expires_at
     and auth.uid() is not null and not public.pm_is_owner()
     and coalesce(current_setting('pulsemarket.listing_life', true), '') <> 'true' then
    raise exception 'Listing expiry is set by PulseMarket — renew from My listings.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_listing_life_trg on public.listings;
create trigger pm_guard_listing_life_trg before insert or update on public.listings
  for each row execute function public.pm_guard_listing_life();

-- §4) Plan request / activation / cancel. Price is server-side;
-- activation extends every live listing to the plan end and
-- stacks after a still-active plan.
create or replace function public.request_seller_plan(p_months integer)
returns void language plpgsql security definer set search_path = public as $$
declare v_amount integer;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  v_amount := case p_months
    when 2 then 1500 when 4 then 2500 when 6 then 3500
    when 8 then 4500 when 12 then 6000 end;
  if v_amount is null then raise exception 'Choose a plan: 2, 4, 6, 8 months or 1 year.'; end if;
  if not exists (select 1 from public.verifications
                  where user_id = auth.uid() and status = 'approved'
                    and coalesce(flagged, false) = false) then
    raise exception 'Only verified sellers can buy a plan.';
  end if;
  if exists (select 1 from public.seller_plans
              where user_id = auth.uid() and status = 'pending_payment') then
    raise exception 'You already have a plan waiting for payment confirmation.';
  end if;
  insert into public.seller_plans (user_id, plan_months, amount)
  values (auth.uid(), p_months, v_amount);
end $$;
revoke execute on function public.request_seller_plan(integer) from public;
grant execute on function public.request_seller_plan(integer) to authenticated;

create or replace function public.activate_seller_plan(p_request_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_plan public.seller_plans%rowtype; v_start timestamptz; v_end timestamptz;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can activate plans.';
  end if;
  select * into v_plan from public.seller_plans where id = p_request_id for update;
  if not found or v_plan.status <> 'pending_payment' then
    raise exception 'That plan request is not waiting for payment.';
  end if;
  select greatest(now(), coalesce(max(expires_at), now())) into v_start
    from public.seller_plans
   where user_id = v_plan.user_id and status = 'active' and expires_at > now();
  v_end := v_start + (v_plan.plan_months || ' months')::interval;
  update public.seller_plans
     set status = 'active', starts_at = v_start, expires_at = v_end,
         boosts_total = v_plan.plan_months, boosts_used = 0, updated_at = now()
   where id = p_request_id;
  perform set_config('pulsemarket.listing_life', 'true', true);
  update public.listings set expires_at = v_end
   where seller_id = v_plan.user_id and status = 'active'
     and (expires_at is null or expires_at < v_end);
end $$;
revoke execute on function public.activate_seller_plan(uuid) from public;
grant execute on function public.activate_seller_plan(uuid) to authenticated;

create or replace function public.cancel_seller_plan(p_request_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can cancel plan requests.';
  end if;
  update public.seller_plans set status = 'cancelled', updated_at = now()
   where id = p_request_id and status = 'pending_payment';
  if not found then raise exception 'That plan request is not waiting for payment.'; end if;
end $$;
revoke execute on function public.cancel_seller_plan(uuid) from public;
grant execute on function public.cancel_seller_plan(uuid) to authenticated;

-- §5) Free renew: +30 days, only when expired or within 7 days
-- of expiry (early renewals cannot stack years). Owner only.
create or replace function public.renew_listing(p_listing_id uuid)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare v_listing public.listings%rowtype; v_new timestamptz;
begin
  select * into v_listing from public.listings where id = p_listing_id for update;
  if not found then raise exception 'That listing was not found.'; end if;
  if v_listing.seller_id <> auth.uid() then
    raise exception 'Only the seller can renew this listing.';
  end if;
  if v_listing.status <> 'active' then
    raise exception 'Only a live listing can be renewed.';
  end if;
  if v_listing.expires_at is not null
     and v_listing.expires_at > now() + interval '7 days' then
    raise exception 'This listing still has plenty of time — renew in its last 7 days.';
  end if;
  v_new := greatest(now(), coalesce(v_listing.expires_at, now()))
           + interval '30 days';
  perform set_config('pulsemarket.listing_life', 'true', true);
  update public.listings set expires_at = v_new where id = p_listing_id;
  return v_new;
end $$;
revoke execute on function public.renew_listing(uuid) from public;
grant execute on function public.renew_listing(uuid) to authenticated;

-- §6) Included plan boost: spend one credit, 7 days, top of
-- feed. Atomic credit spend; never on expired/reserved/sold or
-- already-boosted listings. The boost-column guard (§8) allows
-- this RPC through its transaction flag.
create or replace function public.redeem_plan_boost(p_listing_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_listing public.listings%rowtype; v_plan_id uuid;
begin
  select * into v_listing from public.listings where id = p_listing_id for update;
  if not found then raise exception 'That listing was not found.'; end if;
  if v_listing.seller_id <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
  end if;
  if v_listing.status <> 'active'
     or (v_listing.expires_at is not null and v_listing.expires_at <= now()) then
    raise exception 'Only a live, unexpired listing can be boosted.';
  end if;
  if v_listing.boosted_until is not null and v_listing.boosted_until > now() then
    raise exception 'This listing is already boosted.';
  end if;
  update public.seller_plans set boosts_used = boosts_used + 1, updated_at = now()
   where id = (select id from public.seller_plans
                where user_id = auth.uid() and status = 'active'
                  and expires_at > now() and boosts_used < boosts_total
                order by expires_at asc limit 1)
  returning id into v_plan_id;
  if v_plan_id is null then
    raise exception 'No included plan boosts left — boost for ₦500 or get a plan.';
  end if;
  perform set_config('pulsemarket.plan_boost', 'true', true);
  update public.listings
     set boost_tier = 500, boosted_until = now() + interval '7 days'
   where id = p_listing_id;
end $$;
revoke execute on function public.redeem_plan_boost(uuid) from public;
grant execute on function public.redeem_plan_boost(uuid) to authenticated;

-- §7) Boost purchase: flat ₦500 only now, never on an expired
-- listing. (Replaces M20 purchase_boost; same queue + team
-- confirmation, 7-day window applied in §9.)
create or replace function public.purchase_boost(p_listing_id uuid, p_tier integer)
returns void language plpgsql security definer set search_path = public as $$
declare v_seller uuid; v_status text; v_boosted_until timestamptz; v_expires timestamptz;
begin
  if auth.uid() is null then raise exception 'Sign in first to boost a listing.'; end if;
  if p_listing_id is null then raise exception 'A boost needs a listing.'; end if;
  if p_tier is null or p_tier <> 500 then
    raise exception 'A boost is ₦500 for 7 days.';
  end if;
  select seller_id, status, boosted_until, expires_at
    into v_seller, v_status, v_boosted_until, v_expires
    from public.listings where id = p_listing_id;
  if not found then raise exception 'That listing does not exist.'; end if;
  if v_seller <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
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

-- §8) Boost columns: team-only as before (M57), plus the plan
-- boost RPC flag. Sellers still cannot self-grant a boost.
create or replace function public.pm_guard_listing_boost_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner()
     or coalesce(current_setting('pulsemarket.plan_boost', true), '') = 'true' then
    return NEW;
  end if;
  if NEW.boost_tier is distinct from OLD.boost_tier
     or NEW.boosted_until is distinct from OLD.boosted_until then
    raise exception 'A boost is applied by the PulseMarket team once payment is confirmed.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_listing_boost_update_trg on public.listings;
create trigger pm_guard_listing_boost_update_trg before update on public.listings
  for each row execute function public.pm_guard_listing_boost_update();

-- §9) Paid boost applies 7 days for ₦500 (M26 function, only the window + expired check changed).
create or replace function public.pm_apply_paid_boost()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if NEW.status = 'paid' and OLD.status is distinct from 'paid' then
    -- (Milestone 26, M15) Verify: lock the listing row FIRST, before
    -- any of the checks below. Two concurrent team confirmations
    -- (two different purchase rows for the same listing) used to
    -- both pass the "no live boost" check and both apply, so the
    -- seller paid twice for one boost window. The second
    -- confirmation now blocks here until the first commits, then
    -- re-reads the row and sees the live boost below.
    perform 1 from public.listings where id = NEW.listing_id for update;
    -- (Milestone 24) A cancelled purchase can never be marked paid
    -- again: after the boost expired, a cancelled -> paid flip
    -- used to re-apply a fresh 24h/72h boost for free. Create a
    -- new purchase instead.
    if OLD.status = 'cancelled' then
      raise exception 'A cancelled boost purchase cannot be marked paid again — create a new purchase instead.';
    end if;
    -- (Milestone 26, M14) Verify: a purchase row that has already
    -- applied its boost once must never apply again -- whether the
    -- old boost is still live or has since expired. The old guard
    -- (the UPDATE's boosted_until condition below) only blocked
    -- re-apply while the boost was live, so a paid -> pending ->
    -- paid flip after expiry granted a fresh 24h/72h boost with no
    -- new payment. (Milestone 24 already refuses cancelled ->
    -- paid; this closes the remaining flip paths.) A genuinely new
    -- purchase has boost_applied_at null and passes.
    if NEW.boost_applied_at is not null then
      raise exception 'This boost purchase has already applied its boost -- create a new purchase instead.';
    end if;
    -- (Milestone 24) A paid purchase that cannot be applied must
    -- FAIL LOUDLY, not silently skip: the old code updated 0 rows
    -- when the listing was reserved/sold or already had a live
    -- boost, and the team saw a success while the seller's money
    -- sat marked paid with no boost. Now the team sees the failure
    -- and can refund, or confirm again after the order closes.
    -- (purchase_boost already refuses a new purchase while a boost
    -- is live and requires an active listing — but confirmation is
    -- manual, hours or days later, so the listing may have moved
    -- on by then. That is exactly the case this raises for.)
    if not exists (select 1 from public.listings where id = NEW.listing_id) then
      raise exception 'This listing no longer exists — the boost cannot be applied. Refund the buyer if they paid.';
    end if;
    if exists (
      select 1 from public.listings
      where id = NEW.listing_id
        and (status <> 'active'
             or (expires_at is not null and expires_at <= now()))
    ) then
      raise exception 'This listing is not active right now — the boost cannot be applied. Refund the buyer, or confirm again after the order closes.';
    end if;
    if exists (
      select 1 from public.listings
      where id = NEW.listing_id
        and boosted_until is not null and boosted_until > now()
    ) then
      raise exception 'This listing already has a live boost — confirming this purchase would take the money without applying a new boost. Refund the buyer instead.';
    end if;
    update public.listings
      set boost_tier = NEW.tier,
          boosted_until = case
            when NEW.tier = 500 then now() + interval '7 days'
            else now() + interval '72 hours'
          end
      where id = NEW.listing_id
        and status = 'active'
        and (boosted_until is null or boosted_until <= now());
    -- (Milestone 26, M14) Verify: record that THIS purchase row has
    -- applied its boost, so it can never apply again (see the
    -- guard above). Only set the marker when the listing update
    -- actually applied -- otherwise a failed apply would be marked
    -- as done and could never be retried. If the update matched
    -- nothing (unreachable after the lock + checks above), fail
    -- loudly so the mark-paid rolls back instead of silently
    -- taking the money with no boost. (The inner update re-fires
    -- this trigger, but with OLD.status = 'paid' it returns
    -- immediately; pm_touch_boost_purchase_trg refreshes
    -- updated_at.)
    if found then
      update public.boost_purchases
        set boost_applied_at = now()
        where id = NEW.id;
    else
      raise exception 'The boost could not be applied to this listing -- the purchase was not marked paid. Try again or refund the buyer.';
    end if;
  end if;
  return NEW;
end;
$$;
-- §10) Listing update guard (M55 function verbatim except boost caps: ₦500 = 7 days).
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
-- §11) Expiry warnings at 7 / 3 / 1 days. The sweep RPC (called
-- by the app on sign-in + hourly; no pg_cron) writes ONE in-app
-- notification and queues ONE email per threshold per expiry
-- cycle — the unique key makes repeat calls harmless, and a
-- renew (new expires_at) starts a fresh cycle. Only the
-- smallest applicable threshold is sent, so a late first sweep
-- never dumps 7+3+1 at once. Email is queued for the team to
-- send by hand: no server email service exists in this repo.
create table if not exists public.listing_expiry_warnings (
  id uuid primary key default gen_random_uuid(),
  listing_id uuid not null references public.listings (id) on delete cascade,
  seller_id uuid not null references auth.users (id) on delete cascade,
  threshold_days integer not null check (threshold_days in (7, 3, 1)),
  expires_at timestamptz not null,
  email_to text,
  email_subject text not null,
  email_body text not null,
  email_status text not null default 'queued'
    check (email_status in ('queued', 'sent', 'skipped')),
  email_sent_at timestamptz,
  created_at timestamptz not null default now(),
  unique (listing_id, threshold_days, expires_at)
);
create index if not exists listing_expiry_warnings_queue_idx
  on public.listing_expiry_warnings (email_status, created_at);
alter table public.listing_expiry_warnings enable row level security;
drop policy if exists "Team reads expiry warnings" on public.listing_expiry_warnings;
create policy "Team reads expiry warnings" on public.listing_expiry_warnings
  for select using (public.pm_is_owner());

create or replace function public.sweep_listing_expiry_warnings()
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record; v_threshold integer; v_id uuid; v_count integer := 0;
  v_when text; v_body text; v_system_on boolean;
begin
  if auth.uid() is null then return 0; end if;
  for r in
    select l.id, l.seller_id, l.title, l.expires_at, u.email
      from public.listings l
      join auth.users u on u.id = l.seller_id
     where l.status = 'active'
       and l.expires_at is not null
       and l.expires_at > now()
       and l.expires_at <= now() + interval '7 days'
     order by l.expires_at asc
     limit 200
  loop
    v_threshold := case
      when r.expires_at <= now() + interval '1 day' then 1
      when r.expires_at <= now() + interval '3 days' then 3
      else 7 end;
    v_when := to_char(r.expires_at at time zone 'Africa/Lagos',
                      'DD Mon YYYY, HH12:MI AM');
    v_body := 'Your PulseMarket listing "' || left(coalesce(r.title, ''), 80)
      || '" expires on ' || v_when || ' ('
      || v_threshold || case when v_threshold = 1 then ' day' else ' days' end
      || ' left). Renew free for 30 more days from My listings, '
      || 'boost it for ₦500 (7 days at the top), or get a plan '
      || '(from ₦1,500) to keep it live longer with boosts included. '
      || 'Open PulseMarket > My listings to renew.';
    insert into public.listing_expiry_warnings
      (listing_id, seller_id, threshold_days, expires_at,
       email_to, email_subject, email_body)
    values (r.id, r.seller_id, v_threshold, r.expires_at, r.email,
            'Your PulseMarket listing expires in ' || v_threshold
              || case when v_threshold = 1 then ' day' else ' days' end
              || ': ' || left(coalesce(r.title, ''), 80),
            v_body)
    on conflict (listing_id, threshold_days, expires_at) do nothing
    returning id into v_id;
    if v_id is not null then
      v_count := v_count + 1;
      select system_enabled into v_system_on
        from public.notification_prefs where user_id = r.seller_id;
      if not found or coalesce(v_system_on, true) then
        insert into public.notifications (user_id, kind, title, body, link)
        values (r.seller_id, 'system',
                'Listing expires in ' || v_threshold
                  || case when v_threshold = 1 then ' day' else ' days' end,
                v_body, '/listing/' || r.id::text);
      end if;
    end if;
    v_id := null;
  end loop;
  return v_count;
end $$;
revoke execute on function public.sweep_listing_expiry_warnings() from public;
grant execute on function public.sweep_listing_expiry_warnings() to authenticated;

create or replace function public.mark_expiry_email_sent(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can mark expiry emails sent.';
  end if;
  update public.listing_expiry_warnings
     set email_status = 'sent', email_sent_at = now()
   where id = p_id and email_status = 'queued';
  if not found then raise exception 'That expiry email is not in the queue.'; end if;
end $$;
revoke execute on function public.mark_expiry_email_sent(uuid) from public;
grant execute on function public.mark_expiry_email_sent(uuid) to authenticated;

-- Verify after running (read-only):
--   select count(*) from public.listings where expires_at is null;
--   select count(*) from public.seller_plans;
--   select count(*) from public.listing_expiry_warnings;
