-- NOTE 2027-01-02: the morning version of this file RAN once on
-- 2027-01-01. Night additions below were added after it ran and
-- are carried in milestone-103.sql instead. DO NOT re-run this file.
-- =====================================================================
-- MILESTONE 102 — DRAFT ONLY, DO NOT RUN until Richard approves the
-- code push first, then this SQL once separately (2027-01-01).
-- Requires M101 live. Never re-run M31-M101. Idempotent; whole
-- file one transaction. Fees unchanged: buyer 6% held, cash
-- face-to-face free.
-- Fixes: (1) seller can cancel only a PENDING withdrawal (an
-- approved one may already be hand-paid); (2) withdrawal requests
-- are NGN-only until a conversion rule exists, and the payout-bank
-- row is locked in request + mark-paid; (3) evidence of every kind
-- is delete-locked while a dispute is open/under review, return
-- evidence while a return is open; (4) a direct manual withdrawal
-- ledger leg is refused while the seller has an open withdrawal
-- request in that currency (mark-paid's own leg carries a
-- transaction-local flag); (5) identical 'New message' notices
-- dedupe for 2 minutes. Night check 2027-01-01 also: NULL/unknown
-- admin action can never mean paid, non-NGN cannot be approved into
-- a stuck state, bank snapshot compares name+number+account name,
-- paid keeps the approval note and notifies the seller, cancel
-- takes the wallet lock, return-open locks every evidence kind.
-- =====================================================================
begin;
-- Night check 2027-01-01: (6) shipping advance legs need team
-- proof approval in the DB, not only in the app.

-- (1) Cancel only pending (M101 body, minimal change).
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

-- (2a) Request withdrawal: NGN only + bank row locked (M101 body).
create or replace function public.request_withdrawal(p_amount integer, p_currency text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_bank record; v_available bigint; v_open bigint; v_open_count integer; v_id uuid;
        v_cur text := upper(btrim(coalesce(p_currency,'')));
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000000 or v_cur !~ '^[A-Z]{3}$' then
    raise exception 'Enter a whole withdrawal amount and currency.';
  end if;
  -- M102: payout bank is Nigerian and no conversion rule is set.
  if v_cur <> 'NGN' then
    raise exception 'Only NGN can be withdrawn into a Nigerian bank account for now. Contact the PulseMarket team about your other-currency balance.';
  end if;
  perform pg_advisory_xact_lock(hashtext('pm-wallet-' || auth.uid()::text));
  select * into v_bank from public.payout_bank_accounts where seller_id=auth.uid() for update; -- M102: lock, so save/review cannot swap the bank mid-request
  if not found or v_bank.status <> 'approved' then
    raise exception 'Your payout bank must be approved by the team before withdrawal.';
  end if;
  if v_bank.cooling_until > now() then
    raise exception 'Your payout bank is still in 48-hour cooling. Please wait.';
  end if;
  select count(*) into v_open_count from public.withdrawal_requests
   where seller_id=auth.uid() and status in ('pending','approved');
  if v_open_count >= 3 then
    raise exception 'You already have 3 withdrawal requests waiting. Cancel one or wait for the team before asking again.';
  end if;
  select coalesce(sum(amount),0) into v_available from public.wallet_ledger
   where user_id=auth.uid() and bucket='available' and coalesce(currency,'NGN')=v_cur;
  select coalesce(sum(amount),0) into v_open from public.withdrawal_requests
   where seller_id=auth.uid() and currency=v_cur and status in ('pending','approved');
  if p_amount > v_available - v_open then
    raise exception 'Only available balance can be withdrawn. Pending balance is locked until the order completes.';
  end if;
  insert into public.withdrawal_requests(seller_id,amount,currency,bank_name,account_number,account_name)
  values(auth.uid(),p_amount,v_cur,v_bank.bank_name,v_bank.account_number,v_bank.account_name)
  returning id into v_id;
  insert into public.notifications(user_id,kind,title,body,link)
  values(auth.uid(),'system','Withdrawal requested','Your withdrawal request is waiting for team approval. Money leaves only after the team pays you.','/wallet');
  return jsonb_build_object('id',v_id,'status','pending','amount',p_amount,'currency',v_cur);
end $$;

-- (2b) Admin review / mark-paid: bank row locked, NGN only on
-- paid, transaction-local flag for the ledger leg (M101 body).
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
  if v_status in ('approved','rejected','paid') then
    insert into public.notifications(user_id,kind,title,body,link)
    values(w.seller_id,'system','Withdrawal '||v_status,
      case when v_status='approved' then 'Your withdrawal was approved. The team will pay by hand, then mark it paid.'
           when v_status='paid' then 'Your withdrawal was paid by the PulseMarket team. Check your bank account.'
           else 'Your withdrawal request was rejected. Your available balance was not touched.' end,'/wallet');
  end if;
  return jsonb_build_object('id',w.id,'status',v_status);
end $$;

-- (4) Withdrawal ledger-leg guard (M101 team-only body widened).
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

-- (3) Evidence delete guard widened (M16 body; the only exemption
-- was, and stays, system rows with no auth user).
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

-- (5) Notice binding guard + 'New message' dedupe (M99 body).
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

-- (6) Shipping advance needs team proof approval (night check
-- 2027-01-01). The app already checks; this closes direct-API
-- inserts of the paired advance legs before approval.
create or replace function public.pm_m102_shipping_advance_proof()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.kind = 'shipping_advance' and not exists (
    select 1 from public.orders o
     where o.id = NEW.order_id
       and o.shipping_proof_approved_at is not null
  ) then
    raise exception 'Shipping advance needs team proof approval first.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m102_shipping_advance_proof() from public, anon, authenticated;
drop trigger if exists pm_m102_shipping_advance_proof on public.wallet_ledger;
create trigger pm_m102_shipping_advance_proof
before insert on public.wallet_ledger
for each row execute function public.pm_m102_shipping_advance_proof();

revoke all on function public.request_withdrawal(integer,text),
  public.cancel_my_withdrawal(uuid),
  public.admin_review_withdrawal(uuid,text,text) from public, anon;
grant execute on function public.request_withdrawal(integer,text),
  public.cancel_my_withdrawal(uuid),
  public.admin_review_withdrawal(uuid,text,text) to authenticated;

commit;
