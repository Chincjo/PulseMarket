-- =====================================================================
-- MILESTONE 103 — DRAFT ONLY, DO NOT RUN until Richard approves the
-- code push first, then this SQL once separately (morning deep check
-- 2027-01-02). Requires M102 live. Never re-run M31-M102: the local
-- milestone-102.sql file gained night additions AFTER the morning
-- version ran on 2027-01-01, so those additions live here instead.
-- Contents: (1) cancel withdrawal takes wallet lock; (2) admin
-- withdrawal review: NULL action refused (was falling into paid),
-- non-NGN cannot be approved into a stuck state, paid bank snapshot
-- compares name+number+account name, note kept, lock order fixed,
-- paid notice only from the M100 trigger (no duplicate); (3) manual
-- withdrawal leg guard takes wallet lock; (4) evidence delete locks
-- order row, return-open locks every kind; (5) 'New message' dedupe
-- 10 -> 2 minutes; (6) shipping advance needs team proof approval
-- in the DB; (7) rejected payout bank re-saved with same details
-- returns to pending (was stuck); (8) payout-bank review NULL
-- action refused, reject only from pending/approved, note kept;
-- (9) respond_offer NULL status refused; (10) contact-guard mirror
-- for transposed platform spellings and solicitation handles.
-- Fees unchanged: buyer 6% held, cash face-to-face free.
-- Idempotent; whole file one transaction.
-- =====================================================================
begin;

-- (1) Cancel only pending + wallet lock.
create or replace function public.cancel_my_withdrawal(p_request_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w record;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  perform pg_advisory_xact_lock(hashtext('pm-wallet-' || auth.uid()::text));
  select * into w from public.withdrawal_requests
   where id = p_request_id and seller_id = auth.uid() for update;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  -- M102: only pending can be cancelled by the seller. An
  -- approved request may already have been hand-paid by the team.
  if w.status = 'approved' then
    raise exception 'This withdrawal was approved and the team is paying it — contact the PulseMarket team if you need to cancel it.';
  end if;
  if w.status <> 'pending' then
    raise exception 'This withdrawal can no longer be cancelled.';
  end if;
  update public.withdrawal_requests set status='cancelled', updated_at=now() where id=w.id;
  insert into public.notifications(user_id,kind,title,body,link)
  values(auth.uid(),'system','Withdrawal cancelled','You cancelled your withdrawal request. The money stays in your available balance.','/wallet');
  return jsonb_build_object('id',w.id,'status','cancelled');
end $$;

-- (2) Admin withdrawal review.
create or replace function public.admin_review_withdrawal(p_request_id uuid, p_action text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w record; v_bank record; v_available bigint; v_status text; v_seller uuid;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can review withdrawals.'; end if;
  if p_action is null or p_action not in ('approve','reject','paid') then raise exception 'Unknown withdrawal action.'; end if;
  select seller_id into v_seller from public.withdrawal_requests where id=p_request_id;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  -- Lock order matches cancel/request: wallet lock, then row lock.
  perform pg_advisory_xact_lock(hashtext('pm-wallet-' || v_seller::text));
  select * into w from public.withdrawal_requests where id=p_request_id for update;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  if p_action='approve' then
    if w.status <> 'pending' then raise exception 'Only a pending withdrawal can be approved.'; end if;
    if w.currency <> 'NGN' then
      raise exception 'This withdrawal is not NGN. Do not approve it for a Nigerian bank account — reject it or contact the seller about conversion first.';
    end if;
    v_status:='approved';
  elsif p_action='reject' then
    if w.status not in ('pending','approved') then raise exception 'This withdrawal cannot be rejected now.'; end if;
    v_status:='rejected';
  else
    if w.status <> 'approved' then raise exception 'Approve the withdrawal before marking it paid.'; end if;
    -- M102: no conversion rule yet — never pay a non-NGN request
    -- into a Nigerian bank account as if it were naira.
    if w.currency <> 'NGN' then
      raise exception 'This withdrawal is not NGN. Do not pay it into a Nigerian bank account — contact the seller about conversion first.';
    end if;
    select * into v_bank from public.payout_bank_accounts where seller_id=w.seller_id for update; -- M102: lock the bank row while paying
    if not found or v_bank.status <> 'approved' or v_bank.cooling_until > now()
       or v_bank.account_number is distinct from w.account_number
       or v_bank.bank_name is distinct from w.bank_name
       or v_bank.account_name is distinct from w.account_name then
      raise exception 'The seller payout bank changed or is no longer approved/cooled — do not pay this request. Reject it and ask the seller to request again.';
    end if;
    if exists (select 1 from public.wallet_ledger
                where user_id=w.seller_id and bucket='available'
                group by coalesce(currency,'NGN') having sum(amount) < 0) then
      raise exception 'This seller owes PulseMarket money (negative available balance) — settle the debt before paying any withdrawal.';
    end if;
    select coalesce(sum(amount),0) into v_available from public.wallet_ledger
     where user_id=w.seller_id and bucket='available' and coalesce(currency,'NGN')=w.currency;
    if v_available < w.amount then raise exception 'Seller available balance is too low for this payout.'; end if;
    -- M102: transaction-local flag so the ledger guard below can
    -- tell this approved mark-paid leg from a direct manual leg.
    perform set_config('pm.withdrawal_leg_ok', w.id::text, true);
    insert into public.wallet_ledger(order_id,user_id,bucket,kind,amount,currency,note,created_by)
    values(null,w.seller_id,'available','withdrawal',-w.amount,w.currency,
      'Withdrawal request '||w.id::text||' paid by hand by PulseMarket team.',auth.uid());
    v_status:='paid';
  end if;
  update public.withdrawal_requests set status=v_status,
    admin_note=coalesce(nullif(btrim(coalesce(p_note,'')),''), admin_note), reviewed_by=auth.uid(),
    reviewed_at=now(), paid_at=case when v_status='paid' then now() else paid_at end,
    updated_at=now() where id=w.id;
  if v_status in ('approved','rejected') then
    insert into public.notifications(user_id,kind,title,body,link)
    values(w.seller_id,'system','Withdrawal '||v_status,
      case when v_status='approved' then 'Your withdrawal was approved. The team will pay by hand, then mark it paid.'
           else 'Your withdrawal request was rejected. Your available balance was not touched.' end,'/wallet');
  end if;
  return jsonb_build_object('id',w.id,'status',v_status);
end $$;

-- (3) Manual withdrawal leg guard + wallet lock.
create or replace function public.pm_m101_withdrawal_team_only()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_flag text;
begin
  if NEW.kind = 'withdrawal' and auth.uid() is not null
     and not public.pm_is_owner() then
    raise exception 'Withdrawals are paid by the PulseMarket team after approval — request one from your Wallet.';
  end if;
  -- M102: a direct (manual) withdrawal leg must not double-pay a
  -- seller who already has an open withdrawal request in this
  -- currency. The one exception is admin_review_withdrawal's own
  -- mark-paid leg, which sets a transaction-local flag naming the
  -- approved request; the flag only counts when it matches this
  -- leg's seller, currency and amount exactly.
  if NEW.kind = 'withdrawal' and NEW.amount < 0 then
    perform pg_advisory_xact_lock(hashtext('pm-wallet-' || NEW.user_id::text));
    v_flag := coalesce(current_setting('pm.withdrawal_leg_ok', true), '');
    if not (
      v_flag ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      and exists (select 1 from public.withdrawal_requests r
                   where r.id = v_flag::uuid
                     and r.seller_id = NEW.user_id
                     and r.currency = coalesce(NEW.currency, 'NGN')
                     and r.amount = -NEW.amount
                     and r.status = 'approved')
    ) and exists (select 1 from public.withdrawal_requests r
                   where r.seller_id = NEW.user_id
                     and r.currency = coalesce(NEW.currency, 'NGN')
                     and r.status in ('pending', 'approved')) then
      raise exception 'This seller already has an open withdrawal request in this currency — pay it through the withdrawal queue (mark it paid) instead of recording a separate payout, so they are not paid twice.';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m101_withdrawal_team_only on public.wallet_ledger;
create trigger pm_m101_withdrawal_team_only
before insert on public.wallet_ledger
for each row execute function public.pm_m101_withdrawal_team_only();

-- (4) Evidence delete guard.
create or replace function public.pm_block_dispute_evidence_delete()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return OLD;
  end if;
  -- Lock the order row first so a dispute/return opening in a
  -- parallel transaction cannot slip past the checks below.
  perform 1 from public.orders where id = OLD.order_id for update;
  -- M102: ALL kinds are locked while a dispute is open/under
  -- review on the order (packing/unboxing/waybill photos are
  -- dispute proof too), and return photos while a return is open.
  if exists (
    select 1 from public.disputes
    where order_id = OLD.order_id
      and status in ('open', 'under_review')
  ) then
    raise exception 'This evidence belongs to an order with an open report — it cannot be deleted until the report is resolved.';
  end if;
  if exists (
    select 1 from public.orders
    where id = OLD.order_id and return_status = 'opened'
  ) then
    raise exception 'This evidence cannot be deleted while the return is open.';
  end if;
  return OLD;
end;
$$;
drop trigger if exists pm_block_dispute_evidence_delete_trg on public.evidence;
create trigger pm_block_dispute_evidence_delete_trg
  before delete on public.evidence
  for each row execute function public.pm_block_dispute_evidence_delete();

-- (5) Notice binding guard, 2-minute dedupe.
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
    -- M102: identical 'New message' notices (same sender,
    -- recipient, chat link and body) dedupe for 2 minutes, so a
    -- double-send / retry cannot spam the recipient. The app's
    -- notifyUser never throws, so a refused repeat breaks nothing.
    perform pg_advisory_xact_lock(727099,
      hashtext('message:' || new.sender_id::text || ':' || new.user_id::text
               || ':' || coalesce(new.link, '') || ':' || coalesce(new.body, '')));
    if exists (select 1 from public.notifications n
                where n.user_id = new.user_id
                  and n.sender_id = new.sender_id
                  and n.kind = 'message'
                  and n.title = 'New message'
                  and n.link is not distinct from new.link
                  and n.body is not distinct from new.body
                  and n.created_at > now() - interval '2 minutes') then
      raise exception 'That notification was already sent.';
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

-- (6) Shipping advance needs team proof approval.
create or replace function public.pm_m103_shipping_advance_proof()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.kind = 'shipping_advance' then
    perform 1 from public.orders where id = NEW.order_id for update;
    if not exists (
    select 1 from public.orders o
     where o.id = NEW.order_id
       and o.shipping_proof_approved_at is not null
    ) then
      raise exception 'Shipping advance needs team proof approval first.';
    end if;
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m103_shipping_advance_proof() from public, anon, authenticated;
drop trigger if exists pm_m102_shipping_advance_proof on public.wallet_ledger;
drop trigger if exists pm_m103_shipping_advance_proof on public.wallet_ledger;
create trigger pm_m103_shipping_advance_proof
before insert on public.wallet_ledger
for each row execute function public.pm_m103_shipping_advance_proof();

-- (7) Payout bank re-save after rejection.
create or replace function public.save_payout_bank(p_bank_name text, p_account_number text, p_account_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v record;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  if char_length(btrim(coalesce(p_bank_name,''))) not between 2 and 80
     or coalesce(p_account_number,'') !~ '^[0-9]{10}$'
     or char_length(btrim(coalesce(p_account_name,''))) not between 3 and 120 then
    raise exception 'Enter bank name, 10-digit account number, and exact account name.';
  end if;
  select * into v from public.payout_bank_accounts where seller_id = auth.uid() for update;
  if found and v.bank_name = btrim(p_bank_name)
     and v.account_number = p_account_number
     and v.account_name = btrim(p_account_name) then
    if v.status = 'rejected' then
      -- M103: same correct details after a rejection go back to
      -- pending for a fresh team check (was stuck forever).
      -- Cooling is kept: the account never changed.
      update public.payout_bank_accounts
         set status='pending', admin_note=null, reviewed_by=null,
             reviewed_at=null, updated_at=now()
       where seller_id = auth.uid();
      insert into public.notifications(user_id,kind,title,body,link)
      values(auth.uid(),'system','Payout bank saved','Your payout bank is waiting for team name check again.','/wallet');
    end if;
    return public.my_payout_bank(); -- unchanged: no cooling reset
  end if;
  insert into public.payout_bank_accounts(seller_id,bank_name,account_number,account_name)
  values(auth.uid(), btrim(p_bank_name), p_account_number, btrim(p_account_name))
  on conflict(seller_id) do update set
    bank_name=excluded.bank_name, account_number=excluded.account_number,
    account_name=excluded.account_name, status='pending', admin_note=null,
    reviewed_by=null, reviewed_at=null,
    cooling_until=now()+interval '48 hours', updated_at=now();
  insert into public.notifications(user_id,kind,title,body,link)
  values(auth.uid(),'system','Payout bank saved','Your payout bank is waiting for team name check. Changing bank resets approval and starts 48-hour cooling.','/wallet');
  return public.my_payout_bank();
end $$;

-- (8) Payout bank review guards.
create or replace function public.admin_review_payout_bank(
  p_seller_id uuid, p_action text, p_note text default null,
  p_expected_account_number text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v record; v_status text;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can review payout banks.'; end if;
  if p_action is null or p_action not in ('approve','reject') then raise exception 'Unknown payout bank action.'; end if;
  select * into v from public.payout_bank_accounts where seller_id=p_seller_id for update;
  if not found then raise exception 'Payout bank not found.'; end if;
  if p_expected_account_number is not null
     and v.account_number is distinct from p_expected_account_number then
    raise exception 'This payout bank changed since the queue loaded — reload and check the new details before approving.';
  end if;
  if p_action='approve' and v.status <> 'pending' then
    raise exception 'This payout bank was already reviewed — reload the queue.';
  end if;
  if p_action='reject' and v.status not in ('pending','approved') then
    raise exception 'This payout bank was already reviewed — reload the queue.';
  end if;
  v_status := case when p_action='approve' then 'approved' else 'rejected' end;
  update public.payout_bank_accounts set status=v_status, admin_note=coalesce(nullif(btrim(coalesce(p_note,'')),''), admin_note),
    reviewed_by=auth.uid(), reviewed_at=now(), updated_at=now()
   where seller_id=p_seller_id;
  insert into public.notifications(user_id,kind,title,body,link)
  values(p_seller_id,'system','Payout bank '||v_status,
    case when v_status='approved' then 'Your payout bank passed team name check. Withdrawal still waits for cooling and request approval.'
         else 'Your payout bank was not approved. Check the account name and save it again.' end,'/wallet');
  return jsonb_build_object('seller_id',p_seller_id,'status',v_status);
end $$;

-- (9) respond_offer NULL status (M99 body, one line changed).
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
  if p_status is null or p_status not in ('accepted', 'declined') then -- M103: NULL wrote NULL status, offer unanswerable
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

-- (10) Contact guard mirror (M99 body + M103 block).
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
  -- M103 mirror of app contactGuard additions (2027-01-02):
  -- transposed platform spellings, bare 'watsap me', solicitation
  -- with a handle, profile-link pointers, short-link names.
  if v ~ '\m(wahtsapp|whatssapp|wazapp|telegrm|instgram|tiktk|snapcht|discrod)\s+(is\s+)?@?[\w.]{3,}'
     or v ~ '\m(whatsapp|watsap|whatsap|wahtsapp)\s+me\M'
     or v ~ '\m(email|mail|text|call|ping)\s+me\s+(at\s+)?@?[\w.]{3,}'
     or v ~ '\m(my\s+)?(profile|page)\s+link\M'
     or v ~ '\mlink\s+on\s+(my\s+)?(page|profile)\M'
     or v ~ '\m(tinyurl|bit\.ly|cutt\.ly)\b' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_contact_extra() from public, anon, authenticated;

revoke all on function public.cancel_my_withdrawal(uuid),
  public.admin_review_withdrawal(uuid,text,text),
  public.save_payout_bank(text,text,text),
  public.admin_review_payout_bank(uuid,text,text,text),
  public.respond_offer(uuid,text) from public, anon;
grant execute on function public.cancel_my_withdrawal(uuid),
  public.admin_review_withdrawal(uuid,text,text),
  public.save_payout_bank(text,text,text),
  public.admin_review_payout_bank(uuid,text,text,text),
  public.respond_offer(uuid,text) to authenticated;
commit;
