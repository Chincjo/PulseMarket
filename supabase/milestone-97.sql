-- ===========================================================================
-- MILESTONE 97 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (morning deep check
-- 2026-12-30). REQUIRES M82-M96 already live. Idempotent; whole file
-- one transaction. Never re-run M31-M96. Money/fee % do not change.
-- Fixes:
--  (1) M96 blocked @richardshop, the example Seller ID the app itself
--      shows — DB now matches the app exemption.
--  (2) M96 blocked EVERY order on a swap listing, but buy-outright
--      is Richard's design (Buy beside Swap). Only an ACCEPTED swap
--      blocks ordering now.
--  (3) Dispute updates had no transition guard: resolve with no
--      outcome/note, rewrite outcome after resolve, reopen after
--      money moved, re-point order/reporter were all possible by
--      direct team API. All refused now; reopen only before any
--      release/refund/partial leg, clearing outcome+note.
--  (4) Disputes update policy compared the raw JWT email, so the
--      dotted-Gmail spelling of the owner mailbox could open Admin
--      but never resolve. Now pm_is_owner() like return_shipping.
--  (5) A second dispute on one order could never save its return
--      split (dispute_id could not move). Re-point allowed while
--      unpaid + unbooked, to a dispute on the same order.
--  (6) Unfreeze-on-resolve ignored other open disputes and did not
--      set the unfreeze flag its sibling triggers set.
--  (7) Owner freeze/unfreeze had no dispute check (freeze with no
--      dispute, unfreeze during one). Both bound to dispute state;
--      frozen-with-no-dispute can still be unfrozen by the owner.
--  (8) Weight freeze blocked honest correction on a reserved,
--      still-unpriced shipping order (team floor then overcharges).
--      Edits allowed while every open order is reserved+unpriced.
--  (9) Completed swap (both received) left the listing 'reserved'
--      forever. It flips to 'sold' now.
-- (10) Contact mirror: 'name dot shop' + ask-for-number/bank.
-- Run whole file once in Supabase SQL editor after Richard approves
-- the code push, then approves this SQL separately.
-- ===========================================================================
begin;

-- 1) Seller @ID: @richardshop allowed again (M96 body + exemption).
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
     or (v_notrail ~ '^(the|real|my|official)?(team|staff|admin|support|help|owner|system|mod|rio|richard)(shop|store|ng|pm|official|team|support)?$' and v_notrail <> 'richardshop') -- M97: example ID stays allowed, as in the app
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

-- 2) Buy-outright on a swap listing works; accepted swap still blocks.
create or replace function public.pm_m96_no_order_on_swap()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.swap_offers so
             where so.listing_id = NEW.listing_id and so.status = 'accepted') then
    raise exception 'This item is in a swap deal — it cannot be ordered.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m96_no_order_on_swap() from public, anon, authenticated;
drop trigger if exists pm_m96_no_order_on_swap on public.orders;
create trigger pm_m96_no_order_on_swap
  before insert on public.orders
  for each row execute function public.pm_m96_no_order_on_swap();

-- 3) Dispute update transitions (M83 body + guards).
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
    if NEW.resolution_outcome is distinct from OLD.resolution_outcome then
      raise exception 'The outcome is already recorded — it cannot be rewritten.';
    end if;
    NEW.resolved_at := OLD.resolved_at;
  elsif OLD.status = 'resolved' and NEW.status in ('open', 'under_review') then
    -- Reopen only before money moved; outcome/note clear so the
    -- money guards read the fresh state, not the old decision.
    if exists (select 1 from public.wallet_ledger
               where order_id = OLD.order_id
                 and kind in ('release', 'refund', 'partial_release')) then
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

-- 4) Disputes update policy: normalised owner check.
drop policy if exists "Only the team updates disputes" on public.disputes;
create policy "Only the team updates disputes"
  on public.disputes for update
  using (public.pm_is_owner())
  with check (public.pm_is_owner());

-- 5) Return-shipping dispute re-point (M56 body + narrow exception).
create or replace function public.pm_validate_return_shipping_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if NEW.order_id is distinct from OLD.order_id then
    raise exception 'A return shipping record stays with its order.';
  end if;
  if NEW.dispute_id is distinct from OLD.dispute_id then
    -- M97: a second dispute on the same order may take over the
    -- split while nothing is paid or booked yet.
    if OLD.booked_at is not null or OLD.buyer_paid_at is not null
       or OLD.seller_paid_at is not null
       or not exists (select 1 from public.disputes d
                      where d.id = NEW.dispute_id and d.order_id = OLD.order_id) then
      raise exception 'A return shipping record stays with its order.';
    end if;
  end if;
  if OLD.booked_at is not null
    or OLD.buyer_paid_at is not null
    or OLD.seller_paid_at is not null then
    if NEW.cost is distinct from OLD.cost
      or NEW.gig_discount is distinct from OLD.gig_discount
      or NEW.buyer_share is distinct from OLD.buyer_share
      or NEW.seller_share is distinct from OLD.seller_share then
      raise exception 'This return is already booked or a share is paid — the split can no longer be changed.';
    end if;
  end if;
  if (OLD.buyer_paid_at is not null and NEW.buyer_paid_at is distinct from OLD.buyer_paid_at)
    or (OLD.seller_paid_at is not null and NEW.seller_paid_at is distinct from OLD.seller_paid_at) then
    raise exception 'This share is already marked paid — the payment time cannot be changed.';
  end if;
  if NEW.booked_at is distinct from OLD.booked_at then
    if OLD.booked_at is not null then
      raise exception 'This return is already booked.';
    end if;
    if NEW.booked_at is not null
      and (NEW.cost - NEW.gig_discount) <> 0
      and (NEW.buyer_paid_at is null or NEW.seller_paid_at is null) then
      raise exception 'Both shares must be marked paid before the return can be booked.';
    end if;
  end if;
  if OLD.booked_at is not null and NEW.booking_ref is distinct from OLD.booking_ref then
    raise exception 'This return is already booked — the booking reference cannot be changed.';
  end if;
  return NEW;
end $$;

-- 6) Unfreeze on resolve: flag + no other open dispute.
create or replace function public.pm_unfreeze_on_dispute_resolve()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status = 'resolved'
    and OLD.status is distinct from 'resolved'
    and NEW.order_id is not null
    and not exists (select 1 from public.disputes d
                    where d.order_id = NEW.order_id and d.id <> NEW.id
                      and d.status in ('open', 'under_review')) then
    perform set_config('pulsemarket.unfreeze_rpc', 'true', true);
    update public.orders
      set frozen = false, updated_at = now()
      where id = NEW.order_id and coalesce(frozen, false);
  end if;
  return NEW;
end $$;
drop trigger if exists pm_unfreeze_on_dispute_resolve_trg on public.disputes;
create trigger pm_unfreeze_on_dispute_resolve_trg
  after update on public.disputes
  for each row execute function public.pm_unfreeze_on_dispute_resolve();

-- 7) Owner freeze/unfreeze bound to dispute state.
create or replace function public.pm_m97_owner_freeze_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.pm_is_owner() then return NEW; end if;
  if NEW.frozen is distinct from OLD.frozen then
    if coalesce(NEW.frozen, false)
       and not exists (select 1 from public.disputes d
                       where d.order_id = OLD.id
                         and d.status in ('open', 'under_review')) then
      raise exception 'Freeze needs an open dispute on this order first.';
    end if;
    if not coalesce(NEW.frozen, false)
       and exists (select 1 from public.disputes d
                   where d.order_id = OLD.id
                     and d.status in ('open', 'under_review')) then
      raise exception 'A dispute is still open — resolve it before unfreezing.';
    end if;
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m97_owner_freeze_guard() from public, anon, authenticated;
drop trigger if exists pm_m97_owner_freeze_guard on public.orders;
create trigger pm_m97_owner_freeze_guard
  before update on public.orders
  for each row execute function public.pm_m97_owner_freeze_guard();

-- 8) Weight correction while reserved + shipping unpriced.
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
        -- M97: reserved + shipping not priced yet may still be
        -- corrected; the team prices from the fixed weight.
        and not (o.status = 'reserved'
                 and coalesce(o.delivery_method, '') = 'shipping'
                 and coalesce(o.shipping_fee, 0) = 0)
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

-- 9) Completed swap frees the listing as sold.
create or replace function public.pm_m97_swap_completed_sold()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status = 'accepted'
     and NEW.owner_received_at is not null
     and NEW.offerer_received_at is not null then
    update public.listings set status = 'sold'
     where id = NEW.listing_id and status = 'reserved';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m97_swap_completed_sold() from public, anon, authenticated;
drop trigger if exists pm_m97_swap_completed_sold on public.swap_offers;
create trigger pm_m97_swap_completed_sold
  after update on public.swap_offers
  for each row execute function public.pm_m97_swap_completed_sold();

-- 10) Contact mirror additions (M96 body + two patterns).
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
  if v ~ '[0-9][0-9 \-]{8,}[0-9]\s+(first ?bank|gtbank|gtb|gt|access( bank)?|union( bank)?|opay|palmpay|moniepoint|uba|zenith|kuda)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_contact_extra() from public, anon, authenticated;

commit;
