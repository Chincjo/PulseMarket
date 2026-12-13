-- =====================================================================
-- Milestone 59 — Swap section (Richard, 2026-12-13).
-- DO NOT RUN until Richard approves in chat. Code first, then SQL.
-- Run ONCE in the Supabase SQL Editor (whole file), after M58.
-- Idempotent: safe to re-run. NEVER re-run M31-M58 or pin-lock.sql
-- after this.
--
-- A swap item is a normal listing with listing_type = 'swap', so
-- Buy / checkout / chat / money-hold work on it unchanged. Offers
-- (own item or money) live in swap_offers. Accepting an offer
-- moves NO money and ships nothing — swap shipping/handling is
-- not designed yet, so this file deliberately has no money path.
-- =====================================================================

-- §1) Swap columns on listings. Existing rows are 'sell'.
alter table public.listings
  add column if not exists listing_type text not null default 'sell',
  add column if not exists swap_estimate integer,
  add column if not exists swap_video_url text,
  add column if not exists swap_wants text;

do $$ begin
  alter table public.listings add constraint listings_listing_type_check
    check (listing_type in ('sell', 'swap'));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.listings add constraint listings_swap_estimate_check
    check (swap_estimate is null or (swap_estimate >= 0 and swap_estimate <= 50000000));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.listings add constraint listings_swap_wants_check
    check (swap_wants is null or char_length(swap_wants) <= 200);
exception when duplicate_object then null; end $$;

-- The condition video must be the public URL of an upload under
-- the seller's own listing-photos folder (same rule as photos).
do $$ begin
  alter table public.listings add constraint listings_swap_video_url_check
    check (
      swap_video_url is null
      or (
        char_length(swap_video_url) <= 500
        and swap_video_url like
          'https://jkvrkhqmzvpiovalhybf.supabase.co/storage/v1/object/public/listing-photos/'
          || seller_id::text || '/%'
        and position('..' in swap_video_url) = 0
      )
    );
exception when duplicate_object then null; end $$;

create index if not exists listings_swap_idx
  on public.listings (listing_type, status, created_at desc);

-- §2) Swap offers.
create table if not exists public.swap_offers (
  id uuid primary key default gen_random_uuid(),
  listing_id uuid not null references public.listings (id) on delete cascade,
  offerer_id uuid not null references auth.users (id) on delete cascade,
  offer_type text not null check (offer_type in ('item', 'money')),
  offer_title text check (offer_title is null or char_length(offer_title) between 1 and 120),
  offer_description text check (offer_description is null or char_length(offer_description) <= 1000),
  offer_photos text[] not null default '{}',
  money_amount integer check (money_amount is null or (money_amount > 0 and money_amount <= 50000000)),
  status text not null default 'pending'
    check (status in ('pending', 'accepted', 'declined', 'withdrawn')),
  created_at timestamptz not null default now(),
  check (
    (offer_type = 'item' and offer_title is not null and money_amount is null)
    or (offer_type = 'money' and money_amount is not null)
  ),
  check (coalesce(array_length(offer_photos, 1), 0) <= 4)
);

create index if not exists swap_offers_listing_idx
  on public.swap_offers (listing_id, created_at desc);
create index if not exists swap_offers_offerer_idx
  on public.swap_offers (offerer_id, created_at desc);

alter table public.swap_offers enable row level security;

-- The listing owner sees every offer on their item; an offerer
-- sees only their own. Nobody else sees offers at all.
drop policy if exists "Swap offers visible to owner and offerer" on public.swap_offers;
create policy "Swap offers visible to owner and offerer"
  on public.swap_offers for select
  using (
    auth.uid() = offerer_id
    or exists (
      select 1 from public.listings l
      where l.id = listing_id and l.seller_id = auth.uid()
    )
  );

drop policy if exists "Verified users make swap offers" on public.swap_offers;
create policy "Verified users make swap offers"
  on public.swap_offers for insert
  with check (auth.uid() = offerer_id);

-- Status changes only (the §3 trigger decides who may do what).
drop policy if exists "Swap offer parties update status" on public.swap_offers;
create policy "Swap offer parties update status"
  on public.swap_offers for update
  using (
    auth.uid() = offerer_id
    or exists (
      select 1 from public.listings l
      where l.id = listing_id and l.seller_id = auth.uid()
    )
  )
  with check (
    auth.uid() = offerer_id
    or exists (
      select 1 from public.listings l
      where l.id = listing_id and l.seller_id = auth.uid()
    )
  );

-- §3) Guards. Insert: offerer must be approved + not flagged
-- (same gate as listing/chat), the listing must be an ACTIVE
-- swap item, and nobody offers on their own item. Offer photos
-- must be own-folder listing-photos URLs (same rule as listing
-- photos). Update: only status may change, only from 'pending';
-- the owner accepts/declines, the offerer withdraws. The team
-- (service role / owner) is exempt, as elsewhere.
create or replace function public.pm_guard_swap_offer()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_seller uuid;
  v_type text;
  v_status text;
  p text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;

  if tg_op = 'INSERT' then
    if NEW.offerer_id <> auth.uid() then
      raise exception 'You can only make a swap offer as yourself.';
    end if;
    if NEW.status <> 'pending' then
      raise exception 'A new swap offer starts as pending.';
    end if;
    select seller_id, listing_type, status into v_seller, v_type, v_status
      from public.listings where id = NEW.listing_id;
    if v_seller is null or v_type <> 'swap' or v_status <> 'active' then
      raise exception 'That swap item is not available.';
    end if;
    if v_seller = auth.uid() then
      raise exception 'You cannot offer on your own swap item.';
    end if;
    if not exists (
      select 1 from public.verifications
      where user_id = auth.uid() and status = 'approved'
        and coalesce(flagged, false) = false
    ) then
      raise exception 'Only verified users can make swap offers.';
    end if;
    foreach p in array coalesce(NEW.offer_photos, '{}') loop
      if p not like
          'https://jkvrkhqmzvpiovalhybf.supabase.co/storage/v1/object/public/listing-photos/'
          || auth.uid()::text || '/%'
         or position('..' in p) > 0 then
        raise exception 'Swap offer photos must be photos you uploaded yourself.';
      end if;
    end loop;
    NEW.created_at := now();
    return NEW;
  end if;

  -- UPDATE: status only, from pending only.
  if NEW.listing_id is distinct from OLD.listing_id
     or NEW.offerer_id is distinct from OLD.offerer_id
     or NEW.offer_type is distinct from OLD.offer_type
     or NEW.offer_title is distinct from OLD.offer_title
     or NEW.offer_description is distinct from OLD.offer_description
     or NEW.offer_photos is distinct from OLD.offer_photos
     or NEW.money_amount is distinct from OLD.money_amount
     or NEW.created_at is distinct from OLD.created_at then
    raise exception 'A swap offer cannot be edited — withdraw it and send a new one.';
  end if;
  if OLD.status <> 'pending' or NEW.status = OLD.status then
    raise exception 'That swap offer is already settled.';
  end if;
  select seller_id into v_seller from public.listings where id = OLD.listing_id;
  if auth.uid() = v_seller and NEW.status in ('accepted', 'declined') then
    return NEW;
  end if;
  if auth.uid() = OLD.offerer_id and NEW.status = 'withdrawn' then
    return NEW;
  end if;
  raise exception 'You cannot change that swap offer that way.';
end $$;

drop trigger if exists pm_guard_swap_offer_trg on public.swap_offers;
create trigger pm_guard_swap_offer_trg before insert or update on public.swap_offers
  for each row execute function public.pm_guard_swap_offer();

-- §4) A listing's type is set at posting and never changes: a
-- sell listing cannot quietly become a swap (or back) after
-- orders/offers exist. New trigger only — existing listing
-- guards are untouched.
create or replace function public.pm_guard_listing_type()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.listing_type is distinct from OLD.listing_type then
    raise exception 'A listing cannot change between sell and swap.';
  end if;
  return NEW;
end $$;

drop trigger if exists pm_guard_listing_type_trg on public.listings;
create trigger pm_guard_listing_type_trg before update on public.listings
  for each row execute function public.pm_guard_listing_type();

-- §5) Official team estimate. A swap item is born 'pending team
-- estimate'; only the owner RPC below may set the official
-- amount/note/status. Sellers can never set or edit them.
alter table public.listings
  add column if not exists swap_estimate_status text,
  add column if not exists swap_official_estimate integer,
  add column if not exists swap_estimate_note text,
  add column if not exists swap_estimate_at timestamptz;

do $$ begin
  alter table public.listings add constraint listings_swap_estimate_status_check
    check (swap_estimate_status is null
           or swap_estimate_status in ('pending', 'done'));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.listings add constraint listings_swap_official_estimate_check
    check (swap_official_estimate is null
           or (swap_official_estimate > 0 and swap_official_estimate <= 50000000));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.listings add constraint listings_swap_estimate_note_check
    check (swap_estimate_note is null or char_length(swap_estimate_note) <= 500);
exception when duplicate_object then null; end $$;

create index if not exists listings_swap_estimate_queue_idx
  on public.listings (swap_estimate_status, created_at)
  where listing_type = 'swap';

create or replace function public.pm_guard_swap_estimate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if tg_op = 'INSERT' then
    if NEW.listing_type = 'swap' then
      NEW.swap_estimate_status := 'pending';
    else
      NEW.swap_estimate_status := null;
    end if;
    NEW.swap_official_estimate := null;
    NEW.swap_estimate_note := null;
    NEW.swap_estimate_at := null;
    return NEW;
  end if;
  if NEW.swap_estimate_status is distinct from OLD.swap_estimate_status
     or NEW.swap_official_estimate is distinct from OLD.swap_official_estimate
     or NEW.swap_estimate_note is distinct from OLD.swap_estimate_note
     or NEW.swap_estimate_at is distinct from OLD.swap_estimate_at then
    raise exception 'Only the PulseMarket team can set the swap estimate.';
  end if;
  return NEW;
end $$;

drop trigger if exists pm_guard_swap_estimate_trg on public.listings;
create trigger pm_guard_swap_estimate_trg before insert or update on public.listings
  for each row execute function public.pm_guard_swap_estimate();

-- The one way the official estimate is set: owner only, swap
-- listings only, note carries sources + condition reasoning.
create or replace function public.set_swap_estimate(
  p_listing_id uuid, p_estimate integer, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can set swap estimates.';
  end if;
  if p_estimate is null or p_estimate <= 0 or p_estimate > 50000000 then
    raise exception 'That estimate does not look right.';
  end if;
  if p_note is not null and char_length(p_note) > 500 then
    raise exception 'Keep the estimate note under 500 characters.';
  end if;
  update public.listings
     set swap_official_estimate = p_estimate,
         swap_estimate_note = nullif(btrim(coalesce(p_note, '')), ''),
         swap_estimate_status = 'done',
         swap_estimate_at = now()
   where id = p_listing_id and listing_type = 'swap';
  if not found then
    raise exception 'That swap item was not found.';
  end if;
end $$;

grant execute on function public.set_swap_estimate(uuid, integer, text)
  to authenticated;

-- §6) All Swap upgrades (Richard, 2026-12-13: "Add everything").
-- Fairness meter data, top-up money, 48h offer expiry, protected
-- exchange steps, "Condition checked" badge. Still NO automatic
-- money movement: top-up paid/held/released is team-only below,
-- released by hand after both sides confirm receipt.
alter table public.swap_offers
  add column if not exists top_up_amount integer,
  add column if not exists offer_estimate integer,
  add column if not exists expires_at timestamptz,
  add column if not exists exchange_status text,
  add column if not exists top_up_status text,
  add column if not exists owner_shipped_at timestamptz,
  add column if not exists offerer_shipped_at timestamptz,
  add column if not exists owner_received_at timestamptz,
  add column if not exists offerer_received_at timestamptz;

alter table public.listings
  add column if not exists swap_condition_checked boolean not null default false;

do $$ begin
  alter table public.swap_offers add constraint swap_offers_top_up_check
    check (top_up_amount is null
           or (offer_type = 'item' and top_up_amount > 0 and top_up_amount <= 50000000));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.swap_offers add constraint swap_offers_offer_estimate_check
    check (offer_estimate is null or (offer_estimate >= 0 and offer_estimate <= 50000000));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.swap_offers add constraint swap_offers_exchange_status_check
    check (exchange_status is null or exchange_status in ('in_progress', 'completed', 'disputed'));
exception when duplicate_object then null; end $$;

do $$ begin
  alter table public.swap_offers add constraint swap_offers_top_up_status_check
    check (top_up_status is null
           or top_up_status in ('due', 'held', 'released', 'refunded'));
exception when duplicate_object then null; end $$;

-- Offers can now also expire (48 hours, app-side sweep).
alter table public.swap_offers drop constraint if exists swap_offers_status_check;
alter table public.swap_offers add constraint swap_offers_status_check
  check (status in ('pending', 'accepted', 'declined', 'withdrawn', 'expired'));

-- §7) Guards, upgraded. Insert: as §3, plus server stamps
-- expires_at = now() + 48h and clears every exchange/top-up
-- field (nobody is born shipped, received, or paid). Update:
-- core offer fields immutable; pending -> accepted/declined
-- (owner), withdrawn (offerer), expired (either party, only
-- after expires_at); accepted -> each side stamps only their
-- OWN shipped/received times (server time), either side may
-- open a dispute; top_up_status is TEAM-ONLY so nobody can fake
-- "top-up held/released". The badge column is team-only too.
create or replace function public.pm_guard_swap_offer()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_seller uuid;
  v_type text;
  v_status text;
  p text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;

  if tg_op = 'INSERT' then
    if NEW.offerer_id <> auth.uid() then
      raise exception 'You can only make a swap offer as yourself.';
    end if;
    if NEW.status <> 'pending' then
      raise exception 'A new swap offer starts as pending.';
    end if;
    select seller_id, listing_type, status into v_seller, v_type, v_status
      from public.listings where id = NEW.listing_id;
    if v_seller is null or v_type <> 'swap' or v_status <> 'active' then
      raise exception 'That swap item is not available.';
    end if;
    if v_seller = auth.uid() then
      raise exception 'You cannot offer on your own swap item.';
    end if;
    if not exists (
      select 1 from public.verifications
      where user_id = auth.uid() and status = 'approved'
        and coalesce(flagged, false) = false
    ) then
      raise exception 'Only verified users can make swap offers.';
    end if;
    foreach p in array coalesce(NEW.offer_photos, '{}') loop
      if p not like
          'https://jkvrkhqmzvpiovalhybf.supabase.co/storage/v1/object/public/listing-photos/'
          || auth.uid()::text || '/%'
         or position('..' in p) > 0 then
        raise exception 'Swap offer photos must be photos you uploaded yourself.';
      end if;
    end loop;
    NEW.created_at := now();
    NEW.expires_at := now() + interval '48 hours';
    NEW.exchange_status := null;
    NEW.top_up_status := case when NEW.top_up_amount is not null then 'due' else null end;
    NEW.owner_shipped_at := null;
    NEW.offerer_shipped_at := null;
    NEW.owner_received_at := null;
    NEW.offerer_received_at := null;
    return NEW;
  end if;

  -- UPDATE: the offer itself can never be edited.
  if NEW.listing_id is distinct from OLD.listing_id
     or NEW.offerer_id is distinct from OLD.offerer_id
     or NEW.offer_type is distinct from OLD.offer_type
     or NEW.offer_title is distinct from OLD.offer_title
     or NEW.offer_description is distinct from OLD.offer_description
     or NEW.offer_photos is distinct from OLD.offer_photos
     or NEW.money_amount is distinct from OLD.money_amount
     or NEW.top_up_amount is distinct from OLD.top_up_amount
     or NEW.offer_estimate is distinct from OLD.offer_estimate
     or NEW.created_at is distinct from OLD.created_at
     or NEW.expires_at is distinct from OLD.expires_at then
    raise exception 'A swap offer cannot be edited — withdraw it and send a new one.';
  end if;
  if NEW.top_up_status is distinct from OLD.top_up_status then
    raise exception 'Only the PulseMarket team can mark top-up money held or released.';
  end if;
  select seller_id into v_seller from public.listings where id = OLD.listing_id;

  if OLD.status = 'pending' then
    if NEW.exchange_status is distinct from OLD.exchange_status
       or NEW.owner_shipped_at is distinct from OLD.owner_shipped_at
       or NEW.offerer_shipped_at is distinct from OLD.offerer_shipped_at
       or NEW.owner_received_at is distinct from OLD.owner_received_at
       or NEW.offerer_received_at is distinct from OLD.offerer_received_at then
      raise exception 'That swap offer is not accepted yet.';
    end if;
    if auth.uid() = v_seller and NEW.status in ('accepted', 'declined') then
      if NEW.status = 'accepted' then NEW.exchange_status := 'in_progress'; end if;
      return NEW;
    end if;
    if auth.uid() = OLD.offerer_id and NEW.status = 'withdrawn' then
      return NEW;
    end if;
    if NEW.status = 'expired' and OLD.expires_at is not null
       and OLD.expires_at <= now()
       and auth.uid() in (v_seller, OLD.offerer_id) then
      return NEW;
    end if;
    raise exception 'You cannot change that swap offer that way.';
  end if;

  if OLD.status = 'accepted' then
    if NEW.status <> OLD.status then
      raise exception 'An accepted swap cannot change status — open a dispute instead.';
    end if;
    -- Each side stamps only their own steps, server time, once.
    if auth.uid() = v_seller then
      if NEW.offerer_shipped_at is distinct from OLD.offerer_shipped_at
         or NEW.offerer_received_at is distinct from OLD.offerer_received_at then
        raise exception 'You can only mark your own swap steps.';
      end if;
      if OLD.owner_shipped_at is not null
         and NEW.owner_shipped_at is distinct from OLD.owner_shipped_at then
        raise exception 'That step is already marked.';
      end if;
      if OLD.owner_received_at is not null
         and NEW.owner_received_at is distinct from OLD.owner_received_at then
        raise exception 'That step is already marked.';
      end if;
      if NEW.owner_shipped_at is distinct from OLD.owner_shipped_at then
        NEW.owner_shipped_at := now();
      end if;
      if NEW.owner_received_at is distinct from OLD.owner_received_at then
        NEW.owner_received_at := now();
      end if;
    elsif auth.uid() = OLD.offerer_id then
      if NEW.owner_shipped_at is distinct from OLD.owner_shipped_at
         or NEW.owner_received_at is distinct from OLD.owner_received_at then
        raise exception 'You can only mark your own swap steps.';
      end if;
      if OLD.offerer_shipped_at is not null
         and NEW.offerer_shipped_at is distinct from OLD.offerer_shipped_at then
        raise exception 'That step is already marked.';
      end if;
      if OLD.offerer_received_at is not null
         and NEW.offerer_received_at is distinct from OLD.offerer_received_at then
        raise exception 'That step is already marked.';
      end if;
      if NEW.offerer_shipped_at is distinct from OLD.offerer_shipped_at then
        NEW.offerer_shipped_at := now();
      end if;
      if NEW.offerer_received_at is distinct from OLD.offerer_received_at then
        NEW.offerer_received_at := now();
      end if;
    else
      raise exception 'You are not part of that swap.';
    end if;
    -- Dispute can be opened by either side; completion is
    -- derived when both received (never user-claimed early).
    if NEW.exchange_status is distinct from OLD.exchange_status
       and NEW.exchange_status <> 'disputed' then
      raise exception 'Only the PulseMarket team can close a swap that way.';
    end if;
    if NEW.owner_received_at is not null and NEW.offerer_received_at is not null
       and coalesce(NEW.exchange_status, '') <> 'disputed' then
      NEW.exchange_status := 'completed';
    end if;
    return NEW;
  end if;

  raise exception 'That swap offer is already settled.';
end $$;

-- Badge: only the team estimate RPC may set it (with the
-- estimate, after checking the video/photos).
create or replace function public.pm_guard_swap_estimate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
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
  if NEW.swap_estimate_status is distinct from OLD.swap_estimate_status
     or NEW.swap_official_estimate is distinct from OLD.swap_official_estimate
     or NEW.swap_estimate_note is distinct from OLD.swap_estimate_note
     or NEW.swap_estimate_at is distinct from OLD.swap_estimate_at
     or NEW.swap_condition_checked is distinct from OLD.swap_condition_checked then
    raise exception 'Only the PulseMarket team can set the swap estimate.';
  end if;
  return NEW;
end $$;

drop function if exists public.set_swap_estimate(uuid, integer, text);
create or replace function public.set_swap_estimate(
  p_listing_id uuid, p_estimate integer, p_note text,
  p_condition_checked boolean default false)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can set swap estimates.';
  end if;
  if p_estimate is null or p_estimate <= 0 or p_estimate > 50000000 then
    raise exception 'That estimate does not look right.';
  end if;
  if p_note is not null and char_length(p_note) > 500 then
    raise exception 'Keep the estimate note under 500 characters.';
  end if;
  update public.listings
     set swap_official_estimate = p_estimate,
         swap_estimate_note = nullif(btrim(coalesce(p_note, '')), ''),
         swap_estimate_status = 'done',
         swap_estimate_at = now(),
         swap_condition_checked = coalesce(p_condition_checked, false)
   where id = p_listing_id and listing_type = 'swap';
  if not found then
    raise exception 'That swap item was not found.';
  end if;
end $$;

grant execute on function public.set_swap_estimate(uuid, integer, text, boolean)
  to authenticated;

-- §8) Owner notification on a new swap offer. The client cannot
-- use insert_notification here (its authorisation needs an
-- order/conversation party — M47/M58), so a trigger writes the
-- row directly: kind 'message', link to the listing page (an
-- allowlisted route), respecting the owner's message pref.
create or replace function public.pm_notify_swap_offer()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_seller uuid;
  v_title text;
  v_on boolean;
begin
  select seller_id, title into v_seller, v_title
    from public.listings where id = NEW.listing_id;
  if v_seller is null or v_seller = NEW.offerer_id then return NEW; end if;
  select message_enabled into v_on from public.notification_prefs
    where user_id = v_seller;
  if found and coalesce(v_on, true) = false then return NEW; end if;
  insert into public.notifications (user_id, kind, title, body, link, sender_id)
  values (
    v_seller, 'message', 'New swap offer',
    case when NEW.offer_type = 'money'
      then 'Someone offered money for your swap item "' || left(coalesce(v_title, ''), 80) || '". It expires in 48 hours.'
      else 'Someone offered "' || left(coalesce(NEW.offer_title, 'an item'), 80)
           || '" for your swap item "' || left(coalesce(v_title, ''), 80)
           || '". It expires in 48 hours.' end,
    '/listing/' || NEW.listing_id::text,
    NEW.offerer_id);
  return NEW;
end $$;

drop trigger if exists pm_notify_swap_offer_trg on public.swap_offers;
create trigger pm_notify_swap_offer_trg after insert on public.swap_offers
  for each row execute function public.pm_notify_swap_offer();

-- Verify after running (read-only):
--   select column_name from information_schema.columns
--   where table_name = 'listings' and column_name like 'swap%'
--      or column_name = 'listing_type';
--   select count(*) from public.swap_offers;
