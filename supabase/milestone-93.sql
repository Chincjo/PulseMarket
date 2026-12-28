-- ===========================================================================
-- MILESTONE 93 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (morning deep check
-- 2026-12-28). REQUIRES M82-M92 already live. Idempotent; whole file
-- one transaction. Never re-run M31-M92.
-- Fixes: signup-profile server validation; evidence-delete race lock;
-- HIGH handoff-code lock rollback (unlimited guesses); Seller @ID
-- upsert grants + concatenation gaps; swap material-edit declines,
-- accept listing lock, server-stamped exchange steps, whole-number
-- amounts; shipping advance latest-outcome + paired legs; exact
-- seller debt; "New order" notice exact template; offer notices
-- spelled-phone + repeat dedupe; shipping-proof approval state bind;
-- verification resubmit corrections; return withdraw/re-open cap;
-- contact-guard DB mirror gaps.
-- Before running, read-only check for existing lone advance legs:
--   select order_id from wallet_ledger where kind='shipping_advance'
--   group by order_id having count(distinct bucket) < 2;
-- Any row there needs a team repair first (this file stops new ones).
-- Money/fee percentages do not change.
-- Run whole file once in Supabase SQL editor after Richard approves
-- the code push, then approves this SQL separately.
-- ===========================================================================
begin;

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
     and not exists (select 1 from public.verifications v
                      where v.user_id = e.user_id
                        and v.status in ('pending review','approved'));
  delete from public.student_signup_profiles e
   where e.user_id <> auth.uid()
     and regexp_replace(lower(e.university), '[^a-z0-9]', '', 'g')
           = regexp_replace(lower(btrim(p_university)), '[^a-z0-9]', '', 'g')
     and regexp_replace(lower(e.university_id), '[^a-z0-9]', '', 'g')
           = regexp_replace(lower(btrim(p_university_id)), '[^a-z0-9]', '', 'g')
     and e.created_at < now() - interval '7 days'
     and not exists (select 1 from public.verifications v
                      where v.user_id = e.user_id
                        and v.status in ('pending review','approved'));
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

-- Evidence-delete race lock (M58 guard verbatim + FOR UPDATE).
create or replace function public.pm_guard_evidence_delete()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_order public.orders%rowtype;
begin
  if auth.uid() is null or public.pm_is_owner() then return OLD; end if;
  if OLD.order_id is null then return OLD; end if;
  select * into v_order from public.orders where id = OLD.order_id for update; -- M93 race lock
  if not found then return OLD; end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order has an open dispute — its evidence stays until the team resolves it.';
  end if;
  if v_order.return_status = 'opened' then
    raise exception 'This order has an open return — its evidence stays until the return is resolved.';
  end if;
  if OLD.verified and OLD.kind = 'unboxing' and v_order.status in ('delivered','released') then
    raise exception 'This unboxing video is the proof the delivery was confirmed with — it stays on the order.';
  end if;
  if OLD.verified and OLD.kind in ('packing','waybill','receipt')
     and v_order.status in ('shipped','delivered','released') then
    raise exception 'This is the proof the parcel shipped — it stays on the order.';
  end if;
  if OLD.kind = 'dispute' and exists (
    select 1 from public.disputes d
    where d.order_id = OLD.order_id
      and coalesce(d.resolved_at, 'infinity'::timestamptz) >= OLD.created_at
  ) then
    raise exception 'This video backs a dispute on this order — it stays as the record.';
  end if;
  if OLD.kind = 'return' and v_order.return_status is not null then
    raise exception 'These photos back a return on this order — they stay as the record.';
  end if;
  return OLD;
end $$;
revoke all on function public.pm_guard_evidence_delete() from public, anon, authenticated;
drop trigger if exists pm_guard_evidence_delete_trg on public.evidence;
create trigger pm_guard_evidence_delete_trg before delete on public.evidence
  for each row execute function public.pm_guard_evidence_delete();


-- ===========================================================================
-- Morning deep check 2026-12-28 additions. Each re-issued function
-- below is the latest live body plus the marked M93 change only.
-- ===========================================================================

-- 1) HIGH: handoff-code lock was broken. verify_seller_code counts
-- a wrong try, then logs wrong_code/handoff_locked as the buyer;
-- pm_guard_security_log refused those actions, rolling back the
-- whole RPC including the attempt count — unlimited guesses, and
-- an honest typo got a scary wrong error. Same for delivery PIN
-- logs. Exempt only the RPC-flagged logs, buyer-only.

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
    null; -- self-attributed participant note, low harm
  elsif NEW.action in ('wrong_code', 'handoff_locked') then
    -- M93: only verify_seller_code (flagged) may log these, buyer only.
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

-- 2) Seller @ID upserts: app upsert sets user_id+handle, but grants
-- allowed update(handle) only, so PostgREST ON CONFLICT DO UPDATE
-- could permission-deny (pending reservations silently never saved).
-- Triggers already refuse moving an ID to another account and RLS
-- pins rows to the owner, so granting update(user_id) is safe.
grant update (user_id, handle) on public.seller_handles to authenticated;
grant update (user_id, handle) on public.seller_handle_requests to authenticated;

-- 3) Seller @ID concatenation gaps (@teamrio, @pmowner, @helpme,
-- @staffonly): M92 reserved test + anchored concatenations.

create or replace function public.pm_m92_handle_reserved(p_handle text)
returns boolean language plpgsql immutable set search_path = public as $$
declare v_squashed text; v_notrail text;
begin
  v_squashed := replace(p_handle, '_', '');
  v_notrail := regexp_replace(v_squashed, '[0-9]+$', '');
  return v_squashed ~ 'admin|escrow|wallet|security|moderator|administrator|helpdesk|helpcenter|customerservice|supportdesk'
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
     or v_notrail ~ '^(rio|richard)(pm|team|staff|owner|official|support)$';
end $$;
revoke all on function public.pm_m92_handle_reserved(text) from public;
grant execute on function public.pm_m92_handle_reserved(text) to anon, authenticated;

-- 4) Handoff photo bytes: replace policy was dropped in M20; drop
-- again belt-and-braces so no same-path overwrite can return.
drop policy if exists "Students replace their own handoff photos" on storage.objects;

-- 5) Material swap-listing edit auto-declines pending offers:
-- add swap_video_url/category/delivery terms (M81 carry).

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
       or new.courier is distinct from old.courier) then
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

-- 6) Swap accept locks the listing row first, so a concurrent
-- order insert cannot both commit (M91 carry + FOR UPDATE).

create or replace function public.pm_m91_swap_accept_active()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if NEW.status = 'accepted' and OLD.status is distinct from 'accepted'
     and auth.uid() is not null then
    if OLD.expires_at is not null and OLD.expires_at <= now() then
      raise exception 'This swap offer has expired.';
    end if;
    perform 1 from public.listings where id = NEW.listing_id for update;
    -- Active alone is not enough (night check 2026-12-26): a
    -- direct-API order may not have flipped the listing yet.
    if not exists (select 1 from public.listings l
                   where l.id = NEW.listing_id and l.status = 'active')
       or exists (select 1 from public.orders o
                  where o.listing_id = NEW.listing_id
                    and o.status in ('reserved','paid','held','shipped','delivered')) then
      raise exception 'This item is no longer available for a swap.';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_swap_accept_active on public.swap_offers;
create trigger pm_m91_swap_accept_active before update on public.swap_offers
  for each row execute function public.pm_m91_swap_accept_active();
revoke all on function public.pm_m91_swap_accept_active() from public, anon, authenticated;

-- 7) Shipping advance after a refund_return decision that was
-- later superseded: latest outcome binds, like release legs
-- (M86 cross-leg guard carry).

create or replace function public.pm_m84_cross_leg_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_return_status text;
  v_latest_outcome text;
  v_partial integer;
  v_item integer; v_ship integer; v_hand integer;
begin
  if NEW.order_id is null then return NEW; end if;
  if NEW.kind not in ('release', 'refund', 'shipping_advance') then
    return NEW;
  end if;
  -- M86: lock the order row first (this trigger sorts before the
  -- ledger validator that used to take the lock), so a dispute
  -- filed / partial paid in the same moment cannot slip past.
  select return_status into v_return_status
    from public.orders where id = NEW.order_id for update;
  -- Buyer-fault remaining-shipping leg runs with a return opened
  -- and is exempt, same as M82's release branch.
  if NEW.kind = 'release'
     and coalesce(v_return_status, '') <> 'opened'
     and exists (select 1 from public.wallet_ledger
                  where order_id = NEW.order_id and kind = 'refund') then
    raise exception 'This order was already refunded — held money cannot also be released.';
  end if;
  if NEW.kind = 'refund'
     and coalesce(v_return_status, '') <> 'opened'
     and exists (select 1 from public.wallet_ledger
                  where order_id = NEW.order_id and kind = 'release') then
    raise exception 'This order was already released — held money cannot also be refunded.';
  end if;
  if NEW.kind = 'shipping_advance' then
    -- M93: only the LATEST resolved outcome binds the advance.
    select resolution_outcome into v_latest_outcome
      from public.disputes
     where order_id = NEW.order_id and status = 'resolved'
       and resolution_outcome is not null
     order by coalesce(resolved_at, created_at) desc
     limit 1;
    if v_latest_outcome = 'refund_return' then
      raise exception 'The team decided refund-and-return on this order — the shipping advance cannot also be paid.';
    end if;
    if exists (select 1 from public.wallet_ledger
                where order_id = NEW.order_id
                  and kind in ('refund', 'release')) then
      raise exception 'Part of this held money already moved — the shipping advance cannot also be paid.';
    end if;
    -- M85: a team partial release during a dispute used to cancel
    -- the promised shipping advance forever. Allow it while
    -- partial + advance still fits inside item + carrier money
    -- (the overpay case M84 guarded against stays refused).
    -- M86: bucket filter — partial legs are paired (held -X,
    -- available +X), so the unfiltered sum was always 0 and this
    -- cap never fired. abs(): the held advance leg is negative.
    select coalesce(sum(amount),0) into v_partial
      from public.wallet_ledger
     where order_id = NEW.order_id and kind = 'partial_release'
       and bucket = 'available';
    if v_partial > 0 then
      select item_price, shipping_fee, handling_fee
        into v_item, v_ship, v_hand
        from public.orders where id = NEW.order_id;
      if v_partial + abs(NEW.amount) >
         coalesce(v_item,0) + greatest(coalesce(v_ship,0) - coalesce(v_hand,0), 0) then
        raise exception 'Part of this held money already moved — the shipping advance cannot also be paid.';
      end if;
    end if;
  end if;
  -- M85: a dispute filed in the same moment as auto-release must
  -- win. No release leg while a dispute is open (partial_release
  -- is the team's dispute tool and is not affected; the
  -- buyer-fault return leg stays exempt via return 'opened').
  if NEW.kind = 'release'
     and coalesce(v_return_status, '') <> 'opened'
     and exists (select 1 from public.disputes
                  where order_id = NEW.order_id and status in ('open', 'under_review')) then
    raise exception 'A dispute is open on this order — held money cannot be released until the team resolves it.';
  end if;
  -- §3: latest resolved dispute outcome binds release legs.
  if NEW.kind = 'release'
     and coalesce(v_return_status, '') <> 'opened' then
    select resolution_outcome into v_latest_outcome
      from public.disputes
     where order_id = NEW.order_id and status = 'resolved'
       and resolution_outcome is not null
     order by coalesce(resolved_at, created_at) desc
     limit 1;
    if v_latest_outcome = 'refund_return' then
      raise exception 'The team decided refund-and-return on this order — held money cannot be released to the seller.';
    end if;
    -- M86: 'release_part' / 'other' also bind the FULL release —
    -- auto-release used to pay the remainder after a part release,
    -- making part + remainder = full. Amended 2026-12-22: partial
    -- release needs an OPEN dispute, so after resolution the only
    -- exits were refund or a new dispute. The team (owner) may
    -- still release the remainder deliberately; auto-release and
    -- buyer-confirm stay blocked.
    if v_latest_outcome in ('release_part', 'other')
       and not public.pm_is_owner() then
      raise exception 'The team decided a part release on this order — the rest cannot be released in full. Use partial release or refund for the remainder.';
    end if;
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_m84_cross_leg_guard() from public, anon, authenticated;
drop trigger if exists pm_m84_cross_leg on public.wallet_ledger;
create trigger pm_m84_cross_leg
  before insert on public.wallet_ledger
  for each row execute function public.pm_m84_cross_leg_guard();

-- 8) "New order" notice binds to the exact app template (M82
-- carry): prefix-only binding let a buyer push an official-looking
-- contact lure to the seller.

create or replace function public.pm_m81_bind_order_notices()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_order public.orders%rowtype; v_title text;
begin
  if new.sender_id is null or public.pm_is_owner() then return new; end if;
  if new.title = 'Shipping fee confirmed' then
    raise exception 'Only the PulseMarket team confirms shipping fees.';
  elsif new.title in ('New order', 'Buyer marked this order as paid', 'Rider assigned') then
    if coalesce(new.link, '') !~ '^/(order|tracking)/[0-9a-f-]{36}$' then
      raise exception 'That notification does not match a real order.';
    end if;
    v_id := substring(new.link from position('/' in substring(new.link from 2)) + 2)::uuid;
    select * into v_order from public.orders where id = v_id;
    if not found then raise exception 'That notification does not match a real order.'; end if;
    if new.title = 'New order' then
      select title into v_title from public.listings where id = v_order.listing_id;
      if v_order.buyer_id <> new.sender_id or v_order.seller_id <> new.user_id
         or v_order.created_at < now() - interval '1 hour'
         or coalesce(new.body, '') not in (
           'Order ' || v_order.code || ' was reserved for ' || coalesce(v_title,'') || ' — cash, paid face to face when you meet.',
           'Order ' || v_order.code || ' was reserved for ' || coalesce(v_title,'') || ' — the buyer will transfer the money to PulseMarket.') then
        raise exception 'That notification does not match a real order.';
      end if;
    elsif new.title = 'Buyer marked this order as paid' then
      if v_order.buyer_id <> new.sender_id or v_order.seller_id <> new.user_id
         or v_order.status not in ('paid','held','shipped','delivered','released')
         or position(v_order.code in coalesce(new.body, '')) = 0
         -- M82 amendment 2026-12-20: stripped-separator phone
         -- check (spaced/dashed numbers) + wa.me/t.me/tiktok.
         -- The real body (orders.js markPaid) carries only the
         -- order total (under 11 straight digits) and code.
         or lower(coalesce(new.body,'')) ~ '(https?://|www\.|\mwa\.me\M|\mt\.me/|\mwhatsapp\M|\mtelegram\M|\minstagram\M|\mtiktok\M)'
         or regexp_replace(coalesce(new.body,''), '[\s.\-_/(),*#+|:~=;]', '', 'g')
            ~ '(\+?234|0)[789][01][0-9]{8}' then -- M82 no contact suffix
        raise exception 'That notification does not match a real payment.';
      end if;
    else
      -- M82 amendment 2026-12-20: bind to the exact app template
      -- (shipping.js updateRiderDetails saves rider_name/phone on
      -- the order, then notifies with this body), so no extra
      -- contact text can ride along beyond the one legit rider
      -- phone already stored on the order.
      if v_order.seller_id <> new.sender_id or v_order.buyer_id <> new.user_id
         or coalesce(v_order.rider_name, '') = ''
         or coalesce(v_order.rider_phone, '') = ''
         or coalesce(new.body, '') <>
            'The rider for order ' || v_order.code || ' is '
            || v_order.rider_name || ' — ' || v_order.rider_phone || '.' then -- M82
        raise exception 'That notification does not match a real rider.';
      end if;
    end if;
  elsif new.title = 'New message' then
    if coalesce(new.link, '') !~ '^/chat/[0-9a-f-]{36}$' then
      raise exception 'That notification does not match a real message.';
    end if;
    v_id := substring(new.link from 7)::uuid;
    if not exists (select 1 from public.messages m
                    join public.conversations c on c.id = m.conversation_id
                    where m.conversation_id = v_id
                      and m.sender_id = new.sender_id
                      and m.created_at > now() - interval '1 hour'
                      and btrim(left(coalesce(m.body, ''), 120)) = btrim(coalesce(new.body, '')) -- M82
                      and ((c.buyer_id = new.sender_id and c.seller_id = new.user_id)
                        or (c.seller_id = new.sender_id and c.buyer_id = new.user_id))) then
      raise exception 'That notification does not match a real message.';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.pm_m81_bind_order_notices() from public, anon, authenticated;
drop trigger if exists pm_m81_bind_order_notices on public.notifications;
create trigger pm_m81_bind_order_notices
  before insert on public.notifications
  for each row execute function public.pm_m81_bind_order_notices();

-- 9) Offer/meetup/swap notices: spelled-out phone numbers refused,
-- identical repeats deduped for 1 hour (M85 carry).

create or replace function public.pm_m79_bind_offer_notices()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_conv uuid; v_listing uuid; v_clean text; v_spelled text;
begin
  if new.sender_id is null or public.pm_is_owner() then return new; end if;
  -- M82 amendment 2026-12-20: the real app bodies for these
  -- titles are fixed templates (chat.js sendOffer/respondOffer/
  -- schedulePickup/cancelPickupTicket; M59 swap-offer trigger)
  -- carrying only an amount (max 8 digits, offer cap ₦50,000,000),
  -- a fixed-list meetup spot + date/time, or a listing/offer
  -- title — none legitimately carries a link, social handle or
  -- phone. Refuse contact suffixes dressed as an app notice.
  -- Separators are stripped before the phone check so
  -- "0803 123 4567" / "0803-123-4567" cannot slip past; amounts
  -- and meetup dates stay under 11 straight digits, so they
  -- cannot false-positive. "TikTok-style"-type product words
  -- (allowed in listing titles by M73) are blanked first, so an
  -- honest swap-offer notice naming such a listing still lands.
  if new.title in ('Bargain confirmed','Offer accepted','Bargain declined','Offer declined',
                   'New offer','Bargain price','Meetup planned','Meetup cancelled',
                   'New swap offer','Swap update') then
    v_clean := regexp_replace(lower(coalesce(new.body,'')),
      '\m(instagram|telegram|tiktok|whatsapp)[- ](worthy|themed|style)\M', ' ', 'g');
    -- M85: bare platform words are exempt for swap notices only —
    -- their server-templated body embeds the listing/offer title,
    -- and honest titles like "WhatsApp shoes" / "Instagram dress"
    -- (allowed by M73) made the notice insert roll back the whole
    -- swap offer. Links/phones/handles still refused for all.
    -- M93: fold spelled digits before the phone check.
    v_spelled := lower(coalesce(new.body,''));
    v_spelled := regexp_replace(v_spelled, '\m(zero|oh|nought|naught|nil)\M', '0', 'g');
    v_spelled := regexp_replace(v_spelled, '\mone\M', '1', 'g');
    v_spelled := regexp_replace(v_spelled, '\mtwo\M', '2', 'g');
    v_spelled := regexp_replace(v_spelled, '\mthree\M', '3', 'g');
    v_spelled := regexp_replace(v_spelled, '\mfour\M', '4', 'g');
    v_spelled := regexp_replace(v_spelled, '\mfive\M', '5', 'g');
    v_spelled := regexp_replace(v_spelled, '\msix\M', '6', 'g');
    v_spelled := regexp_replace(v_spelled, '\mseven\M', '7', 'g');
    v_spelled := regexp_replace(v_spelled, '\meight\M', '8', 'g');
    v_spelled := regexp_replace(v_spelled, '\mnine\M', '9', 'g');
    if regexp_replace(v_spelled, '[\s.\-_/(),*#+|:~=;]', '', 'g')
         ~ '(\+?234|0)[789][01][0-9]{8}' then
      raise exception 'That notification does not match a real offer.';
    end if;
    if v_clean ~ '(https?://|www\.|\mwa\.me\M|\mt\.me/)'
       or (new.title not in ('New swap offer','Swap update')
           and v_clean ~ '(\mwhatsapp\M|\mtelegram\M|\minstagram\M|\mtiktok\M)')
       or v_clean ~ '@[\w.]{3,}'
       or regexp_replace(coalesce(new.body,''), '[\s.\-_/(),*#+|:~=;]', '', 'g')
          ~ '(\+?234|0)[789][01][0-9]{8}' then
      raise exception 'That notification does not match a real offer.';
    end if;
    -- M82 amendment: declined/cancelled notices may now name an
    -- event of any age (stale honest notices must land), so the
    -- same sender may not repeat the same one to the same person
    -- within 24 hours. The advisory lock serialises concurrent
    -- repeats so two at once cannot both pass. notifyUser()
    -- swallows refusals, so a dropped repeat never breaks the
    -- decline/cancel itself.
    -- M93: identical repeat notices deduped for 1 hour.
    if new.title in ('New offer','Bargain price','Meetup planned','New swap offer','Swap update') then
      perform pg_advisory_xact_lock(727003,
        hashtext(new.sender_id::text || ':' || new.user_id::text
                 || ':' || new.title || ':' || coalesce(new.link,'') || ':' || coalesce(new.body,'')));
      if exists (select 1 from public.notifications n
                  where n.user_id = new.user_id
                    and n.sender_id = new.sender_id
                    and n.title = new.title
                    and n.link is not distinct from new.link
                    and n.body is not distinct from new.body
                    and n.created_at > now() - interval '1 hour') then
        raise exception 'That notification was already sent.';
      end if;
    end if;
    if new.title in ('Bargain declined','Offer declined','Meetup cancelled') then
      perform pg_advisory_xact_lock(727002,
        hashtext(new.sender_id::text || ':' || new.user_id::text
                 || ':' || new.title || ':' || coalesce(new.link,'')));
      if exists (select 1 from public.notifications n
                  where n.user_id = new.user_id
                    and n.sender_id = new.sender_id
                    and n.title = new.title
                    and n.link is not distinct from new.link
                    and n.created_at > now() - interval '24 hours') then
        raise exception 'That notification was already sent.';
      end if;
    end if;
  end if;
  if new.title in ('Bargain confirmed','Offer accepted','Bargain declined','Offer declined',
                   'New offer','Bargain price') then
    if coalesce(new.link,'') !~ '^/chat/[0-9a-f-]{36}$' then
      raise exception 'That notification does not match a real offer.';
    end if;
    v_conv := substring(new.link from 7)::uuid;
    if new.title in ('New offer','Bargain price') then
      if not exists (select 1 from public.messages m
                      join public.conversations c on c.id = m.conversation_id
                      where m.conversation_id = v_conv
                        and m.sender_id = new.sender_id
                        and m.offer_amount is not null
                        and coalesce(m.offer_status,'pending') = 'pending'
                        and m.created_at > now() - interval '1 hour'
                        and ((c.buyer_id = new.sender_id and c.seller_id = new.user_id)
                          or (c.seller_id = new.sender_id and c.buyer_id = new.user_id))) then
        raise exception 'That notification does not match a real offer.';
      end if;
    else
      if not exists (select 1 from public.messages m
                      join public.conversations c on c.id = m.conversation_id
                      where m.conversation_id = v_conv
                        and m.sender_id = new.user_id
                        and m.offer_amount is not null
                        and m.offer_status = case when new.title like '%confirmed' or new.title like '%accepted'
                                                  then 'accepted' else 'declined' end
                        and (new.title like '%declined' or m.created_at > now() - interval '7 days') -- M82: stale offer decline is honest
                        and ((c.buyer_id = new.sender_id and c.seller_id = new.user_id)
                          or (c.seller_id = new.sender_id and c.buyer_id = new.user_id))) then
        raise exception 'That notification does not match a real offer.';
      end if;
    end if;
  elsif new.title in ('Meetup planned','Meetup cancelled') then
    -- Night check 2026-12-18: fake meetup lure/cancel was unbound.
    if coalesce(new.link,'') !~ '^/chat/[0-9a-f-]{36}$' then
      raise exception 'That notification does not match a real meetup.';
    end if;
    v_conv := substring(new.link from 7)::uuid;
    if not exists (select 1 from public.pickup_tickets t
                    join public.conversations c on c.id = t.conversation_id
                    where t.conversation_id = v_conv
                      and t.status = case when new.title = 'Meetup planned' then 'scheduled' else 'cancelled' end
                      and (new.title = 'Meetup cancelled' or t.created_at > now() - interval '7 days') -- M82
                      and ((c.buyer_id = new.sender_id and c.seller_id = new.user_id)
                        or (c.seller_id = new.sender_id and c.buyer_id = new.user_id))) then
      raise exception 'That notification does not match a real meetup.';
    end if;
  elsif new.title in ('New swap offer','Swap update') then
    if coalesce(new.link,'') !~ '^/listing/[0-9a-f-]{36}$' then
      raise exception 'That notification does not match a real swap offer.';
    end if;
    v_listing := substring(new.link from 10)::uuid;
    if not exists (select 1 from public.swap_offers o
                    join public.listings l on l.id = o.listing_id
                    where o.listing_id = v_listing
                      and o.created_at > now() - interval '30 days' -- M82 widened
                      and ((o.offerer_id = new.sender_id and l.seller_id = new.user_id)
                        or (l.seller_id = new.sender_id and o.offerer_id = new.user_id))) then
      raise exception 'That notification does not match a real swap offer.';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.pm_m79_bind_offer_notices() from public, anon, authenticated;
drop trigger if exists pm_m79_bind_offer_notices on public.notifications;
create trigger pm_m79_bind_offer_notices
  before insert on public.notifications
  for each row execute function public.pm_m79_bind_offer_notices();

-- 10) Shipping-proof approval binds to current state: no re-approve,
-- no approve while frozen or GIG direct-pay (M69 carry). Confirm in
-- the app already echoes the waybill.

create or replace function public.approve_shipping_proof(p_order_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_order public.orders%rowtype;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can approve shipping proof.';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'Order not found.'; end if;
  if v_order.shipping_proof_approved_at is not null then
    raise exception 'This shipping proof was already approved.';
  end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — resolve the dispute before approving shipping proof.';
  end if;
  if coalesce(v_order.gig_direct_pay, false) then
    raise exception 'PulseMarket paid GIG directly — there is no seller shipping advance to approve.';
  end if;
  if v_order.status not in ('shipped', 'delivered')
     or nullif(btrim(coalesce(v_order.waybill_number, '')), '') is null
     or v_order.waybill_photo is null or v_order.receipt_photo is null then
    raise exception 'This order has no complete shipping proof to approve.';
  end if;
  perform set_config('pulsemarket.proof_approval_rpc', 'true', true);
  update public.orders
     set shipping_proof_approved_at = now(),
         shipping_proof_approved_by = auth.uid(),
         updated_at = now()
   where id = p_order_id;
end $$;
revoke execute on function public.approve_shipping_proof(uuid) from public, anon;
grant execute on function public.approve_shipping_proof(uuid) to authenticated;

-- 11) Verification resubmit corrections. A rejected user could edit
-- name/country or university/student ID/email in the form, but the
-- resubmit RPCs took photos only and silently kept the old values
-- (typo trap). Corrections now travel with the resubmit, validated
-- server-side, only from 'rejected'. Approved identity stays locked.
-- Guard = M26 body + marked M93 branch changes.

create or replace function public.pm_validate_verification_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_resubmit boolean := coalesce(current_setting('pulsemarket.verification_resubmit', true) = 'true', false);
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  -- Milestone 17 resubmit path: resubmit_verification() sets the
  -- transaction flag 'pulsemarket.verification_resubmit' (the same
  -- pattern as the handoff flag the flagged check below
  -- recognises), and the RPC itself already checked the caller is
  -- the row owner and the row is 'rejected'. Only exactly rejected
  -- -> 'pending review' may pass here, and only with new ID
  -- photos — every other column is still locked, so university /
  -- student ID / student email / invite code / referral /
  -- chat_verified_only cannot move on a resubmit.
  -- (M19) replace_verification_photos() sets the same flag, and
  -- its RPC already checked the row is 'pending review', so the
  -- branch also allows 'pending review' -> 'pending review' with
  -- new photos — and nothing else. Both RPCs clear the rejection
  -- reason/note, so they must end up null here.
  if v_resubmit then
    if auth.uid() <> OLD.user_id then
      raise exception 'Only the student can resubmit their own verification.';
    end if;
    if OLD.status not in ('rejected', 'pending review') or NEW.status <> 'pending review' then
      raise exception 'A resubmission can only move a rejected or waiting verification back to pending review.';
    end if;
    if NEW.flagged is distinct from OLD.flagged
      or NEW.invite_code is distinct from OLD.invite_code
      or NEW.referred_by is distinct from OLD.referred_by
      or NEW.chat_verified_only is distinct from OLD.chat_verified_only
      or NEW.account_type is distinct from OLD.account_type
      or NEW.user_id is distinct from OLD.user_id then
      raise exception 'A resubmission can only update the ID photos and corrected details.';
    end if;
    -- M93: identity corrections only from a rejected row (never a
    -- pending photo replace), validated like the form.
    if OLD.status <> 'rejected'
       and (NEW.university is distinct from OLD.university
         or NEW.student_id is distinct from OLD.student_id
         or NEW.student_email is distinct from OLD.student_email
         or NEW.full_name is distinct from OLD.full_name
         or NEW.country is distinct from OLD.country
         or NEW.currency is distinct from OLD.currency) then
      raise exception 'Details can only be corrected when resubmitting a rejected verification.';
    end if;
    if OLD.status = 'rejected' and coalesce(NEW.account_type, 'student') = 'ordinary' then
      if char_length(btrim(coalesce(NEW.full_name,''))) not between 2 and 100
         or btrim(coalesce(NEW.full_name,'')) !~ '[[:alpha:]]'
         or char_length(btrim(coalesce(NEW.country,''))) not between 2 and 80
         or btrim(coalesce(NEW.country,'')) !~ '[[:alpha:]]'
         or coalesce(NEW.currency,'') !~ '^[A-Z]{3}$'
         or coalesce(NEW.full_name,'') ~ '[[:cntrl:]]'
         or coalesce(NEW.country,'') ~ '[[:cntrl:]]' then
        raise exception 'Check your name and country and try again.';
      end if;
    elsif OLD.status = 'rejected' then
      if char_length(btrim(coalesce(NEW.university,''))) not between 2 and 160
         or char_length(regexp_replace(lower(coalesce(NEW.university,'')), '[^a-z0-9]', '', 'g')) < 2
         or char_length(btrim(coalesce(NEW.student_id,''))) not between 2 and 50
         or char_length(regexp_replace(lower(coalesce(NEW.student_id,'')), '[^a-z0-9]', '', 'g')) < 2
         or char_length(btrim(coalesce(NEW.student_email,''))) > 120
         or (nullif(btrim(coalesce(NEW.student_email,'')),'') is not null
             and btrim(NEW.student_email) !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$')
         or coalesce(NEW.university,'') ~ '[[:cntrl:]]'
         or coalesce(NEW.student_id,'') ~ '[[:cntrl:]]'
         or coalesce(NEW.student_email,'') ~ '[[:cntrl:]]' then
        raise exception 'Check your student details and try again.';
      end if;
    end if;
    -- (M25) Photo rules branch on account type. Student rows keep
    -- the M19 checks verbatim (both ID photos, own folder).
    -- Ordinary rows have no student ID photos: the resubmit /
    -- replace needs the selfie (face_photo_url) instead, in the
    -- caller's own folder, and the optional government ID photo
    -- (gov_id_front_url) must be in the caller's own folder and
    -- a different file from the selfie when one is given.
    if coalesce(NEW.account_type, 'student') = 'ordinary' then
      if NEW.face_photo_url is null or btrim(NEW.face_photo_url) = '' then
        raise exception 'A resubmission needs a selfie photo for face verification.';
      end if;
      if split_part(NEW.face_photo_url, '?', 1) not like auth.uid()::text || '/%' then
        raise exception 'The selfie must be a photo you uploaded from this app.';
      end if;
      if NEW.gov_id_front_url is not null and btrim(NEW.gov_id_front_url) <> '' then
        if split_part(NEW.gov_id_front_url, '?', 1) not like auth.uid()::text || '/%' then
          raise exception 'The ID photo must be a photo you uploaded from this app.';
        end if;
        if NEW.gov_id_front_url = NEW.face_photo_url then
          raise exception 'The selfie and the ID photo must be different files.';
        end if;
      end if;
    else
      if NEW.id_front_url is null or btrim(NEW.id_front_url) = ''
        or NEW.id_back_url is null or btrim(NEW.id_back_url) = ''
        or NEW.id_front_url = NEW.id_back_url then
        raise exception 'A resubmission needs photos of the front and back of your student ID.';
      end if;
      if split_part(NEW.id_front_url, '?', 1) not like auth.uid()::text || '/%'
        or split_part(NEW.id_back_url, '?', 1) not like auth.uid()::text || '/%' then
        raise exception 'The ID photos must be photos you uploaded from this app.';
      end if;
    end if;
    -- (M19) A resubmit / replace clears the earlier rejection
    -- reason and note — it must never smuggle a new one in.
    if NEW.rejection_reason is not null or NEW.rejection_note is not null then
      raise exception 'A resubmission clears the earlier rejection reason.';
    end if;
    return NEW;
  end if;
  -- (M18) ID photos can only change through resubmit_verification()
  -- (the branch above, which returns early). A direct update that
  -- swaps the photo URLs is refused — otherwise the resubmit RPC's
  -- own-folder check means nothing.
  -- (M19) Same for replace_verification_photos(): the branch above
  -- is the only way photos change.
  -- (M25) Same branch as above, outside the resubmit flag:
  -- photo URLs can only change through the resubmit / replace
  -- RPCs. Student rows lock the two ID photos; ordinary rows
  -- lock the selfie and the optional government ID photo instead.
  -- (M26, H5) Cross-type photo lock. The old if/else branched
  -- on NEW.account_type only and locked only the row's own-type
  -- photos, so a student row could freely gain a selfie + gov ID
  -- photo and then flip to ordinary in a second statement with
  -- no face review. Each branch below fires when EITHER side is
  -- that type, and each branch locks BOTH photo sets: own-type
  -- photos stay locked exactly as before, and the other type's
  -- photos are locked too. Net effect on a direct (non-resubmit,
  -- non-owner) update: all four photo columns are locked, which
  -- is what the comments above already promise. The resubmit
  -- branch returns early and the owner bypass at the top returns
  -- NEW, so both legitimate paths are untouched.
  -- Verify: as a student, a direct UPDATE setting face_photo_url
  -- must fail; as an ordinary user, a direct UPDATE setting
  -- id_front_url must fail; a resubmit RPC still changes photos.
  if coalesce(OLD.account_type, 'student') = 'student'
    or coalesce(NEW.account_type, 'student') = 'student' then
    if NEW.id_front_url is distinct from OLD.id_front_url
      or NEW.id_back_url is distinct from OLD.id_back_url then
      raise exception 'ID photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
    if NEW.face_photo_url is distinct from OLD.face_photo_url
      or NEW.gov_id_front_url is distinct from OLD.gov_id_front_url then
      raise exception 'Face verification photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
  end if;
  if coalesce(OLD.account_type, 'student') = 'ordinary'
    or coalesce(NEW.account_type, 'student') = 'ordinary' then
    if NEW.face_photo_url is distinct from OLD.face_photo_url
      or NEW.gov_id_front_url is distinct from OLD.gov_id_front_url then
      raise exception 'Face verification photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
    if NEW.id_front_url is distinct from OLD.id_front_url
      or NEW.id_back_url is distinct from OLD.id_back_url then
      raise exception 'ID photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
  end if;
  -- (M26, H5 + M6) Once approved, the verified identity is
  -- frozen: a direct update must not change account_type,
  -- full_name, country or currency. The owner bypass at the top
  -- of this function still lets the team correct a row, and the
  -- resubmit branch above only runs for rejected / pending-review
  -- rows, so neither legitimate path is affected. Pending rows
  -- are deliberately NOT locked here (see the section header):
  -- a pending flip is still reviewed under the new type.
  -- Verify: as the user, UPDATE verifications SET country =
  -- 'Ghana' on an approved row must fail with the message below;
  -- the same update on a pending row must pass this check.
  if OLD.status = 'approved' then
    if NEW.account_type is distinct from OLD.account_type
      or NEW.full_name is distinct from OLD.full_name
      or NEW.country is distinct from OLD.country
      or NEW.currency is distinct from OLD.currency then
      raise exception 'Account type, name, country and currency cannot be changed after verification is approved.';
    end if;
  end if;
  -- (M19) The rejection reason and note are set only by the team
  -- review RPC (§3). A student writing them directly — e.g. to
  -- fake a rejection, or to wipe a real one — is refused.
  if NEW.rejection_reason is distinct from OLD.rejection_reason
    or NEW.rejection_note is distinct from OLD.rejection_note then
    raise exception 'Only the PulseMarket team can set a rejection reason.';
  end if;
  if NEW.status is distinct from OLD.status then
    raise exception 'Only the PulseMarket team can change a verification status.';
  end if;
  if NEW.flagged is distinct from OLD.flagged
    and not coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false) then
    raise exception 'Only the PulseMarket team can flag an account.';
  end if;
  if NEW.university is distinct from OLD.university
    or NEW.student_id is distinct from OLD.student_id
    or NEW.student_email is distinct from OLD.student_email
  then
    raise exception 'University, student ID and student email cannot be changed after verification is submitted.';
  end if;
  -- (DB-9) Invite codes may be backfilled exactly once: rows created
  -- before invite codes existed have invite_code NULL, and
  -- getOrCreateInviteCode() fills it in. Any other change is refused.
  if NEW.invite_code is distinct from OLD.invite_code
    and OLD.invite_code is not null
  then
    raise exception 'Invite code cannot be changed after verification is submitted.';
  end if;
  if NEW.referred_by is distinct from OLD.referred_by then
    if OLD.referred_by is not null then
      raise exception 'A referral cannot be changed once recorded.';
    end if;
    if NEW.referred_by = NEW.invite_code then
      raise exception 'You cannot refer yourself.';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_verification_update_trg on public.verifications;
create trigger pm_validate_verification_update_trg
  before update on public.verifications
  for each row execute function public.pm_validate_verification_update();
revoke all on function public.pm_validate_verification_update() from public, anon, authenticated;

-- Student resubmit RPC (M36 carry + optional corrected details).
-- Drop+recreate with defaults so old 2-arg calls still work.
drop function if exists public.resubmit_verification(text, text);

create function public.resubmit_verification(p_front_url text, p_back_url text,
  p_university text default null, p_student_id text default null, p_student_email text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_front text;
  v_back text;
  v_account_type text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to resubmit your verification.';
  end if;
  if p_front_url is null or btrim(p_front_url) = ''
    or p_back_url is null or btrim(p_back_url) = '' then
    raise exception 'Add photos of the front and back of your student ID.';
  end if;
  if p_front_url = p_back_url then
    raise exception 'The front and back photos must be different files.';
  end if;
  -- (M18) CRITICAL FIX: the app stores BARE storage paths
  -- ('<uid>/front-<ms>.jpg'), never public URLs — see
  -- src/lib/listings.js. M17's '%verification-ids/<uid>/%' pattern
  -- could never match a bare path, so EVERY resubmit was refused
  -- and a rejected student could never resubmit. The path must
  -- start with the caller's own uid folder, and the object must
  -- actually exist in the private bucket.
  if split_part(p_front_url, '?', 1) not like auth.uid()::text || '/%'
    or split_part(p_back_url, '?', 1) not like auth.uid()::text || '/%'
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'verification-ids'
        and name = split_part(p_front_url, '?', 1)
    )
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'verification-ids'
        and name = split_part(p_back_url, '?', 1)
    ) then
    raise exception 'The ID photos must be photos you uploaded from this app.';
  end if;
  select status, id_front_url, id_back_url, account_type into v_status, v_front, v_back, v_account_type
    from public.verifications
    where user_id = auth.uid();
  if not found then
    raise exception 'You have no verification to resubmit — submit it first.';
  end if;
  -- (M25) Student RPC only: an ordinary row must use the face
  -- verification flow (resubmit_face_verification in §7).
  if v_account_type = 'ordinary' then
    raise exception 'This is for student verifications — ordinary (non-student) verifications use the face verification flow.';
  end if;
  -- (M20) Rejected rows resubmit as before. A pending row resubmits
  -- ONLY when it is missing a photo — the rows M17 let through
  -- without photos. A pending row with both photos uses Replace
  -- photos instead (and, until APP-1 is fixed, the team rejects it
  -- so the student can resubmit normally).
  if v_status = 'pending review' then
    if nullif(btrim(coalesce(v_front, '')), '') is not null
      and nullif(btrim(coalesce(v_back, '')), '') is not null then
      raise exception 'Your photos are already in — use Replace photos while you wait, or wait for the team review.';
    end if;
  elsif v_status <> 'rejected' then
    raise exception 'Only a rejected verification can be resubmitted.';
  end if;
  -- (M36) A resubmit must actually change a photo: submitting
  -- the same two URLs again is a no-op that would otherwise flip
  -- a rejected row back to 'pending review' with nothing new for
  -- the team to review. v_front / v_back are the row's current
  -- URLs, loaded above.
  if p_front_url = v_front and p_back_url = v_back then
    raise exception 'Submit different ID photos — these are the same photos that were already rejected.';
  end if;
  -- Transaction-local flag (gone at commit) that the update trigger
  -- in section 6 recognises. Set it here, inside the RPC, and
  -- nowhere else: the app cannot set it through PostgREST.
  perform set_config('pulsemarket.verification_resubmit', 'true', true);
  update public.verifications
    set status = 'pending review',
        id_front_url = p_front_url,
        id_back_url = p_back_url,
        -- M93: corrected details (rejected rows only; guard checks).
        university = case when v_status = 'rejected' and nullif(btrim(coalesce(p_university,'')),'') is not null
                          then btrim(p_university) else university end,
        student_id = case when v_status = 'rejected' and nullif(btrim(coalesce(p_student_id,'')),'') is not null
                          then btrim(p_student_id) else student_id end,
        student_email = case when v_status = 'rejected' and p_student_email is not null
                             then nullif(btrim(p_student_email),'') else student_email end,
        -- (M19) A resubmit clears the rejection reason and note.
        rejection_reason = null,
        rejection_note = null
    where user_id = auth.uid();
end;
$$;
revoke execute on function public.resubmit_verification(text, text, text, text, text) from public, anon;
grant execute on function public.resubmit_verification(text, text, text, text, text) to authenticated;

-- Ordinary resubmit RPC (M25 carry + optional corrected details).
drop function if exists public.resubmit_face_verification(text, text);

create function public.resubmit_face_verification(p_face_path text, p_gov_id_path text,
  p_full_name text default null, p_country text default null, p_currency text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_account_type text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to resubmit your verification.';
  end if;
  if p_face_path is null or btrim(p_face_path) = '' then
    raise exception 'Add a selfie photo for face verification.';
  end if;
  if p_gov_id_path is not null and btrim(p_gov_id_path) <> ''
    and p_gov_id_path = p_face_path then
    raise exception 'The selfie and the ID photo must be different files.';
  end if;
  -- (M19, student RPCs verbatim) Bare storage paths
  -- ('<uid>/selfie-<ms>.jpg'), in the caller's own folder, and
  -- the object must actually exist in the private bucket. The
  -- gov ID is optional: its checks run only when one is given.
  if split_part(p_face_path, '?', 1) not like auth.uid()::text || '/%'
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'verification-ids'
        and name = split_part(p_face_path, '?', 1)
    )
    or (p_gov_id_path is not null and btrim(p_gov_id_path) <> ''
      and (split_part(p_gov_id_path, '?', 1) not like auth.uid()::text || '/%'
        or not exists (
          select 1 from storage.objects
          where bucket_id = 'verification-ids'
            and name = split_part(p_gov_id_path, '?', 1)
        ))) then
    raise exception 'The selfie must be a photo you uploaded from this app.';
  end if;
  select status, account_type into v_status, v_account_type
    from public.verifications
    where user_id = auth.uid();
  if not found then
    raise exception 'You have no verification to resubmit — submit it first.';
  end if;
  if coalesce(v_account_type, 'student') <> 'ordinary' then
    raise exception 'This is for ordinary (non-student) verifications — student verifications use the student photo flow.';
  end if;
  if v_status <> 'rejected' then
    raise exception 'Only a rejected verification can be resubmitted.';
  end if;
  -- Transaction-local flag (gone at commit) that the update trigger
  -- recognises. Set it here, inside the RPC, and nowhere else: the
  -- app cannot set it through PostgREST. (Same flag as the student
  -- RPCs in m19/02-verification.sql §4–§5.)
  perform set_config('pulsemarket.verification_resubmit', 'true', true);
  update public.verifications
    set status = 'pending review',
        face_photo_url = p_face_path,
        gov_id_front_url = p_gov_id_path,
        full_name = coalesce(nullif(btrim(coalesce(p_full_name,'')),''), full_name),
        country = coalesce(nullif(btrim(coalesce(p_country,'')),''), country),
        currency = coalesce(nullif(upper(btrim(coalesce(p_currency,''))),''), currency),
        -- (M19) A resubmit clears the rejection reason and note.
        rejection_reason = null,
        rejection_note = null
    where user_id = auth.uid();
end;
$$;

revoke execute on function public.resubmit_face_verification(text, text, text, text, text) from public, anon;
grant execute on function public.resubmit_face_verification(text, text, text, text, text) to authenticated;

-- 12) Return open/withdraw loop: one re-open after a withdrawal,
-- then team-only. Counter is server-stamped; app twin in shipping.js.
alter table public.orders add column if not exists return_withdrawals integer not null default 0;
create or replace function public.pm_m93_return_withdrawal_cap()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then
    if auth.uid() is null then NEW.return_withdrawals := coalesce(OLD.return_withdrawals, 0);
    return NEW;
  end if;
  if NEW.return_status = 'opened' and OLD.return_status is distinct from 'opened'
     and coalesce(OLD.return_withdrawals, 0) >= 2 then
    raise exception 'This return was opened and withdrawn twice — email pulsemarketsupport@gmail.com with the order code and the team will look into it.';
  end if;
  if OLD.return_status = 'opened' and NEW.return_status = 'withdrawn' then
    NEW.return_withdrawals := coalesce(OLD.return_withdrawals, 0) + 1;
  else
    NEW.return_withdrawals := coalesce(OLD.return_withdrawals, 0);
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m93_return_withdrawal_cap() from public, anon, authenticated;
drop trigger if exists pm_m93_return_withdrawal_cap on public.orders;
create trigger pm_m93_return_withdrawal_cap before update on public.orders
  for each row execute function public.pm_m93_return_withdrawal_cap();

-- 13) Swap exchange timestamps are server-stamped and frozen once
-- set; swap money amounts must be whole numbers.
create or replace function public.pm_a93_swap_stamp()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if tg_op = 'INSERT' then
    NEW.owner_shipped_at := null; NEW.offerer_shipped_at := null;
    NEW.owner_received_at := null; NEW.offerer_received_at := null;
    if coalesce(NEW.money_amount,0) <> trunc(coalesce(NEW.money_amount,0))
       or coalesce(NEW.top_up_amount,0) <> trunc(coalesce(NEW.top_up_amount,0))
       or coalesce(NEW.offer_estimate,0) <> trunc(coalesce(NEW.offer_estimate,0)) then
      raise exception 'Swap money amounts must be whole numbers.';
    end if;
    if coalesce(NEW.offer_type,'item') <> 'money' then NEW.money_amount := null; end if;
    return NEW;
  end if;
  if OLD.owner_shipped_at is not null and NEW.owner_shipped_at is distinct from OLD.owner_shipped_at then
    raise exception 'Swap shipping steps cannot be changed once recorded.';
  end if;
  if OLD.offerer_shipped_at is not null and NEW.offerer_shipped_at is distinct from OLD.offerer_shipped_at then
    raise exception 'Swap shipping steps cannot be changed once recorded.';
  end if;
  if OLD.owner_received_at is not null and NEW.owner_received_at is distinct from OLD.owner_received_at then
    raise exception 'Swap receipt steps cannot be changed once recorded.';
  end if;
  if OLD.offerer_received_at is not null and NEW.offerer_received_at is distinct from OLD.offerer_received_at then
    raise exception 'Swap receipt steps cannot be changed once recorded.';
  end if;
  if OLD.owner_shipped_at is null and NEW.owner_shipped_at is not null then NEW.owner_shipped_at := now(); end if;
  if OLD.offerer_shipped_at is null and NEW.offerer_shipped_at is not null then NEW.offerer_shipped_at := now(); end if;
  if OLD.owner_received_at is null and NEW.owner_received_at is not null then NEW.owner_received_at := now(); end if;
  if OLD.offerer_received_at is null and NEW.offerer_received_at is not null then NEW.offerer_received_at := now(); end if;
  return NEW;
end $$;
revoke all on function public.pm_a93_swap_stamp() from public, anon, authenticated;
drop trigger if exists pm_a93_swap_stamp on public.swap_offers;
create trigger pm_a93_swap_stamp before insert or update on public.swap_offers
  for each row execute function public.pm_a93_swap_stamp();

-- 14) Contact-guard DB mirror gaps (swap/rating/checkpoint/listing):
-- bare @handle, platform+handle, link-in-bio, bank details and the
-- 2026-12-28 app patterns. Product words still pass.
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
  v := regexp_replace(v, '\m(handle is leather|leather handle|bag handle|handle is broken|discord server|imo state|opay app)\M', ' ', 'g');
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

-- 15) Half-written shipping advance: both legs must land in one
-- statement (app already writes them together). A lone held leg
-- deadlocked return/refund. Existing lone legs, if any, still need
-- a team SQL-Editor repair — check before running (see header).
create or replace function public.pm_m93_advance_pair()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (
    select 1 from new_rows n
    where n.kind = 'shipping_advance' and n.bucket = 'held' and n.order_id is not null
      and not exists (select 1 from public.wallet_ledger w
                      where w.order_id = n.order_id and w.kind = 'shipping_advance'
                        and w.bucket = 'available')
  ) then
    raise exception 'A shipping advance must move both legs together.';
  end if;
  return null;
end $$;
revoke all on function public.pm_m93_advance_pair() from public, anon, authenticated;
drop trigger if exists pm_m93_advance_pair on public.wallet_ledger;
create trigger pm_m93_advance_pair after insert on public.wallet_ledger
  referencing new table as new_rows
  for each statement execute function public.pm_m93_advance_pair();

-- 16) Seller debt must equal the advance exactly: an under-recorded
-- debt bricked the refund flip with no correcting row allowed.
create or replace function public.pm_m93_debt_exact()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_advance integer;
begin
  if NEW.kind <> 'debt' or NEW.order_id is null or auth.uid() is null then return NEW; end if;
  select coalesce(sum(amount),0) into v_advance from public.wallet_ledger
   where order_id = NEW.order_id and kind = 'shipping_advance' and bucket = 'available';
  if v_advance <= 0 or -NEW.amount <> v_advance then
    raise exception 'A seller debt must equal the shipping advance already paid on this order.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m93_debt_exact() from public, anon, authenticated;
drop trigger if exists pm_m93_debt_exact on public.wallet_ledger;
create trigger pm_m93_debt_exact before insert on public.wallet_ledger
  for each row execute function public.pm_m93_debt_exact();

commit;
