-- =====================================================================
-- Milestone 65 — Swap: one accepted offer locks the item
-- (audit run-2, swap.multiple-accept-no-reserve +
--  estimate badge surviving material edits).
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M64.
-- NEVER re-run M31-M64 or pin-lock.sql after this.
--
-- Before: owner could accept many offers on one item, accept
-- after the offer/listing expired or the item was sold/reserved,
-- promising one item to many people (multiple top-ups/shipments).
-- The team estimate + "Condition checked" badge also survived
-- title/photo/condition/price edits, so a different item could
-- wear the checked badge.
--
-- Fix, smallest complete: a partial unique index (one accepted
-- offer per listing, enforced even for service-role writes), a
-- guard that locks the listing row and rechecks availability on
-- offer insert and on accept, an after-trigger that auto-declines
-- the other pending offers and reserves the listing, and an
-- estimate guard that resets the official estimate/badge to
-- 'pending' on any material edit. No M59 function is carried or
-- redefined except the small estimate guard (latest definition
-- + reset), so nothing is downgraded.
-- =====================================================================

-- §1) Clean any pre-existing duplicates before the index can
-- exist: keep the earliest accepted offer per listing, decline
-- the rest. Runs as service role (auth.uid() null), so the M59
-- guard exempts it. No-op when there are no duplicates.
update public.swap_offers so
   set status = 'declined', exchange_status = null
 where so.status = 'accepted'
   and exists (
     select 1 from public.swap_offers earlier
      where earlier.listing_id = so.listing_id
        and earlier.status = 'accepted'
        and (earlier.created_at, earlier.id) < (so.created_at, so.id)
   );

-- One accepted offer per listing, ever. This is the hard lock:
-- even a race or a direct write cannot create a second one.
create unique index if not exists swap_offers_one_accepted_idx
  on public.swap_offers (listing_id)
  where status = 'accepted';

-- §2) Accept/insert guard. Locks the listing row first so two
-- accepts (or an accept racing a new offer) serialise, then
-- rechecks: item still an active, unexpired swap listing, no
-- open money order on it, no offer already accepted, and (on
-- accept) the offer itself has not expired. Applies to the
-- platform owner too when acting as seller; only service-role
-- writes (auth.uid() null, team fixing by hand) are exempt,
-- and the unique index still binds those.
create or replace function public.pm_guard_swap_accept()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_type text;
  v_status text;
  v_expires timestamptz;
begin
  if auth.uid() is null then return NEW; end if;
  if tg_op = 'UPDATE'
     and not (OLD.status = 'pending' and NEW.status = 'accepted') then
    return NEW;
  end if;

  select listing_type, status, expires_at
    into v_type, v_status, v_expires
    from public.listings
   where id = NEW.listing_id
   for update;
  if v_type is null or v_type <> 'swap' or v_status <> 'active'
     or (v_expires is not null and v_expires <= now()) then
    raise exception 'That swap item is not available.';
  end if;
  if exists (
    select 1 from public.orders o
     where o.listing_id = NEW.listing_id
       and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
  ) then
    raise exception 'That swap item already has an open order.';
  end if;
  if exists (
    select 1 from public.swap_offers so
     where so.listing_id = NEW.listing_id
       and so.status = 'accepted'
       and so.id <> NEW.id
  ) then
    raise exception 'An offer on this swap item was already accepted.';
  end if;
  if tg_op = 'UPDATE' and OLD.expires_at is not null
     and OLD.expires_at <= now() then
    raise exception 'That swap offer has expired.';
  end if;
  return NEW;
end $$;

drop trigger if exists pm_guard_swap_accept_trg on public.swap_offers;
create trigger pm_guard_swap_accept_trg
  before insert or update on public.swap_offers
  for each row execute function public.pm_guard_swap_accept();

-- §3) The moment one offer is accepted: every other pending
-- offer on the item is auto-declined and the listing is
-- reserved, so it leaves the feeds and cannot be bought or
-- offered on again. Declines run as the accepting owner, which
-- the M59 guard allows (pending -> declined by owner).
create or replace function public.pm_swap_accepted_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if OLD.status = 'pending' and NEW.status = 'accepted' then
    update public.swap_offers
       set status = 'declined'
     where listing_id = NEW.listing_id
       and id <> NEW.id
       and status = 'pending';
    update public.listings
       set status = 'reserved'
     where id = NEW.listing_id
       and status = 'active';
  end if;
  return NEW;
end $$;

drop trigger if exists pm_swap_accepted_lock_trg on public.swap_offers;
create trigger pm_swap_accepted_lock_trg
  after update on public.swap_offers
  for each row execute function public.pm_swap_accepted_lock();

-- §4) Estimate badge reset. Latest pm_guard_swap_estimate
-- (M59 §7) carried with one change: a material edit (title,
-- photos, condition, price, category, condition video) resets
-- the official estimate, note and "Condition checked" badge
-- back to 'pending team estimate' — the team must re-check the
-- item as it now is. Applies to the platform owner editing
-- their own item too; set_swap_estimate changes no material
-- field, so it is unaffected. Service-role writes exempt.
create or replace function public.pm_guard_swap_estimate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if tg_op = 'INSERT' then
    if NEW.listing_type = 'swap' then
      NEW.swap_estimate_status := 'pending';
    else
      NEW.swap_estimate_status := null;
    end if;
    NEW.swap_official_estimate := null;
    NEW.swap_estimate_note := null;
    NEW.swap_estimate_at := null;
    NEW.swap_condition_checked := false;
    return NEW;
  end if;
  if NEW.listing_type = 'swap'
     and (NEW.title is distinct from OLD.title
       or NEW.photos is distinct from OLD.photos
       or NEW.condition is distinct from OLD.condition
       or NEW.price is distinct from OLD.price
       or NEW.category is distinct from OLD.category
       or NEW.swap_video_url is distinct from OLD.swap_video_url) then
    NEW.swap_estimate_status := 'pending';
    NEW.swap_official_estimate := null;
    NEW.swap_estimate_note := null;
    NEW.swap_estimate_at := null;
    NEW.swap_condition_checked := false;
    return NEW;
  end if;
  if not public.pm_is_owner()
     and (NEW.swap_estimate_status is distinct from OLD.swap_estimate_status
       or NEW.swap_official_estimate is distinct from OLD.swap_official_estimate
       or NEW.swap_estimate_note is distinct from OLD.swap_estimate_note
       or NEW.swap_estimate_at is distinct from OLD.swap_estimate_at
       or NEW.swap_condition_checked is distinct from OLD.swap_condition_checked) then
    raise exception 'Only the PulseMarket team can set the swap estimate.';
  end if;
  return NEW;
end $$;

-- Verify after running (read-only):
-- V1 select indexname from pg_indexes
--     where indexname = 'swap_offers_one_accepted_idx';
-- V2 select tgname from pg_trigger
--     where tgname in ('pm_guard_swap_accept_trg',
--                      'pm_swap_accepted_lock_trg') and not tgisinternal;
-- V3 select listing_id, count(*) from public.swap_offers
--     where status = 'accepted' group by 1 having count(*) > 1;
--    -- must return 0 rows
