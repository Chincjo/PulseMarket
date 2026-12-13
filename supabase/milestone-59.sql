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

-- Verify after running (read-only):
--   select column_name from information_schema.columns
--   where table_name = 'listings' and column_name like 'swap%'
--      or column_name = 'listing_type';
--   select count(*) from public.swap_offers;
