-- ===========================================================================
-- MILESTONE 90 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (night deep check 2026-12-22).
-- Fixes: CRITICAL gig_direct_pay client-writable (carrier paid twice);
-- GIG drop-off failing honest sellers (courier rewrite); team refund /
-- buyer-fault return GIG formulas (carrier back only if GIG unpaid);
-- partial-release cap GIG-aware; pending @ID steal + freed-handle
-- cooldown + reserved substrings + pending-read grant; Helper queue
-- spam/forge hardening; one accepted swap per listing; GIG assign/mark
-- status guards; silent delivery-address no-op.
-- Carries: pm_validate_ledger_insert (M88), pm_validate_order_update
-- (M83), partial_release_order (M83), handle fns (M87), GIG RPCs (M88)
-- with only M90-marked changes. Idempotent. Never re-run M31-M89.
-- PREREQUISITES: M86-M89 must already be live (M89 Helper tables must
-- exist or section 4 fails mid-file). Run whole file once in Supabase
-- SQL editor after Richard approves the code push. Never re-run M90
-- once a later milestone supersedes its carried functions.
-- PRE-CHECK before running (must return 0 rows, else resolve by hand
-- first or section 3 index creation aborts the file):
--   select listing_id, count(*) from public.swap_offers
--    where status='accepted' group by listing_id having count(*)>1;
-- Morning deep check 2026-12-23 additions: GIG ship needs dropped+paid
-- in DB; assign locks order row (assign-vs-refund race); owner clear
-- exit while GIG unpaid; @ID cooldown on reservation path; Helper
-- caps advisory-locked; GIG RPC state/cost guards tightened.
-- Morning deep check 2026-12-24 additions: return-rejected 48h clock
-- in DB (seller early-release bypass); order insert needs active
-- listing (swap double-sell); GIG RPCs refuse open disputes; buyer
-- delivery first-save after GIG paid; expired @ID re-request fresh;
-- reserved-word anchoring; contact-guard DB mirror refresh; invite
-- code format; grace needs approved verification + LYD/SOS rates;
-- swap money cap currency-aware; listing delete keeps boost records;
-- team un-dispute swap. Partial-run note: file is idempotent, if a
-- section fails fix the cause and re-run the whole file.
-- Night deep check 2026-12-24 additions (section 13): section 6
-- double-then syntax error fixed (file could not run at all);
-- GIG direct-pay Nigeria/NGN gate + refund-decision lock + seller
-- clear + dropped lock; grace offer starts only after approval;
-- shipping-fee cap currency-aware; swap raw 50m caps replaced by
-- currency-aware cap; contact-guard DB mirror strengthened;
-- whole file wrapped in one transaction (partial run = no run).
-- Night deep check 2026-12-23 additions: non-NGN release/partial
-- currency-default trap; completed swap top-up visible to Admin;
-- GIG assign/mark need the flag; @ID reservation lifetime cap +
-- no second handle while active; Helper admin_summary owner-only;
-- verification lock lets SQL-editor team corrections through.
-- ===========================================================================
begin;

-- 1) gig_direct_pay guard: only request_gig_dropoff may set it, one-way.
create or replace function public.pm_m90_gig_flag_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if tg_op='INSERT' then NEW.gig_direct_pay := false; return NEW; end if;
  if NEW.gig_direct_pay is distinct from OLD.gig_direct_pay then
    if coalesce(current_setting('pulsemarket.gig_direct_rpc',true),'') <> '1' then -- only request/clear RPCs set this
      raise exception 'GIG direct-pay cannot be changed by hand — it is set when the seller requests a GIG park.';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_gig_flag on public.orders;
create trigger pm_m90_gig_flag before insert or update on public.orders
  for each row execute function public.pm_m90_gig_flag_guard();

-- 2) Freed-handle cooldown tombstone (no client access).
create table if not exists public.seller_handle_cooldown (
  handle text primary key, user_id uuid, freed_at timestamptz not null default now());
alter table public.seller_handle_cooldown enable row level security;
revoke all on public.seller_handle_cooldown from anon, authenticated;
grant select (user_id, handle, expires_at) on public.seller_handle_requests to authenticated;

-- 3) One accepted swap offer per listing (double-accept race).
create unique index if not exists swap_offers_one_accepted_idx
  on public.swap_offers (listing_id) where status='accepted';

-- 4) Helper queue hardening.
create or replace function public.pm_m90_ai_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if tg_table_name='ai_suggestions' then
    if not public.pm_is_owner() then
      if NEW.task = 'admin_summary' then
        raise exception 'That Helper task is for the PulseMarket team only.'; end if;
      perform pg_advisory_xact_lock(hashtextextended('pm_m90_ai:'||NEW.user_id::text,0));
      NEW.provider := 'local-fallback'; NEW.status := 'suggested';
      NEW.expires_at := now() + interval '24 hours'; NEW.created_at := now();
      if char_length(NEW.input_hash) > 128 or pg_column_size(NEW.suggestion) > 8192 then
        raise exception 'Suggestion is too large.'; end if;
      if (select count(*) from public.ai_suggestions
          where user_id=NEW.user_id and created_at > now() - interval '1 hour') >= 60 then
        raise exception 'Too many Helper requests this hour — try again later.'; end if;
    end if;
  else
    if not public.pm_is_owner() then
      perform pg_advisory_xact_lock(hashtextextended('pm_m90_support:'||NEW.user_id::text,0));
      NEW.status := 'pending_rio_check'; NEW.reviewed_by := null;
      NEW.reviewed_at := null; NEW.created_at := now();
      if (select count(*) from public.support_drafts
          where user_id=NEW.user_id and created_at > now() - interval '1 hour') >= 10 then
        raise exception 'Too many support messages this hour — try again later.'; end if;
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_ai_guard on public.ai_suggestions;
create trigger pm_m90_ai_guard before insert on public.ai_suggestions
  for each row execute function public.pm_m90_ai_guard();
drop trigger if exists pm_m90_support_guard on public.support_drafts;
create trigger pm_m90_support_guard before insert on public.support_drafts
  for each row execute function public.pm_m90_ai_guard();
create or replace function public.pm_m90_ai_update_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if not public.pm_is_owner() then
    NEW.user_id:=OLD.user_id; NEW.task:=OLD.task; NEW.input_hash:=OLD.input_hash;
    NEW.suggestion:=OLD.suggestion; NEW.provider:=OLD.provider;
    NEW.created_at:=OLD.created_at; NEW.expires_at:=OLD.expires_at;
    if NEW.status not in ('suggested','accepted','rejected') then
      raise exception 'That suggestion status cannot be set by hand.'; end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_ai_update_guard on public.ai_suggestions;
create trigger pm_m90_ai_update_guard before update on public.ai_suggestions
  for each row execute function public.pm_m90_ai_update_guard();


-- 5) GIG RPCs (M88 carry, M90 changes marked)

create or replace function public.request_gig_dropoff(p_order_id uuid,p_area text,p_city text,p_state text)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_dropoffs;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.seller_id <> auth.uid() then raise exception 'Only the seller can request a GIG park for this order.'; end if;
  if o.delivery_method <> 'shipping' or o.status <> 'held' or coalesce(o.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=o.id and d.status in ('open','under_review')) then
    raise exception 'GIG drop-off opens once buyer money is held and no dispute is open.'; end if; -- 2026-12-24 open-dispute guard
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind in ('refund','release')) then
    raise exception 'Money already moved on this order — GIG drop-off is closed.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='shipping_advance') then
    raise exception 'Shipping advance already paid — this order cannot switch to GIG direct-pay.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='partial_release') then
    raise exception 'Part of the held money was already released — this order cannot switch to GIG direct-pay.'; end if;
  insert into public.gig_dropoffs(order_id,seller_id,seller_area,seller_city,seller_state,estimate_carrier)
  values(o.id,o.seller_id,btrim(p_area),btrim(p_city),btrim(p_state),greatest(coalesce(o.shipping_fee,0)-coalesce(o.handling_fee,0),0))
  on conflict(order_id) do update set seller_area=excluded.seller_area,seller_city=excluded.seller_city,
    seller_state=excluded.seller_state,status='requested',park_name=null,park_address=null,park_city=null,
    booking_ref=null,actual_carrier_cost=null,difference=null,payment_status='unpaid',
    assigned_at=null,dropped_at=null,updated_at=now()
    where public.gig_dropoffs.status in ('requested','cancelled') and public.gig_dropoffs.paid_at is null
  returning * into r;
  if r.order_id is null then
    select * into r from public.gig_dropoffs where order_id=o.id;
    if r.status='cancelled' then raise exception 'This GIG drop-off was cancelled after payment — ask the PulseMarket team.'; end if;
    raise exception 'Your GIG park is already assigned — message the PulseMarket team to change your area.'; -- 2026-12-24 no silent no-op
  end if;
  perform set_config('pulsemarket.gig_direct_rpc','1',true); -- M90 guard flag
  update public.orders set gig_direct_pay=true, updated_at=now() where id=o.id; -- M90: no courier rewrite
  return r;
end $$;

create or replace function public.assign_gig_dropoff(p_order_id uuid,p_park_name text,p_park_address text,p_park_city text,p_booking_ref text,p_actual_cost integer,p_paid boolean)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare r public.gig_dropoffs; v_diff integer; v_order public.orders;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can assign a GIG park.'; end if;
  p_paid := coalesce(p_paid,false);
  if p_actual_cost is not null and (p_actual_cost < 0 or p_actual_cost > 10000000) then
    raise exception 'Actual GIG cost must be a whole naira amount under 10,000,000.'; end if;
  if nullif(btrim(coalesce(p_park_name,'')),'') is null
     or nullif(btrim(coalesce(p_park_address,'')),'') is null
     or nullif(btrim(coalesce(p_park_city,'')),'') is null then
    raise exception 'Add the GIG park name, address and city.'; end if;
  -- Lock order row FIRST (same order as ledger validator): closes
  -- assign-paid vs team-refund race paying the carrier twice.
  select * into v_order from public.orders where id=p_order_id for update;
  if v_order.id is null then raise exception 'Order not found.'; end if;
  if not coalesce(v_order.gig_direct_pay,false) then
    raise exception 'This order is not a GIG direct-pay order — its carrier money goes to the seller, so PulseMarket must not pay GIG too.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=v_order.id and kind in ('refund','release')) then
    raise exception 'Money already moved on this order — GIG assignment is closed.'; end if;
  select * into r from public.gig_dropoffs where order_id=p_order_id for update;
  if r.order_id is null then raise exception 'No GIG drop-off request for this order.'; end if;
  if r.status in ('dropped','cancelled') then raise exception 'This GIG drop-off is already finished — its cost cannot change.'; end if;
  if exists (select 1 from public.orders o where o.id=p_order_id and o.status in ('cancelled','refunded','released')) then
    raise exception 'This order has ended — GIG assignment is closed.'; end if;
  if p_paid and r.paid_at is null and (v_order.status <> 'held' or coalesce(v_order.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=v_order.id and d.status in ('open','under_review'))) then
    raise exception 'Pay GIG only while buyer money is held and no dispute is open.'; end if;
  if r.paid_at is not null and p_actual_cost is distinct from r.actual_carrier_cost then
    raise exception 'GIG was already paid at the recorded cost — settle any difference openly, do not rewrite it.'; end if;
  if p_paid and p_actual_cost is null then raise exception 'Enter the actual GIG cost paid.'; end if; -- M90 guards
  v_diff := case when p_actual_cost is null then null else p_actual_cost - coalesce(r.estimate_carrier,0) end;
  update public.gig_dropoffs set park_name=btrim(p_park_name),park_address=btrim(p_park_address),park_city=btrim(p_park_city),
    booking_ref=nullif(btrim(coalesce(p_booking_ref,'')),''),actual_carrier_cost=p_actual_cost,difference=v_diff,
    status=case when p_paid or paid_at is not null then 'paid' else 'assigned' end,assigned_at=now(),
    paid_at=case when p_paid then coalesce(paid_at,now()) else paid_at end,
    payment_status=case when not p_paid and paid_at is null then 'unpaid' when v_diff>0 then 'top_up_due' when v_diff<0 then 'refund_due' else 'paid' end,
    updated_at=now() where order_id=p_order_id returning * into r;
  return r;
end $$;

create or replace function public.mark_gig_dropped(p_order_id uuid)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare r public.gig_dropoffs;
begin
  update public.gig_dropoffs g set status='dropped',dropped_at=now(),updated_at=now()
   where g.order_id=p_order_id and g.seller_id=auth.uid() and g.paid_at is not null
     and g.status in ('assigned','paid') and g.park_name is not null
     and exists (select 1 from public.orders o where o.id=g.order_id and o.status='held' and coalesce(o.gig_direct_pay,false) and not coalesce(o.frozen,false) and not exists (select 1 from public.disputes d where d.order_id=o.id and d.status in ('open','under_review')))
   returning * into r; -- M90 status guard
  if r.order_id is null then raise exception 'Wait for PulseMarket to pay GIG and assign your park first.'; end if;
  return r;
end $$;

create or replace function public.save_gig_delivery(p_order_id uuid,p_city text,p_area text,p_address text,p_phone text,p_preference text)
returns public.gig_deliveries language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_deliveries;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.buyer_id <> auth.uid() then raise exception 'Only the buyer can save the delivery place for this order.'; end if;
  -- 2026-12-24: a FIRST save is always allowed on a live shipping
  -- order (checkout save is best-effort; seller+team may move first,
  -- and a parcel booked with no delivery place was a dead end).
  -- Changing an existing row still closes once GIG is paid/shipped.
  if o.delivery_method <> 'shipping' or o.status in ('cancelled','refunded','released') then
    raise exception 'Delivery place can only be saved on a live shipping order.'; end if;
  if exists (select 1 from public.gig_deliveries where order_id=o.id)
     and (o.status in ('shipped','delivered')
       or exists (select 1 from public.gig_dropoffs g where g.order_id=o.id and g.paid_at is not null)) then
    raise exception 'GIG is already booked for this order — message the PulseMarket team to change the delivery place.'; end if;
  if coalesce(p_preference,'pickup') not in ('pickup','home') then raise exception 'Choose GIG park pickup or home delivery.'; end if;
  insert into public.gig_deliveries(order_id,buyer_id,buyer_city,buyer_area,buyer_address,buyer_phone,preference)
  values(o.id,o.buyer_id,btrim(p_city),btrim(p_area),btrim(p_address),btrim(p_phone),coalesce(p_preference,'pickup'))
  on conflict(order_id) do update set buyer_city=excluded.buyer_city,buyer_area=excluded.buyer_area,
    buyer_address=excluded.buyer_address,buyer_phone=excluded.buyer_phone,preference=excluded.preference,
    updated_at=now() where public.gig_deliveries.status='requested'
  returning * into r;
  if r.order_id is null then
    raise exception 'Your delivery place is already assigned — message the PulseMarket team to change it.'; -- M90 no silent no-op
  end if;
  return r;
end $$;

create or replace function public.assign_gig_delivery(p_order_id uuid,p_mode text,p_park_name text,p_park_address text,p_park_city text,p_instructions text,p_ready boolean)
returns public.gig_deliveries language plpgsql security definer set search_path=public as $$
declare r public.gig_deliveries;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can assign the buyer delivery place.'; end if;
  if p_mode not in ('pickup','home') then raise exception 'Choose pickup or home delivery.'; end if;
  if p_mode='pickup' and (nullif(btrim(coalesce(p_park_name,'')),'') is null
     or nullif(btrim(coalesce(p_park_address,'')),'') is null
     or nullif(btrim(coalesce(p_park_city,'')),'') is null) then
    raise exception 'Add the buyer GIG park name, address and city.'; end if;
  if exists (select 1 from public.orders o where o.id=p_order_id
             and o.status not in ('held','shipped')) then
    raise exception 'Buyer delivery can only be assigned on a held or shipped order.'; end if; -- M90
  if p_ready and not exists (select 1 from public.gig_dropoffs g
             where g.order_id=p_order_id and g.paid_at is not null and g.dropped_at is not null) then
    raise exception 'Mark ready only after the seller dropped the parcel at GIG.'; end if; -- 2026-12-24
  update public.gig_deliveries set mode=p_mode,
    park_name=case when p_mode='pickup' then btrim(p_park_name) else null end,
    park_address=case when p_mode='pickup' then btrim(p_park_address) else null end,
    park_city=case when p_mode='pickup' then btrim(p_park_city) else null end,
    instructions=nullif(btrim(coalesce(p_instructions,'')),''),
    status=case when p_mode='home' then 'home_confirmed' when p_ready or ready_at is not null then 'ready' else 'assigned' end,
    assigned_at=now(), ready_at=case when p_ready then coalesce(ready_at,now()) else ready_at end,
    updated_at=now() where order_id=p_order_id returning * into r;
  if r.order_id is null then raise exception 'No buyer delivery place for this order.'; end if;
  return r;
end $$;

-- 6) Seller @ID (M87 carry, M90 changes marked)

create or replace function public.pm_seller_handle_problem(p_handle text)
returns text language plpgsql immutable set search_path = public as $$
declare v_handle text; v_squashed text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if v_handle !~ '^[a-z0-9_]{3,24}$' then
    return 'Use 3 to 24 letters, numbers or _ only.';
  end if;
  if v_handle ~ '^[0-9_]+$'
     or v_handle ~ '(^|_)(0|234)[789][01][0-9]{8}($|_)' then
    return 'Seller ID cannot look like a phone number.';
  end if;
  v_squashed := replace(v_handle, '_', '');
  if v_handle in (
      'admin','administrator','support','official','pulsemarket','pulsehub',
      'pulse_market','pulse_hub','team','staff','moderator','mod','help',
      'verified','trusted','topseller','top_seller','seller','buyer','system',
      'security','payments','payment','wallet','escrow','refund','whatsapp',
      'telegram','instagram','tiktok','facebook','gmail','yahoo','outlook',
      'hotmail','root','owner','rio','richard')
     or v_squashed ~ 'pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|gmail|yahoo|outlook|hotmail'
     or v_squashed ~ '^(theadmin|admin[0-9]+|theteam|thestaff|theowner)$'
     or v_handle ~ '(^|_)(admin|security|escrow|wallet|payment|refund|team|staff|owner|system|help|mod|rio|richard)[0-9]*($|_)' then -- 2026-12-24 anchored: badminton_shop passes
    return 'That Seller ID is reserved or looks like PulseMarket.';
  end if;
  return null;
end $$;

create or replace function public.pm_validate_seller_handle()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_problem text;
  v_status text;
  v_flagged boolean;
begin
  NEW.handle := lower(regexp_replace(btrim(coalesce(NEW.handle, '')), '^@+', ''));
  v_problem := public.pm_seller_handle_problem(NEW.handle);
  if v_problem is not null then raise exception '%', v_problem; end if;

  -- Only an approved, unflagged verified account can claim/change.
  select status, flagged into v_status, v_flagged
    from public.verifications where user_id = NEW.user_id;
  if v_status is distinct from 'approved' or coalesce(v_flagged, false) then
    raise exception 'Only verified sellers can claim a Seller ID.';
  end if;

  -- M90: pending reservation cannot be stolen; freed handle cools down.
  if exists (select 1 from public.seller_handle_requests r
             where r.handle = NEW.handle and r.user_id <> NEW.user_id
               and r.expires_at > now()) then
    raise exception 'That Seller ID is reserved for another seller.';
  end if;
  if exists (select 1 from public.seller_handle_cooldown c
             where c.handle = NEW.handle and c.user_id <> NEW.user_id
               and c.freed_at > now() - interval '30 days') then
    raise exception 'That Seller ID was recently used — choose another for now.';
  end if;
  if tg_op = 'INSERT' then
    NEW.created_at := now();
    NEW.updated_at := now();
  else
    if NEW.user_id is distinct from OLD.user_id then
      raise exception 'Seller ID cannot move to another account.';
    end if;
    -- Slow impersonation churn: one change every 7 days.
    if NEW.handle is distinct from OLD.handle
       and OLD.updated_at > now() - interval '7 days' then
      raise exception 'You can change your Seller ID again after 7 days.';
    end if;
    if NEW.handle is distinct from OLD.handle then
      insert into public.seller_handle_cooldown(handle, user_id, freed_at)
      values (OLD.handle, OLD.user_id, now())
      on conflict (handle) do update set user_id=excluded.user_id, freed_at=now();
    end if;
    NEW.created_at := OLD.created_at;
    NEW.updated_at := case when NEW.handle is distinct from OLD.handle
      then now() else OLD.updated_at end;
  end if;
  return NEW;
end $$;

-- 7) Partial release (M83 carry, M90 cap)

create or replace function public.partial_release_order(p_order_id uuid, p_amount integer, p_reason text)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller uuid := auth.uid();
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_partial integer := 0;
  v_remaining integer;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can pay the seller part of the held money.';
  end if;
  if p_order_id is null then
    raise exception 'A partial release needs an order.';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'A partial release needs an amount over 0.';
  end if;
  if v_reason is null then
    raise exception 'Say why the seller is being paid part of the money.';
  end if;
  if char_length(v_reason) > 280 then
    raise exception 'Keep the reason under 280 characters.';
  end if;

  -- Lock the order row first: concurrent partial releases queue
  -- here, and the sums below are read after the lock.
  select * into v_order
  from public.orders
  where id = p_order_id
  for update;
  if not found then
    raise exception 'Order not found.';
  end if;

  if v_order.payment_method <> 'held' then
    raise exception 'Cash orders are settled face to face — there is no held money to partly release.';
  end if;
  if v_order.status not in ('shipped', 'delivered') then
    raise exception 'This order is % — there is no held money to partly release.', v_order.status;
  end if;
  -- The dispute is the reason: the buyer is not cooperating, so
  -- the team pays the seller part of the money now. No open
  -- dispute, no partial release.
  if not exists (
    select 1 from public.disputes d
    where d.order_id = v_order.id
      and d.status in ('open', 'under_review')
  ) then
    raise exception 'A partial release needs an open dispute on this order.';
  end if;
  if coalesce(v_order.return_status, '') = 'opened' then
    raise exception 'A return is open — the held money cannot be partly released.';
  end if;
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind in ('release', 'refund')
  ) then
    raise exception 'This order was already released or refunded — there is no held money left to partly release.';
  end if;

  select coalesce(sum(amount), 0) into v_advance
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'shipping_advance'
    and bucket = 'available';

  select coalesce(sum(amount), 0) into v_partial
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'partial_release'
    and bucket = 'available';

  -- The seller's remaining payout: item price + shipping fee,
  -- minus the advance already paid and minus partial releases
  -- already paid. A partial can never be more than that.
  v_remaining := greatest(v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee, 0) end) - v_advance - v_partial, 0); -- M90 GIG item only
  if p_amount > v_remaining then
    raise exception 'The seller is only owed % more on this order — a partial release cannot be more than that.', v_remaining;
  end if;

  -- M83: identical amount + reason on this order inside
  -- 10 minutes is refused (timeout retry of a partial release
  -- paid the seller twice; mirrors the M82 repayment rule).
  -- The reason rides in the ledger note (there is no reason
  -- column), so the repeat is detected on the exact note the
  -- first call wrote. A GENUINE second partial of the same
  -- amount for the same reason must wait 10 minutes (or the
  -- team words the reason differently). The order row lock
  -- above serialises concurrent calls, so two at once cannot
  -- both pass.
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id
      and kind = 'partial_release' and bucket = 'available'
      and amount = p_amount
      and note = 'Partial release — team paid the seller part of the held money for order '
                 || v_order.code || ': ' || v_reason
      and created_at > now() - interval '10 minutes'
  ) then
    raise exception 'An identical partial release was just recorded for this order — check before paying it again.';
  end if;

  -- Held leg first, then the available leg (the ledger trigger
  -- requires the held leg to exist before the available leg).
  insert into public.wallet_ledger
    (order_id, user_id, bucket, kind, amount, currency, note, created_by)
  values
    (v_order.id, v_order.seller_id, 'held', 'partial_release', -p_amount, coalesce(v_order.currency,'NGN'),
     'Partial release — team paid the seller part of the held money for order ' || v_order.code || ': ' || v_reason,
     v_caller);

  insert into public.wallet_ledger
    (order_id, user_id, bucket, kind, amount, currency, note, created_by)
  values
    (v_order.id, v_order.seller_id, 'available', 'partial_release', p_amount, coalesce(v_order.currency,'NGN'),
     'Partial release — team paid the seller part of the held money for order ' || v_order.code || ': ' || v_reason,
     v_caller);

  insert into public.security_log (user_id, order_id, action, detail)
  values (v_caller, v_order.id, 'partial_release',
          'Partial release of ' || p_amount || ' to the seller for order ' || v_order.code || ': ' || v_reason);

  return v_remaining - p_amount;
end;
$$;

revoke execute on function public.partial_release_order(uuid, integer, text) from public;
grant execute on function public.partial_release_order(uuid, integer, text) to authenticated;

-- 8) Order-update validator (M83 carry, M90 buyer-fault GIG)

create or replace function public.pm_validate_order_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner boolean := public.pm_is_owner();
  v_is_buyer boolean := v_uid = OLD.buyer_id;
  v_is_seller boolean := v_uid = OLD.seller_id;
  v_via_rpc boolean := coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false);
  -- (Milestone 23) Set (transaction-local) by the dispute triggers
  -- in §2/§9 before THEY flip the frozen flag, so their updates
  -- pass the §6 branch below even when the caller is the buyer.
  v_via_unfreeze boolean := coalesce(current_setting('pulsemarket.unfreeze_rpc', true) = 'true', false);
  v_handoff_ok boolean;
  v_flag_only boolean;
  -- (M52) Partial release + shipping advance already paid, for
  -- the partial-aware §10 checks below.
  v_partial integer := 0;
  v_advance integer := 0;
  -- (M55) M2: true only while the team re-price RPC is running
  -- (see the assignment before §1 below).
  v_shipfee_ok boolean := false;
  -- (M25 shipping change) Same-city check for the rider branch:
  -- the listing's state/country, looked up when rider details
  -- change (see §11 below).
  v_listing_state text;
  v_listing_country text;
begin
  if v_uid is null then
    return NEW;
  end if;

  -- (a) Money timestamps are stamped here, from the database clock,
  -- not the phone's clock. A caller-supplied value is overwritten.
  if OLD.status = 'reserved' and NEW.status = 'paid' then
    NEW.paid_at := now();
  end if;
  if OLD.status = 'paid' and NEW.status = 'held' then
    NEW.held_at := now();
  end if;
  if OLD.status is distinct from 'delivered' and NEW.status = 'delivered' then
    NEW.delivered_at := now();
  end if;
  if OLD.status is distinct from 'released' and NEW.status = 'released' then
    NEW.released_at := now();
  end if;
  -- M83: shipping_proof_at is stamped by the server at the
  -- held -> shipped proof submission (submitShippingProof sends
  -- the phone's clock; a backdated stamp fakes how long the
  -- parcel has been travelling). Once set it never moves, and
  -- it cannot be pre-set before proof exists. Section 9 below
  -- still judges the proof fields on this same update.
  if OLD.shipping_proof_at is not null then
    NEW.shipping_proof_at := OLD.shipping_proof_at;
  elsif OLD.status = 'held' and NEW.status = 'shipped' then
    NEW.shipping_proof_at := now();
  else
    NEW.shipping_proof_at := null;
  end if;

  -- (M55) M2: the team re-price step — set_confirmed_shipping_fee
  -- sets the transaction-local 'pulsemarket.shipping_fee_rpc'
  -- flag, then changes ONLY shipping_fee and total, with total =
  -- old total - old fee + new fee. v_shipfee_ok is true only when
  -- the flag is set, the arithmetic holds, and NO other §1 field
  -- changed — any other field change in the same update still hits
  -- the §1 refusal below. Same pattern as 'pulsemarket.handoff_rpc'.
  v_shipfee_ok := coalesce(current_setting('pulsemarket.shipping_fee_rpc', true) = 'true', false)
    and NEW.shipping_fee is distinct from OLD.shipping_fee
    and NEW.total = OLD.total - coalesce(OLD.shipping_fee, 0) + NEW.shipping_fee
    and NEW.id is not distinct from OLD.id
    and NEW.code is not distinct from OLD.code
    and NEW.listing_id is not distinct from OLD.listing_id
    and NEW.buyer_id is not distinct from OLD.buyer_id
    and NEW.seller_id is not distinct from OLD.seller_id
    and NEW.item_price is not distinct from OLD.item_price
    and NEW.service_fee is not distinct from OLD.service_fee
    and NEW.secure_fee is not distinct from OLD.secure_fee
    and NEW.payment_method is not distinct from OLD.payment_method
    and NEW.delivery_method is not distinct from OLD.delivery_method
    and NEW.created_at is not distinct from OLD.created_at
    and NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.ship_to_state is not distinct from OLD.ship_to_state
    and NEW.currency is not distinct from OLD.currency
    and NEW.ship_to_country is not distinct from OLD.ship_to_country
    and coalesce(OLD.frozen, false) = false; -- (M56) F10: never re-price a frozen order

  -- 1) Money and identity fields never change after the order is placed.
  if not v_shipfee_ok and (NEW.id is distinct from OLD.id
    or NEW.code is distinct from OLD.code
    or NEW.listing_id is distinct from OLD.listing_id
    or NEW.buyer_id is distinct from OLD.buyer_id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.item_price is distinct from OLD.item_price
    or NEW.service_fee is distinct from OLD.service_fee
    or NEW.secure_fee is distinct from OLD.secure_fee
    or NEW.shipping_fee is distinct from OLD.shipping_fee
    or NEW.total is distinct from OLD.total
    or NEW.payment_method is distinct from OLD.payment_method
    or NEW.delivery_method is distinct from OLD.delivery_method
    or NEW.created_at is distinct from OLD.created_at
    or NEW.meetup_spot is distinct from OLD.meetup_spot
    or NEW.ship_to_state is distinct from OLD.ship_to_state
    -- (M28) The currency and the ship-to country were missing
    -- here: anyone allowed to update the order could re-denominate
    -- it after the buyer paid, and M27 §8 then priced later ledger
    -- legs in the NEW currency — legs in two currencies, money
    -- released / refunded in the wrong one. (transport_ref is NOT
    -- locked: the seller adds the plate / flight number at shipping
    -- proof time, see shipping.js submitShippingProof.)
    or NEW.currency is distinct from OLD.currency
    or NEW.ship_to_country is distinct from OLD.ship_to_country)
  then
    raise exception 'Order details cannot be changed after the order is placed.';
  end if;

  -- (Milestone 26, H4) Courier name may change ONLY on the held -> shipped
  -- move: submitShippingProof always re-sends the transport name and the
  -- seller re-types it, so any difference used to fail the move in §1
  -- above. Any other courier change is still refused, with the §1 message.
  -- Verify: courier change outside held -> shipped is refused; held ->
  -- shipped with a (re-typed) courier name passes.
  if NEW.courier is distinct from OLD.courier
    and not (OLD.status = 'held' and NEW.status = 'shipped') then
    raise exception 'Order details cannot be changed after the order is placed.';
  end if;

  -- The seller code never lives on the order any more (Milestone 14).
  if NEW.seller_code is not null then
    raise exception 'Seller codes are stored in the handoff table, not on the order.';
  end if;

  -- 2) Timestamps only move with the status move they belong to.
  -- (They are stamped above, so a change here means the caller is
  -- trying to move one without its status move.)
  if NEW.paid_at is distinct from OLD.paid_at
    and not (OLD.status = 'reserved' and NEW.status = 'paid') then
    raise exception 'paid_at can only be set when the order is marked paid.';
  end if;
  if NEW.held_at is distinct from OLD.held_at
    and not (OLD.status = 'paid' and NEW.status = 'held') then
    raise exception 'held_at can only be set when the transfer is confirmed.';
  end if;
  if NEW.delivered_at is distinct from OLD.delivered_at
    and not (OLD.status is distinct from 'delivered' and NEW.status = 'delivered') then
    raise exception 'delivered_at can only be set when delivery is confirmed.';
  end if;
  if NEW.released_at is distinct from OLD.released_at
    and not (OLD.status is distinct from 'released' and NEW.status = 'released') then
    raise exception 'released_at can only be set when the money is released.';
  end if;

  -- 3) Frozen money does not move at all until the team resolves the
  -- dispute and unfreezes the order.
  if coalesce(OLD.frozen, false) and NEW.status is distinct from OLD.status then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (DB-15) A return cannot be opened or changed while the order is
  -- frozen — the team resolves the dispute first, then the return.
  -- The unfreeze itself only flips `frozen`, so this never blocks
  -- it. (Handoff confirms are left alone: the status gate above
  -- and the ledger frozen check already stop any money moving.)
  if coalesce(OLD.frozen, false)
    and (NEW.return_status is distinct from OLD.return_status
         or NEW.return_reason is distinct from OLD.return_reason) then
    raise exception 'This order is frozen — a return cannot be opened or changed until the dispute is resolved.';
  end if;

  -- 4) Status moves: only the listed actor may make each move.
  if NEW.status is distinct from OLD.status then
    -- (c) A return that is open stops any release: the money must
    -- stay put until the team resolves the return.
    -- (M45) It also stops any delivery confirmation: confirming
    -- would start the 48-hour clock under the team's feet,
    -- and if the return were then rejected the money could
    -- auto-release immediately, possibly before the buyer
    -- files a dispute. The app refuses it (confirmDelivery)
    -- but the three ->delivered branches below had no such
    -- check. No honest flow moves to delivered with a return
    -- open — resolveReturn only ever moves to refunded (with
    -- return_status resolved, together) and rejectReturn only
    -- flips return_status — so the guard needs no
    -- resolving-update exception, unlike the refund branches.
    -- (M46) The four guards below used to test
    -- OLD.return_status — the return as it stood BEFORE
    -- this update. One combined UPDATE could therefore
    -- move the order to delivered or released AND open a
    -- return at the same time, and every guard read the
    -- old (closed) return and let it through: delivered
    -- with an open return (the 48-hour clock running under
    -- the team) or released with an open return (the money
    -- gone, the team unable to refund). They now test
    -- NEW.return_status — the return as this update leaves
    -- it. No honest flow moves to delivered or released
    -- with a return open, so the guards still need no
    -- resolving-update exception. The refund branches keep
    -- their OLD test with the NEW = 'resolved' exception
    -- (the resolveReturn path) — untouched.
    if NEW.status = 'released' and coalesce(NEW.return_status, '') = 'opened' then
      raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
    end if;

    -- Milestone 17: held -> released is forbidden for EVERYONE,
    -- including the team. Money is only released after delivery is
    -- confirmed (delivered -> released, below). A held order the
    -- seller never ships exits through held -> refunded (team
    -- refund, kept below), never through release — so a buyer can
    -- never release before the item arrives, and the team cannot
    -- do it for them either. Deleting the old branch alone would
    -- have left the generic "cannot move" error; this says why.
    if OLD.status = 'held' and NEW.status = 'released' then
      raise exception 'Money is only released after delivery is confirmed — it cannot be released while the order is still held.';
    end if;

    if OLD.status = 'reserved' and NEW.status = 'paid' and v_is_buyer and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'cash' and coalesce(NEW.return_status, '') <> 'opened' then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'cancelled' and v_is_buyer then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'cancelled' and v_is_seller then
      -- (M18) The seller may cancel a reserved order the buyer has
      -- ghosted on — the listing goes back to active. Never from
      -- 'paid': the buyer may already have transferred, and only
      -- the team can unwind that.
      null;
    elsif OLD.status = 'paid' and NEW.status = 'held' and v_owner and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'paid' and NEW.status = 'cancelled' and v_is_buyer then
      null;
    elsif OLD.status in ('reserved', 'paid') and NEW.status = 'cancelled' and v_owner then
      -- (M18) The team may cancel a reserved or paid order (a
      -- ghosted buyer, a fraudulent listing). Cancelling a paid
      -- order is a team-only unwind — the transfer is returned by
      -- hand, outside the ledger.
      null;
    elsif OLD.status = 'held' and NEW.status = 'shipped' and v_is_seller and OLD.payment_method = 'held'
      -- (M36) A meet-in-person order never ships: it goes
      -- held -> delivered directly. Shipping proof on a meetup
      -- order used to pass this branch.
      and OLD.delivery_method = 'shipping' then
      null;
    elsif OLD.status = 'held' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and OLD.delivery_method = 'meetup' and coalesce(NEW.return_status, '') <> 'opened' then
      -- (M21) held -> delivered is the meet-in-person path only. A
      -- shipping order must pass through 'shipped' (waybill + PIN +
      -- tracking) before it can be delivered.
      null;
    elsif OLD.status = 'held' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      -- (F2) Team refund of an order the seller never shipped
      -- (refundHeldOrder, /admin). The refund legs must already
      -- exist — the (b) check below enforces that — and the app
      -- refuses it while a return is open or the order is frozen.
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and coalesce(NEW.return_status, '') <> 'opened' then
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      null;
    -- (Milestone 26, L8) coalesce(OLD.delivered_at, now()): a NULL
    -- delivered_at now refuses the seller branch explicitly instead of
    -- silently (now() is never <= now() - 48h). Behaviour-identical;
    -- no default that would GRANT the branch is used.
    elsif OLD.status = 'delivered' and NEW.status = 'released'
      and (v_is_buyer or v_owner
           or (v_is_seller and greatest(coalesce(OLD.delivered_at, now()), coalesce(OLD.return_rejected_at, OLD.delivered_at, now())) <= now() - interval '48 hours')) -- 2026-12-24 rejected-return clock
      and OLD.payment_method = 'held' then
      -- The seller branch is the 48h auto-release only: once the
      -- buyer confirmed delivery 48h ago, the release is due
      -- whoever's phone runs the check. A seller can never release
      -- early — that would skip the buyer's return window.
      null;
    elsif OLD.status = 'delivered' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      null;
    else
      raise exception 'Order cannot move from % to %.', OLD.status, NEW.status;
    end if;

    -- Delivery needs the handoff (meet in person) or the verified
    -- unboxing video (shipping). Release of a meet-in-person order
    -- needs the handoff too.
    if NEW.status = 'delivered' or (NEW.status = 'released' and OLD.delivery_method = 'meetup') then
      if OLD.delivery_method = 'meetup' then
        v_handoff_ok := OLD.handoff_scanned_at is not null
          and OLD.handoff_photo_buyer is not null
          and OLD.handoff_photo_seller is not null
          and coalesce(OLD.buyer_confirmed, false)
          and coalesce(OLD.seller_confirmed, false);
        if not v_handoff_ok then
          raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
        end if;
      elsif NEW.status = 'delivered' and OLD.delivery_method = 'shipping' then
        if not public.pm_has_verified_unboxing(OLD.id) then
          raise exception 'Add your unboxing video first — it must be recorded in the app and no longer than 60 seconds.';
        end if;
      end if;
    end if;

    -- (b) The status must have its money behind it already: the
    -- app writes the ledger rows first and then moves the status,
    -- so at this point the rows must exist. A status-only update
    -- (no ledger) used to mark money held / released / refunded
    -- that never moved.
    if OLD.status = 'paid' and NEW.status = 'held' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'hold' and bucket = 'held'
      ) then
        raise exception 'No hold is recorded for this order — the money cannot be marked held.';
      end if;
      -- (Milestone 24) A hold leg alone does not prove the money is
      -- there: a cancel that crashed after writing its reversal
      -- leaves a hold leg AND a refund leg in the held bucket, and
      -- the sum is zero. The whole held bucket must equal the
      -- order total, or the order cannot be marked held (marking
      -- it would resurrect a cancelled order).
      if (select coalesce(sum(amount), 0) from public.wallet_ledger
          where order_id = OLD.id and bucket = 'held') <> OLD.total then
        raise exception 'The held amount does not match this order total — the money cannot be marked held.';
      end if;
    end if;
    if NEW.status = 'released' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'release' and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'release' and bucket = 'available'
      ) then
        raise exception 'No release is recorded for this order — the money cannot be marked released.';
      end if;
    end if;
    if NEW.status = 'refunded' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'refund' and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'refund' and bucket = 'available'
      ) then
        raise exception 'No refund is recorded for this order — it cannot be marked refunded.';
      end if;
    end if;

    -- (d) Shipping needs proof: a held order becomes shipped only
    -- with a waybill number, a waybill photo and a delivery PIN.
    if OLD.status = 'held' and NEW.status = 'shipped' then
      if NEW.waybill_number is null or btrim(NEW.waybill_number) = ''
        or NEW.waybill_photo is null
        or NEW.delivery_pin is null then
        raise exception 'Shipping proof needs a waybill number, a waybill photo and a delivery PIN.';
      end if;
      -- Morning 2026-12-23: GIG direct-pay orders ship only after the
      -- parcel was really dropped at the assigned park and GIG paid
      -- (app checked this; direct API walked around it).
      if coalesce(OLD.gig_direct_pay,false) and not exists (
        select 1 from public.gig_dropoffs g
        where g.order_id = OLD.id and g.paid_at is not null and g.dropped_at is not null
      ) then
        raise exception 'Drop the parcel at your assigned GIG park first — PulseMarket must pay GIG before this order can ship.';
      end if;
    end if;
  end if;

  -- 5) Handoff scan / attempts / lock: only the server-side code
  -- check (verify_seller_code) or the team may write these. A buyer
  -- typing the code into a direct API call cannot mark their own
  -- handoff scanned.
  if NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
    or NEW.code_attempts is distinct from OLD.code_attempts
    or NEW.handoff_locked is distinct from OLD.handoff_locked
  then
    if not (v_via_rpc or v_owner) then
      raise exception 'The seller code can only be checked through the handoff scan.';
    end if;
  end if;

  -- (M36) A locked handoff cannot be confirmed or re-photographed:
  -- confirmHandoff must check handoff_locked app-side, and this is
  -- the server backstop — either side confirming (or swapping a
  -- handoff photo) while the lock is on is refused, so a locked
  -- handoff can never complete and unblock release. The team
  -- unlock itself is exempt: an owner update that sets
  -- handoff_locked back to false passes (the §5 check above already
  -- lets only the owner / the code-check RPC write the lock).
  if coalesce(OLD.handoff_locked, false)
    and not (v_owner and NEW.handoff_locked = false)
    and (NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller) then
    raise exception 'This handoff is locked after too many wrong codes — ask the PulseMarket team to unlock it before confirming.';
  end if;

  -- 6) Frozen flag: the buyer may freeze (file a dispute); only the
  -- team may unfreeze (resolve it).
  if NEW.frozen is distinct from OLD.frozen then
    if v_owner then
      null;
    elsif v_is_buyer and NEW.frozen = true and coalesce(OLD.frozen, false) = false then
      -- (Milestone 26, M8) A buyer may freeze only while a dispute is open.
      -- Verify: freeze with no open dispute is refused. Safe for real
      -- filings: fileDispute (src/lib/disputes.js) inserts the dispute
      -- (status 'open') BEFORE its follow-up frozen=true update, so the
      -- dispute already exists when this check runs. Team branch untouched.
      if not exists (select 1 from public.disputes d where d.order_id = OLD.id and d.status in ('open', 'under_review')) then
        raise exception 'You can only freeze an order while a dispute is open — file a dispute first and the PulseMarket team will look at it.';
      end if;
      null;
    -- (Milestone 23) The dispute triggers set this flag
    -- (transaction-local) when THEY flip the flag — §2 unfreezing
    -- on delete, §9 re-freezing on re-open — so their updates pass
    -- even when the caller is the buyer deleting their own dispute.
    -- Without it, §2's whole DELETE failed here: the deleter is the
    -- buyer, and only the team may unfreeze. A caller cannot set
    -- the flag through the API (set_config is not exposed there),
    -- and it dies with the transaction — same as handoff_rpc.
    elsif v_via_unfreeze then
      null;
    else
      raise exception 'Only the PulseMarket team can change the frozen flag.';
    end if;
  end if;

  -- (Milestone 26, L9) Handoff fields are blocked while the order is frozen
  -- in EITHER direction: the standalone pm_freeze_handoff_fields() (M23
  -- §13) checks OLD.frozen only, so a single combined update flipping
  -- frozen=true together with a handoff field slipped past it. Non-team
  -- callers only; the team bypasses this, as in M23 §13. The unfreeze
  -- itself only flips `frozen`, so it is never blocked here.
  -- Verify: a handoff change with OLD.frozen or NEW.frozen true is refused
  -- for non-team callers, with the M23 §13 message.
  -- NOTE (M49 §6, fixed here — see §6 below): pm_freeze_handoff_fields()
  -- itself now checks NEW.frozen too, so the bypass is closed in both
  -- triggers, not only in this one.
  if not v_owner
    and (coalesce(OLD.frozen, false) or coalesce(NEW.frozen, false))
    and (NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller
         or NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed) then
    raise exception 'This order is frozen — the handoff cannot change until the dispute is resolved.';
  end if;

  -- 7) Handoff photos: each side sets only its own, and it must be a
  -- file they uploaded to their own folder in the evidence bucket
  -- (the URL pattern the app's own uploads produce). (e) A photo is
  -- frozen once that side has confirmed — the evidence cannot be
  -- swapped after the handoff is agreed.
  if NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer then
    -- (Milestone 24) The team may correct a handoff photo too —
    -- before this, only the buyer could set it, so a wrong photo
    -- could only be fixed outside the app. The "cannot change
    -- after confirm" rule below still applies to everyone.
    if not (v_is_buyer or v_owner) then
      raise exception 'Only the buyer can set the buyer handoff photo.';
    end if;
    if coalesce(OLD.buyer_confirmed, false) then
      raise exception 'The buyer handoff photo cannot be changed after the buyer confirmed.';
    end if;
    -- (Milestone 26, L16) Checked against the BUYER's folder (OLD.buyer_id),
    -- not the caller's: a team correction of the buyer photo used to fail
    -- because the URL is in the buyer's folder, not the team's.
    -- Verify: team correction of a buyer photo in the buyer's folder passes.
    if NEW.handoff_photo_buyer is not null
      and NEW.handoff_photo_buyer not like '%/storage/v1/object/public/evidence-media/' || OLD.buyer_id::text || '/%' then
      raise exception 'The handoff photo must be a photo uploaded from this app.';
    end if;
    -- (M49) HIGH 2, same hole as the waybill/receipt photos in §9
    -- below: the folder check alone let a buyer complete a meetup
    -- handoff with a photo from ANOTHER order (or the same photo
    -- for both sides) — the photo is the meetup proof, and a
    -- recycled one says nothing about this handover. The app
    -- uploads handoff photos to
    -- '<user>/handoff-<orderId>-buyer-<timestamp>.jpg'
    -- (handoff.js uploadHandoffPhoto), so the bound pattern below
    -- is the check — the same shape as the M47 §9 binding, and a
    -- URL in the right shape with no file behind it does not pass.
    -- Only a photo that actually changed is re-checked.
    if NEW.handoff_photo_buyer is not null
      and (
        NEW.handoff_photo_buyer not like '%/storage/v1/object/public/evidence-media/' || OLD.buyer_id::text || '/handoff-' || OLD.id::text || '-buyer-%'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id = 'evidence-media'
            and o.name = split_part(NEW.handoff_photo_buyer, '/evidence-media/', 2)
        )
      ) then
      raise exception 'The handoff photo must be a photo uploaded from this app for this order.';
    end if;
  end if;
  if NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller then
    -- (Milestone 24) Same team bypass as the buyer photo above.
    if not (v_is_seller or v_owner) then
      raise exception 'Only the seller can set the seller handoff photo.';
    end if;
    if coalesce(OLD.seller_confirmed, false) then
      raise exception 'The seller handoff photo cannot be changed after the seller confirmed.';
    end if;
    -- (Milestone 26, L16) Checked against the SELLER's folder (OLD.seller_id),
    -- not the caller's — same precedent as the §9 waybill/receipt checks.
    -- Verify: team correction of a seller photo in the seller's folder passes.
    if NEW.handoff_photo_seller is not null
      and NEW.handoff_photo_seller not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
      raise exception 'The handoff photo must be a photo uploaded from this app.';
    end if;
    -- (M49) Same binding as the buyer photo above, for the seller
    -- side: '<user>/handoff-<orderId>-seller-<timestamp>.jpg'.
    if NEW.handoff_photo_seller is not null
      and (
        NEW.handoff_photo_seller not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/handoff-' || OLD.id::text || '-seller-%'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id = 'evidence-media'
            and o.name = split_part(NEW.handoff_photo_seller, '/evidence-media/', 2)
        )
      ) then
      raise exception 'The handoff photo must be a photo uploaded from this app for this order.';
    end if;
  end if;
  -- (M49) The two handoff photos must differ: one recycled photo
  -- cannot stand in for both sides of the handover — the same
  -- backstop M47 §9 put on the waybill/receipt pair. Only
  -- checked when a photo changed, so a team correction of an
  -- unrelated field on an already-photographed order never trips it.
  if (NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
      or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller)
    and NEW.handoff_photo_buyer is not null
    and NEW.handoff_photo_seller is not null
    and NEW.handoff_photo_buyer = NEW.handoff_photo_seller then
    raise exception 'The buyer and seller handoff photos must be different photos.';
  end if;

  -- 8) Dual confirm: only your own flag, only after the scan and
  -- your own photo, and never un-confirming.
  if NEW.buyer_confirmed is distinct from OLD.buyer_confirmed then
    if not v_is_buyer or NEW.buyer_confirmed is not true
      or OLD.handoff_scanned_at is null or OLD.handoff_photo_buyer is null then
      raise exception 'Only the buyer can confirm, after scanning the code and taking the handoff photo.';
    end if;
  end if;
  if NEW.seller_confirmed is distinct from OLD.seller_confirmed then
    if not v_is_seller or NEW.seller_confirmed is not true
      or OLD.handoff_scanned_at is null or OLD.handoff_photo_seller is null then
      raise exception 'Only the seller can confirm, after the code is scanned and taking the handoff photo.';
    end if;
  end if;

  -- (M52) A spent PIN is cleared by the server the moment delivery
  -- confirms: a PIN that stays on the row for ever could be reused
  -- if any path re-opens a confirmable state later. The §9 proof
  -- block below would refuse the change (a PIN change outside
  -- held -> shipped), so its condition exempts exactly this change.
  if OLD.status = 'shipped' and NEW.status = 'delivered'
    and OLD.delivery_method = 'shipping'
    and OLD.delivery_pin is not null then
    NEW.delivery_pin := null;
  end if;


  -- 9) Shipping proof: seller only, only with the held -> shipped move.
  -- (f) One exception: setting ONLY the shipping_advance_released
  -- flag, on a shipped/delivered order whose proof is complete and
  -- whose advance is already in the ledger — the retry step in
  -- submitShippingProof, after the advance was paid but the flag
  -- update was lost.
  -- (M52) The PIN-clear on delivery (just above) is exempted
  -- here: the PIN goes null in the same update that flips the
  -- order to 'delivered', with every other proof field unchanged.
  if (NEW.delivery_pin is distinct from OLD.delivery_pin
    or NEW.waybill_number is distinct from OLD.waybill_number
    or NEW.waybill_photo is distinct from OLD.waybill_photo
    or NEW.receipt_photo is distinct from OLD.receipt_photo
    or NEW.driver_phone is distinct from OLD.driver_phone
    or NEW.shipping_proof_at is distinct from OLD.shipping_proof_at
    or NEW.shipping_advance_released is distinct from OLD.shipping_advance_released)
    and not (OLD.status = 'shipped' and NEW.status = 'delivered'
      and OLD.delivery_method = 'shipping'
      and OLD.delivery_pin is not null and NEW.delivery_pin is null
      and NEW.waybill_number is not distinct from OLD.waybill_number
      and NEW.waybill_photo is not distinct from OLD.waybill_photo
      and NEW.receipt_photo is not distinct from OLD.receipt_photo
      and NEW.driver_phone is not distinct from OLD.driver_phone
      and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
      and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released)
  then
    v_flag_only :=
      NEW.delivery_pin is not distinct from OLD.delivery_pin
      and NEW.waybill_number is not distinct from OLD.waybill_number
      and NEW.waybill_photo is not distinct from OLD.waybill_photo
      and NEW.receipt_photo is not distinct from OLD.receipt_photo
      and NEW.driver_phone is not distinct from OLD.driver_phone
      and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
      and NEW.shipping_advance_released is distinct from OLD.shipping_advance_released;
    if v_flag_only then
      if not (v_is_seller and NEW.shipping_advance_released = true
              and OLD.status in ('shipped', 'delivered') and NEW.status = OLD.status
              and OLD.waybill_number is not null and OLD.receipt_photo is not null
              and exists (
                select 1 from public.wallet_ledger
                where order_id = OLD.id and kind = 'shipping_advance'
                  and bucket = 'available' and amount > 0
              )) then
        raise exception 'The shipping advance flag can only be set once the advance is in the ledger.';
      end if;
    else
      -- (M21) Team correction: a wrong delivery PIN blocks the buyer
      -- at handover and a typo'd waybill number breaks tracking, so
      -- the team may fix the text fields after shipping. Team-only,
      -- no status change, and the photos stay locked (a re-uploaded
      -- photo cannot be re-pointed here).
      -- (Milestone 22) The flag stays locked here too: the old
      -- condition let the team flip shipping_advance_released in
      -- the same update as a PIN fix, even with no advance in the
      -- ledger — which then made the advance retry skip a
      -- legitimate advance. (A flag-only change still goes through
      -- the seller path above, which requires the advance.)
      -- (M36) The team correction must leave the order with a
      -- valid PIN and waybill number: without this the team
      -- could 'correct' a PIN to garbage (or blank the waybill)
      -- after shipping, and the buyer could never complete the
      -- handover.
      if v_owner and NEW.status = OLD.status and OLD.status in ('shipped', 'delivered')
        and NEW.waybill_photo is not distinct from OLD.waybill_photo
        and NEW.receipt_photo is not distinct from OLD.receipt_photo
        and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
        and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released
        and (NEW.delivery_pin ~ '^[0-9]{6}$'
          or (OLD.status = 'delivered' and NEW.delivery_pin is null)) -- (M54) (a)
        and NEW.waybill_number is not null and btrim(NEW.waybill_number) <> '' then
        null;
      elsif not (v_is_seller and OLD.status = 'held' and NEW.status = 'shipped') then
        raise exception 'Shipping proof can only be submitted by the seller when the money is held.';
      end if;
      if NEW.delivery_pin is not null and NEW.delivery_pin !~ '^[0-9]{6}$' then
        raise exception 'The delivery PIN must be 6 digits.';
      end if;
      if NEW.waybill_number is not null and btrim(NEW.waybill_number) = '' then
        raise exception 'The waybill number cannot be empty.';
      end if;
      -- (M21) Only a photo that actually changed is re-checked, and
      -- it is checked against the seller's folder, not the caller's:
      -- the team correcting a PIN must not trip on the seller's
      -- existing photo.
      -- (M47) HIGH 2 — the waybill photo must be THIS order's
      -- waybill photo, and the receipt photo THIS order's receipt
      -- photo. The app uploads shipping proof to
      -- '<seller>/shipping/<orderId>-waybill-<timestamp>.jpg' and
      -- '...-<orderId>-receipt-<timestamp>.jpg'
      -- (shipping.js uploadEvidencePhoto), so the bound pattern
      -- below is the check — the old seller-folder substring let
      -- a seller ship order B with order A's photos and collect
      -- the 50% advance for a parcel never sent. No legacy
      -- folder-only fallback is kept: there are no pre-existing
      -- orders in production (orders 0 when M47 was built), so no
      -- old-pattern photo needs grandfathering. Only a photo that
      -- actually changed is re-checked (a team PIN/waybill
      -- correction must not trip on the seller's existing photo),
      -- and the object must exist in storage — a URL string in
      -- the right shape with no file behind it does not pass.
      if NEW.waybill_photo is distinct from OLD.waybill_photo
        and NEW.waybill_photo is not null
        and (
          NEW.waybill_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/shipping/' || OLD.id::text || '-waybill-%'
          or not exists (
            select 1 from storage.objects o
            where o.bucket_id = 'evidence-media'
              and o.name = split_part(NEW.waybill_photo, '/evidence-media/', 2)
          )
        ) then
        raise exception 'The waybill photo must be a photo uploaded from this app for this order.';
      end if;
      if NEW.receipt_photo is distinct from OLD.receipt_photo
        and NEW.receipt_photo is not null
        and (
          NEW.receipt_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/shipping/' || OLD.id::text || '-receipt-%'
          or not exists (
            select 1 from storage.objects o
            where o.bucket_id = 'evidence-media'
              and o.name = split_part(NEW.receipt_photo, '/evidence-media/', 2)
          )
        ) then
        raise exception 'The receipt photo must be a photo uploaded from this app for this order.';
      end if;
      -- (M47) The two photos must differ: one recycled photo
      -- cannot stand in for both the waybill and the receipt.
      -- The app already refuses identical bytes
      -- (submitShippingProof, shipping.js); this is the server
      -- backstop for a direct API call. Only checked when a photo
      -- changed, so a team PIN/waybill correction on an
      -- already-proofed order never trips it.
      if (NEW.waybill_photo is distinct from OLD.waybill_photo
          or NEW.receipt_photo is distinct from OLD.receipt_photo)
        and NEW.waybill_photo is not null
        and NEW.receipt_photo is not null
        and NEW.waybill_photo = NEW.receipt_photo then
        raise exception 'The receipt photo must be a photo of the receipt itself, not the waybill photo again.';
      end if;
    end if;
  end if;

  -- 10) Returns: the buyer opens (after shipping), the team resolves.
  if NEW.return_status is distinct from OLD.return_status then
    if NEW.return_status = 'opened' then
      if not v_is_buyer or OLD.status not in ('shipped', 'delivered') then
        raise exception 'A return can only be opened by the buyer after the item has shipped.';
      end if;
      -- (M36) Cash and meet-in-person orders hold no money, so
      -- there is no held refund to resolve — a return is
      -- sorted out face to face. Refuse the opening here, not
      -- at resolve time, so the order never sits with an open
      -- return the team cannot resolve through the ledger. The
      -- app already refuses both (shipping.js openReturn);
      -- this is the server backstop.
      if OLD.payment_method = 'cash' or OLD.delivery_method = 'meetup' then
        raise exception 'A return can only be opened on a held payment for a shipped order — cash and meet-in-person orders are sorted out face to face.';
      end if;
      -- (M53) L9: a return could open while a dispute was open —
      -- the branch only checked the frozen flag, and frozen can
      -- be false with a dispute open (the ledger trigger's
      -- dispute guard only bites when frozen). The dispute
      -- resolves first; a return after that is filed fresh.
      if exists (
        select 1 from public.disputes d
        where d.order_id = OLD.id
          and d.status in ('open', 'under_review')
      ) then
        raise exception 'This order has an open dispute — the PulseMarket team resolves it first.';
      end if;

      -- (M21) A return that was already resolved cannot be opened
      -- again — re-opening stalled every release while it sat open.
      -- Something new after a resolution goes through a dispute.
      -- (Milestone 24) A rejected return is terminal too.
      if OLD.return_status in ('resolved', 'rejected') then
        raise exception 'This return was already resolved or rejected — it cannot be opened again. If something new came up, file a dispute and the PulseMarket team will look at it.';
      end if;
      -- (M20 M-7) The reason must travel with the opening: a
      -- return opened without a fault-prefixed reason can never
      -- be refunded, because the ledger prices the refund from
      -- the stored reason prefix. The app always sets it; this
      -- is the backstop for a direct API call.
      if NEW.return_reason is null
        or (NEW.return_reason not like 'Seller fault%'
            and NEW.return_reason not like 'Buyer fault%') then
        raise exception 'Opening a return needs a reason that starts with "Seller fault" or "Buyer fault".';
      end if;
    elsif NEW.return_status = 'resolved' then
      if not v_owner or OLD.return_status <> 'opened' or NEW.status <> 'refunded' then -- (M54) (b)
        raise exception 'Only the PulseMarket team can resolve an open return, and only together with the refund.';
      end if;
      -- (M28) Resolving must follow the money: the refund legs must
      -- already be written (resolveReturn writes them first, then
      -- flips status + return_status together). A return resolved
      -- with no refund unblocks release, and refund legs can never
      -- be written afterwards (they need return_status = 'opened')
      -- so the buyer would lose the refund and the seller could
      -- take a full release. Buyer-fault also needs the
      -- remaining-shipping release leg when anything is owed
      -- (resolveReturn writes it in the same call as the refund
      -- legs). Cash orders hold no money, so they resolve with no
      -- legs (sorted out face to face) and are exempt here.
      if OLD.payment_method = 'held' then
        -- (M52) A partial release already paid to the seller comes
        -- out of every refund amount below. M51 taught the ledger
        -- trigger and resolveReturn, but this order trigger still
        -- demanded the FULL total / item price — so resolving a
        -- return after any partial release was refused AFTER the
        -- refund legs were written, and the order could never
        -- close (no app path can finish it; only direct SQL).
        select coalesce(sum(amount), 0) into v_partial
        from public.wallet_ledger
        where order_id = OLD.id and kind = 'partial_release' and bucket = 'available';
        select coalesce(sum(amount), 0) into v_advance
        from public.wallet_ledger
        where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available';
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = OLD.id and kind = 'refund' and bucket = 'held'
        ) or not exists (
          select 1 from public.wallet_ledger
          where order_id = OLD.id and kind = 'refund' and bucket = 'available'
        ) then
          raise exception 'A return can only be resolved after the refund is recorded — resolve it through the return flow, not by hand.';
        end if;
        -- (M36) The refund amount is re-validated against the
        -- CURRENT reason, not the one the return was opened
        -- under: the team may correct the fault label while
        -- the return is open, and the legs are priced from the
        -- stored reason — so a seller-fault-priced refund
        -- resolving under a buyer-fault label (or the reverse)
        -- is refused here. Seller fault pays the buyer the
        -- FULL total; buyer fault pays the item price only
        -- (resolveReturn, src/lib/shipping.js). The
        -- remaining-shipping release leg for buyer fault is
        -- checked just below, as M28 already does. A return
        -- with no fault prefix (opened before M20) is left
        -- unvalidated rather than stranded.
        if OLD.return_reason like 'Seller fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.total - v_partial then
            raise exception 'A seller-fault return refunds the buyer the order total in full — the recorded refund does not match.';
          end if;
        elsif OLD.return_reason like 'Buyer fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> (case when coalesce(OLD.gig_direct_pay,false) then greatest(OLD.item_price - v_partial,0) else greatest(OLD.item_price - greatest(v_partial + v_advance - (OLD.shipping_fee - coalesce(OLD.handling_fee,0)), 0), 0) end) then -- M90
            raise exception 'A buyer-fault return refunds the buyer the item price only — the recorded refund does not match.';
          end if;
        end if;
        if OLD.return_reason like 'Buyer fault%'
          and not coalesce(OLD.gig_direct_pay,false) -- M90 GIG carrier never to seller
          and greatest((OLD.shipping_fee - coalesce(OLD.handling_fee,0)) - v_advance - v_partial, 0) > 0
          and not exists (
            select 1 from public.wallet_ledger
            where order_id = OLD.id and kind = 'release' and bucket = 'available'
              and amount = greatest((OLD.shipping_fee - coalesce(OLD.handling_fee,0)) - v_advance - v_partial, 0)
          ) then
          raise exception 'A buyer-fault return can only be resolved after the seller''s remaining shipping fee is recorded.';
        end if;
      end if;
    elsif NEW.return_status = 'withdrawn' then
      -- M83: the buyer may withdraw their own open return (they
      -- changed their mind / the item is fine) — before this the
      -- only exits were team resolve/reject, so the held money
      -- stayed blocked until the team acted. Buyer only, order
      -- status unchanged, and never once a refund leg exists
      -- (money already moved — the team finishes that return).
      -- The reason stays on the row for the record; a withdrawn
      -- return may be re-opened later like a fresh one (the
      -- 'opened' branch above only bars resolved/rejected).
      if not v_is_buyer or OLD.return_status <> 'opened'
        or NEW.status <> OLD.status
        or exists (select 1 from public.wallet_ledger
                   where order_id = OLD.id and kind = 'refund') then
        raise exception 'Only the buyer can withdraw an open return, and only before any refund is recorded.';
      end if;
    elsif NEW.return_status = 'rejected' then
      -- (Milestone 24) A bogus return can be rejected by the team:
      -- the order carries on as if the return never happened
      -- (release and the 48h auto-release already unblock on
      -- anything but 'opened'), and the buyer's recourse if
      -- something is still wrong is a dispute. Terminal: a
      -- rejected return cannot be re-opened (see above).
      if not v_owner or OLD.return_status <> 'opened' then
        raise exception 'Only the PulseMarket team can reject an open return.';
      end if;
    else
      raise exception 'Unknown return status.';
    end if;
  end if;
  if NEW.return_reason is distinct from OLD.return_reason then
    -- (M20 §12-B, WIDENED — see the file header, note B-2.) The
    -- team may correct the fault label while the return is open
    -- (staying 'opened') or in the same update that resolves it.
    -- The correction MUST land before the refund legs are written:
    -- the ledger prices the refund from the stored reason at
    -- insert time, and once the return is resolved the ledger
    -- refuses refund legs outright — so a correction allowed ONLY
    -- at resolution would always arrive too late to price the
    -- refund. resolveReturn must therefore write the corrected
    -- reason FIRST (its own order update), then the refund legs,
    -- then the resolving update.
    -- (M36) The team correction arm now requires a fault
    -- prefix on the NEW reason and no longer allows 'resolved'
    -- as the new status: a correction that lands with the
    -- resolving update would arrive after the refund legs were
    -- priced from the old reason (the legs are written before
    -- the resolving update), so the correction must be its own
    -- update while the return is still open — exactly what
    -- resolveReturn already does.
    if v_owner and OLD.return_status = 'opened'
      and NEW.return_status = 'opened'
      and (NEW.return_reason like 'Seller fault%' or NEW.return_reason like 'Buyer fault%') then
      null;
    elsif not (v_is_buyer and NEW.return_status = 'opened'
            and OLD.return_status is distinct from 'opened') then
      raise exception 'The return reason can only be set when the return is opened.';
    end if;
  end if;

  -- 11) Rider details (M19 Decision 6). The team may set them
  -- any time, as before. The SELLER may also set them, but ONLY
  -- for their own order, ONLY while the order is held or shipped,
  -- and ONLY when the order is SAME-CITY — ship_to_state equals
  -- the listing's state AND ship_to_country equals the listing's
  -- country (looked up below; a missing ship_to_country on a
  -- pre-M25 order counts as the listing's country, as in
  -- pm_validate_order_insert). The transport name plays no part:
  -- any free-text transport qualifies when the order is
  -- same-city. Every other status or actor is still team-only,
  -- and a rider edit may not smuggle a status change with it.
  if (NEW.rider_name is distinct from OLD.rider_name
      or NEW.rider_phone is distinct from OLD.rider_phone) then
    -- (M25 shipping change) Same-city is judged from the listing,
    -- not from a courier name (see §11 above).
    select state, country into v_listing_state, v_listing_country
      from public.listings where id = OLD.listing_id;
    -- (M20 §12-C) The team may set rider details any time
    -- EXCEPT on a terminal order, and never smuggled with a status
    -- change.
    if v_owner and NEW.status = OLD.status
      and OLD.status not in ('cancelled', 'refunded', 'released') then
      null;
    elsif v_is_seller
      and OLD.status in ('held', 'shipped')
      -- (M38) Regions are free text for ordinary sellers, so
      -- the same-city check compares trimmed and lowercased, like
      -- the app's rider check (shipping.js updateRiderDetails) —
      -- the exact comparison refused a same-city rider edit
      -- whenever the buyer typed the region with different case
      -- or spaces, and the app had already passed it.
      and lower(btrim(coalesce(OLD.ship_to_state, ''))) = lower(btrim(coalesce(v_listing_state, '')))
      and lower(btrim(coalesce(OLD.ship_to_country, v_listing_country))) = lower(btrim(coalesce(v_listing_country, '')))
      and NEW.status = OLD.status
      -- (Milestone 24) No rider edits while a dispute is open —
      -- the rider details are part of what the team is reviewing.
      and not coalesce(OLD.frozen, false)
    then
      if NEW.rider_name is not null and btrim(NEW.rider_name) = '' then
        raise exception 'The rider name cannot be empty.';
      end if;
      if NEW.rider_phone is not null
        and NEW.rider_phone !~ '^\+?[0-9][0-9 ()-]{6,14}$' then
        raise exception 'That rider phone number does not look right.';
      end if;
    else
      raise exception 'Only the PulseMarket team can set rider details, except the seller for a held or shipped same-city order.';
    end if;
  end if;

  return NEW;
end;
$$;

-- 9) Ledger validator (M88 carry, M90 refund formulas)

create or replace function public.pm_validate_ledger_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_half integer := 0;
  v_held_sum integer := 0;
  v_owed integer := 0;
  v_avail_sum integer := 0;
  v_partial integer := 0;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'partial_release')
    and NEW.order_id is null then
    raise exception 'A % ledger entry needs an order.', NEW.kind;
  end if;

  if NEW.order_id is not null then
    -- (F4) Lock the order row first: every sum read below (advance,
    -- held sum, owed debt) is then taken after the lock, so two
    -- concurrent money moves for this order queue here and the
    -- second one sees the first one's committed rows. The app's
    -- paired insert holds the lock for both of its rows (same
    -- transaction), and auto_release_overdue_orders() already holds
    -- it (FOR UPDATE SKIP LOCKED) — re-locking in the same
    -- transaction is a no-op.
    select * into v_order from public.orders where id = NEW.order_id for update;
    if not found then
      raise exception 'That order does not exist.';
    end if;
    -- (M36) A leg that names a currency must name the ORDER's
    -- currency (coalesce(NEW.currency, 'NGN') must equal
    -- coalesce(v_order.currency, 'NGN')). The M27 fill-in
    -- below silently re-labels a wrong currency, so without
    -- this a caller writing a USD leg on an NGN order would
    -- have it counted as naira. A leg that names NO currency
    -- (release_order, auto-release) still passes and is
    -- filled in below — refusing those would break the 48h
    -- auto-release on every non-NGN order, and the app always
    -- writes the order's currency (recordLedgerMove).
    if NEW.currency is not null
      and NEW.currency <> coalesce(v_order.currency, 'NGN') then
      raise exception 'A ledger entry for this order must be in the order''s currency.';
    end if;
    -- (M27 §8) Currency backstop: a ledger leg for an order is
    -- always in the order's currency. The app writes it in
    -- recordLedgerMove (src/lib/orders.js), but RPC-written legs
    -- (release_order, auto_release_overdue_orders) never set it,
    -- so those legs used to land with no currency and the
    -- per-currency wallet sums dropped them. The order's currency
    -- wins over whatever the caller sent; legs with no order keep
    -- the caller's currency untouched.
    NEW.currency := coalesce(v_order.currency, 'NGN');
    -- Shipping advance already paid out for this order.
    select coalesce(sum(amount), 0) into v_advance
    from public.wallet_ledger
    where order_id = NEW.order_id
      and kind = 'shipping_advance'
      and bucket = 'available';
    -- (M51) Partial releases already paid to the seller on this
    -- order (kind 'partial_release', bucket 'available') — the
    -- seller's payout already taken. Every amount below that
    -- prices the seller's remaining payout subtracts it, so a
    -- later release or refund can never pay the same money twice.
    select coalesce(sum(amount), 0) into v_partial
    from public.wallet_ledger
    where order_id = NEW.order_id
      and kind = 'partial_release'
      and bucket = 'available';
  end if;

  -- Frozen money does not move: the team resolves the dispute first.
  -- (M51) 'partial_release' is deliberately NOT in this list: a
  -- partial release is paid WHILE the dispute is open, so the order
  -- is frozen by design. The partial_release branch below only ever
  -- lets the team write it, and only while a dispute is open.
  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'debt')
    and NEW.order_id is not null
    and coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (M52) M50's dispute guard lives in release_order() only — but
  -- this trigger is the last line of defence for direct inserts,
  -- and it only checked the frozen flag, which the app flips in a
  -- SEPARATE update after the dispute insert (a direct dispute
  -- insert never sets it). With an open dispute and frozen=false,
  -- the seller (after 48h, on a delivered order) could insert the
  -- two release legs directly and get paid despite the dispute —
  -- and likewise claim the shipping advance. An open or
  -- under-review dispute now blocks release and shipping-advance
  -- legs here too, mirroring M50 §3. 'partial_release' stays
  -- exempt: it is paid DURING an open dispute by design. 'refund'
  -- and 'debt' are NOT covered here: the resolve flow writes them
  -- while unfreezing, and their own branches + the order-update
  -- trigger guard them.
  if NEW.kind in ('release', 'shipping_advance')
    and NEW.order_id is not null
    and exists (
      select 1 from public.disputes d
      where d.order_id = NEW.order_id
        and d.status in ('open', 'under_review')
    ) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  if NEW.kind = 'hold' then
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can hold money for an order.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never hold money.';
    end if;
    -- (F11) A hold is the team confirming the buyer's transfer
    -- arrived, which only ever happens while the order is 'paid'.
    if v_order.status <> 'paid' then
      raise exception 'A hold can only be recorded once the buyer has marked the order paid.';
    end if;
    if NEW.user_id <> v_order.seller_id or NEW.bucket <> 'held'
      or NEW.amount <> v_order.total then
      raise exception 'A hold must put the order total in the seller''s held bucket.';
    end if;
    -- M88: shipping not priced yet (unknown GIG route/international,
    -- shipping_fee 0) cannot be held — team sets exact fee first.
    if v_order.delivery_method = 'shipping' and coalesce(v_order.shipping_fee,0) <= 0 then
      raise exception 'Shipping for this order is not priced yet — the PulseMarket team must set the confirmed shipping fee before money is held.';
    end if;
  elsif NEW.kind = 'release' then
    -- M82: no full release on top of refund legs (buyer-fault
    -- shipping leg runs with return opened and is exempt).
    if coalesce(v_order.return_status, '') <> 'opened'
       and exists (select 1 from public.wallet_ledger
                   where order_id = NEW.order_id and kind = 'refund') then
      raise exception 'This order was already refunded — held money cannot also be released.';
    end if;
    -- (DB-1a) Only the buyer, the team, or the seller after 48h can
    -- release held money. Without this, the seller could insert
    -- the two release rows themselves while the order is still
    -- 'held' and take the money before delivery — the trigger only
    -- checked amounts and status, never who was writing. The seller
    -- branch mirrors the order-update trigger (48h auto-release
    -- only). The buyer-fault remaining-shipping leg is written by
    -- the team, so pm_is_owner() covers it.
    -- (Milestone 24) The seller branch also covers a 'released'
    -- order: release_order() completes a half-move there, and the
    -- bucket branches below only ever allow the exact missing
    -- completion leg on a released order, so a seller still cannot
    -- write anything else. The 48h gate still applies.
    if not (auth.uid() = v_order.buyer_id or public.pm_is_owner()
      or (auth.uid() = v_order.seller_id and v_order.status in ('delivered', 'released')
          and v_order.delivered_at is not null
          and greatest(v_order.delivered_at, coalesce(v_order.return_rejected_at, v_order.delivered_at)) <= now() - interval '48 hours')) then -- 2026-12-24
      raise exception 'Only the buyer, the PulseMarket team, or the seller after 48 hours can release held money.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never release held money.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A release pays the seller of the order.';
    end if;
    if not exists (
      select 1 from public.wallet_ledger
      where order_id = NEW.order_id and kind = 'hold' and bucket = 'held'
    ) then
      raise exception 'A release needs the money to be held first.';
    end if;
    if NEW.bucket = 'held' then
      -- (Milestone 23) A release held leg is also allowed on a
      -- 'released' order when it completes a missing leg — the
      -- available leg is already there with the right amount
      -- (release_order §4a verifies it before writing). Any other
      -- released-order release is still refused.
      -- Verify: (Milestone 26, H6) team-only zero-leg repair — a
      -- 'released' order with NO release leg at all (both legs were
      -- lost / never written) may gain its held leg, but only from
      -- the team. Non-team callers are still refused, and the
      -- exact-amount check (-(total - advance)) and the return-open
      -- check below still apply. The matching available leg needs
      -- no change: its branch already accepts a 'released' order
      -- once this held leg exists (actor check allows the team;
      -- amount must be item_price + shipping_fee - advance).
      if v_order.status <> 'delivered'
        and not (
          v_order.status = 'released'
          and exists (
            select 1 from public.wallet_ledger
            where order_id = NEW.order_id and kind = 'release' and bucket = 'available'
              and amount = greatest(v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial, 0)
          )
          or (
            v_order.status = 'released'
            and public.pm_is_owner()
            and not exists (
              select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind = 'release'
            )
            -- (M27 §9) ... and no refund leg exists. A 'released'
            -- order that was actually refunded (refund legs present,
            -- status wrong) must never gain release legs on top of
            -- the refund — that would pay the seller money the buyer
            -- already got back. Mirrors release_order() (M24), which
            -- refuses to complete a half-move when refund legs exist.
            and not exists (
              select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind = 'refund'
            )
          )
        ) then
        raise exception 'A release can only be written once delivery is confirmed.';
      end if;
      if coalesce(v_order.return_status, '') = 'opened' then
        raise exception 'A return is open — the held money cannot be released.';
      end if;
      if NEW.amount <> -(v_order.total - v_advance - v_partial) then
        raise exception 'A release must take exactly what is still held (total minus any advance and any partial release already paid).';
      end if;
    elsif NEW.bucket = 'available' then
      -- The full release, or the remaining-shipping leg of a
      -- buyer-fault return (the buyer gets the item price back, the
      -- seller keeps the rest of the shipping fee).
      if NEW.amount = greatest(v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial, 0)
        and coalesce(v_order.return_status, '') <> 'opened' then
        -- (Milestone 23) Same completion allowance as the held leg
        -- above: a 'released' order may gain its missing available
        -- leg when the held leg is already there with the right
        -- amount (release_order §4a verifies it first).
        if v_order.status <> 'delivered'
          and not (
            v_order.status = 'released'
            and exists (
              select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind = 'release' and bucket = 'held'
                and amount = -(v_order.total - v_advance - v_partial)
            )
          ) then
          raise exception 'A release can only be written once delivery is confirmed.';
        end if;
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = NEW.order_id and kind = 'release' and bucket = 'held'
        ) then
          raise exception 'A release to the seller needs its held leg first.';
        end if;
      elsif coalesce(v_order.return_status, '') = 'opened'
        and NEW.amount = greatest((case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial, 0) then
        -- Buyer-fault return leg: written while the order is still
        -- shipped or delivered, as part of resolving the return.
        if v_order.status not in ('shipped', 'delivered') then
          raise exception 'The remaining-shipping leg can only be written while the order is shipped or delivered.';
        end if;
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = NEW.order_id and kind = 'refund' and bucket = 'held'
        ) then
          raise exception 'The remaining-shipping leg needs the refund held leg first.';
        end if;
        -- (Milestone 24) This leg is the buyer-fault remainder
        -- ONLY: on a seller-fault return the buyer is refunded the
        -- FULL total (shipping included), so paying the seller the
        -- shipping remainder too would conjure money from nothing.
        -- And the buyer's refund must already be written — the old
        -- check only required the held leg, so in the window after
        -- the refund legs were written but before the order flipped
        -- to refunded, a seller-fault return could still take this
        -- leg (a seller after 48h on a delivered order passes the
        -- release actor check above).
        if v_order.return_reason not like 'Buyer fault%' then
          raise exception 'The remaining-shipping leg is only for a buyer-fault return.';
        end if;
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = NEW.order_id and kind = 'refund' and bucket = 'available'
        ) then
          raise exception 'The remaining-shipping leg needs the buyer refund first.';
        end if;
      else
        raise exception 'A release must pay the seller exactly the item price plus the shipping fee, minus any advance already paid.';
      end if;
    else
      raise exception 'A release moves money between held and available only.';
    end if;
  elsif NEW.kind = 'shipping_advance' then
    -- (M36) No advance while a return is open — mirrors the
    -- release branch's return-open check below. Paying the
    -- seller half the shipping fee while the team is deciding
    -- the return would hand them money the refund may claw
    -- back.
    if coalesce(v_order.return_status, '') = 'opened' then
      raise exception 'A return is open — the shipping advance cannot be paid while the team resolves it.';
    end if;
    -- (DB-1d) Only the seller (or the team fixing a record) can
    -- claim the shipping advance. The trigger already checks the
    -- row pays the seller; this checks who is writing it.
    if auth.uid() <> v_order.seller_id and not public.pm_is_owner() then
      raise exception 'Only the seller can claim the shipping advance.';
    end if;
    if v_order.payment_method <> 'held' or v_order.status not in ('shipped', 'delivered') then
      raise exception 'A shipping advance is only paid once the order has shipped.';
    end if;
    -- (M25 shipping change) No courier allowlist any more: the
    -- advance is proof-complete only. Any transport name earns it
    -- once the waybill number + receipt photo are on the order
    -- (checked just below) — the old allowlist check is gone.
    -- A meet-in-person order can never reach here with a real
    -- advance anyway: its shipping fee is 0, so the only legs it
    -- could ever write are a pair of 0 rows.
    -- The proof must already be on the order: the app saves the
    -- waybill number + receipt photo and ships the order first, so
    -- an advance with no proof behind it is refused here.
    if v_order.waybill_number is null or btrim(v_order.waybill_number) = ''
      or v_order.receipt_photo is null then
      raise exception 'A shipping advance needs the waybill number and receipt photo on the order.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A shipping advance pays the seller of the order.';
    end if;
    if coalesce(v_order.gig_direct_pay,false) then raise exception 'PulseMarket paid GIG directly — no shipping advance goes to the seller.'; end if;
    v_half := (v_order.shipping_fee - coalesce(v_order.handling_fee,0)) / 2; -- (M62) half the carrier base; handling stays with PulseMarket
    if NEW.bucket = 'held' and NEW.amount <> -v_half then
      raise exception 'A shipping advance moves exactly half the shipping fee out of hold.';
    elsif NEW.bucket = 'available' then
      if NEW.amount <> v_half then
        raise exception 'A shipping advance pays exactly half the shipping fee.';
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'shipping_advance' and bucket = 'held'
      ) then
        raise exception 'A shipping advance to the seller needs its held leg first.';
      end if;
    elsif NEW.bucket not in ('held', 'available') then
      raise exception 'A shipping advance moves money between held and available only.';
    end if;
  elsif NEW.kind = 'refund' then
    -- (M20 D-3 / M-1 — READ THIS BEFORE CHANGING THE AMOUNTS
    -- BELOW.) A buyer who is refunded loses NOTHING when the
    -- seller is at fault (seller-fault return: FULL total), and
    -- the books must still balance. A TEAM refund with no return
    -- open is different: the buyer gets item + shipping back and
    -- the fees stay with PulseMarket (owner decision 2026-11-26).
    -- The old amounts created money whenever a shipping advance
    -- had been paid: the buyer leg paid item + shipping in full
    -- (8,500) while the seller KEPT the advance (1,750) with no
    -- debt recorded — 8,500 + 1,750 = 10,250 out of 8,925 held,
    -- so 1,325 naira was conjured out of nothing on a 5,000 /
    -- 3,500 order with a 1,750 advance. The fixed leg design is:
    --   * refund held leg, seller: -(total - advance)
    --   * refund available leg, buyer: +total for a seller-fault
    --     return (the FULL total, fees included); +(item_price +
    --     shipping_fee) for a team refund with no return open
    --     (NOT the total, NOT total - advance)
    --   * seller debt leg, seller available: -advance (kind
    --     'debt', written by the team via recordSellerDebt; skip
    --     it when advance = 0)
    -- The buyer nets the refund amount; the seller nets 0
    -- (advance received, then owed straight back); the hold
    -- drains to 0; on a team refund the fee stays with
    -- PulseMarket.
    -- WHY THERE IS NO SEPARATE +advance BUYER LEG: the
    -- wallet_ledger_one_refund_idx unique index allows exactly
    -- ONE 'refund' row per (order, bucket), so a second
    -- buyer-available refund row and a seller-available refund
    -- row can never exist — the +advance is folded into the
    -- buyer's leg instead (+total on a seller-fault return,
    -- +item + shipping on a team refund), and the clawback rides
    -- on the existing 'debt' kind (one debt per order, draft §2
    -- index), which is exactly what resolveReturn already
    -- records. The net money movement is identical to the
    -- four-leg sketch (held -(total-advance); buyer +(refund
    -- amount - advance); seller -advance; buyer +advance) —
    -- only the row shape differs.
    -- Buyer-fault is unchanged and already balances: refund
    -- available pays the buyer the item price only, and the
    -- 'release' remaining-shipping leg pays the seller
    -- (shipping - advance), so the buyer nets
    -- item + shipping - advance and the seller keeps the advance.
    -- (Milestone 26, H8) NO check in this trigger requires the
    -- seller-debt leg before a refund leg — deliberately. The
    -- debt leg is ALWAYS written AFTER both refund legs: the app
    -- writes both refund legs in one recordLedgerMove call, held
    -- leg first (src/lib/orders.js:76, src/lib/shipping.js:106);
    -- resolveReturn seller-fault writes the refund legs at
    -- src/lib/shipping.js:1227, then recordSellerDebt at :1235,
    -- then flips to refunded; refundHeldOrder writes the refund
    -- legs at src/lib/orders.js:1254, then the debt write at
    -- :1297, then closeOut() flips to refunded. Requiring the
    -- debt first would refuse every real refund with an advance.
    -- Enforcement lives at the flip instead: M21's
    -- pm_m21_require_refund_debt() (supabase/milestone-21.sql:90)
    -- refuses to mark an order refunded while an advance is owed
    -- with no debt row. Residual gap, stated plainly: refund legs
    -- written but the order never flipped to refunded (a crash,
    -- or a team session stopping after the legs) leaves the buyer
    -- refunded and the seller keeping the advance until someone
    -- next tries the flip or re-runs the team flow.
    -- (DB-2) Cash orders never hold money, so they can never refund
    -- through the ledger. A cash return is sorted out face to face.
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never refund through the ledger.';
    end if;
    -- M82 mirror: no refund on top of a full release leg.
    if exists (select 1 from public.wallet_ledger
               where order_id = NEW.order_id and kind = 'release' and bucket = 'available'
                 and amount = greatest(v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial, 0)
                 and amount > 0) then
      raise exception 'This order was already released to the seller — it cannot also be refunded.';
    end if;
    -- (DB-1b) A refund while a return is open is the team's job:
    -- the buyer opens the return, the team adjudicates fault. A
    -- buyer inserting refund rows directly could pick 'Seller
    -- fault' and pay themselves in full with no adjudication. (A
    -- cancel reversal from reserved/paid has no return open, so it
    -- is unaffected.)
    if coalesce(v_order.return_status, '') = 'opened' and not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can write a refund while a return is open.';
    end if;
    if NEW.bucket = 'held' then
      if NEW.user_id <> v_order.seller_id
        or NEW.amount <> -(v_order.total - v_advance - v_partial) then
        raise exception 'A refund must take exactly what is still held (total minus any advance and any partial release already paid).';
      end if;
      -- Either a return is open (the normal refund), or the order
      -- is still reserved/paid and the hold is being reversed on
      -- cancellation — or (F2) the team is refunding a held order
      -- the seller never shipped, with no return open — or
      -- (Milestone 34) the team is reversing a stranded hold on a
      -- cancelled order: reconcileOrder's "reverse-stranded-hold"
      -- (src/lib/orders.js) writes a refund held leg on an order
      -- that is already 'cancelled', and without 'cancelled' in
      -- the owner list below the trigger refused it, so the
      -- stranded hold could never be reversed.
      if coalesce(v_order.return_status, '') <> 'opened'
        and v_order.status not in ('reserved', 'paid')
        and not (public.pm_is_owner() and v_order.status in ('held', 'shipped', 'delivered', 'cancelled')) then
        raise exception 'A refund out of hold needs an open return, or a team refund of a held, shipped, delivered or cancelled order.';
      end if;
      -- Verify: (Milestone 26, H7) when no return is open and the
      -- order is still reserved/paid, the hold reversal is the
      -- buyer or the team cancelling — a seller must never write
      -- it. Safe for the honest flow: cancelOrder
      -- (src/lib/orders.js:1690) only lets the buyer or the team
      -- cancel a paid order, and a seller cancelling reserved
      -- writes no leg (no hold exists yet on a reserved order).
      if coalesce(v_order.return_status, '') <> 'opened'
        and v_order.status in ('reserved', 'paid')
        and not (auth.uid() = v_order.buyer_id or public.pm_is_owner()) then
        raise exception 'Only the buyer or the PulseMarket team can reverse a hold on a reserved or paid order.';
      end if;
    elsif NEW.bucket = 'available' then
      if public.pm_is_owner() and v_order.status in ('held', 'shipped', 'delivered')
        and coalesce(v_order.return_status, '') <> 'opened' then
        -- (F2) Team refund with no return open (refundHeldOrder):
        -- owner decision 2026-11-26 — team refunds KEEP the fee:
        -- the buyer gets item + shipping back, NOT the total. A
        -- held order never shipped has no advance; on a
        -- shipped/delivered order the app must also record the
        -- shipping advance as a seller debt (recordSellerDebt,
        -- -advance) so the seller does not keep money the buyer
        -- was refunded — see the M-1 note at the top of the
        -- refund branch. No return is open, so the fault-amount
        -- rules below do not apply.
        if NEW.user_id <> v_order.buyer_id
          or NEW.amount <> v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false)
             and exists (select 1 from public.gig_dropoffs g where g.order_id=v_order.id and g.paid_at is not null)
             then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_partial then -- M90
          raise exception 'A team refund pays the buyer the item price plus the shipping fee, less any partial release already paid to the seller — the fees stay with PulseMarket.';
        end if;
      else
        if coalesce(v_order.return_status, '') <> 'opened' then
          raise exception 'A refund to the buyer needs an open return.';
        end if;
        if v_order.status not in ('shipped', 'delivered') then
          raise exception 'A refund to the buyer can only be written once the order has shipped.';
        end if;
        if NEW.user_id <> v_order.buyer_id then
          raise exception 'A refund pays the buyer of the order.';
        end if;
        if v_order.return_reason like 'Seller fault%' then
          -- (M20 D-3 / M-1) The buyer gets the FULL total back,
          -- fees included. The amount is the total — NOT
          -- item + shipping and NOT total - advance (the advance
          -- is clawed back separately as a seller debt; see the
          -- note at the top of the refund branch).
          if NEW.amount <> v_order.total - v_partial then
            raise exception 'A seller-fault refund pays the buyer the order total in full, less any partial release already paid to the seller.';
          end if;
        elsif v_order.return_reason like 'Buyer fault%' then
          if NEW.amount <> (case when coalesce(v_order.gig_direct_pay,false)
              then greatest(v_order.item_price - v_partial, 0)
              else v_order.item_price - greatest(v_partial + v_advance - (v_order.shipping_fee - coalesce(v_order.handling_fee,0)), 0) end) then -- M90
            raise exception 'A buyer-fault refund pays the buyer the item price only, less any partial release that already ate into it.';
          end if;
        else
          raise exception 'A refund to the buyer needs a return reason that says whose fault it is.';
        end if;
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'refund' and bucket = 'held'
      ) then
        raise exception 'A refund to the buyer needs its held leg first.';
      end if;
    else
      raise exception 'A refund moves money between held and available only.';
    end if;
  elsif NEW.kind = 'partial_release' then
    -- (M51) Part of the held money paid to the seller early, by the
    -- team, while a dispute is open (the buyer is not cooperating).
    -- The partial comes out of the seller's payout — item price +
    -- shipping fee, minus the advance already paid — so every later
    -- release / refund above prices the remainder (v_partial).
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can pay the seller part of the held money.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never release held money.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A partial release pays the seller of the order.';
    end if;
    if v_order.status not in ('shipped', 'delivered') then
      raise exception 'A partial release needs an order that has shipped.';
    end if;
    -- A partial release only ever happens while a dispute is open
    -- on this order — and never after the money already moved in
    -- full (release / refund legs) or while a return owns it.
    if not exists (
      select 1 from public.disputes d
      where d.order_id = NEW.order_id
        and d.status in ('open', 'under_review')
    ) then
      raise exception 'A partial release needs an open dispute on this order.';
    end if;
    if coalesce(v_order.return_status, '') = 'opened' then
      raise exception 'A return is open — the held money cannot be partly released.';
    end if;
    if exists (
      select 1 from public.wallet_ledger
      where order_id = NEW.order_id and kind in ('release', 'refund')
    ) then
      raise exception 'This order was already released or refunded — there is no held money left to partly release.';
    end if;
    if NEW.bucket = 'held' then
      if NEW.amount >= 0
        or NEW.amount < -greatest(v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial, 0) then
        raise exception 'A partial release must take part of what the seller is still owed.';
      end if;
    elsif NEW.bucket = 'available' then
      if NEW.amount <= 0
        or NEW.amount > greatest(v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial, 0) then
        raise exception 'A partial release must pay the seller part of what they are still owed.';
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'partial_release' and bucket = 'held'
      ) then
        raise exception 'A partial release to the seller needs its held leg first.';
      end if;
      -- (M54) H1: the two legs must be equal and opposite — the
      -- old check capped each leg separately, so a held leg of
      -- -1000 with an available leg of +600 passed, and the 400
      -- difference could be released twice (once here, once in
      -- the later full release, which prices the remainder off
      -- the available sum only). The available leg must pay
      -- exactly what the held legs took, less what the
      -- available legs already paid. Both sums are read before
      -- this insert (the order row is locked at the top of this
      -- function, so two concurrent legs queue here).
      select coalesce(sum(amount), 0) into v_held_sum
        from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'partial_release' and bucket = 'held';
      if NEW.amount <> -v_held_sum - v_partial then
        raise exception 'A partial release to the seller must pay exactly what its held leg took, less any partial release already paid.';
      end if;
    else
      raise exception 'A partial release moves money between held and available only.';
    end if;
  elsif NEW.kind = 'debt' then
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can record a seller debt.';
    end if;
    if NEW.order_id is not null and NEW.user_id <> v_order.seller_id then
      raise exception 'A seller debt belongs to the seller of the order.';
    end if;
    if NEW.bucket <> 'available' or NEW.amount >= 0 then
      raise exception 'A seller debt is a negative available entry.';
    end if;
    -- (M52) A debt is the shipping advance the seller kept after a
    -- seller-fault refund — it can never exceed the advance already
    -- paid on this order (less any debt already recorded). Without
    -- a cap a team typo (or a future caller) could record a debt
    -- larger than the advance, and the debt gate would block that
    -- seller from listing / withdrawing until an inflated "debt"
    -- is repaid. v_advance is the advance already paid (computed
    -- at the top of this function); v_owed is reused as scratch.
    select coalesce(sum(amount), 0) into v_owed
    from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'debt';
    if -NEW.amount > greatest(v_advance + v_owed, 0) then
      raise exception 'A seller debt cannot exceed the shipping advance already paid on this order.';
    end if;
  elsif NEW.kind = 'repayment' then
    -- (DB-1c) A repayment is the team recording money the seller
    -- paid back. A seller writing repayment rows for themselves
    -- would clear their own debt with no payment — and no app code
    -- ever writes a repayment, so a direct API insert is currently
    -- the only way one appears.
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can record a repayment.';
    end if;
    if NEW.order_id is null then
      raise exception 'A repayment needs an order.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A repayment belongs to the seller who owed the debt.';
    end if;
    -- M82: serialise per seller (hole cap races across orders)
    -- and refuse an identical repayment in 10 minutes (timeout
    -- retry of a partial repayment credited twice).
    perform pg_advisory_xact_lock(727001, hashtext(NEW.user_id::text));
    if exists (select 1 from public.wallet_ledger
               where order_id = NEW.order_id and kind = 'repayment'
                 and amount = NEW.amount
                 and created_at > now() - interval '10 minutes') then
      raise exception 'An identical repayment was just recorded for this order — check before recording it again.';
    end if;
    -- (Milestone 22) A repayment settles the debt WITHOUT crediting
    -- the seller's withdrawable balance, so it lives in the
    -- 'settled' bucket, never 'available'. The old rule wrote it as
    -- a positive 'available' entry: after a seller-fault refund the
    -- seller's available balance is advance (+1,750) + debt (-1,750)
    -- = 0, and recording the genuine 1,750 repayment as +1,750
    -- 'available' put the balance back to +1,750 — money the seller
    -- had already received once as the advance and then paid back.
    -- Withdrawing it would have paid the advance twice. The debt
    -- math is unchanged: sellerDebtAmount() nets 'debt' against
    -- 'repayment' by kind (no bucket filter), and the balances RPC
    -- and the app only sum the 'held' and 'available' buckets, so a
    -- 'settled' repayment is invisible to withdrawable balances.
    -- The cap below is kind-based, so it still caps the repayment
    -- at the outstanding debt. (The wallet_ledger bucket CHECK is
    -- widened to include 'settled' in §8 of milestone-22.sql.)
    -- Morning check 2026-12-19 (M81): 'settled' stays allowed, and
    -- 'available' is allowed only up to the seller's negative
    -- available hole in this currency. Advance withdrawn then debt
    -- recorded leaves available at -advance; a settled-only cash
    -- repayment cleared the gate but future earnings still filled
    -- the hole, charging the seller twice. Capping at the hole
    -- keeps the M22 conjured-credit case impossible (hole = 0).
    if NEW.amount <= 0 or NEW.bucket not in ('settled', 'available') then
      raise exception 'A repayment settles a debt — settled bucket, or available up to the negative balance.';
    end if;
    if NEW.bucket = 'available' then
      select coalesce(sum(amount), 0) into v_avail_sum
        from public.wallet_ledger
        where user_id = NEW.user_id and bucket = 'available'
          and coalesce(currency, 'NGN') = coalesce(NEW.currency, 'NGN');
      if NEW.amount > greatest(-v_avail_sum, 0) then
        raise exception 'A repayment cannot credit more than the seller negative balance.';
      end if;
    end if;
    -- A repayment may never exceed what the seller still owes on
    -- this order — otherwise a seller could mint money by writing
    -- repayment rows for themselves. (The order-row lock above
    -- serialises concurrent repayments, so two at once cannot both
    -- pass against the same outstanding debt.)
    select coalesce(sum(abs(amount)), 0) into v_owed
    from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'debt';
    select v_owed - coalesce(sum(amount), 0) into v_owed
    from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'repayment';
    if NEW.amount > v_owed then
      raise exception 'A repayment cannot exceed the debt still owed on this order.';
    end if;
  elsif NEW.kind = 'withdrawal' then
    if NEW.bucket <> 'available' or NEW.amount >= 0
      or (NEW.user_id <> auth.uid() and not public.pm_is_owner()) then
      raise exception 'A withdrawal takes money out of your own available balance.';
    end if;
    -- (F4) A withdrawal usually has no order to lock, so serialise
    -- per user instead: two concurrent withdrawals can no longer
    -- both read the same balance and both pass.
    perform pg_advisory_xact_lock(727001, hashtext(NEW.user_id::text));
    -- (M28) The balance check used to sum EVERY currency together:
    -- a user holding only NGN could pass the check for a USD
    -- withdrawal (and a user with a USD balance but NGN debt could
    -- be wrongly blocked). Balances are per currency (M27 §1 RPC),
    -- so only legs in the withdrawal's own currency count.
    select coalesce(sum(amount), 0) into v_avail_sum
    from public.wallet_ledger
    where user_id = NEW.user_id and bucket = 'available'
      and coalesce(currency, 'NGN') = coalesce(NEW.currency, 'NGN');
    if v_avail_sum + NEW.amount < 0 then
      raise exception 'A withdrawal cannot take more than the available balance.';
    end if;
  else
    -- Verify: (Milestone 26) defence in depth — the M6:121 CHECK
    -- already limits kind to ('hold', 'release', 'refund',
    -- 'shipping_advance', 'withdrawal', 'debt', 'repayment',
    -- 'partial_release') and all eight kinds have a branch above,
    -- so no honest insert
    -- reaches this ELSE; it exists so an unknown kind can never
    -- slip through silently if the CHECK is ever widened.
    raise exception 'Unknown ledger kind: %.', NEW.kind;
  end if;

  -- Held money can never leave hold more than entered: the order's
  -- held sum must stay >= 0 after this row. This is the backstop
  -- against a release and a refund (or any two racing money moves)
  -- draining the same hold twice — the unique indexes only stop
  -- two rows of the SAME kind. (F4) The order-row lock taken above
  -- is what makes this read-then-check safe against a concurrent
  -- move: the second move waits, then re-reads the sum including
  -- the first move's committed rows.
  if NEW.bucket = 'held' and NEW.amount < 0 and NEW.order_id is not null then
    select coalesce(sum(amount), 0) into v_held_sum
    from public.wallet_ledger
    where order_id = NEW.order_id and bucket = 'held';
    if v_held_sum + NEW.amount < 0 then
      raise exception 'There is not enough money held for this order to cover this move.';
    end if;
  end if;

  return NEW;
end;
$$;

-- Rollback: restore carried functions from M83/M87/M88 and drop pm_m90_* triggers/tables/index. Needs Richard approval.

-- 10) Morning deep check 2026-12-23 additions.

-- Owner exit: undo a mistaken GIG request while GIG is still unpaid
-- and nothing was dropped. After payment there is no undo — the
-- carrier pot stays with PulseMarket (settled openly).
create or replace function public.clear_gig_direct_pay(p_order_id uuid)
returns public.orders language plpgsql security definer set search_path=public as $$
declare o public.orders;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can undo a GIG drop-off.'; end if;
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null then raise exception 'Order not found.'; end if;
  if not coalesce(o.gig_direct_pay,false) then return o; end if;
  if o.status not in ('held','paid','reserved') then
    raise exception 'GIG direct-pay can only be undone before the parcel ships.'; end if;
  if exists (select 1 from public.gig_dropoffs g where g.order_id=o.id
             and (g.paid_at is not null or g.dropped_at is not null)) then
    raise exception 'GIG was already paid or the parcel dropped — this cannot be undone.'; end if;
  update public.gig_dropoffs set status='cancelled', updated_at=now() where order_id=o.id;
  perform set_config('pulsemarket.gig_direct_rpc','1',true);
  update public.orders set gig_direct_pay=false, updated_at=now() where id=o.id returning * into o;
  return o;
end $$;
revoke all on function public.clear_gig_direct_pay(uuid) from public, anon;
grant execute on function public.clear_gig_direct_pay(uuid) to authenticated;

-- @ID reservation path (M87 carry): cooldown check + no endless
-- renewal. Same-handle update keeps the original expiry; only a
-- different handle starts a fresh 30 days.
create or replace function public.pm_validate_seller_handle_request()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_problem text;
begin
  NEW.handle := lower(regexp_replace(btrim(coalesce(NEW.handle, '')), '^@+', ''));
  v_problem := public.pm_seller_handle_problem(NEW.handle);
  if v_problem is not null then raise exception '%', v_problem; end if;
  if tg_op = 'UPDATE' and NEW.user_id is distinct from OLD.user_id then
    raise exception 'Seller ID cannot move to another account.';
  end if;
  if exists (select 1 from public.seller_handles
             where handle = NEW.handle and user_id <> NEW.user_id) then
    raise exception 'That Seller ID is already taken.';
  end if;
  if exists (select 1 from public.seller_handles where user_id = NEW.user_id) then
    raise exception 'You already have a Seller ID — change it from your profile instead of reserving another.';
  end if;
  if exists (select 1 from public.seller_handle_cooldown c
             where c.handle = NEW.handle and c.user_id <> NEW.user_id
               and c.freed_at > now() - interval '30 days') then
    raise exception 'That Seller ID was recently used — choose another for now.';
  end if;
  delete from public.seller_handle_requests
   where handle = NEW.handle and user_id <> NEW.user_id and expires_at <= now();
  if exists (select 1 from public.seller_handle_requests
             where handle = NEW.handle and user_id <> NEW.user_id
               and expires_at > now()) then
    raise exception 'That Seller ID is already reserved.';
  end if;
  if tg_op = 'INSERT' then
    NEW.created_at := now();
    NEW.expires_at := now() + interval '30 days';
  elsif OLD.expires_at <= now() then
    -- 2026-12-24: re-request after expiry is a FRESH reservation
    -- (was: told "reserved" with expiry already past, anyone could
    -- take it and verification activation never fired).
    NEW.created_at := now();
    NEW.expires_at := now() + interval '30 days';
  else
    NEW.created_at := OLD.created_at;
    -- Toggling handles must not squat forever: total reservation
    -- life is capped at 60 days from the first reservation.
    NEW.expires_at := case when NEW.handle is distinct from OLD.handle
      then least(now() + interval '30 days', OLD.created_at + interval '60 days')
      else OLD.expires_at end;
  end if;
  NEW.updated_at := now();
  return NEW;
end $$;

-- Availability must agree with claim rules (cooldown included).
create or replace function public.seller_handle_available(p_handle text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare v_handle text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if public.pm_seller_handle_problem(v_handle) is not null then return false; end if;
  return not exists (select 1 from public.seller_handles
                     where handle = v_handle and user_id is distinct from auth.uid())
     and not exists (select 1 from public.seller_handle_requests
                     where handle = v_handle and expires_at > now()
                       and user_id is distinct from auth.uid())
     and not exists (select 1 from public.seller_handle_cooldown
                     where handle = v_handle
                       and user_id is distinct from auth.uid()
                       and freed_at > now() - interval '30 days'); -- 2026-12-24 self-exempt
end $$;
revoke all on function public.seller_handle_available(text) from public;
grant execute on function public.seller_handle_available(text) to anon, authenticated;

-- Trigger functions need no direct execute.
revoke all on function public.pm_m90_gig_flag_guard() from public, anon, authenticated;
revoke all on function public.pm_m90_ai_guard() from public, anon, authenticated;
revoke all on function public.pm_m90_ai_update_guard() from public, anon, authenticated;

-- Pending/rejected identity fields were direct-API editable mid-review
-- (currency/country/name/account type swap before approval). Lock
-- them from first submit; only the team can correct them. Resubmit
-- is photo-only, so honest flow is untouched.
create or replace function public.pm_m90_verification_identity_lock()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is not null and not public.pm_is_owner() and (
       NEW.account_type is distinct from OLD.account_type
    or NEW.full_name is distinct from OLD.full_name
    or NEW.country is distinct from OLD.country
    or NEW.currency is distinct from OLD.currency) then
    raise exception 'Your name, account type, country and currency are locked after submitting — ask the PulseMarket team to correct them.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_verification_identity_lock on public.verifications;
create trigger pm_m90_verification_identity_lock
  before update on public.verifications
  for each row execute function public.pm_m90_verification_identity_lock();
revoke all on function public.pm_m90_verification_identity_lock() from public, anon, authenticated;


-- 11) Night deep check 2026-12-23.
-- (a) Currency-default trap: wallet_ledger.currency defaults to
-- 'NGN' (M25), so release_order legs that omit currency arrived
-- as 'NGN' and the ledger validator refused every non-NGN
-- release/partial ("must be in the order's currency") — honest
-- USD/GHS money stuck held. Dropping the default lets the
-- validator stamp the order currency as its comment intends;
-- the app always writes currency explicitly on its own legs.
alter table public.wallet_ledger alter column currency drop default;

-- (b) Completed-swap Admin list: see section 12(j) final shape
-- (the narrower 2026-12-23 version was removed 2026-12-24 night
-- so Admin never sees a half-shape mid-file).

-- 12) Morning deep check 2026-12-24.
-- (a) Rejected-return clock: app restarts the buyer's 48h window at
-- return_rejected_at, but every SQL seller/auto gate used
-- delivered_at only — seller could release ~48h early by direct RPC
-- after a rejected return, killing the restarted dispute window.
-- release_order + auto_release_overdue_orders carried from M88 with
-- only the marked clock change; ledger validator + order-update
-- trigger fixed in place above.
create or replace function public.release_order(p_order_id uuid)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  -- Captured ONCE, up front: every check below uses v_caller (and
  -- pm_is_owner(), which reads the caller's JWT email), never a
  -- re-read after a trigger could have run.
  v_caller uuid := auth.uid();
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_held_out integer;
  v_avail_in integer;
  v_has_held_leg boolean := false;
  v_has_avail_leg boolean := false;
  v_held_amount integer;
  v_avail_amount integer;
  v_partial integer := 0;
begin
  if p_order_id is null then
    raise exception 'A release needs an order.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to release this order.';
  end if;

  -- Lock the order row first: concurrent releases queue here, and
  -- the sums below are read after the lock (same pattern as the
  -- ledger trigger and auto_release_overdue_orders()).
  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found.';
  end if;

  if v_order.payment_method <> 'held' then
    raise exception 'Cash orders are settled face to face — there is no held money to release.';
  end if;

  -- (M20-a) Party check FIRST: nobody who is not the buyer, the
  -- seller or the team learns anything about this order — not even
  -- whether it is already released. (The full actor check with the
  -- seller's 48h rule still runs below, before any money moves.)
  if not (v_caller = v_order.buyer_id
          or v_caller = v_order.seller_id
          or public.pm_is_owner()) then
    raise exception 'Only the buyer, the seller or the PulseMarket team can release this order.';
  end if;

  -- Which release legs, if any, are already written? Read now so
  -- the idempotency branches below and the inserts both use the
  -- same picture.
  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held'
  ) into v_has_held_leg;

  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available'
  ) into v_has_avail_leg;

  -- Money math, re-derived from the order: the shipping advance
  -- already paid is subtracted from both legs so the seller is
  -- never paid the same money twice. An advance can never exceed
  -- the shipping fee (the ledger trigger's held-sum backstop
  -- refuses it), so total - advance stays positive for any real
  -- order; a negative value here means corrupt data, so refuse
  -- instead of writing a nonsense leg.
  -- (M51) Partial releases already paid to the seller are
  -- subtracted the same way: the seller is only ever paid the
  -- remainder of item price + shipping fee. The half-move
  -- completion checks below compare against these same amounts,
  -- so they inherit the subtraction with no further change.
  -- (M20-b) Computed here, before the early return, so the leg
  -- amounts below can be verified against it.
  select coalesce(sum(amount), 0) into v_advance
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'shipping_advance'
    and bucket = 'available';

  select coalesce(sum(amount), 0) into v_partial
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'partial_release'
    and bucket = 'available';

  v_held_out := v_order.total - v_advance - v_partial;
  v_avail_in := v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_advance - v_partial; -- M88 GIG item only

  if v_held_out < 0 then
    raise exception 'There is nothing left held for this order — the advance already covered it.';
  end if;
  if v_avail_in < 0 then
    raise exception 'There is nothing left to release for this order.';
  end if;

  -- Already released, money already moved: return the order
  -- as-is, never pay twice. (A 'released' order with NO release
  -- legs cannot exist — the order-update trigger refuses it — so
  -- one that is ever found is refused loudly instead of papered
  -- over.)
  if v_order.status = 'released' then
    if v_has_held_leg and v_has_avail_leg then
      -- (M20-b) A half-move leg with a WRONG amount must never be
      -- papered over by returning the order as-is.
      select amount into v_held_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'held';
      if v_held_amount <> -v_held_out then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      select amount into v_avail_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'available';
      if v_avail_amount <> v_avail_in then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      return v_order;
    end if;
    -- (Milestone 23) A released order missing ONE leg is a pre-M19
    -- half-move (or a crash between the two leg writes): complete
    -- the missing leg instead of stranding the seller's money with
    -- no repair path. The existing leg is verified against the
    -- expected amount first, and only the missing leg is written.
    -- Buyer or team only. The ledger trigger (§4b) accepts a
    -- release leg on a released order only when it completes a
    -- missing leg, so no other path can use this to pay twice.
    if v_has_held_leg or v_has_avail_leg then
      -- (Milestone 24) A refunded order must never be completed:
      -- if the money was already refunded, finishing the release
      -- would pay the seller too. And the seller may complete
      -- their own half-move after 48h (same time gate as a normal
      -- release) — the old check excluded them, so a half-released
      -- order could only be completed by the buyer or the team.
      if exists (
        select 1 from public.wallet_ledger
        where order_id = v_order.id and kind = 'refund'
      ) then
        raise exception 'This order was already refunded — the release cannot be completed.';
      end if;
      -- (Milestone 26, M9) The half-move completion must refuse a frozen
      -- order and an open return, exactly like the main release path
      -- below — completing a half-move would otherwise pay the seller
      -- while a dispute or return is open. Checks and messages copied
      -- verbatim from the main path.
      -- Verify: frozen or open-return half-move completion is refused.
      if coalesce(v_order.frozen, false) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      -- (M50) A dispute can be open without the frozen flag set
      -- (the flag is flipped by a separate update) — the dispute
      -- row itself is the guard, so an open or under-review
      -- dispute blocks release even when frozen is false. Same
      -- guard M36 put on auto_release_overdue_orders.
      if exists (
        select 1 from public.disputes d
        where d.order_id = v_order.id
          and d.status in ('open', 'under_review')
      ) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      if coalesce(v_order.return_status, '') = 'opened' then
        raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
      end if;
      if not (v_caller = v_order.buyer_id or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and greatest(v_order.delivered_at, coalesce(v_order.return_rejected_at, v_order.delivered_at)) <= now() - interval '48 hours')) then -- 2026-12-24 rejected-return clock
        raise exception 'Only the buyer, the PulseMarket team, or the seller after 48 hours can complete this release.';
      end if;
      if v_has_held_leg then
        select amount into v_held_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'held';
        if v_held_amount <> -v_held_out then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if v_has_avail_leg then
        select amount into v_avail_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'available';
        if v_avail_amount <> v_avail_in then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if not v_has_held_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
           'Released from hold for order ' || v_order.code, v_order.buyer_id);
      end if;
      if not v_has_avail_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
           'Released to seller for order ' || v_order.code, v_order.buyer_id);
      end if;
      update public.listings
      set status = 'sold'
      where id = v_order.listing_id
        and status = 'reserved';
      return v_order;
    end if;
    -- (Milestone 26, H6) Wording only: this branch runs when the order is
    -- marked released but NO release legs exist, so no money moved — the old
    -- message claimed the opposite. (The ledger-trigger repair is another
    -- worker's section.)
    -- Verify: zero-leg released order reports no money moved.
    raise exception 'This order is marked released but no release legs exist — no money moved. Ask the PulseMarket team to repair it.';
  end if;

  -- Milestone 17: release opens only after delivery is confirmed.
  if v_order.status = 'held' then
    raise exception 'The money is still held — release opens once delivery is confirmed. Confirm delivery first, then release the money to the seller.';
  end if;
  if v_order.status <> 'delivered' then
    raise exception 'This order is % — there is no held money to release.', v_order.status;
  end if;

  -- Milestone 12: a frozen order (open dispute) cannot release
  -- until the team resolves it.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (M50) A dispute can be open without the frozen flag set (the
  -- flag is flipped by a separate update) — the dispute row
  -- itself is the guard, so an open or under-review dispute
  -- blocks release even when frozen is false. Same guard M36 put
  -- on auto_release_overdue_orders. The app auto-release sweep
  -- calls this function, so it inherits the guard — no app
  -- change needed.
  if exists (
    select 1 from public.disputes d
    where d.order_id = v_order.id
      and d.status in ('open', 'under_review')
  ) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- A return that is open stops any release: the money must stay
  -- put until the team resolves the return.
  if coalesce(v_order.return_status, '') = 'opened' then
    raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
  end if;

  -- A refund already drained the hold (a return was resolved, or
  -- the team refunded a held order): there is nothing left to
  -- release. This cannot happen for a 'delivered' order through
  -- the app — resolving a return always moves the order to
  -- 'refunded' — but a direct API write could leave the rows
  -- behind, so refuse in plain words instead of letting the
  -- ledger trigger's held-sum backstop refuse it cryptically.
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'refund' and bucket = 'held'
  ) then
    raise exception 'This order was already refunded — there is no held money to release.';
  end if;

  -- Actor: buyer any time; team any time; seller only once 48h
  -- have passed since delivery (the auto-release branch — a
  -- seller releasing early would skip the buyer's return window).
  if not (v_caller = v_order.buyer_id
          or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and greatest(v_order.delivered_at, coalesce(v_order.return_rejected_at, v_order.delivered_at)) <= now() - interval '48 hours')) then -- 2026-12-24 rejected-return clock
    if v_caller = v_order.seller_id then
      raise exception 'The seller can only release 48 hours after delivery — the buyer still has time to check the item.';
    end if;
    raise exception 'Only the buyer or the PulseMarket team can release this order.';
  end if;

  -- Milestone 7: a meet-in-person order releases only after the
  -- handoff is complete — code scanned, both photos, both sides
  -- confirmed. (Shipping orders were gated on the verified
  -- unboxing video at delivery, not at release — same as the
  -- order-update trigger, which checks the handoff only for a
  -- meet-in-person release.)
  if v_order.delivery_method = 'meetup' then
    if not (v_order.handoff_scanned_at is not null
            and v_order.handoff_photo_buyer is not null
            and v_order.handoff_photo_seller is not null
            and coalesce(v_order.buyer_confirmed, false)
            and coalesce(v_order.seller_confirmed, false)) then
      raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
    end if;
  end if;

  -- (M20-b) Any release leg already written must equal the expected
  -- amount — a retried call or a pre-M19 half-move with a wrong
  -- amount is refused loudly instead of completed blindly.
  if v_has_held_leg then
    select amount into v_held_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held';
    if v_held_amount <> -v_held_out then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;
  if v_has_avail_leg then
    select amount into v_avail_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available';
    if v_avail_amount <> v_avail_in then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;

  -- Ledger legs first, held leg before available leg (the ledger
  -- trigger requires the held leg to exist before the available
  -- leg). Each leg is skipped when it already exists, so a retried
  -- call or a pre-M19 half-move never pays twice. created_by is
  -- the buyer, matching the app-side release and M10's
  -- auto-release.
  if not v_has_held_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
       'Released from hold for order ' || v_order.code, v_order.buyer_id);
  end if;

  if not v_has_avail_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
       'Released to seller for order ' || v_order.code, v_order.buyer_id);
  end if;

  -- Status second, in the SAME transaction: either the money and
  -- the status move together, or neither does. The order-update
  -- trigger re-checks the same gates and stamps released_at from
  -- the database clock, so only the status is set here.
  update public.orders
  set status = 'released',
      updated_at = now()
  where id = v_order.id
  returning * into v_order;

  -- (M20-c) The listing flips to sold in the same transaction.
  -- The old code left it to the app's best-effort follow-up, so an
  -- app crash after the RPC left a released order's listing
  -- buyable again. (The app may still set it — setting 'sold'
  -- twice is harmless.)
  -- (M21) Only flip a listing that is still 'reserved'. The seller
  -- may have flipped it back to 'active' mid-order, and an active
  -- listing can only be reserved — so an unconditional flip failed
  -- the whole release and stranded the money. The money move must
  -- never fail over a listing label.
  update public.listings
  set status = 'sold'
  where id = v_order.listing_id
    and status = 'reserved';

  return v_order;
end;
$$;


create or replace function public.auto_release_overdue_orders()
returns setof text
language plpgsql
security definer
set search_path = public
as $$
declare
  o record;
  v_advance integer;
  v_partial integer;
  v_held_out integer;
  v_release_in integer;
  v_has_held_leg boolean := false;
  v_has_avail_leg boolean := false;
  v_held_amount integer;
  v_avail_amount integer;
begin
  for o in
    select *
    from public.orders ord
    where ord.status = 'delivered'
      and ord.payment_method = 'held'
      and ord.delivered_at is not null
      and greatest(ord.delivered_at, coalesce(ord.return_rejected_at, ord.delivered_at)) <= now() - interval '48 hours' -- 2026-12-24
      and ord.return_status is distinct from 'opened'
      -- Milestone 12 frozen guard: an order under dispute never
      -- auto-releases while its money is frozen.
      -- (Milestone 22) The table is aliased 'ord': 'o' is the loop
      -- record, and o.frozen inside this query read the unassigned
      -- record and raised "record o is not assigned yet" on every
      -- call — the server-side 48h release could never run at all.
      and not coalesce(ord.frozen, false)
      -- (M36) A dispute can be open without the frozen flag set
      -- (the flag is flipped by a separate update) — the
      -- dispute row itself is the guard, so an open or
      -- under-review dispute blocks auto-release even when
      -- frozen is false.
      and not exists (
        select 1 from public.disputes d
        where d.order_id = ord.id
          and d.status in ('open', 'under_review')
      )
    order by ord.delivered_at asc
    for update skip locked
  loop
    -- (M20 M-4) Each order runs in its own exception block, so one
    -- bad order (wrong leg amounts, a trigger refusal) is skipped
    -- with a NOTICE instead of aborting the whole batch.
    begin
    -- (M36) The hold leg must exist before any release leg is
    -- written: a hold leg (kind 'hold', bucket 'held') for
    -- exactly the order total. Without it the release would
    -- pay the seller money that was never held. A missing
    -- hold skips this order only — the batch carries on — and
    -- the skip is logged to security_log ('release_blocked',
    -- already in the M20 whitelist) so the team can see it.
    if not exists (
      select 1 from public.wallet_ledger
      where order_id = o.id and kind = 'hold' and bucket = 'held'
        and amount = o.total
    ) then
      raise notice 'Auto-release skipped order %: no hold leg for the order total.', o.code;
      begin
        insert into public.security_log (user_id, order_id, action, detail)
        values (o.seller_id, o.id, 'release_blocked',
                'Auto-release skipped order ' || o.code || ': no hold leg for the order total.');
      exception when others then
        null;
      end;
      continue;
    end if;
    -- Shipping advance already released for this order (Milestone 8:
    -- half the shipping fee can already sit in "available"). It has
    -- already left "held", so it must not leave "held" a second time
    -- and must not be paid to the seller a second time.
    select coalesce(sum(amount), 0) into v_advance
    from public.wallet_ledger
    where order_id = o.id
      and kind = 'shipping_advance'
      and bucket = 'available';

    -- (M51) Partial releases already paid to the seller — the
    -- auto-release pays the remainder only, like release_order().
    select coalesce(sum(amount), 0) into v_partial
    from public.wallet_ledger
    where order_id = o.id
      and kind = 'partial_release'
      and bucket = 'available';

    v_held_out := greatest(o.total - v_advance - v_partial, 0);
    v_release_in := greatest(o.item_price + (case when coalesce(o.gig_direct_pay,false) then 0 else o.shipping_fee - coalesce(o.handling_fee,0) end) - v_advance - v_partial, 0); -- M88

    -- (M20 M-4) Each release leg is checked separately, exactly
    -- like release_order(): a leg already written is verified
    -- against the expected amount (a wrong amount is refused
    -- loudly — the per-order exception block below turns it into
    -- a skipped order, not an aborted batch), and whichever leg is
    -- missing is written. The old code only looked for the held
    -- leg, so a crash between the two writes stranded the
    -- seller's available leg while still flipping the order to
    -- 'released'. Zero-amount legs ARE written (release_order
    -- does the same): the order-update trigger refuses a release
    -- without both legs, so skipping them would strand a 0-naira
    -- order for ever.
    select exists (
      select 1 from public.wallet_ledger
      where order_id = o.id and kind = 'release' and bucket = 'held'
    ) into v_has_held_leg;

    select exists (
      select 1 from public.wallet_ledger
      where order_id = o.id and kind = 'release' and bucket = 'available'
    ) into v_has_avail_leg;

    if v_has_held_leg then
      select amount into v_held_amount
      from public.wallet_ledger
      where order_id = o.id and kind = 'release' and bucket = 'held';
      if v_held_amount <> -v_held_out then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
    end if;
    if v_has_avail_leg then
      select amount into v_avail_amount
      from public.wallet_ledger
      where order_id = o.id and kind = 'release' and bucket = 'available';
      if v_avail_amount <> v_release_in then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
    end if;

    if not v_has_held_leg then
      insert into public.wallet_ledger
        (order_id, user_id, bucket, kind, amount, currency, note, created_by)
      values
        (o.id, o.seller_id, 'held', 'release', -v_held_out, o.currency,
         'Auto-release (48h) — released from hold for order ' || o.code,
         null);
    end if;
    if not v_has_avail_leg then
      insert into public.wallet_ledger
        (order_id, user_id, bucket, kind, amount, currency, note, created_by)
      values
        (o.id, o.seller_id, 'available', 'release', v_release_in, o.currency,
         'Auto-release (48h) — released to seller for order ' || o.code,
         null);
    end if;

    update public.orders
    set status = 'released',
        released_at = coalesce(released_at, now()),
        updated_at = now()
    where id = o.id;

    -- (M21) Only flip a listing that is still 'reserved' — see
    -- release_order() above. An unconditional flip failed the
    -- per-order block and the order was silently skipped every run.
    update public.listings
    set status = 'sold'
    where id = o.listing_id
      and status = 'reserved';

    -- Tell both parties, unless that party turned release
    -- notifications off (M20 SQL-12 / draft §5). This insert is
    -- inside the SECURITY DEFINER function, so it is NOT blocked
    -- by the notifications RLS the way app-side cross-user
    -- inserts are, and it does NOT go through
    -- insert_notification() — pg_cron has no auth.uid(), so the
    -- prefs table is read directly here instead. No prefs row (or
    -- no prefs table at all) means everything on. It must never
    -- block the release itself, so a failure here is swallowed.
    begin
      if to_regclass('public.notification_prefs') is null
        or not exists (
          select 1 from public.notification_prefs
          where user_id = o.buyer_id
            and coalesce(release_enabled, true) = false
        ) then
        insert into public.notifications (user_id, kind, title, body, link)
        values
          (o.buyer_id, 'release',
           'Money released for order ' || o.code,
           '48 hours passed since delivery, so the held money for order ' || o.code || ' was released to the seller.',
           '/order/' || o.id::text);
      end if;
      if to_regclass('public.notification_prefs') is null
        or not exists (
          select 1 from public.notification_prefs
          where user_id = o.seller_id
            and coalesce(release_enabled, true) = false
        ) then
        insert into public.notifications (user_id, kind, title, body, link)
        values
          (o.seller_id, 'release',
           'Money released for order ' || o.code,
           '48 hours passed since delivery, so the held money for order ' || o.code || ' was released to your available balance.',
           '/order/' || o.id::text);
      end if;
    exception when others then
      null;
    end;

    return next o.code;
    exception when others then
      raise notice 'Auto-release skipped order %: %', o.code, sqlerrm;
    end;
  end loop;
  return;
end;
$$;


-- (b) Order insert needs a live listing: swap accept reserves the
-- listing and the app refuses non-active, but the order-insert
-- validator never checked status — a direct-API order on a
-- swap-reserved/sold/hidden listing double-sold one physical item.
create or replace function public.pm_m90_order_listing_live()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_status text; v_expires timestamptz;
begin
  if auth.uid() is null then return NEW; end if; -- team SQL-editor repair
  select status, expires_at into v_status, v_expires
    from public.listings where id = NEW.listing_id for share;
  if v_status is distinct from 'active'
     or (v_expires is not null and v_expires <= now()) then
    raise exception 'This item is no longer available — it may have been sold, reserved for a swap, or expired.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_order_listing_live on public.orders;
create trigger pm_m90_order_listing_live
  before insert on public.orders
  for each row execute function public.pm_m90_order_listing_live();
revoke all on function public.pm_m90_order_listing_live() from public, anon, authenticated;

-- (c) Contact guard DB mirror refresh (M86 carry): honest phrases
-- the app allows ("handle with care", "my x is XL", "chat outside
-- school hours here") were refused; coded bypasses the app now
-- blocks (misspelled platform + bare handle, "join my discord",
-- "search <name> on insta", "link in my profile", fee-avoidance
-- "pay direct and save", split phone) walked past the DB.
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
  v := regexp_replace(v, '[\u200b-\u200f\u2060\ufeff]', '', 'g');
  v := translate(v, '０１２３４５６７８９', '0123456789');
  v := translate(v, 'аеоірсху', 'aeoipcxy');
  v := regexp_replace(v, '\m(twitter (bird|logo)|telegram app)\M', ' ', 'g');
  v := regexp_replace(v, '\m(handle is broken|handle with care|handle: (leather|strong|wooden|metal|plastic)|username (print|printed)|my username is printed|follow me (for more|here|on pulsemarket))\M', ' ', 'g');
  v := regexp_replace(v, '\mmy x is (xs|s|m|l|xl|xxl|xxxl|small|medium|large)\M', ' ', 'g');
  v := regexp_replace(v, '\m(chat|message) me outside (school|lecture|class|work) hours( here| in this app)?\M', ' ', 'g');
  v := regexp_replace(v, '@pulsemarket\M', ' ', 'g');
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
     or v ~ '\m(link|links) in (my )?(bio|profile)\M'
     or v ~ '@\s+[\w.]{3,}'
     or v ~ '\m(whatsappp|watsap|watsapp|whatsap|wh4tsapp)\s+@?[\w.]{3,}'
     or v ~ '\mjoin my (discord|telegram|whatsapp)\M'
     or v ~ '\m(search|find) [\w.]{3,} on (insta|instagram|ig|tiktok|whatsapp|telegram|facebook|twitter|x|snapchat|discord)\M'
     or v ~ '\msame name on (insta|instagram|ig|tiktok|whatsapp|telegram|facebook|twitter|x|snapchat|discord)\M'
     or v ~ '\mmy bio has it\M'
     or v ~ '\m(pay direct|deal direct|direct deal|outside (the )?app|off app)\M[^.]{0,30}\m(save|cheaper|no fee|no fees|less|discount)\M'
     or v ~ '\m(no fees?|save (the )?[0-9]+ ?(percent|%|fee))\M[^.]{0,30}\m(direct|outside|off app|transfer)\M'
     or v ~ '\mtransfer to my (opay|palmpay|moniepoint|kuda|gtb|gtbank|access|uba|zenith|first bank)\M'
     or v ~ '\m(number|phone) ends( in| with)?\s*[0-9]{3,}' then
    raise exception 'Do not put phone numbers or links in a listing — chat inside PulseMarket instead.';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m85_listing_contact_extra() from public, anon, authenticated;
drop trigger if exists pm_m85_listing_contact on public.listings;
create trigger pm_m85_listing_contact
before insert or update of title, description, swap_wants, courier, state, seller_label on public.listings
for each row execute function public.pm_m85_listing_contact_extra();

-- (d) Grace pick needs approved verification (copy promises "within
-- 24 hours after verification"; picker showed pre-approval and the
-- trigger checked only a live offer, so the one pick ever could burn
-- unused, and old accounts got a fresh new-user waiver).
create or replace function public.pm_grace_period_set_window()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.verifications v
                 where v.user_id = NEW.user_id and v.status = 'approved'
                   and not coalesce(v.flagged, false)) then
    raise exception 'The grace offer opens after your verification is approved.';
  end if;
  if not exists (
    select 1 from public.grace_offers o
    where o.user_id = NEW.user_id
      and o.offered_at > now() - interval '24 hours'
  ) then
    raise exception 'The grace offer has ended — it was only open for 24 hours from when it first appeared.';
  end if;
  NEW.chosen_at := now();
  if NEW.box = '2days' then
    NEW.starts_at := now();
    NEW.ends_at := now() + interval '2 days';
  elsif NEW.box = '3days' then
    NEW.starts_at := now();
    NEW.ends_at := now() + interval '3 days';
  end if;
  if NEW.box = 'week' then
    NEW.starts_at := null;
    NEW.ends_at := null;
  end if;
  NEW.qualifying_order_id := null;
  return NEW;
end $$;

-- (e) Invite code format + referred_by must exist (direct API could
-- claim PM-ADMIN1 or burn attribution on a nonexistent code).
create or replace function public.pm_m90_invite_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if NEW.invite_code is not null
     and (tg_op='INSERT' or NEW.invite_code is distinct from OLD.invite_code)
     and NEW.invite_code !~ '^PM-[A-HJ-NP-Z2-9]{6}$' then
    raise exception 'That invite code does not look right.';
  end if;
  if NEW.referred_by is not null
     and (tg_op='INSERT' or NEW.referred_by is distinct from OLD.referred_by)
     and not exists (select 1 from public.verifications
                     where invite_code = NEW.referred_by
                       and user_id <> NEW.user_id) then
    raise exception 'That referral code was not found — check it and try again.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_invite_guard on public.verifications;
create trigger pm_m90_invite_guard
  before insert or update on public.verifications
  for each row execute function public.pm_m90_invite_guard();
revoke all on function public.pm_m90_invite_guard() from public, anon, authenticated;

-- (f) Swap money/top-up cap is currency-aware (raw 50,000,000 in any
-- currency let a $100 listing take a $50m money offer).
create or replace function public.pm_m90_swap_money_cap()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_currency text; v_cap numeric;
begin
  select coalesce(currency,'NGN') into v_currency
    from public.listings where id = NEW.listing_id;
  v_cap := greatest(1, round(50000000 / public.pm_currency_rate(coalesce(v_currency,'NGN'))));
  if coalesce(NEW.money_amount,0) > v_cap
     or coalesce(NEW.top_up_amount,0) > v_cap
     or coalesce(NEW.offer_estimate,0) > v_cap then
    raise exception 'That money amount does not look right for this listing.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_swap_money_cap on public.swap_offers;
create trigger pm_m90_swap_money_cap
  before insert or update of money_amount, top_up_amount, offer_estimate on public.swap_offers
  for each row execute function public.pm_m90_swap_money_cap();
revoke all on function public.pm_m90_swap_money_cap() from public, anon, authenticated;

-- (g) Listing delete keeps boost payment records (M69 guard checked
-- orders/chats/swaps only; boost_purchases cascaded away).
create or replace function public.pm_refuse_listing_delete_with_history()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return OLD; end if;
  if exists (select 1 from public.orders where listing_id = OLD.id)
     or exists (select 1 from public.conversations where listing_id = OLD.id)
     or exists (select 1 from public.swap_offers where listing_id = OLD.id)
     or exists (select 1 from public.boost_purchases where listing_id = OLD.id) then
    raise exception 'This listing has orders, chats, swap offers or boost payments on it — mark it sold instead of deleting it, so the history stays.';
  end if;
  return OLD;
end $$;
revoke execute on function public.pm_refuse_listing_delete_with_history() from public, anon, authenticated;
drop trigger if exists pm_refuse_listing_delete_with_history_trg on public.listings;
create trigger pm_refuse_listing_delete_with_history_trg
  before delete on public.listings
  for each row execute function public.pm_refuse_listing_delete_with_history();

-- (h) Team can un-dispute a swap (only exit was cancel, which refunds
-- held top-up and relists even after one side received the item).
create or replace function public.admin_resolve_swap_dispute(p_offer_id uuid)
returns public.swap_offers language plpgsql security definer set search_path=public as $$
declare r public.swap_offers;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can resolve a swap dispute.';
  end if;
  update public.swap_offers set exchange_status = null
   where id = p_offer_id and status = 'accepted' and exchange_status = 'disputed'
   returning * into r;
  if r.id is null then raise exception 'That swap is not a disputed accepted swap.'; end if;
  return r;
end $$;
revoke all on function public.admin_resolve_swap_dispute(uuid) from public, anon;
grant execute on function public.admin_resolve_swap_dispute(uuid) to authenticated;

-- (i) Claiming a Seller ID clears your own pending reservation (an
-- active + pending pair squatted the second handle with no delete
-- path, and the request validator then blocked its owner).
create or replace function public.pm_m90_handle_claim_clears_request()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  delete from public.seller_handle_requests where user_id = NEW.user_id;
  return NEW;
end $$;
drop trigger if exists pm_m90_handle_claim_clears_request on public.seller_handles;
create trigger pm_m90_handle_claim_clears_request
  after insert or update on public.seller_handles
  for each row execute function public.pm_m90_handle_claim_clears_request();
revoke all on function public.pm_m90_handle_claim_clears_request() from public, anon, authenticated;

-- (j) Admin swap list shows dispute/stamps so team cancel is never
-- blind after one side received (extends §11 list).
drop function if exists public.admin_list_accepted_swaps();
create function public.admin_list_accepted_swaps()
returns table (offer_id uuid, listing_id uuid, listing_title text,
               offer_title text, top_up_amount integer, top_up_status text,
               created_at timestamptz, offer_type text,
               money_amount integer, currency text, exchange_status text,
               owner_received_at timestamptz, offerer_received_at timestamptz)
language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can list accepted swaps.';
  end if;
  return query
    select so.id, so.listing_id, l.title, so.offer_title,
           so.top_up_amount, so.top_up_status, so.created_at,
           so.offer_type, so.money_amount, coalesce(l.currency,'NGN'),
           so.exchange_status, so.owner_received_at, so.offerer_received_at
      from public.swap_offers so
      join public.listings l on l.id = so.listing_id
     where so.status = 'accepted'
       and (coalesce(so.exchange_status, '') <> 'completed'
            or so.top_up_status in ('due','held'))
     order by (so.exchange_status = 'disputed') desc,
              (so.top_up_status in ('due','held')) desc,
              so.created_at asc limit 500;
end $$;
revoke execute on function public.admin_list_accepted_swaps() from public, anon;
grant execute on function public.admin_list_accepted_swaps() to authenticated;

-- 13) Night deep check 2026-12-24.
-- (a) GIG direct-pay is Nigeria-only: a foreign/NGN-mismatched
-- order could set the flag, then shipping was hard-blocked until
-- GIG was paid+dropped (impossible abroad) and the top-up math
-- mixed currencies. Also: no GIG pay/drop after a refund_return
-- decision, mark-dropped locks the order row, seller can clear
-- their own mistaken request while unpaid, plain errors for
-- missing area/city/state, estimate refreshed on re-request.
create or replace function public.pm_m90_latest_outcome(p_order_id uuid)
returns text language sql stable security definer set search_path=public as $$
  select resolution_outcome from public.disputes
   where order_id = p_order_id and status = 'resolved'
     and resolution_outcome is not null
   order by coalesce(resolved_at, created_at) desc limit 1
$$;
revoke all on function public.pm_m90_latest_outcome(uuid) from public, anon, authenticated;

create or replace function public.request_gig_dropoff(p_order_id uuid,p_area text,p_city text,p_state text)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_dropoffs; v_country text;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.seller_id <> auth.uid() then raise exception 'Only the seller can request a GIG park for this order.'; end if;
  if nullif(btrim(coalesce(p_area,'')),'') is null
     or nullif(btrim(coalesce(p_city,'')),'') is null
     or nullif(btrim(coalesce(p_state,'')),'') is null then
    raise exception 'Add your area, city and state so the team can find your nearest GIG park.'; end if;
  select country into v_country from public.listings where id=o.listing_id;
  if coalesce(o.currency,'NGN') <> 'NGN'
     or coalesce(nullif(btrim(coalesce(o.ship_to_country,'')),''),'Nigeria') <> 'Nigeria'
     or coalesce(nullif(btrim(coalesce(v_country,'')),''),'Nigeria') <> 'Nigeria' then
    raise exception 'GIG drop-off is for Nigeria orders paid in naira — message the PulseMarket team for this order''s shipping.'; end if;
  if o.delivery_method <> 'shipping' or o.status <> 'held' or coalesce(o.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=o.id and d.status in ('open','under_review')) then
    raise exception 'GIG drop-off opens once buyer money is held and no dispute is open.'; end if;
  if public.pm_m90_latest_outcome(o.id) = 'refund_return' then
    raise exception 'The team decided refund-and-return on this order — do not send the parcel to GIG.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind in ('refund','release')) then
    raise exception 'Money already moved on this order — GIG drop-off is closed.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='shipping_advance') then
    raise exception 'Shipping advance already paid — this order cannot switch to GIG direct-pay.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='partial_release') then
    raise exception 'Part of the held money was already released — this order cannot switch to GIG direct-pay.'; end if;
  insert into public.gig_dropoffs(order_id,seller_id,seller_area,seller_city,seller_state,estimate_carrier)
  values(o.id,o.seller_id,btrim(p_area),btrim(p_city),btrim(p_state),greatest(coalesce(o.shipping_fee,0)-coalesce(o.handling_fee,0),0))
  on conflict(order_id) do update set seller_area=excluded.seller_area,seller_city=excluded.seller_city,
    seller_state=excluded.seller_state,status='requested',park_name=null,park_address=null,park_city=null,
    booking_ref=null,actual_carrier_cost=null,difference=null,payment_status='unpaid',
    estimate_carrier=excluded.estimate_carrier,
    assigned_at=null,dropped_at=null,updated_at=now()
    where public.gig_dropoffs.status in ('requested','cancelled') and public.gig_dropoffs.paid_at is null
  returning * into r;
  if r.order_id is null then
    select * into r from public.gig_dropoffs where order_id=o.id;
    if r.status='cancelled' then raise exception 'This GIG drop-off was cancelled after payment — ask the PulseMarket team.'; end if;
    raise exception 'Your GIG park is already assigned — message the PulseMarket team to change your area.';
  end if;
  perform set_config('pulsemarket.gig_direct_rpc','1',true);
  update public.orders set gig_direct_pay=true, updated_at=now() where id=o.id;
  return r;
end $$;

create or replace function public.assign_gig_dropoff(p_order_id uuid,p_park_name text,p_park_address text,p_park_city text,p_booking_ref text,p_actual_cost integer,p_paid boolean)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare r public.gig_dropoffs; v_diff integer; v_order public.orders;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can assign a GIG park.'; end if;
  p_paid := coalesce(p_paid,false);
  if p_actual_cost is not null and (p_actual_cost < 0 or p_actual_cost > 10000000) then
    raise exception 'Actual GIG cost must be a whole naira amount under 10,000,000.'; end if;
  if nullif(btrim(coalesce(p_park_name,'')),'') is null
     or nullif(btrim(coalesce(p_park_address,'')),'') is null
     or nullif(btrim(coalesce(p_park_city,'')),'') is null then
    raise exception 'Add the GIG park name, address and city.'; end if;
  select * into v_order from public.orders where id=p_order_id for update;
  if v_order.id is null then raise exception 'Order not found.'; end if;
  if coalesce(v_order.currency,'NGN') <> 'NGN' then
    raise exception 'GIG direct-pay is naira-only — this order is not in naira, do not pay GIG from its carrier pot.'; end if;
  if not coalesce(v_order.gig_direct_pay,false) then
    raise exception 'This order is not a GIG direct-pay order — its carrier money goes to the seller, so PulseMarket must not pay GIG too.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=v_order.id and kind in ('refund','release')) then
    raise exception 'Money already moved on this order — GIG assignment is closed.'; end if;
  select * into r from public.gig_dropoffs where order_id=p_order_id for update;
  if r.order_id is null then raise exception 'No GIG drop-off request for this order.'; end if;
  if r.status in ('dropped','cancelled') then raise exception 'This GIG drop-off is already finished — its cost cannot change.'; end if;
  if v_order.status in ('cancelled','refunded','released') then
    raise exception 'This order has ended — GIG assignment is closed.'; end if;
  if p_paid and r.paid_at is null and (v_order.status <> 'held' or coalesce(v_order.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=v_order.id and d.status in ('open','under_review'))
     or public.pm_m90_latest_outcome(v_order.id) = 'refund_return') then
    raise exception 'Pay GIG only while buyer money is held, no dispute is open and no refund was decided.'; end if;
  if r.paid_at is not null and p_actual_cost is distinct from r.actual_carrier_cost then
    raise exception 'GIG was already paid at the recorded cost — settle any difference openly, do not rewrite it.'; end if;
  if p_paid and coalesce(p_actual_cost,0) <= 0 then raise exception 'Enter the actual GIG cost paid (over ₦0).'; end if;
  v_diff := case when p_actual_cost is null then null else p_actual_cost - coalesce(r.estimate_carrier,0) end;
  update public.gig_dropoffs set park_name=btrim(p_park_name),park_address=btrim(p_park_address),park_city=btrim(p_park_city),
    booking_ref=nullif(btrim(coalesce(p_booking_ref,'')),''),actual_carrier_cost=p_actual_cost,difference=v_diff,
    status=case when p_paid or paid_at is not null then 'paid' else 'assigned' end,assigned_at=now(),
    paid_at=case when p_paid then coalesce(paid_at,now()) else paid_at end,
    payment_status=case when not p_paid and paid_at is null then 'unpaid' when v_diff>0 then 'top_up_due' when v_diff<0 then 'refund_due' else 'paid' end,
    updated_at=now() where order_id=p_order_id returning * into r;
  return r;
end $$;

create or replace function public.mark_gig_dropped(p_order_id uuid)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_dropoffs;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.seller_id <> auth.uid() then
    raise exception 'Only the seller can mark this parcel dropped.'; end if;
  if o.status <> 'held' or not coalesce(o.gig_direct_pay,false) or coalesce(o.frozen,false)
     or exists (select 1 from public.disputes d where d.order_id=o.id and d.status in ('open','under_review'))
     or public.pm_m90_latest_outcome(o.id) = 'refund_return'
     or exists (select 1 from public.wallet_ledger where order_id=o.id and kind in ('refund','release')) then
    raise exception 'This order cannot be dropped at GIG now — message the PulseMarket team.'; end if;
  update public.gig_dropoffs g set status='dropped',dropped_at=now(),updated_at=now()
   where g.order_id=p_order_id and g.seller_id=auth.uid() and g.paid_at is not null
     and g.status in ('assigned','paid') and g.park_name is not null
   returning * into r;
  if r.order_id is null then raise exception 'Wait for PulseMarket to pay GIG and assign your park first.'; end if;
  return r;
end $$;

-- Seller may undo their own mistaken GIG request while unpaid and
-- not dropped (was owner-only: one wrong tap froze shipping).
create or replace function public.clear_gig_direct_pay(p_order_id uuid)
returns public.orders language plpgsql security definer set search_path=public as $$
declare o public.orders;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null then raise exception 'Order not found.'; end if;
  if not (public.pm_is_owner() or o.seller_id = auth.uid()) then
    raise exception 'Only the seller or the PulseMarket team can undo a GIG drop-off.'; end if;
  if not coalesce(o.gig_direct_pay,false) then return o; end if;
  if o.status not in ('held','paid','reserved') then
    raise exception 'GIG direct-pay can only be undone before the parcel ships.'; end if;
  if exists (select 1 from public.gig_dropoffs g where g.order_id=o.id
             and (g.paid_at is not null or g.dropped_at is not null)) then
    raise exception 'GIG was already paid or the parcel dropped — this cannot be undone.'; end if;
  update public.gig_dropoffs set status='cancelled', updated_at=now() where order_id=o.id;
  perform set_config('pulsemarket.gig_direct_rpc','1',true);
  update public.orders set gig_direct_pay=false, updated_at=now() where id=o.id returning * into o;
  return o;
end $$;
revoke all on function public.clear_gig_direct_pay(uuid) from public, anon;
grant execute on function public.clear_gig_direct_pay(uuid) to authenticated;

-- (b) Grace offer clock starts only after verification approval
-- (app also gates it; direct API could burn the one pick early).
create or replace function public.pm_m90_grace_offer_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if not exists (select 1 from public.verifications v
                 where v.user_id = NEW.user_id and v.status = 'approved'
                   and not coalesce(v.flagged, false)) then
    raise exception 'The grace offer opens after your verification is approved.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_grace_offer_guard on public.grace_offers;
create trigger pm_m90_grace_offer_guard
  before insert on public.grace_offers
  for each row execute function public.pm_m90_grace_offer_guard();
revoke all on function public.pm_m90_grace_offer_guard() from public, anon, authenticated;

-- (c) Team shipping-fee cap is currency-aware (M88 carry + cap;
-- was uncapped in DB, flat 100,000 in app for every currency).
create or replace function public.set_confirmed_shipping_fee(p_order_id uuid, p_fee integer)
returns integer language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders%rowtype;
  v_gig_carrier integer;
  v_new_total integer;
  v_handling integer;
  v_shipping integer;
  v_cap integer;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can set the shipping fee.';
  end if;
  if p_fee is null or p_fee <= 0 then
    raise exception 'Enter a shipping fee over 0.';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'Order not found.'; end if;
  v_cap := greatest(1, round(2000000 / public.pm_currency_rate(coalesce(v_order.currency,'NGN'))));
  if p_fee > v_cap then
    raise exception 'That carrier fee looks too high for this order''s currency — check the amount (cap %).', v_cap;
  end if;
  if v_order.delivery_method <> 'shipping' then
    raise exception 'Only shipping orders have a shipping fee to confirm.';
  end if;
  if v_order.payment_method = 'cash' then
    raise exception 'Cash orders are settled face to face — there is no shipping fee to confirm.';
  end if;
  if v_order.status not in ('reserved', 'paid') then
    raise exception 'The shipping fee can only be set before the money is held — this order is already past that.';
  end if;
  if v_order.frozen then
    raise exception 'This order is frozen while a report is open — the shipping fee cannot change until the team resolves it.';
  end if;
  if exists (select 1 from public.wallet_ledger
              where order_id = p_order_id and kind = 'hold' and bucket = 'held') then
    raise exception 'This order already has money in hold — the shipping fee cannot change now. Finish confirming the transfer first.';
  end if;
  select public.pm_gig_carrier_fee(l.state, v_order.ship_to_state, l.country,
           v_order.ship_to_country, coalesce(v_order.currency,'NGN'), l.parcel_weight_kg)
    into v_gig_carrier from public.listings l where l.id = v_order.listing_id;
  if v_gig_carrier is not null and p_fee < v_gig_carrier then
    raise exception 'That carrier fee is below the GIG rate for this parcel (%) — set at least the GIG rate.', v_gig_carrier;
  end if;
  v_handling := round(p_fee * 0.05)::integer;
  v_shipping := p_fee + v_handling;
  if v_shipping = v_order.shipping_fee then
    raise exception 'That is already the shipping fee on this order.';
  end if;
  v_new_total := v_order.total - coalesce(v_order.shipping_fee, 0) + v_shipping;
  perform set_config('pulsemarket.shipping_fee_rpc', 'true', true);
  update public.orders
    set shipping_fee = v_shipping, handling_fee = v_handling, total = v_new_total
    where id = p_order_id;
  insert into public.security_log (user_id, order_id, action, detail)
  values (auth.uid(), p_order_id, 'shipping_fee_set',
          'Shipping fee set to ' || v_shipping || ' (carrier ' || p_fee || ' + handling ' || v_handling || ') for order ' || v_order.code
          || ' — total is now ' || v_new_total || '.');
  return v_new_total;
end;
$$;
revoke execute on function public.set_confirmed_shipping_fee(uuid,integer) from public,anon;
grant execute on function public.set_confirmed_shipping_fee(uuid,integer) to authenticated;

-- (d) Swap raw 50,000,000 caps (any currency) replaced by the
-- currency-aware cap: drop the old check constraints that mention
-- 50000000 on listings/swap_offers, cap listing estimates too,
-- and make the team estimate RPC currency-aware.
do $$
declare c record;
begin
  for c in
    select con.conname, rel.relname
      from pg_constraint con
      join pg_class rel on rel.oid = con.conrelid
      join pg_namespace nsp on nsp.oid = rel.relnamespace
     where nsp.nspname = 'public'
       and rel.relname in ('listings','swap_offers')
       and con.contype = 'c'
       and pg_get_constraintdef(con.oid) like '%50000000%'
  loop
    execute format('alter table public.%I drop constraint %I', c.relname, c.conname);
  end loop;
end $$;

create or replace function public.pm_m90_listing_swap_cap()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_cap numeric;
begin
  v_cap := greatest(1, round(50000000 / public.pm_currency_rate(coalesce(NEW.currency,'NGN'))));
  if coalesce(NEW.swap_estimate,0) < 0 or coalesce(NEW.swap_estimate,0) > v_cap
     or coalesce(NEW.swap_official_estimate,0) < 0
     or coalesce(NEW.swap_official_estimate,0) > v_cap then
    raise exception 'That swap estimate does not look right for this listing''s currency.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m90_listing_swap_cap on public.listings;
create trigger pm_m90_listing_swap_cap
  before insert or update of swap_estimate, swap_official_estimate, currency on public.listings
  for each row execute function public.pm_m90_listing_swap_cap();
revoke all on function public.pm_m90_listing_swap_cap() from public, anon, authenticated;

create or replace function public.set_swap_estimate(
  p_listing_id uuid, p_estimate integer, p_note text,
  p_condition_checked boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare v_currency text; v_cap numeric;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can set swap estimates.';
  end if;
  select coalesce(currency,'NGN') into v_currency
    from public.listings where id = p_listing_id and listing_type = 'swap';
  if v_currency is null then raise exception 'That swap item was not found.'; end if;
  v_cap := greatest(1, round(50000000 / public.pm_currency_rate(v_currency)));
  if p_estimate is null or p_estimate <= 0 or p_estimate > v_cap then
    raise exception 'That estimate does not look right.';
  end if;
  if p_note is not null and char_length(p_note) > 500 then
    raise exception 'Keep the estimate note under 500 characters.';
  end if;
  update public.listings
     set swap_official_estimate = p_estimate,
         swap_estimate_note = nullif(btrim(coalesce(p_note, '')), ''),
         swap_estimate_status = 'done',
         swap_estimate_at = now(),
         swap_condition_checked = coalesce(p_condition_checked, false)
   where id = p_listing_id and listing_type = 'swap';
end $$;
grant execute on function public.set_swap_estimate(uuid, integer, text, boolean) to authenticated;

-- (e) Swap offer guard (M82 carry): raw 50m cap -> currency-aware,
-- and no shipped stamp while a top-up/money amount is still only
-- 'due' (UI already blocks it; direct API could ghost-ship).
create or replace function public.pm_m73_swap_offer_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_cap numeric;
begin
  if tg_op = 'INSERT'
     or new.offer_title is distinct from old.offer_title
     or new.offer_description is distinct from old.offer_description
     or new.offer_photos is distinct from old.offer_photos
     or new.money_amount is distinct from old.money_amount
     or new.top_up_amount is distinct from old.top_up_amount then
    select greatest(1, round(50000000 / public.pm_currency_rate(coalesce(l.currency,'NGN'))))
      into v_cap from public.listings l where l.id = new.listing_id;
    if char_length(coalesce(new.offer_title,'')) > 120
       or char_length(coalesce(new.offer_description,'')) > 1000
       or coalesce(array_length(new.offer_photos,1),0) > 4
       or coalesce(new.money_amount,0) < 0
       or coalesce(new.top_up_amount,0) < 0
       or coalesce(new.offer_estimate,0) < 0
       or (v_cap is not null and (coalesce(new.money_amount,0) > v_cap
           or coalesce(new.top_up_amount,0) > v_cap
           or coalesce(new.offer_estimate,0) > v_cap)) then
      raise exception 'That swap offer does not look right.';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.offer_title is distinct from old.offer_title
        or new.offer_description is distinct from old.offer_description)
     and not public.pm_is_owner()
     and (lower(coalesce(new.offer_title,'') || ' ' || coalesce(new.offer_description,'')) ~ '(https?://|www\.|\mwa\.me\M|\mt\.me/)'
     or regexp_replace(coalesce(new.offer_title,'') || ' ' || coalesce(new.offer_description,''), '[\s.\-_/(),*#+|:~=;]', '', 'g')
        ~ '(\+?234|0)[789][01][0-9]{8}'
     or lower(coalesce(new.offer_title,'') || ' ' || coalesce(new.offer_description,''))
        ~ '\m(whatsapp|whats app|telegram|instagram|insta|snapchat|tiktok|ig|wa|tg|tt)\s*[:@-]\s*@?[\w.]{2,}'
     or (coalesce(new.offer_title,'') || ' ' || coalesce(new.offer_description,'')) ~ '[✓✔✅☑🛡🏆]') then
    raise exception 'Do not put phone numbers, links or verified ticks in a swap offer — chat inside PulseMarket instead.';
  end if;
  if tg_op = 'UPDATE' then
    if (old.owner_shipped_at is not null and new.owner_shipped_at is null)
       or (old.offerer_shipped_at is not null and new.offerer_shipped_at is null)
       or (old.owner_received_at is not null and new.owner_received_at is null)
       or (old.offerer_received_at is not null and new.offerer_received_at is null) then
      raise exception 'Swap shipping steps cannot be undone.';
    end if;
    if ((new.owner_shipped_at is not null and old.owner_shipped_at is null)
        or (new.offerer_shipped_at is not null and old.offerer_shipped_at is null))
       and coalesce(old.top_up_status,'none') = 'due' then
      raise exception 'Wait until the top-up money is held before marking anything shipped.';
    end if;
    if new.owner_received_at is not null and old.owner_received_at is null
       and ((coalesce(old.offer_type,'item') <> 'money' and old.offerer_shipped_at is null)
         or (old.offer_type = 'money' and old.offerer_received_at is null)) then
      raise exception 'The other item has not been shipped yet.';
    end if;
    if new.offerer_received_at is not null and old.offerer_received_at is null
       and old.owner_shipped_at is null then
      raise exception 'The other item has not been shipped yet.';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.pm_m73_swap_offer_guard() from public, anon, authenticated;
drop trigger if exists pm_m73_swap_offer on public.swap_offers;
create trigger pm_m73_swap_offer
before insert or update on public.swap_offers
for each row execute function public.pm_m73_swap_offer_guard();

-- (f) Contact-guard DB mirror strengthened to match the app
-- (direct-API listings walked past: URLs/domains, dot-split and
-- bare phones, international numbers, whatsapp:/dm-me-on handles,
-- my-ig-is, bio pointers, linktree, my-x-is, talk-outside,
-- account-before-bank, bank-first details, slang platforms).
-- Honest phrases the app allows are exempted the same way.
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
  v := regexp_replace(v, '[\u200b-\u200f\u2060\ufeff]', '', 'g');
  v := translate(v, '０１２３４５６７８９', '0123456789');
  v := translate(v, 'аеоірсху', 'aeoipcxy');
  v := regexp_replace(v, '\m(twitter (bird|logo)|telegram app)\M', ' ', 'g');
  v := regexp_replace(v, '\m(handle is broken|handle broken|bag handle|leather handle|handle leather|handle strong|handle with care|handle: (leather|strong|wooden|metal|plastic)|username (print|printed)|my username is printed|follow me (for more|here|on pulsemarket))\M', ' ', 'g');
  v := regexp_replace(v, '\mmy x is (xs|s|m|l|xl|xxl|xxxl|small|medium|large)\M', ' ', 'g');
  v := regexp_replace(v, '\m(chat|message) me outside (school|lecture|class|work) hours( here| in this app)?\M', ' ', 'g');
  v := regexp_replace(v, '\m(talk|chat|meet) outside (the )?(lecture|school|class|work)( hall| hours)?\M', ' ', 'g');
  v := regexp_replace(v, '\mcheck (my )?bio for (size|measurements|sizes)\M', ' ', 'g');
  v := regexp_replace(v, '\mlink in (the )?bio of (the )?manufacturer\M', ' ', 'g');
  v := regexp_replace(v, '@pulsemarket\M', ' ', 'g');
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
  -- Collapse separators between digit groups (dot/comma/slash too).
  v_digits := regexp_replace(v_digits, '([0-9])[^0-9a-z+]+([0-9])', '\1\2', 'g');
  v_digits := regexp_replace(v_digits, '([0-9])[^0-9a-z+]+([0-9])', '\1\2', 'g');
  if v_digits ~ '(\+?\s*2\s*3\s*4|0)[789][01][0-9]{8}'
     or v_digits ~ '\m[789][01][0-9]{8}\M'
     or v_digits ~ '(\+|00)[0-9]{8,15}\M'
     or v ~ '(https?://|www\.)'
     or v ~ '\m[\w-]+\.(com|net|org|ng|io|co|me|ly|xyz|shop|store|site|online|app|dev|ai|ee|link|page|bio|social|chat|info|biz)\M'
     or v ~ '@[\w.]{4,}'
     or v ~ '\m[\w-]+\s+dot\s+(com|net|org|ng|io|co|me|ly|ee|xyz)\M'
     or v ~ '\m(dm|message|chat|reach|contact|ping|text|call|add)( me)?( here)? on (whatsapp|whats app|whats-app|telegram|instagram|insta|snapchat|snap|tiktok|signal|imo)\M'
     or v ~ '\m(whats-?app|whats app) me\M'
     or v ~ '\m(whatsapp|telegram|instagram|insta|snapchat|tiktok|ig|wa|tg|tt)\s*[:@-]\s*@?[\w.]{2,}'
     or v ~ '\m(whatsapp|telegram|instagram|insta|snapchat|tiktok)\s+(is\s+)?@?[\w.]*[0-9][\w.]*'
     or v ~ '\m(my\s+)?(ig|insta|telegram|tiktok|snapchat|snap|whatsapp|tg|tt|wa)\s+(is\s+)?@?[\w.]{3,}'
     or v ~ '\b[\w.]{3,}\s+on the gram\M'
     or v ~ '\mmy (e-?mail|mail) is\s+[\w.+-]+\s+(at|@)\s*(gmail|yahoo|outlook|hotmail)\M'
     or v ~ '[\w.+-]+\s*(\[at\]|\(at\))\s*(gmail|yahoo|outlook|hotmail)\M'
     or v ~ '\m(find|follow|add|search) me\s+@?[\w.]{3,}'
     or v ~ '\m(my\s+)?(handle|username|user name)\s*[:@-]?\s*(is\s+)?@?[\w.]{3,}'
     or v ~ '\m(bank|acct|account|transfer to|pay into)\M[^.]{0,20}[0-9][0-9\s-]{8,}[0-9]'
     or v ~ '[0-9][0-9\s-]{8,}[0-9]\s+(opay|palmpay|moniepoint|kuda|gtbank|gtb|access|uba|zenith|first bank)\M'
     or v ~ '\m(opay|palmpay|moniepoint|kuda|gtbank|gtb|access bank|uba|zenith|first bank)\M[^.]{0,15}[0-9][0-9\s-]{7,}[0-9]'
     or v ~ '\m(pay|send|transfer) to\s+[0-9][0-9\s-]{7,}[0-9]'
     or v ~ '\m(send|pay|transfer) to (my )?(opay|palmpay|moniepoint|kuda|gtbank|gtb|access|uba|zenith)\s+[\w.]{3,}'
     or v ~ '\m(link|links) in (my )?(bio|profile)\M'
     or v ~ '\mlink on (my )?profile\M'
     or v ~ '\m(see|check) (my )?(bio|profile)\M'
     or v ~ '\m(number|phone|contact|details)\s+(is\s+)?in (my )?(bio|profile)\M'
     or v ~ '\m(profile|bio) has (my )?(details|number|contact|it)\M'
     or v ~ '\m(linktree|linktr|beacons)\M'
     or v ~ '\mmy x is\s+@?[\w.]{3,}'
     or v ~ '\m(let''?s|lets|talk|chat|message|text|call|reach me|contact me)\M[^.]{0,20}\moutside\M'
     or v ~ '@\s+[\w.]{3,}'
     or v ~ '\m(whatsappp|watsap|watsapp|whatsap|wh4tsapp)\s+@?[\w.]{3,}'
     or v ~ '\mjoin my (discord|telegram|whatsapp)\M'
     or v ~ '\m(search|find) [\w.]{3,} on (insta|instagram|ig|tiktok|whatsapp|telegram|facebook|twitter|x|snapchat|discord)\M'
     or v ~ '\msame name on (insta|instagram|ig|tiktok|whatsapp|telegram|facebook|twitter|x|snapchat|discord)\M'
     or v ~ '\mmy bio has it\M'
     or v ~ '\m(pay direct|deal direct|direct deal|outside (the )?app|off app)\M[^.]{0,30}\m(save|cheaper|no fee|no fees|less|discount)\M'
     or v ~ '\m(no fees?|save (the )?[0-9]+ ?(percent|%|fee))\M[^.]{0,30}\m(direct|outside|off app|transfer)\M'
     or v ~ '\mdeal outside( the)? app\M'
     or v ~ '\mtransfer to my (opay|palmpay|moniepoint|kuda|gtb|gtbank|access|uba|zenith|first bank)\M'
     or v ~ '\m(zap|tgram|tele)(\s+me\M|\s*[:@]\s*@?[\w.]{3,}|\s+is\s+@?[\w.]{3,}|\s+@?[\w.]*[0-9][\w.]*)'
     or v ~ '\mmy (zap|tele|tgram) is\s+@?[\w.]{3,}'
     or v ~ '\mgreen app\s+@?[\w.]{3,}'
     or v ~ '\msearch my name (everywhere|online|on)\M'
     or v ~ '\m(number|phone) ends( in| with)?\s*[0-9]{3,}' then
    raise exception 'Do not put phone numbers or links in a listing — chat inside PulseMarket instead.';
  end if;
  return new;
end $$;
revoke execute on function public.pm_m85_listing_contact_extra() from public, anon, authenticated;
drop trigger if exists pm_m85_listing_contact on public.listings;
create trigger pm_m85_listing_contact
before insert or update of title, description, swap_wants, courier, state, seller_label on public.listings
for each row execute function public.pm_m85_listing_contact_extra();

-- (g) Cancelled-paid manual return can be marked done (was listed
-- forever, indistinguishable from still-owed = double hand-return).
alter table public.orders add column if not exists manual_return_done_at timestamptz;
create or replace function public.mark_manual_return_done(p_order_id uuid)
returns public.orders language plpgsql security definer set search_path=public as $$
declare o public.orders;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can mark a manual return done.';
  end if;
  update public.orders set manual_return_done_at = coalesce(manual_return_done_at, now()),
    updated_at = now()
   where id = p_order_id and status = 'cancelled' and paid_at is not null
   returning * into o;
  if o.id is null then raise exception 'That order is not a cancelled paid order.'; end if;
  return o;
end $$;
revoke all on function public.mark_manual_return_done(uuid) from public, anon;
grant execute on function public.mark_manual_return_done(uuid) to authenticated;
create or replace function public.pm_m90_manual_return_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.manual_return_done_at is distinct from old.manual_return_done_at
     and auth.uid() is not null and not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can mark a manual return done.';
  end if;
  return new;
end $$;
drop trigger if exists pm_m90_manual_return_guard on public.orders;
create trigger pm_m90_manual_return_guard
  before update of manual_return_done_at on public.orders
  for each row execute function public.pm_m90_manual_return_guard();
revoke all on function public.pm_m90_manual_return_guard() from public, anon, authenticated;

commit;
