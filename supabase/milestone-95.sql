-- ===========================================================================
-- MILESTONE 95 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (morning deep check
-- 2026-12-29). REQUIRES M82-M94 already live. Idempotent; whole file
-- one transaction. Never re-run M31-M94. Money/fee % do not change.
-- Fixes:
--  (1) HIGH: shipping advance claimed AFTER a team partial release
--      overpaid the seller (partial cap subtracts advance, advance
--      branch never subtracted partial) and then blocked release.
--      Advance is now refused once any partial exists — the partial
--      already counts the carrier money.
--  (2) Parcel weight / category could be edited mid-order by direct
--      API (app froze them, DB freeze list was stale) — the GIG fee
--      floor prices from live weight, so this moved buyer money.
--  (3) Swap material-edit auto-decline missed meetup_spot + weight.
--  (4) Contact guard: adding "@pulsemarket" shielded a second
--      @handle; reversed bank names (digits then access/firstbank/
--      gt/union) leaked account numbers.
--  (5) Seller @ID leftovers (@helpmarket, @teammarket, @sellerteam,
--      @therichard, @pmreal, @realpm); @badminton no longer refused
--      (admin substring), foreign phone numbers refused.
--  (6) Reject-vs-resolve race: rejecting a return after refund legs
--      were written stranded the refund. Reject now refuses once a
--      refund leg exists (mirrors the withdrawn branch).
-- Run whole file once in Supabase SQL editor after Richard approves
-- the code push, then approves this SQL separately.
-- ===========================================================================
begin;

-- 1) No shipping advance after a partial release.
create or replace function public.pm_m95_advance_no_partial()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.kind = 'shipping_advance' and exists (
    select 1 from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'release_part'
  ) then
    raise exception 'The team already paid part of this order out — no separate shipping advance can be claimed.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_advance_no_partial() from public, anon, authenticated;
drop trigger if exists pm_m95_advance_no_partial on public.wallet_ledger;
create trigger pm_m95_advance_no_partial
  before insert on public.wallet_ledger
  for each row execute function public.pm_m95_advance_no_partial();

-- 2) Weight/category freeze while an order is open (owner exempt,
-- same as the existing deal-field freeze).
create or replace function public.pm_m95_listing_weight_freeze()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (NEW.parcel_weight_kg is distinct from OLD.parcel_weight_kg
      or NEW.item_weight_kg is distinct from OLD.item_weight_kg
      or NEW.packaging_weight_kg is distinct from OLD.packaging_weight_kg
      or NEW.category is distinct from OLD.category)
    and not public.pm_is_owner()
    and exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
    raise exception 'This listing has an open order — its weight and category cannot be changed.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_listing_weight_freeze() from public, anon, authenticated;
drop trigger if exists pm_m95_listing_weight_freeze on public.listings;
create trigger pm_m95_listing_weight_freeze
  before update on public.listings
  for each row execute function public.pm_m95_listing_weight_freeze();

-- 3) Swap edit auto-decline: add meetup_spot + weights (M93 body).
create or replace function public.pm_m81_swap_edit_declines_offers()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.listing_type, 'sell') = 'swap'
     and (new.title is distinct from old.title
       or new.description is distinct from old.description
       or new.price is distinct from old.price
       or new.photos is distinct from old.photos
       or new.condition is distinct from old.condition
       or new.swap_wants is distinct from old.swap_wants
       or new.swap_video_url is distinct from old.swap_video_url
       or new.category is distinct from old.category
       or new.delivery_methods is distinct from old.delivery_methods
       or new.ships_to is distinct from old.ships_to
       or new.state is distinct from old.state
       or new.country is distinct from old.country
       or new.courier is distinct from old.courier
       or new.meetup_spot is distinct from old.meetup_spot
       or new.parcel_weight_kg is distinct from old.parcel_weight_kg
       or new.item_weight_kg is distinct from old.item_weight_kg
       or new.packaging_weight_kg is distinct from old.packaging_weight_kg) then
    update public.swap_offers set status = 'declined'
     where listing_id = new.id and status = 'pending';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m81_swap_edit_declines_offers() from public, anon, authenticated;
drop trigger if exists pm_m81_swap_edit_declines_offers on public.listings;
create trigger pm_m81_swap_edit_declines_offers
  after update on public.listings
  for each row execute function public.pm_m81_swap_edit_declines_offers();

-- 4) Contact guard additions (additive trigger; M93 trigger stays).
create or replace function public.pm_m95_contact_extra()
returns trigger language plpgsql security definer set search_path = public as $$
declare v text; h text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if tg_table_name = 'listings' then
    v := coalesce(NEW.title,'') || ' ' || coalesce(NEW.description,'') || ' '
      || coalesce(NEW.swap_wants,'') || ' ' || coalesce(NEW.courier,'') || ' '
      || coalesce(NEW.state,'') || ' ' || coalesce(NEW.seller_label,'');
  elsif tg_table_name = 'swap_offers' then
    v := coalesce(NEW.offer_title,'') || ' ' || coalesce(NEW.offer_description,'');
  elsif tg_table_name = 'ratings' then
    v := coalesce(NEW.comment,'');
  elsif tg_table_name = 'shipping_checkpoints' then
    v := coalesce(NEW.location,'') || ' ' || coalesce(NEW.note,'');
  else
    return NEW;
  end if;
  v := lower(v);
  -- Any @handle other than @pulsemarket itself is refused, even when
  -- @pulsemarket also appears in the same text.
  for h in select (regexp_matches(v, '@[\w.]{4,}', 'g'))[1] loop
    if h <> '@pulsemarket' then
      raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
    end if;
  end loop;
  if v ~ '[0-9][0-9 \-]{8,}[0-9]\s+(first ?bank|gtbank|gtb|gt|access( bank)?|union( bank)?|opay|palmpay|moniepoint|uba|zenith|kuda)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_contact_extra() from public, anon, authenticated;
drop trigger if exists pm_m95_contact_extra_listings on public.listings;
create trigger pm_m95_contact_extra_listings before insert or update on public.listings
  for each row execute function public.pm_m95_contact_extra();
drop trigger if exists pm_m95_contact_extra_swap on public.swap_offers;
create trigger pm_m95_contact_extra_swap before insert or update on public.swap_offers
  for each row execute function public.pm_m95_contact_extra();
drop trigger if exists pm_m95_contact_extra_ratings on public.ratings;
create trigger pm_m95_contact_extra_ratings before insert or update on public.ratings
  for each row execute function public.pm_m95_contact_extra();
drop trigger if exists pm_m95_contact_extra_checkpoints on public.shipping_checkpoints;
create trigger pm_m95_contact_extra_checkpoints before insert or update on public.shipping_checkpoints
  for each row execute function public.pm_m95_contact_extra();

-- 5) Seller @ID mirror (M94 body + 2026-12-29 additions).
create or replace function public.pm_m92_handle_reserved(p_handle text)
returns boolean language plpgsql immutable set search_path = public as $$
declare v_squashed text; v_notrail text;
begin
  v_squashed := replace(p_handle, '_', '');
  v_notrail := regexp_replace(v_squashed, '[0-9]+$', '');
  return v_squashed ~ '(^admin|admin$)|escrow|wallet|security|moderator|administrator|helpdesk|helpcenter|customerservice|supportdesk'
     or v_squashed ~ '[0-9]{10,}'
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
     or v_notrail ~ '^(the)?(richard|rio)(real|official)?$';
end $$;
revoke all on function public.pm_m92_handle_reserved(text) from public;
grant execute on function public.pm_m92_handle_reserved(text) to anon, authenticated;

-- 6) Rejecting a return after refund legs exist strands the refund.
create or replace function public.pm_m95_return_reject_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if OLD.return_status = 'opened' and NEW.return_status = 'rejected'
     and exists (select 1 from public.wallet_ledger
                 where order_id = OLD.id and kind = 'refund') then
    raise exception 'A refund is already recorded for this return — finish resolving it instead of rejecting.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_return_reject_guard() from public, anon, authenticated;
drop trigger if exists pm_m95_return_reject_guard on public.orders;
create trigger pm_m95_return_reject_guard
  before update on public.orders
  for each row execute function public.pm_m95_return_reject_guard();

commit;
