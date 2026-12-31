-- =====================================================================
-- MILESTONE 100 — DRAFT ONLY, DO NOT RUN until Richard approves the
-- code push first, then this SQL once separately (2026-12-31).
-- Wallet updates: seller pending/held balance visible but locked,
-- wallet page, order money timeline, seller payout bank, withdrawal
-- request + team approval, money alerts. NO deposit feature.
-- Fees unchanged: buyer 6% held, cash face-to-face free, shipping
-- separated. Pending becomes available only through the existing
-- release paths (buyer confirm / 48h auto-release, no dispute).
-- Dispute/refund reversals use existing ledger paths and remove
-- pending. Withdrawal only from available + team approval + paid.
-- Never re-run M31-M99.
-- =====================================================================
begin;

create table if not exists public.payout_bank_accounts (
  seller_id uuid primary key references auth.users(id) on delete cascade,
  bank_name text not null check (char_length(btrim(bank_name)) between 2 and 80),
  account_number text not null check (account_number ~ '^[0-9]{10}$'),
  account_name text not null check (char_length(btrim(account_name)) between 3 and 120),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  cooling_until timestamptz not null default (now() + interval '48 hours'),
  admin_note text,
  reviewed_by uuid references auth.users(id) on delete set null,
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.withdrawal_requests (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references auth.users(id) on delete cascade,
  amount integer not null check (amount > 0 and amount <= 100000000),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  status text not null default 'pending' check (status in ('pending','approved','rejected','paid','cancelled')),
  bank_name text not null,
  account_number text not null check (account_number ~ '^[0-9]{10}$'),
  account_name text not null,
  admin_note text,
  reviewed_by uuid references auth.users(id) on delete set null,
  reviewed_at timestamptz,
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists withdrawal_requests_seller_idx
  on public.withdrawal_requests(seller_id, created_at desc);
create index if not exists withdrawal_requests_status_idx
  on public.withdrawal_requests(status, created_at asc);
alter table public.payout_bank_accounts enable row level security;
alter table public.withdrawal_requests enable row level security;
revoke all on public.payout_bank_accounts, public.withdrawal_requests from anon, authenticated;

create or replace function public.my_payout_bank()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v record;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into v from public.payout_bank_accounts where seller_id = auth.uid();
  if not found then return null; end if;
  return jsonb_build_object('bank_name', v.bank_name,
    'account_last4', right(v.account_number, 4), 'account_name', v.account_name,
    'status', v.status, 'cooling_until', v.cooling_until, 'admin_note', v.admin_note);
end $$;

create or replace function public.save_payout_bank(p_bank_name text, p_account_number text, p_account_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  if char_length(btrim(coalesce(p_bank_name,''))) not between 2 and 80
     or coalesce(p_account_number,'') !~ '^[0-9]{10}$'
     or char_length(btrim(coalesce(p_account_name,''))) not between 3 and 120 then
    raise exception 'Enter bank name, 10-digit account number, and exact account name.';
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

create or replace function public.request_withdrawal(p_amount integer, p_currency text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_bank record; v_available bigint; v_open bigint; v_id uuid; v_cur text := upper(btrim(coalesce(p_currency,'')));
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000000 or v_cur !~ '^[A-Z]{3}$' then
    raise exception 'Enter a whole withdrawal amount and currency.';
  end if;
  perform pg_advisory_xact_lock(hashtext('pm-wallet-' || auth.uid()::text));
  select * into v_bank from public.payout_bank_accounts where seller_id=auth.uid();
  if not found or v_bank.status <> 'approved' then
    raise exception 'Your payout bank must be approved by the team before withdrawal.';
  end if;
  if v_bank.cooling_until > now() then
    raise exception 'Your payout bank is still in 48-hour cooling. Please wait.';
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

create or replace function public.my_withdrawal_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  return coalesce((select jsonb_agg(to_jsonb(w) - 'account_number' order by w.created_at desc)
    from (select id,amount,currency,status,bank_name,account_name,admin_note,created_at,paid_at
          from public.withdrawal_requests where seller_id=auth.uid()
          order by created_at desc limit 50) w), '[]'::jsonb);
end $$;

create or replace function public.admin_wallet_queue()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can see the wallet queue.'; end if;
  return jsonb_build_object(
    'banks', coalesce((select jsonb_agg(to_jsonb(b) order by b.updated_at asc) from
      (select seller_id,bank_name,account_number,account_name,status,cooling_until,admin_note,updated_at
       from public.payout_bank_accounts where status='pending' order by updated_at asc limit 100) b),'[]'::jsonb),
    'requests', coalesce((select jsonb_agg(to_jsonb(w) order by w.created_at asc) from
      (select id,seller_id,amount,currency,status,bank_name,account_number,account_name,admin_note,created_at
       from public.withdrawal_requests where status in ('pending','approved')
       order by created_at asc limit 100) w),'[]'::jsonb));
end $$;

create or replace function public.admin_review_payout_bank(p_seller_id uuid, p_action text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_status text;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can review payout banks.'; end if;
  if p_action not in ('approve','reject') then raise exception 'Unknown payout bank action.'; end if;
  v_status := case when p_action='approve' then 'approved' else 'rejected' end;
  update public.payout_bank_accounts set status=v_status, admin_note=nullif(btrim(coalesce(p_note,'')),''),
    reviewed_by=auth.uid(), reviewed_at=now(), updated_at=now()
   where seller_id=p_seller_id;
  if not found then raise exception 'Payout bank not found.'; end if;
  insert into public.notifications(user_id,kind,title,body,link)
  values(p_seller_id,'system','Payout bank '||v_status,
    case when v_status='approved' then 'Your payout bank passed team name check. Withdrawal still waits for cooling and request approval.'
         else 'Your payout bank was not approved. Check the account name and save it again.' end,'/wallet');
  return jsonb_build_object('seller_id',p_seller_id,'status',v_status);
end $$;

create or replace function public.admin_review_withdrawal(p_request_id uuid, p_action text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w record; v_available bigint; v_status text;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can review withdrawals.'; end if;
  if p_action not in ('approve','reject','paid') then raise exception 'Unknown withdrawal action.'; end if;
  select * into w from public.withdrawal_requests where id=p_request_id for update;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  perform pg_advisory_xact_lock(hashtext('pm-wallet-' || w.seller_id::text));
  if p_action='approve' then
    if w.status <> 'pending' then raise exception 'Only a pending withdrawal can be approved.'; end if;
    v_status:='approved';
  elsif p_action='reject' then
    if w.status not in ('pending','approved') then raise exception 'This withdrawal cannot be rejected now.'; end if;
    v_status:='rejected';
  else
    if w.status <> 'approved' then raise exception 'Approve the withdrawal before marking it paid.'; end if;
    select coalesce(sum(amount),0) into v_available from public.wallet_ledger
     where user_id=w.seller_id and bucket='available' and coalesce(currency,'NGN')=w.currency;
    if v_available < w.amount then raise exception 'Seller available balance is too low for this payout.'; end if;
    insert into public.wallet_ledger(order_id,user_id,bucket,kind,amount,currency,note,created_by)
    values(null,w.seller_id,'available','withdrawal',-w.amount,w.currency,
      'Withdrawal request '||w.id::text||' paid by hand by PulseMarket team.',auth.uid());
    v_status:='paid';
  end if;
  update public.withdrawal_requests set status=v_status,
    admin_note=nullif(btrim(coalesce(p_note,'')),''), reviewed_by=auth.uid(),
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

-- Money alerts from real ledger rows only. Pending alert shows the
-- seller entitlement (item + net shipping; GIG direct-pay item only),
-- never the full buyer total with fees.
create or replace function public.pm_m100_money_alert()
returns trigger language plpgsql security definer set search_path = public as $$
declare o record; v_pending bigint;
begin
  if NEW.order_id is not null then
    select * into o from public.orders where id=NEW.order_id;
  end if;
  if NEW.kind='hold' and NEW.bucket='held' and NEW.amount>0 and o.id is not null then
    v_pending := o.item_price + case when coalesce(o.gig_direct_pay,false) then 0
      else greatest(0, coalesce(o.shipping_fee,0)-coalesce(o.handling_fee,0)) end;
    insert into public.notifications(user_id,kind,title,body,link)
    values(NEW.user_id,'order','Pending balance updated',
      'Buyer money for order '||o.code||' is held. Your pending balance from this order is '||
      coalesce(o.currency,'NGN')||' '||v_pending::text||', locked until buyer confirmation or 48 hours with no dispute.',
      '/wallet');
  elsif NEW.bucket='available' and NEW.amount>0 and NEW.kind in ('release','partial_release','shipping_advance') then
    insert into public.notifications(user_id,kind,title,body,link)
    values(NEW.user_id,'release','Available balance updated',
      coalesce(NEW.currency,'NGN')||' '||NEW.amount::text||' moved to your available balance. You can request withdrawal from Wallet.','/wallet');
  elsif NEW.kind='refund' and NEW.bucket='held' and NEW.amount<0 and o.id is not null then
    insert into public.notifications(user_id,kind,title,body,link)
    values(NEW.user_id,'dispute','Pending balance reversed',
      'Held money for order '||o.code||' was reversed after refund/dispute decision. It is no longer pending for withdrawal.','/wallet');
  elsif NEW.kind='withdrawal' and NEW.bucket='available' and NEW.amount<0 then
    insert into public.notifications(user_id,kind,title,body,link)
    values(NEW.user_id,'system','Withdrawal paid',
      'The PulseMarket team paid your withdrawal of '||coalesce(NEW.currency,'NGN')||' '||abs(NEW.amount)::text||'. Your available balance dropped by that amount.','/wallet');
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m100_money_alert on public.wallet_ledger;
create trigger pm_m100_money_alert after insert on public.wallet_ledger
for each row execute function public.pm_m100_money_alert();

revoke all on function public.my_payout_bank(), public.save_payout_bank(text,text,text),
  public.request_withdrawal(integer,text), public.my_withdrawal_requests(),
  public.admin_wallet_queue(), public.admin_review_payout_bank(uuid,text,text),
  public.admin_review_withdrawal(uuid,text,text) from public, anon;
grant execute on function public.my_payout_bank(), public.save_payout_bank(text,text,text),
  public.request_withdrawal(integer,text), public.my_withdrawal_requests(),
  public.admin_wallet_queue(), public.admin_review_payout_bank(uuid,text,text),
  public.admin_review_withdrawal(uuid,text,text) to authenticated;

commit;
