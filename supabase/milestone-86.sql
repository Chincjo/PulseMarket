-- ===========================================================================
-- MILESTONE 86 — nightly deep check 2026-12-21. DRAFT ONLY.
-- DO NOT RUN until Richard approves SQL separately (code first,
-- then SQL, run once). Idempotent: safe to re-run this file itself.
-- WARNING: never re-run milestone-85.sql after this file — it would
-- revert §2/§3 below. How to run (after approval): Supabase
-- dashboard -> SQL Editor -> paste this whole file -> Run.
--
-- §1 HIGH (live now): M85 §1 revoked execute on pm_is_swap_offerer
--    from anon, but the listings SELECT policy references it for
--    every role — signed-out listing reads error instead of
--    filtering. Grant anon execute (auth.uid() is null, helper
--    returns false; same pattern as pm_is_owner in M71).
-- §2 Cross-leg guard (M85 carry): partial-release sum had no bucket
--    filter (paired legs net 0, cap was dead code — advance after a
--    full partial release overpaid the seller); abs() for the
--    negative held leg; order row lock taken in the guard itself;
--    under_review disputes block release like open ones;
--    release_part/other outcomes bind the full release (auto-release
--    paid the remainder); no shipping advance after refund_return.
-- §3 Listing contact guard (M85 carry): honest phrases the app
--    allows ("handle is broken", "follow me here", "@pulsemarket")
--    were refused by the database.
-- §4 Reject-return race: rejecting after refund/release legs moved
--    stranded a paid refund (rejected is terminal). Extra trigger
--    refuses it. Same shape: filing a dispute after refund/release
--    legs moved froze a half-closed order — refused at insert.
-- AMENDED morning deep check 2026-12-22 (before first run):
-- §2 owner exit for release_part/other remainder (partial release
--    needs an OPEN dispute, so "partial stays open" was false —
--    auto-release/buyer-confirm stay blocked, the team can close
--    the remainder deliberately); §3 @pulsemarket word boundary +
--    bank/link-in-bio patterns; §4 dispute guard takes the order
--    lock (dispute-vs-release race both committed); §5 blocked-pair
--    dispute-kind notice bound to a real dispute/return; §6
--    return_reason frozen once refund legs exist; §7 waybill
--    unique per seller (cross-seller same number was unshippable);
-- §8 cancel-reversal leg refused on a held/shipped/delivered
--    order (cancel-vs-confirmReceipt race stranded the hold).
-- ===========================================================================

-- §1) Signed-out listing reads work again.
grant execute on function public.pm_is_swap_offerer(uuid) to anon;

-- §2) Cross-leg + dispute guard (M85 carry, M86 changes marked).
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
    -- M86: no advance extraction after a refund-and-return decision.
    if exists (select 1 from public.disputes
                where order_id = NEW.order_id and status = 'resolved'
                  and resolution_outcome = 'refund_return') then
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

-- §3) Listing contact guard — direct-API gaps (extra trigger;
-- M73 guard unchanged). Judges changed public fields only, like
-- M73, so legacy rows stay editable.
create or replace function public.pm_m85_listing_contact_extra()
returns trigger language plpgsql set search_path = public as $$
declare v text; v_digits text;
begin
  if tg_op = 'UPDATE'
     and new.title is not distinct from old.title
     and new.description is not distinct from old.description
     and new.swap_wants is not distinct from old.swap_wants
     and new.courier is not distinct from old.courier
     and new.state is not distinct from old.state
     and new.seller_label is not distinct from old.seller_label then
    return new;
  end if;
  v := lower(coalesce(new.title,'') || ' ' || coalesce(new.description,'')
       || ' ' || coalesce(new.swap_wants,'') || ' ' || coalesce(new.courier,'')
       || ' ' || coalesce(new.state,'') || ' ' || coalesce(new.seller_label,''));
  -- Strip zero-width marks, fold fullwidth digits and Cyrillic
  -- lookalikes before judging (mirrors contactGuard.js).
  v := regexp_replace(v, '[\u200b-\u200f\u2060\ufeff]', '', 'g');
  v := translate(v, '０１２３４５６７８９', '0123456789');
  v := translate(v, 'аеоірсху', 'aeoipcxy');
  v := regexp_replace(v, '\m(twitter (bird|logo)|telegram app|discord server)\M', ' ', 'g');
  -- M86: honest phrases the app allows (contactGuard.js exemptions)
  -- were refused here: "bag handle is broken", "follow me here",
  -- "@pulsemarket".
  v := regexp_replace(v, '\m(handle is broken|follow me (for more|here|on pulsemarket))\M', ' ', 'g');
  v := regexp_replace(v, '@pulsemarket\M', ' ', 'g'); -- 2026-12-22: word boundary, @pulsemarketng must not pass
  -- Spelled-out phone digits, then the Nigerian shape.
  v_digits := v;
  v_digits := regexp_replace(v_digits, '\m(zero|oh|nought|nil)\M', '0', 'g');
  v_digits := regexp_replace(v_digits, '\mone\M', '1', 'g');
  v_digits := regexp_replace(v_digits, '\mtwo\M', '2', 'g');
  v_digits := regexp_replace(v_digits, '\mthree\M', '3', 'g');
  v_digits := regexp_replace(v_digits, '\mfour\M', '4', 'g');
  v_digits := regexp_replace(v_digits, '\mfive\M', '5', 'g');
  v_digits := regexp_replace(v_digits, '\msix\M', '6', 'g');
  v_digits := regexp_replace(v_digits, '\mseven\M', '7', 'g');
  v_digits := regexp_replace(v_digits, '\meight\M', '8', 'g');
  v_digits := regexp_replace(v_digits, '\mnine\M', '9', 'g');
  -- Digit runs only (spaces/dashes between digits): unrelated
  -- numbers separated by words never join into a fake phone.
  if v_digits ~ '(\+?\s*2\s*3\s*4|0)[\s-]*[789][\s-]*[01]([\s-]*[0-9]){8}'
     or v ~ '@[\w.]{4,}'
     or v ~ '\m[\w-]+\s+dot\s+(com|net|org|ng|io|co|me|ly|ee|xyz)\M'
     or v ~ '\m(ping|text|call|add)( me)?( here)? on (whatsapp|whats app|whats-app|telegram|instagram|insta|snapchat|snap|tiktok|signal|imo)\M'
     or v ~ '\m(whats-?app|whats app) me\M'
     or v ~ '\b[\w.]{3,}\s+on the gram\M'
     or v ~ '\mmy (e-?mail|mail) is\s+[\w.+-]+\s+(at|@)\s*(gmail|yahoo|outlook|hotmail)\M'
     or v ~ '\m(find|follow|add|search) me\s+@?[\w.]{3,}'
     or v ~ '\m(my\s+)?(handle|username|user name)\s*[:@-]?\s*(is\s+)?@?[\w.]{3,}'
     or v ~ '\m(bank|acct|account|transfer to|pay into)\M[^.]{0,20}[0-9][0-9\s-]{8,}[0-9]'
     or v ~ '\m(link|links) in (my )?bio\M'
     or v ~ '@\s+[\w.]{3,}' then
    raise exception 'Do not put phone numbers or links in a listing — chat inside PulseMarket instead.';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m85_listing_contact_extra() from public, anon, authenticated;
drop trigger if exists pm_m85_listing_contact on public.listings;
create trigger pm_m85_listing_contact
before insert or update of title, description, swap_wants, courier, state, seller_label on public.listings
for each row execute function public.pm_m85_listing_contact_extra();

-- §4) No reject / no new dispute after money already moved.
create or replace function public.pm_m86_return_reject_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.return_status = 'rejected'
     and coalesce(OLD.return_status, '') = 'opened'
     and exists (select 1 from public.wallet_ledger
                  where order_id = OLD.id and kind in ('refund', 'release')) then
    raise exception 'Money already moved on this return — finish Resolve return instead of rejecting it.';
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_m86_return_reject_guard() from public, anon, authenticated;
drop trigger if exists pm_m86_return_reject on public.orders;
create trigger pm_m86_return_reject
  before update on public.orders
  for each row execute function public.pm_m86_return_reject_guard();

create or replace function public.pm_m86_dispute_leg_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- 2026-12-22: take the same order lock the cross-leg guard
  -- takes, else a dispute and a release racing each other both
  -- pass their checks (each invisible to the other) and both
  -- commit — money released AND an open dispute.
  perform 1 from public.orders where id = NEW.order_id for update;
  if exists (select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind in ('refund', 'release')) then
    raise exception 'Money already moved on this order — contact the PulseMarket team instead of filing a new dispute.';
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_m86_dispute_leg_guard() from public, anon, authenticated;
drop trigger if exists pm_m86_dispute_leg on public.disputes;
create trigger pm_m86_dispute_leg
  before insert on public.disputes
  for each row execute function public.pm_m86_dispute_leg_guard();

-- Verify after running (read-only):
--   set role anon; select count(*) from public.listings; reset role;
--   select tgname from pg_trigger where tgname like 'pm_m86%';

-- §5) Blocked-pair notice guard (M85 §5 carry): kind='dispute'
-- was exempt with free body/link, so a blocked user could push
-- "A problem was reported" + contact details to the person who
-- blocked them, bypassing prefs. Exempt only a real event: link
-- names an order between the two parties with an open dispute or
-- opened return (app notices use /order/<id>).
create or replace function public.pm_m85_blocked_notice_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.sender_id is null or new.sender_id = new.user_id
     or public.pm_is_owner() then
    return new;
  end if;
  if new.kind = 'dispute'
     and new.link ~ '^/order/[0-9a-f-]{36}$'
     and exists (
       select 1 from public.orders o
       where o.id = substring(new.link from 8)::uuid
         and ((o.buyer_id = new.sender_id and o.seller_id = new.user_id)
           or (o.seller_id = new.sender_id and o.buyer_id = new.user_id))
         and (coalesce(o.return_status, '') = 'opened'
              or exists (select 1 from public.disputes d
                          where d.order_id = o.id
                            and d.status in ('open', 'under_review')))) then
    return new;
  end if;
  if exists (
    select 1 from public.blocked_users b
    where (b.blocker_id = new.user_id and b.blocked_id = new.sender_id)
       or (b.blocker_id = new.sender_id and b.blocked_id = new.user_id)
  ) then
    raise exception 'That notification does not match a real event.';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m85_blocked_notice_guard() from public, anon, authenticated;
drop trigger if exists pm_m85_blocked_notice on public.notifications;
create trigger pm_m85_blocked_notice
  before insert on public.notifications
  for each row execute function public.pm_m85_blocked_notice_guard();

-- §6) return_reason frozen once refund legs exist: opposite-fault
-- concurrent resolves could flip the fault label after legs were
-- priced for the other fault, and every retry then failed the
-- amount-vs-label check forever.
create or replace function public.pm_m86_return_reason_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.return_reason is distinct from old.return_reason
     and exists (select 1 from public.wallet_ledger
                  where order_id = old.id and kind = 'refund') then
    raise exception 'The return fault is already recorded with the refund — it cannot be changed now.';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m86_return_reason_guard() from public, anon, authenticated;
drop trigger if exists pm_m86_return_reason on public.orders;
create trigger pm_m86_return_reason
  before update on public.orders
  for each row execute function public.pm_m86_return_reason_guard();

-- §7) Waybill unique per seller, not worldwide: two sellers using
-- different transports with the same short waybill number — the
-- second proof died on the global index and the held order could
-- never ship. Same-seller reuse stays refused.
drop index if exists public.orders_waybill_normalised_unique_idx;
create unique index if not exists orders_waybill_seller_unique_idx
  on public.orders (seller_id, upper(regexp_replace(waybill_number, '[^A-Za-z0-9]', '', 'g')))
  where regexp_replace(coalesce(waybill_number,''), '[^A-Za-z0-9]', '', 'g') <> '';

-- §8) Cancel-reversal leg refused once the order is held/shipped/
-- delivered: cancel racing confirmReceipt wrote the reversal on
-- a held order, stranding it (release cross-leg-blocked, refund
-- half-recorded). Team refunds use a different note and are
-- unaffected; the stranded-hold reversal on a cancelled order
-- still passes.
create or replace function public.pm_m86_cancel_reversal_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_status text;
begin
  if NEW.kind = 'refund' and NEW.bucket = 'held'
     and coalesce(NEW.note, '') like '%cancelled%' then
    select status into v_status from public.orders
     where id = NEW.order_id for update;
    if v_status in ('held', 'shipped', 'delivered', 'released') then
      raise exception 'This order is already % — its held money cannot be reversed by a cancel.', v_status;
    end if;
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_m86_cancel_reversal_guard() from public, anon, authenticated;
drop trigger if exists pm_m86_cancel_reversal on public.wallet_ledger;
create trigger pm_m86_cancel_reversal
  before insert on public.wallet_ledger
  for each row execute function public.pm_m86_cancel_reversal_guard();
