-- =====================================================================
-- MILESTONE 101 — DRAFT ONLY, DO NOT RUN until Richard approves the
-- code push first, then this SQL once separately (night deep check
-- 2026-12-31). Requires M99 + M100 live. Never re-run M31-M100.
-- Fixes: (1) evidence cap half-fix (M36 all-time cap still blocked
-- legit dispute re-file videos after M99 opened the window);
-- (2) payout-bank approval bound to the account the team saw;
-- (3) withdrawal paid rechecks bank + seller debt in any currency;
-- (4) seller can cancel own withdrawal; open-request flood cap;
-- (5) identical payout-bank re-save no longer resets approval;
-- (6) admin wallet queue shows verified name + true totals;
-- (7) withdrawal ledger legs are team-only (seller cannot insert
-- own withdrawal leg and bypass bank approval/cooling);
-- (8) Seller @ID DB mirror for the night's app additions.
-- Fees unchanged: buyer 6% held, cash face-to-face free.
-- =====================================================================
begin;

-- (1) Evidence cap: same since-last-resolved-dispute window as
-- M99's validator. The M36 trigger counted all-time, so at 10
-- dispute videos the DB refused a fresh re-file video the app
-- allowed, and 48h auto-release paid the seller. Also stamp
-- created_at server-side so the window cannot be backdated.
create or replace function public.pm_cap_evidence_per_kind()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_count integer;
begin
  perform pg_advisory_xact_lock(727002, hashtext(NEW.order_id::text));
  NEW.created_at := now();
  select count(*) into v_count from public.evidence e
   where e.order_id = NEW.order_id and e.kind = NEW.kind
     and e.created_at > coalesce(
       (select max(coalesce(d.resolved_at, d.created_at))
          from public.disputes d
         where d.order_id = NEW.order_id and d.status = 'resolved'),
       '-infinity'::timestamptz);
  if v_count >= 10 then
    raise exception 'Only 10 evidence files of one kind can be added for one order.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_cap_evidence_per_kind_trg on public.evidence;
create trigger pm_cap_evidence_per_kind_trg
before insert on public.evidence
for each row execute function public.pm_cap_evidence_per_kind();

-- (5) Identical re-save keeps approval/cooling; only a real change
-- resets them. Row locked so save/review cannot interleave.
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
    return public.my_payout_bank(); -- unchanged: no reset, no spam notice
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

-- (4a) Withdrawal flood cap: at most 3 open requests per seller.
create or replace function public.request_withdrawal(p_amount integer, p_currency text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_bank record; v_available bigint; v_open bigint; v_open_count integer; v_id uuid;
        v_cur text := upper(btrim(coalesce(p_currency,'')));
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

-- (4b) Seller cancels own open request (typo no longer locks the
-- reservation until an admin happens to reject it).
create or replace function public.cancel_my_withdrawal(p_request_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w record;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into w from public.withdrawal_requests
   where id = p_request_id and seller_id = auth.uid() for update;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  if w.status not in ('pending','approved') then
    raise exception 'This withdrawal can no longer be cancelled.';
  end if;
  update public.withdrawal_requests set status='cancelled', updated_at=now() where id=w.id;
  insert into public.notifications(user_id,kind,title,body,link)
  values(auth.uid(),'system','Withdrawal cancelled','You cancelled your withdrawal request. The money stays in your available balance.','/wallet');
  return jsonb_build_object('id',w.id,'status','cancelled');
end $$;

-- (6) Queue carries the verified name for the name check and true
-- totals past the 100-row page.
create or replace function public.admin_wallet_queue()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can see the wallet queue.'; end if;
  return jsonb_build_object(
    'banks', coalesce((select jsonb_agg(to_jsonb(b) order by b.updated_at asc) from
      (select p.seller_id,p.bank_name,p.account_number,p.account_name,p.status,
              p.cooling_until,p.admin_note,p.updated_at, v.full_name as verified_name
       from public.payout_bank_accounts p
       left join public.verifications v on v.user_id = p.seller_id
       where p.status='pending' order by p.updated_at asc limit 100) b),'[]'::jsonb),
    'requests', coalesce((select jsonb_agg(to_jsonb(w) order by w.created_at asc) from
      (select id,seller_id,amount,currency,status,bank_name,account_number,account_name,admin_note,created_at
       from public.withdrawal_requests where status in ('pending','approved')
       order by created_at asc limit 100) w),'[]'::jsonb),
    'totals', jsonb_build_object(
      'banks', (select count(*) from public.payout_bank_accounts where status='pending'),
      'pending', (select count(*) from public.withdrawal_requests where status='pending'),
      'approved', (select count(*) from public.withdrawal_requests where status='approved')));
end $$;

-- (2) Approval is bound to the account number the team saw. The
-- old 3-arg function is dropped; the app passes the expected
-- number (and falls back to 3 args until this SQL runs, which
-- then matches the defaulted 4th parameter).
drop function if exists public.admin_review_payout_bank(uuid,text,text);
create or replace function public.admin_review_payout_bank(
  p_seller_id uuid, p_action text, p_note text default null,
  p_expected_account_number text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v record; v_status text;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can review payout banks.'; end if;
  if p_action not in ('approve','reject') then raise exception 'Unknown payout bank action.'; end if;
  select * into v from public.payout_bank_accounts where seller_id=p_seller_id for update;
  if not found then raise exception 'Payout bank not found.'; end if;
  if p_expected_account_number is not null
     and v.account_number is distinct from p_expected_account_number then
    raise exception 'This payout bank changed since the queue loaded — reload and check the new details before approving.';
  end if;
  if p_action='approve' and v.status <> 'pending' then
    raise exception 'This payout bank was already reviewed — reload the queue.';
  end if;
  v_status := case when p_action='approve' then 'approved' else 'rejected' end;
  update public.payout_bank_accounts set status=v_status, admin_note=nullif(btrim(coalesce(p_note,'')),''),
    reviewed_by=auth.uid(), reviewed_at=now(), updated_at=now()
   where seller_id=p_seller_id;
  insert into public.notifications(user_id,kind,title,body,link)
  values(p_seller_id,'system','Payout bank '||v_status,
    case when v_status='approved' then 'Your payout bank passed team name check. Withdrawal still waits for cooling and request approval.'
         else 'Your payout bank was not approved. Check the account name and save it again.' end,'/wallet');
  return jsonb_build_object('seller_id',p_seller_id,'status',v_status);
end $$;

-- (3) Paid rechecks: current bank still approved, cooled and the
-- same account as the request snapshot; seller owes no debt in
-- ANY currency (mirrors the manual payout debt gate).
create or replace function public.admin_review_withdrawal(p_request_id uuid, p_action text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w record; v_bank record; v_available bigint; v_status text;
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
    select * into v_bank from public.payout_bank_accounts where seller_id=w.seller_id;
    if not found or v_bank.status <> 'approved' or v_bank.cooling_until > now()
       or v_bank.account_number is distinct from w.account_number then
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

-- (7) Withdrawal legs are team-only. A seller inserting their own
-- withdrawal leg would drain the recorded balance and bypass bank
-- approval, cooling and the request queue. System inserts with no
-- auth (service role / SQL editor) are untouched.
create or replace function public.pm_m101_withdrawal_team_only()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.kind = 'withdrawal' and auth.uid() is not null
     and not public.pm_is_owner() then
    raise exception 'Withdrawals are paid by the PulseMarket team after approval — request one from your Wallet.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m101_withdrawal_team_only on public.wallet_ledger;
create trigger pm_m101_withdrawal_team_only
before insert on public.wallet_ledger
for each row execute function public.pm_m101_withdrawal_team_only();

-- (8) Seller @ID reserved mirror (M99 body + night additions).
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
     or (v_notrail ~ '^(the|real|my|official)?(team|staff|admin|support|help|owner|system|mod|rio|richard)(shop|store|ng|pm|official|team|support)?$') -- M99: exact @richardshop is exempted in pm_seller_handle_problem by RAW handle only, so a leet fold landing here still blocks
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
     or v_notrail ~ '^(the)?(richard|rio)(real|official)?$'
     -- M98 mirror of app fix: @richardshop lookalikes and
     -- team-sounding IDs blocked; exact @richardshop stays allowed
     -- (callers also test the digit-stripped base, so the exact
     -- handle is exempted by name here, not by v_notrail).
     or v_notrail ~ '^richard(shop(ng|s|team)?|help)$'
     -- M99: any ID containing richardshop (@therealrichardshop,
     -- @richardshop1, @my_richardshop) is a lookalike; the exact
     -- @richardshop never reaches here (raw-exact exemption in
     -- pm_seller_handle_problem).
     or v_squashed like '%richardshop%'
     or v_notrail in ('pmshopng','careteam','customercare','servicecenter',
        'servicecentre','servicedesk','trustandsafety','fraudteam',
        'disputeteam','resolutionteam')
     -- M101 mirror of app fix: _ng/desk/bank impersonations and
     -- 9-digit contact IDs (@seller_ng, @pulse_desk, @opayshop,
     -- @shop803123456). Anchored; honest names still pass.
     or v_notrail ~ '^(seller|buyer|root|facebook|instagram|tiktok|telegram|whatsapp)(ng|desk|shop|store)?$'
     or v_notrail ~ '^(pulse|market|pm|help|support|care|service)(desk|center|centre)$'
     or v_notrail ~ '^(opay|palmpay|moniepoint|kuda|gtb|gtbank|bank|cash|money|safe|trust|secure)(shop|store|ng|desk)?$'
     or length(regexp_replace(v_squashed, '[^0-9]', '', 'g')) >= 9;
end $$;
revoke all on function public.pm_m92_handle_reserved(text) from public;
grant execute on function public.pm_m92_handle_reserved(text) to anon, authenticated;

revoke all on function public.save_payout_bank(text,text,text),
  public.request_withdrawal(integer,text), public.cancel_my_withdrawal(uuid),
  public.admin_wallet_queue(),
  public.admin_review_payout_bank(uuid,text,text,text),
  public.admin_review_withdrawal(uuid,text,text) from public, anon;
grant execute on function public.save_payout_bank(text,text,text),
  public.request_withdrawal(integer,text), public.cancel_my_withdrawal(uuid),
  public.admin_wallet_queue(),
  public.admin_review_payout_bank(uuid,text,text,text),
  public.admin_review_withdrawal(uuid,text,text) to authenticated;

commit;
