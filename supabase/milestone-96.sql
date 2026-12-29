-- ===========================================================================
-- MILESTONE 96 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (night deep check
-- 2026-12-29). REQUIRES M82-M95 already live. Idempotent; whole file
-- one transaction. Never re-run M31-M95. Money/fee % do not change.
-- Fixes:
--  (1) HIGH: M95 section 1 never fired — it checked ledger kind
--      'release_part' (a dispute outcome) instead of 'partial_release'
--      (the real ledger kind), so a shipping advance could still be
--      claimed after a team partial release. One word fixed.
--  (2) Reserved orders waiting for the team to price shipping
--      (shipping_fee = 0) were cancelled by the hourly expiry cron at
--      48h even though the buyer could not pay an exact total yet.
--      Expiry now skips them, same as the app sweep.
--  (3) An order could be placed (direct API) on a swap listing or a
--      listing with an accepted swap — two deals on one item.
--  (4) M95 contact trigger re-judged old grandfathered text on ANY
--      update (checkout flip, mark sold), rolling back honest flows.
--      Now only judged when the text itself changes.
--  (5) Transport name / reference at shipping proof could carry a
--      phone or handle shown to the buyer as an official line.
--  (6) A return could be opened (direct API) after refund/release
--      legs exist, stranding the order with no clean exit.
--  (7) Zero swap top-up / money amount created a permanently stuck
--      accepted swap (due forever, team RPC refuses <= 0).
--  (8) Seller @ID: staff/team impersonation (@theteamshop, @realstaff)
--      and phone-in-handle with one letter (@0803a1234567) passed.
--  (9) Rating comment length was client-only (280 cap now in DB).
-- Run whole file once in Supabase SQL editor after Richard approves
-- the code push, then approves this SQL separately.
-- ===========================================================================
begin;

-- 1) No shipping advance after a partial release (M95, kind fixed).
create or replace function public.pm_m95_advance_no_partial()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.kind = 'shipping_advance' and exists (
    select 1 from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'partial_release'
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

-- 2) Reservation expiry skips orders still waiting for shipping price.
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
        insert into public.security_log (user_id, order_id, action, detail)
        values (null, o.id, 'reserved_order_expired',
                'Reserved order ' || o.code || ' is past its expiry window but carries a hold leg — NOT auto-cancelled. Team: check whether the buyer transferred off-app.');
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

-- 3) No order on a swap listing / accepted swap.
create or replace function public.pm_m96_no_order_on_swap()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.listings l
             where l.id = NEW.listing_id and l.listing_type = 'swap')
     or exists (select 1 from public.swap_offers so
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

-- 4) M95 contact trigger: only judge text that actually changed.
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
  if v ~ '[0-9][0-9 \-]{8,}[0-9]\s+(first ?bank|gtbank|gtb|gt|access( bank)?|union( bank)?|opay|palmpay|moniepoint|uba|zenith|kuda)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_contact_extra() from public, anon, authenticated;

-- 5) Transport name/reference cannot carry contact details.
create or replace function public.pm_m96_courier_contact_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.courier is distinct from OLD.courier
     or NEW.transport_ref is distinct from OLD.transport_ref then
    v := lower(coalesce(NEW.courier,'') || ' ' || coalesce(NEW.transport_ref,''));
    if v ~ '@[\w.]{4,}'
       or v ~ '(whatsapp|telegram|instagram|tiktok|facebook)\M'
       or v ~ '[0-9][0-9 +\-]{8,}[0-9]' then
      raise exception 'Do not put contact details in the transport name — chat inside PulseMarket instead.';
    end if;
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m96_courier_contact_guard() from public, anon, authenticated;
drop trigger if exists pm_m96_courier_contact_guard on public.orders;
create trigger pm_m96_courier_contact_guard
  before update on public.orders
  for each row execute function public.pm_m96_courier_contact_guard();

-- 6) No return opening after refund/release legs exist.
create or replace function public.pm_m96_return_no_legs()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(OLD.return_status,'') is distinct from 'opened'
     and NEW.return_status = 'opened'
     and exists (select 1 from public.wallet_ledger
                 where order_id = OLD.id and kind in ('refund','release')) then
    raise exception 'This order was already refunded or released — the money has already moved.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m96_return_no_legs() from public, anon, authenticated;
drop trigger if exists pm_m96_return_no_legs on public.orders;
create trigger pm_m96_return_no_legs
  before update on public.orders
  for each row execute function public.pm_m96_return_no_legs();

-- 7) Zero swap top-up / money amount is refused (null = none).
create or replace function public.pm_m96_swap_amount_positive()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(NEW.top_up_amount, 1) <= 0
     or coalesce(NEW.money_amount, 1) <= 0 then
    raise exception 'Swap money amounts must be above zero, or left empty.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m96_swap_amount_positive() from public, anon, authenticated;
drop trigger if exists pm_m96_swap_amount_positive on public.swap_offers;
create trigger pm_m96_swap_amount_positive
  before insert or update of top_up_amount, money_amount on public.swap_offers
  for each row execute function public.pm_m96_swap_amount_positive();

-- 8) Seller @ID mirror (M95 body + impersonation / digit-count rules).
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
     or v_notrail ~ '^(the|real|my|official)?(team|staff|admin|support|help|owner|system|mod|rio|richard)(shop|store|ng|pm|official|team|support)?$'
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

-- 9) Rating comment length cap in the database too.
create or replace function public.pm_m96_rating_comment_cap()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if char_length(coalesce(NEW.comment,'')) > 280 then
    raise exception 'Rating comments are limited to 280 characters.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m96_rating_comment_cap() from public, anon, authenticated;
drop trigger if exists pm_m96_rating_comment_cap on public.ratings;
create trigger pm_m96_rating_comment_cap
  before insert or update of comment on public.ratings
  for each row execute function public.pm_m96_rating_comment_cap();

commit;
