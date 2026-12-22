-- ===========================================================================
-- MILESTONE 88 — GIG direct-pay drop-off + real GIG Basic rates by
-- parcel weight/station zone (2026-12-22). DRAFT ONLY, DO NOT RUN until
-- Richard approves push first, then SQL88 once separately.
-- Richard/PulseMarket pays GIG; seller only drops parcel at assigned park.
-- Buyer shipping estimate+5% handling stays in hold: carrier part is
-- PulseMarket carrier pot (never seller advance/release), handling stays
-- PulseMarket, seller release = item price only on gig_direct_pay orders.
-- Buyer city/area/address/phone live in gig_deliveries (buyer+team
-- RLS only, never orders/seller); admin assigns nearest buyer park +
-- pickup code, home delivery only when team confirms with GIG.
-- Actual GIG cost + difference recorded: actual>estimate = buyer top-up due,
-- actual<estimate = buyer refund due (team settles openly, no silent keep).
-- Old/other-courier orders unchanged (gig_direct_pay=false).
-- Money functions below carry latest bodies (validator M82, release/auto
-- M62) with only the GIG carrier-zero change marked M88. Never re-run
-- M31-M87 after this. Rollback needs Richard approval + restoring those
-- functions from M82/M62/M42/M79 and dropping gig_dropoffs/
-- gig_direct_pay/parcel_weight_kg. Rates: Basic (2% disc + 7.5% VAT
-- incl) extracted steps only; unknown pair/unmapped state/>50kg/
-- international = shipping_fee 0 at insert, team sets exact carrier
-- fee via set_confirmed_shipping_fee, hold blocked until then.
-- Missing parcel weight on a Nigeria-domestic shipping order is
-- refused at insert (old listings: seller adds weight first).
-- ===========================================================================
alter table public.orders add column if not exists gig_direct_pay boolean not null default false;

create table if not exists public.gig_dropoffs (
  order_id uuid primary key references public.orders(id) on delete cascade,
  seller_id uuid not null references auth.users(id) on delete cascade,
  seller_area text not null check (char_length(btrim(seller_area)) between 2 and 80),
  seller_city text not null check (char_length(btrim(seller_city)) between 2 and 80),
  seller_state text not null check (char_length(btrim(seller_state)) between 2 and 80),
  status text not null default 'requested' check (status in ('requested','assigned','paid','dropped','cancelled')),
  park_name text, park_address text, park_city text,
  booking_ref text, drop_code text not null default upper(substr(md5(random()::text),1,6)),
  estimate_carrier integer, actual_carrier_cost integer check (actual_carrier_cost is null or actual_carrier_cost >= 0),
  difference integer, payment_status text not null default 'unpaid'
    check (payment_status in ('unpaid','paid','top_up_due','refund_due')),
  assigned_at timestamptz, paid_at timestamptz, dropped_at timestamptz,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
alter table public.gig_dropoffs enable row level security;
drop policy if exists gig_dropoffs_read on public.gig_dropoffs;
create policy gig_dropoffs_read on public.gig_dropoffs for select to authenticated
  using (auth.uid() = seller_id or public.pm_is_owner());
revoke all on public.gig_dropoffs from anon, authenticated;
grant select on public.gig_dropoffs to authenticated; -- writes RPC-only below

create or replace function public.request_gig_dropoff(p_order_id uuid,p_area text,p_city text,p_state text)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_dropoffs;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.seller_id <> auth.uid() then raise exception 'Only the seller can request a GIG park for this order.'; end if;
  if o.delivery_method <> 'shipping' or o.status <> 'held' or coalesce(o.frozen,false) then
    raise exception 'GIG drop-off opens once buyer money is held.'; end if;
  if exists (select 1 from public.wallet_ledger where order_id=o.id and kind='shipping_advance') then
    raise exception 'Shipping advance already paid — this order cannot switch to GIG direct-pay.'; end if;
  insert into public.gig_dropoffs(order_id,seller_id,seller_area,seller_city,seller_state,estimate_carrier)
  values(o.id,o.seller_id,btrim(p_area),btrim(p_city),btrim(p_state),greatest(coalesce(o.shipping_fee,0)-coalesce(o.handling_fee,0),0))
  on conflict(order_id) do update set seller_area=excluded.seller_area,seller_city=excluded.seller_city,
    seller_state=excluded.seller_state,updated_at=now() where public.gig_dropoffs.status='requested'
  returning * into r;
  if r.order_id is null then select * into r from public.gig_dropoffs where order_id=o.id; end if;
  update public.orders set gig_direct_pay=true, courier='GIG Logistics', updated_at=now() where id=o.id;
  return r;
end $$;

create or replace function public.assign_gig_dropoff(p_order_id uuid,p_park_name text,p_park_address text,p_park_city text,p_booking_ref text,p_actual_cost integer,p_paid boolean)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare r public.gig_dropoffs; v_diff integer;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can assign a GIG park.'; end if;
  if p_actual_cost is not null and p_actual_cost < 0 then raise exception 'Actual GIG cost cannot be negative.'; end if;
  select * into r from public.gig_dropoffs where order_id=p_order_id for update;
  if r.order_id is null then raise exception 'No GIG drop-off request for this order.'; end if;
  v_diff := case when p_actual_cost is null then null else p_actual_cost - coalesce(r.estimate_carrier,0) end;
  update public.gig_dropoffs set park_name=btrim(p_park_name),park_address=btrim(p_park_address),park_city=btrim(p_park_city),
    booking_ref=nullif(btrim(coalesce(p_booking_ref,'')),''),actual_carrier_cost=p_actual_cost,difference=v_diff,
    status=case when p_paid then 'paid' else 'assigned' end,assigned_at=now(),
    paid_at=case when p_paid then coalesce(paid_at,now()) else paid_at end,
    payment_status=case when not p_paid then 'unpaid' when v_diff>0 then 'top_up_due' when v_diff<0 then 'refund_due' else 'paid' end,
    updated_at=now() where order_id=p_order_id returning * into r;
  return r;
end $$;

create or replace function public.mark_gig_dropped(p_order_id uuid)
returns public.gig_dropoffs language plpgsql security definer set search_path=public as $$
declare r public.gig_dropoffs;
begin
  update public.gig_dropoffs set status='dropped',dropped_at=now(),updated_at=now()
   where order_id=p_order_id and seller_id=auth.uid() and paid_at is not null returning * into r;
  if r.order_id is null then raise exception 'Wait for PulseMarket to pay GIG and assign your park first.'; end if;
  return r;
end $$;
revoke execute on function public.request_gig_dropoff(uuid,text,text,text) from public,anon;
revoke execute on function public.assign_gig_dropoff(uuid,text,text,text,text,integer,boolean) from public,anon;
revoke execute on function public.mark_gig_dropped(uuid) from public,anon;
grant execute on function public.request_gig_dropoff(uuid,text,text,text) to authenticated;
grant execute on function public.assign_gig_dropoff(uuid,text,text,text,text,integer,boolean) to authenticated;
grant execute on function public.mark_gig_dropped(uuid) to authenticated;


-- Buyer delivery place: PRIVATE (buyer + team only). Never put exact
-- buyer address/phone on orders — seller reads the order row.
create table if not exists public.gig_deliveries (
  order_id uuid primary key references public.orders(id) on delete cascade,
  buyer_id uuid not null references auth.users(id) on delete cascade,
  buyer_city text not null check (char_length(btrim(buyer_city)) between 2 and 80),
  buyer_area text not null check (char_length(btrim(buyer_area)) between 2 and 80),
  buyer_address text not null check (char_length(btrim(buyer_address)) between 2 and 240),
  buyer_phone text not null check (buyer_phone ~ '^\+?[0-9][0-9 -]{6,19}$'),
  preference text not null default 'pickup' check (preference in ('pickup','home')),
  mode text check (mode in ('pickup','home')),
  status text not null default 'requested'
    check (status in ('requested','assigned','ready','home_confirmed','cancelled')),
  park_name text, park_address text, park_city text, instructions text,
  pickup_code text not null default upper(substr(md5(random()::text),1,6)),
  assigned_at timestamptz, ready_at timestamptz,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
alter table public.gig_deliveries enable row level security;
drop policy if exists gig_deliveries_read on public.gig_deliveries;
create policy gig_deliveries_read on public.gig_deliveries for select to authenticated
  using (auth.uid() = buyer_id or public.pm_is_owner());
revoke all on public.gig_deliveries from anon, authenticated;
grant select on public.gig_deliveries to authenticated; -- writes RPC-only

create or replace function public.save_gig_delivery(p_order_id uuid,p_city text,p_area text,p_address text,p_phone text,p_preference text)
returns public.gig_deliveries language plpgsql security definer set search_path=public as $$
declare o public.orders; r public.gig_deliveries;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null or o.buyer_id <> auth.uid() then raise exception 'Only the buyer can save the delivery place for this order.'; end if;
  if o.delivery_method <> 'shipping' or o.status in ('cancelled','refunded','released') then
    raise exception 'Delivery place can only be saved on an open shipping order.'; end if;
  if coalesce(p_preference,'pickup') not in ('pickup','home') then raise exception 'Choose GIG park pickup or home delivery.'; end if;
  insert into public.gig_deliveries(order_id,buyer_id,buyer_city,buyer_area,buyer_address,buyer_phone,preference)
  values(o.id,o.buyer_id,btrim(p_city),btrim(p_area),btrim(p_address),btrim(p_phone),coalesce(p_preference,'pickup'))
  on conflict(order_id) do update set buyer_city=excluded.buyer_city,buyer_area=excluded.buyer_area,
    buyer_address=excluded.buyer_address,buyer_phone=excluded.buyer_phone,preference=excluded.preference,
    updated_at=now() where public.gig_deliveries.status='requested'
  returning * into r;
  if r.order_id is null then select * into r from public.gig_deliveries where order_id=o.id; end if;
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
  update public.gig_deliveries set mode=p_mode,
    park_name=case when p_mode='pickup' then btrim(p_park_name) else null end,
    park_address=case when p_mode='pickup' then btrim(p_park_address) else null end,
    park_city=case when p_mode='pickup' then btrim(p_park_city) else null end,
    instructions=nullif(btrim(coalesce(p_instructions,'')),''),
    status=case when p_mode='home' then 'home_confirmed' when p_ready then 'ready' else 'assigned' end,
    assigned_at=now(), ready_at=case when p_ready then coalesce(ready_at,now()) else ready_at end,
    updated_at=now() where order_id=p_order_id returning * into r;
  if r.order_id is null then raise exception 'No buyer delivery place for this order.'; end if;
  return r;
end $$;
revoke execute on function public.save_gig_delivery(uuid,text,text,text,text,text) from public,anon;
revoke execute on function public.assign_gig_delivery(uuid,text,text,text,text,text,boolean) from public,anon;
grant execute on function public.save_gig_delivery(uuid,text,text,text,text,text) to authenticated;
grant execute on function public.assign_gig_delivery(uuid,text,text,text,text,text,boolean) to authenticated;

-- Partial release on a GIG order cannot eat carrier pot (cap at item price).
create or replace function public.pm_m88_gig_partial_guard()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_item integer; v_paid integer;
begin
  if NEW.kind='partial_release' and NEW.bucket='available' and NEW.order_id is not null
     and exists(select 1 from public.orders where id=NEW.order_id and gig_direct_pay) then
    select item_price into v_item from public.orders where id=NEW.order_id;
    select coalesce(sum(amount),0) into v_paid from public.wallet_ledger
     where order_id=NEW.order_id and kind='partial_release' and bucket='available';
    if v_paid + NEW.amount > coalesce(v_item,0) then
      raise exception 'GIG shipping money stays with PulseMarket — partial release cannot pass the item price.'; end if;
  end if; return NEW;
end $$;
revoke execute on function public.pm_m88_gig_partial_guard() from public,anon,authenticated;
drop trigger if exists pm_m88_gig_partial on public.wallet_ledger;
create trigger pm_m88_gig_partial before insert on public.wallet_ledger
  for each row execute function public.pm_m88_gig_partial_guard();

-- §Money carries (M82 validator, M62 release/auto; M88 lines only change)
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
          and v_order.delivered_at <= now() - interval '48 hours')) then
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
          or NEW.amount <> v_order.item_price + (case when coalesce(v_order.gig_direct_pay,false) then 0 else v_order.shipping_fee - coalesce(v_order.handling_fee,0) end) - v_partial then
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
          if NEW.amount <> v_order.item_price - greatest(v_partial + v_advance - (v_order.shipping_fee - coalesce(v_order.handling_fee,0)), 0) then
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


-- §3a) Offer/meetup/swap notice binding (M79 carry).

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
              and v_order.delivered_at <= now() - interval '48 hours')) then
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
              and v_order.delivered_at <= now() - interval '48 hours')) then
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
      and ord.delivered_at <= now() - interval '48 hours'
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

-- ===========================================================================
-- §GIG RATES (M88, 2026-12-22) — server twin of src/lib/gigRates.js.
-- Keep table/pairs/mapping identical on both sides.
-- ===========================================================================
alter table public.listings add column if not exists parcel_weight_kg numeric(6,2)
  check (parcel_weight_kg is null or (parcel_weight_kg > 0 and parcel_weight_kg <= 200));
-- Richard 2026-12-22: normal + packaging = total; GIG rate uses total.
-- parcel_weight_kg stays the total (server twin); split shown to both sides.
alter table public.listings add column if not exists item_weight_kg numeric(6,2)
  check (item_weight_kg is null or (item_weight_kg > 0 and item_weight_kg <= 200));
alter table public.listings add column if not exists packaging_weight_kg numeric(6,2)
  check (packaging_weight_kg is null or (packaging_weight_kg >= 0 and packaging_weight_kg <= 200));

-- New shipping listings must carry a weight; switching a listing to
-- shipping must too. Status-only moves on old listings are untouched
-- (their shipping checkout is blocked in app + order insert below
-- until the seller adds the weight — never guessed).
create or replace function public.pm_m88_listing_weight_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if NEW.item_weight_kg is not null then
    if NEW.packaging_weight_kg is null then
      raise exception 'Enter packaging weight too (0 if none) — normal + packaging = total.';
    end if;
    NEW.parcel_weight_kg := round(NEW.item_weight_kg + NEW.packaging_weight_kg, 2);
    if NEW.parcel_weight_kg > 200 then raise exception 'Total parcel weight is over 200kg.'; end if;
  elsif NEW.packaging_weight_kg is not null then
    raise exception 'Enter normal item weight too, or clear packaging and enter total weight only.';
  end if;
  if 'shipping' = any(coalesce(NEW.delivery_methods, array[]::text[]))
     and (NEW.parcel_weight_kg is null or NEW.parcel_weight_kg <= 0)
     and (tg_op = 'INSERT'
          or NEW.delivery_methods is distinct from OLD.delivery_methods
          or NEW.parcel_weight_kg is distinct from OLD.parcel_weight_kg) then
    raise exception 'Enter the parcel weight in kg — GIG shipping is priced by weight. Weigh the item with its packaging.';
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_m88_listing_weight_guard() from public,anon,authenticated;
drop trigger if exists pm_m88_listing_weight on public.listings;
create trigger pm_m88_listing_weight before insert or update on public.listings
  for each row execute function public.pm_m88_listing_weight_guard();

create or replace function public.pm_gig_station(p_state text)
returns text language sql immutable as $$
  select case regexp_replace(lower(btrim(coalesce(p_state,''))), '\s+', ' ', 'g')
    when 'abia' then 'UHA' when 'akwa ibom' then 'UYO' when 'anambra' then 'AWK'
    when 'bayelsa' then 'YEN' when 'cross river' then 'CAL' when 'edo' then 'BNI'
    when 'enugu' then 'ENU' when 'fct - abuja' then 'ABV' when 'imo' then 'ORI'
    when 'kaduna' then 'KAD' when 'kano' then 'KAN' when 'kwara' then 'ILR'
    when 'lagos' then 'LOS' when 'ondo' then 'AKE' when 'osun' then 'OSO'
    when 'oyo' then 'IBA' when 'plateau' then 'JOS' when 'rivers' then 'PHC'
    when 'aba' then 'ABA' when 'abuja' then 'ABV' when 'akure' then 'AKE'
    when 'asaba' then 'ASA' when 'auchi' then 'AUC' when 'awka' then 'AWK'
    when 'benin' then 'BNI' when 'benin city' then 'BNI' when 'calabar' then 'CAL'
    when 'ekpoma' then 'EKP' when 'ibadan' then 'IBA' when 'ife' then 'IFE'
    when 'ile-ife' then 'IFE' when 'ilorin' then 'ILR' when 'jos' then 'JOS'
    when 'nnewi' then 'NNI' when 'onitsha' then 'ONA' when 'owerri' then 'ORI'
    when 'osogbo' then 'OSO' when 'port harcourt' then 'PHC' when 'warri' then 'QRW'
    when 'umuahia' then 'UHA' when 'uyo' then 'UYO' when 'yenagoa' then 'YEN'
    when 'zaria' then 'ZRI'
    else null end;
$$;
-- Delta (Warri/Asaba ambiguous) and station-less states (Kogi, Ogun,
-- Ekiti, Nasarawa, Niger, Benue, Ebonyi, Adamawa, Bauchi, Borno,
-- Gombe, Jigawa, Katsina, Kebbi, Sokoto, Taraba, Yobe, Zamfara)
-- deliberately return null: team confirms, never a guessed zone.

create or replace function public.pm_gig_zone(p_from text, p_to text)
returns integer language sql immutable as $$
  select case
    when p_from is null or p_to is null then null
    when p_from = p_to then 1
    when (p_from='PHC' and p_to='LOS') or (p_from='LOS' and p_to='PHC') then 3
    when (p_from='PHC' and p_to='ABV') or (p_from='ABV' and p_to='PHC') then 3
    when (p_from='PHC' and p_to='QRW') or (p_from='QRW' and p_to='PHC') then 2
    when (p_from='PHC' and p_to='YEN') or (p_from='YEN' and p_to='PHC') then 2
    when (p_from='PHC' and p_to='UYO') or (p_from='UYO' and p_to='PHC') then 2
    when (p_from='PHC' and p_to='ORI') or (p_from='ORI' and p_to='PHC') then 2
    when (p_from='PHC' and p_to='ASA') or (p_from='ASA' and p_to='PHC') then 2
    when (p_from='PHC' and p_to='ABA') or (p_from='ABA' and p_to='PHC') then 2
    when (p_from='PHC' and p_to='KAN') or (p_from='KAN' and p_to='PHC') then 4
    when (p_from='PHC' and p_to='KAD') or (p_from='KAD' and p_to='PHC') then 4
    when (p_from='PHC' and p_to='JOS') or (p_from='JOS' and p_to='PHC') then 4
    when (p_from='PHC' and p_to='ZRI') or (p_from='ZRI' and p_to='PHC') then 4
    when (p_from='PHC' and p_to='ILR') or (p_from='ILR' and p_to='PHC') then 4
    when (p_from='LOS' and p_to='IBA') or (p_from='IBA' and p_to='LOS') then 2
    when (p_from='LOS' and p_to='AKE') or (p_from='AKE' and p_to='LOS') then 2
    when (p_from='LOS' and p_to='BNI') or (p_from='BNI' and p_to='LOS') then 2
    when (p_from='LOS' and p_to='QRW') or (p_from='QRW' and p_to='LOS') then 2
    when (p_from='LOS' and p_to='ABV') or (p_from='ABV' and p_to='LOS') then 3
    when (p_from='LOS' and p_to='KAN') or (p_from='KAN' and p_to='LOS') then 4
    when (p_from='LOS' and p_to='KAD') or (p_from='KAD' and p_to='LOS') then 4
    when (p_from='LOS' and p_to='JOS') or (p_from='JOS' and p_to='LOS') then 4
    when (p_from='ABV' and p_to='JOS') or (p_from='JOS' and p_to='ABV') then 2
    when (p_from='ABV' and p_to='KAD') or (p_from='KAD' and p_to='ABV') then 2
    when (p_from='ABV' and p_to='KAN') or (p_from='KAN' and p_to='ABV') then 2
    when (p_from='ABV' and p_to='ZRI') or (p_from='ZRI' and p_to='ABV') then 2
    else null end;
$$;

-- NGN carrier rate (Basic, VAT incl) or null when unpriceable:
-- unknown pair, missing/invalid weight, or >50kg (team confirms).
-- Weight rounds UP to the next extracted step (conservative).
create or replace function public.pm_gig_rate(p_seller_state text, p_ship_to_state text, p_weight numeric)
returns integer language plpgsql immutable as $$
declare v_zone integer;
begin
  if p_weight is null or p_weight <= 0 or p_weight > 50 then return null; end if;
  v_zone := public.pm_gig_zone(public.pm_gig_station(p_seller_state),
                               public.pm_gig_station(p_ship_to_state));
  if v_zone is null then return null; end if;
  return case
    when p_weight <= 2 then (array[4959,5803,6436,7596])[v_zone]
    when p_weight <= 2.5 then (array[6457,8168,8641,11090])[v_zone]
    when p_weight <= 3 then (array[7102,8813,10769,12446])[v_zone]
    when p_weight <= 4 then (array[8286,9997,12440,14168])[v_zone]
    when p_weight <= 5 then (array[9900,11181,14045,15631])[v_zone]
    when p_weight <= 7 then (array[12590,13333,15545,17353])[v_zone]
    when p_weight <= 10 then (array[16034,16561,19249,19936])[v_zone]
    when p_weight <= 20 then (array[26257,26784,29472,30159])[v_zone]
    when p_weight <= 50 then (array[40775,44790,46452,49672])[v_zone]
    else null end;
end $$;

-- Carrier fee in the ORDER currency, or null = team confirms exact
-- fee (international, non-Nigeria domestic, blank ship-to country,
-- unknown pair, >50kg, missing weight).
create or replace function public.pm_gig_carrier_fee(
  p_seller_state text, p_ship_to_state text, p_seller_country text,
  p_ship_to_country text, p_currency text, p_weight numeric)
returns integer language sql stable as $$
  with norm as (select
    regexp_replace(lower(btrim(coalesce(nullif(btrim(p_seller_country),''),'Nigeria'))), '\s+',' ','g') as seller_c,
    case when nullif(btrim(coalesce(p_ship_to_country,'')),'') is null then null
         else regexp_replace(lower(btrim(p_ship_to_country)), '\s+',' ','g') end as ship_c)
  select case
    when ship_c is null or ship_c <> seller_c or seller_c <> 'nigeria' then null
    when public.pm_gig_rate(p_seller_state,p_ship_to_state,p_weight) is null then null
    else greatest(1, round(public.pm_gig_rate(p_seller_state,p_ship_to_state,p_weight)
      / public.pm_currency_rate(coalesce(p_currency,'NGN')))::integer)
  end from norm;
$$;

-- Updated pm_shipping_fee: weight is required. New 3-arg/6-arg =
-- carrier + 5% handling, 0 = team confirms. Old weightless 2-arg/
-- 5-arg no longer return the old ₦1,500/2,500/3,500 estimates —
-- they return 0 (team confirms) so no caller can under-collect.
create or replace function public.pm_shipping_fee(p_seller_state text, p_ship_to_state text, p_weight numeric)
returns integer language sql immutable as $$
  select coalesce(r + round(r*0.05)::integer, 0)
  from public.pm_gig_rate(p_seller_state,p_ship_to_state,p_weight) r;
$$;
create or replace function public.pm_shipping_fee(
  p_seller_state text, p_ship_to_state text, p_seller_country text,
  p_ship_to_country text, p_currency text, p_weight numeric)
returns integer language sql stable as $$
  select coalesce(r + round(r*0.05)::integer, 0)
  from public.pm_gig_carrier_fee(p_seller_state,p_ship_to_state,p_seller_country,
                                 p_ship_to_country,p_currency,p_weight) r;
$$;
create or replace function public.pm_shipping_fee(p_seller_state text, p_ship_to_state text)
returns integer language sql immutable as $$ select 0; $$;
create or replace function public.pm_shipping_fee(
  p_seller_state text, p_ship_to_state text, p_seller_country text,
  p_ship_to_country text, p_currency text)
returns integer language sql immutable as $$ select 0; $$;
revoke execute on function public.pm_gig_station(text) from public,anon;
revoke execute on function public.pm_gig_zone(text,text) from public,anon;
revoke execute on function public.pm_gig_rate(text,text,numeric) from public,anon;
revoke execute on function public.pm_gig_carrier_fee(text,text,text,text,text,numeric) from public,anon;
revoke execute on function public.pm_shipping_fee(text,text,numeric) from public,anon;
revoke execute on function public.pm_shipping_fee(text,text,text,text,text,numeric) from public,anon;
grant execute on function public.pm_gig_station(text) to authenticated;
grant execute on function public.pm_gig_zone(text,text) to authenticated;
grant execute on function public.pm_gig_rate(text,text,numeric) to authenticated;
grant execute on function public.pm_gig_carrier_fee(text,text,text,text,text,numeric) to authenticated;
grant execute on function public.pm_shipping_fee(text,text,numeric) to authenticated;
grant execute on function public.pm_shipping_fee(text,text,text,text,text,numeric) to authenticated;

-- Handling split stamp (M62 carry, GIG carrier): known route =>
-- handling = shipping_fee - carrier (exact app fee => 5% handling);
-- team-confirm route => 0 now, set_confirmed_shipping_fee stamps
-- the split when the team sets the exact fee.
create or replace function public.pm_stamp_handling_fee()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_carrier integer;
begin
  if NEW.delivery_method = 'shipping' then
    select public.pm_gig_carrier_fee(l.state, NEW.ship_to_state, l.country,
             NEW.ship_to_country, coalesce(NEW.currency,'NGN'), l.parcel_weight_kg)
      into v_carrier from public.listings l where l.id = NEW.listing_id;
    NEW.handling_fee := case when v_carrier is null then 0
      else greatest(coalesce(NEW.shipping_fee,0) - v_carrier, 0) end;
  else
    NEW.handling_fee := 0;
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_stamp_handling_fee() from public,anon,authenticated;
drop trigger if exists pm_stamp_handling_fee_trg on public.orders;
create trigger pm_stamp_handling_fee_trg before insert on public.orders
  for each row execute function public.pm_stamp_handling_fee();

-- Team re-price (M79 carry + M88 known-GIG-rate floor above).
create or replace function public.set_confirmed_shipping_fee(p_order_id uuid, p_fee integer)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_gig_carrier integer; -- M88 known-rate floor
  v_new_total integer;
  v_handling integer;
  v_shipping integer;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can set the shipping fee.';
  end if;
  if p_fee is null or p_fee <= 0 then
    raise exception 'Enter a shipping fee over 0.';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'Order not found.';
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
  -- (M56) F10: never re-price an order mid-dispute — the frozen
  -- money is the amount at stake, and changing it while the
  -- team reviews the report moves the goalposts.
  if v_order.frozen then
    raise exception 'This order is frozen while a report is open — the shipping fee cannot change until the team resolves it.';
  end if;
  -- M79 (2026-12-18): never re-price once a hold leg exists — a
  -- crash between hold leg and 'held' flip left the order
  -- unconfirmable at the new total (hold sum must equal total).
  if exists (select 1 from public.wallet_ledger
              where order_id = p_order_id and kind = 'hold' and bucket = 'held') then
    raise exception 'This order already has money in hold — the shipping fee cannot change now. Finish confirming the transfer first.';
  end if;
  -- (M62) p_fee is the CARRIER fee (e.g. the GIG quote); the buyer
  -- pays carrier + 5% handling, stored in shipping_fee with the
  -- handling split out in handling_fee (kept by PulseMarket).
  -- M88: never set a carrier fee below the known GIG rate for this
  -- listing's weight/route (unknown routes: team fee is the exact fee).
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

-- Order insert validator (M42 carry; only shipping branch is M88 GIG).
create or replace function public.pm_validate_order_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_listing public.listings%rowtype;
  v_service integer;
  v_secure integer;
  -- (M40) The agreed-terms snapshot for this buyer / seller /
  -- listing, when a deal was agreed. Read once below and reused by
  -- the delivery checks.
  v_terms jsonb;
  v_agreed_price integer;
  v_term_methods text[];
  v_term_ships_to text;
  v_term_courier text;
  -- (M40b) The accept time of the snapshot, for the 48-hour
  -- deal expiry below.
  v_accepted_at timestamptz;
  v_gig_carrier integer; -- M88
  v_seller_c text; v_ship_c text; -- M88
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.status is distinct from 'reserved' then
    raise exception 'A new order always starts as reserved.';
  end if;
  if NEW.buyer_id is distinct from auth.uid() then
    raise exception 'An order can only be placed as yourself.';
  end if;
  if NEW.buyer_id = NEW.seller_id then
    raise exception 'You cannot buy your own listing.';
  end if;
  if NEW.seller_code is not null then
    raise exception 'Seller codes are stored in the handoff table, not on the order.';
  end if;
  if NEW.delivery_pin is not null then
    raise exception 'A new order has no delivery PIN yet.';
  end if;
  if coalesce(NEW.frozen, false) then
    raise exception 'A new order is never frozen.';
  end if;
  if coalesce(NEW.code_attempts, 0) <> 0
    or coalesce(NEW.handoff_locked, false)
    or NEW.handoff_scanned_at is not null
    or NEW.handoff_photo_buyer is not null
    or NEW.handoff_photo_seller is not null
    or coalesce(NEW.buyer_confirmed, false)
    or coalesce(NEW.seller_confirmed, false)
    or coalesce(NEW.shipping_advance_released, false)
    or NEW.return_status is not null
    -- (M36) Shipping / rider / return history must also start
    -- empty: a new order cannot already carry a waybill, a
    -- receipt, a driver, a rider, shipping-proof time or a
    -- return reason. (delivery_pin is refused just above.)
    or NEW.waybill_number is not null
    or NEW.waybill_photo is not null
    or NEW.receipt_photo is not null
    or NEW.driver_phone is not null
    or NEW.shipping_proof_at is not null
    or NEW.rider_name is not null
    or NEW.rider_phone is not null
    or NEW.return_reason is not null
    or NEW.paid_at is not null
    or NEW.held_at is not null
    or NEW.delivered_at is not null
    or NEW.released_at is not null
  then
    raise exception 'A new order cannot already carry handoff, shipping or payment history.';
  end if;

  -- Lock the listing row: two buyers reserving the same item at the
  -- same time now queue here instead of both reading it 'active'.
  -- (The partial unique index in Milestone 15 section 5 is the
  -- backstop — it refuses a second open order for the listing even
  -- if the lock were ever bypassed.)
  select * into v_listing from public.listings where id = NEW.listing_id for update;
  if not found then
    raise exception 'That listing does not exist.';
  end if;
  if v_listing.status <> 'active' then
    raise exception 'This item is no longer available.';
  end if;
  if v_listing.seller_id <> NEW.seller_id then
    raise exception 'That listing belongs to a different seller.';
  end if;

  -- (DB-5) Only a verified, unflagged student can place an order.
  -- The app requires verification before checkout; a direct API
  -- call could otherwise order with no verification row at all.
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id
      and status = 'approved'
  ) then
    raise exception 'Only approved students can place an order — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id and coalesce(flagged, false)
  ) then
    raise exception 'This account is flagged and cannot place orders.';
  end if;

  -- (M26 M7) The seller must be approved and unflagged too, in
  -- the exact shape of the buyer check above. The listing
  -- insert/update checks only run when the listing itself is
  -- written, so without this a flagged or never-verified
  -- seller's listing could still be bought.
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id
      and status = 'approved'
  ) then
    raise exception 'Only approved sellers can sell — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id and coalesce(flagged, false)
  ) then
    raise exception 'This seller account is flagged and cannot sell.';
  end if;

  -- (A c6) Cash is paid face to face, so a cash order can never
  -- ship — shipping proof needs status 'held', which a cash order
  -- never reaches. The app refuses this too; the database is the
  -- backstop.
  if NEW.payment_method = 'cash' and NEW.delivery_method = 'shipping' then
    raise exception 'Cash is paid face to face — choose meet in person.';
  end if;
  -- (M20 M-23) The agreed price is honoured: an item_price
  -- equal to the conversation's agreed_price is accepted when a
  -- conversation exists for this buyer and listing with that
  -- price agreed (0 < agreed <= listing price — the conversation
  -- update trigger already guarantees an agreed price only ever
  -- comes from an accepted offer). Fees below are re-derived
  -- from NEW.item_price, so no fee change is needed.
  if NEW.item_price <> v_listing.price
    and not exists (
      select 1 from public.conversations c
      where c.buyer_id = NEW.buyer_id
        and c.seller_id = NEW.seller_id
        and c.listing_id = NEW.listing_id
        and c.agreed_price = NEW.item_price
        and c.agreed_price > 0
        and c.agreed_price <= v_listing.price
        -- (M40b) The deal lives 48 hours from acceptance: an
        -- agreed price with no snapshot has no accept time to
        -- measure, so it is honoured as before; a snapshot older
        -- than 48 hours no longer prices an order. (The regex only
        -- guards the cast — a timestamp respond_offer never
        -- writes cannot crash the check; the shape check below
        -- refuses it instead.)
        and (c.agreed_terms is null
          or (c.agreed_terms->>'accepted_at' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
            and (c.agreed_terms->>'accepted_at')::timestamptz > now() - interval '48 hours'))
    ) then
    raise exception 'The order price must match the listing price or the price you agreed with the seller.';
  end if;

  -- (M40) The agreed-terms snapshot: when this buyer and seller
  -- agreed a deal on this listing, the delivery details on record
  -- are the ones from accept time. A seller changing them
  -- afterwards cannot move the deal — the checks below run
  -- against the SNAPSHOT, not the live listing, when one exists.
  -- The snapshot's price must equal the agreed price: the snapshot
  -- is only ever written by respond_offer at accept time, from the
  -- same offer amount, so a price that disagrees is not a real
  -- snapshot (§5 revokes the column from the app roles, so a
  -- direct rewrite is refused before it reaches here — the tie to
  -- the accepted offer is the second check that it is genuine).
  -- The shape checks run
  -- in two steps so a garbage price can never reach the cast: the
  -- first refuses a non-object, a missing agreed price, a
  -- non-numeric price or a ships-to outside the two known values,
  -- and only then is the price compared. Each snapshot field
  -- applies only when present; a missing field falls back to the
  -- live listing, so an older listing with no courier never becomes
  -- un-orderable. (The unique index on (listing_id, buyer_id)
  -- means one conversation per buyer and listing, so this read is
  -- unambiguous.)
  select agreed_terms, agreed_price into v_terms, v_agreed_price
  from public.conversations
  where buyer_id = NEW.buyer_id
    and seller_id = NEW.seller_id
    and listing_id = NEW.listing_id
    and agreed_terms is not null
  order by created_at desc
  limit 1;
  -- (M40b) The deal lives 48 hours from acceptance (Richard,
  -- 2026-12-06): an older snapshot is treated as ABSENT, not
  -- refused — the buyer simply orders on the live listing, as the
  -- app does when the deal has lapsed. A snapshot with no usable
  -- accept time, or one dated in the future, is not a real deal
  -- at all: only respond_offer writes snapshots, with now(), so
  -- refuse those the way the shape check refuses a bad price.
  if v_terms is not null then
    begin
      v_accepted_at := (v_terms->>'accepted_at')::timestamptz;
    exception when others then
      v_accepted_at := null;
    end;
    if v_accepted_at is null
      or v_accepted_at > now() + interval '5 minutes' then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if now() - v_accepted_at > interval '48 hours' then
      v_terms := null;
    end if;
  end if;
  if v_terms is not null then
    if jsonb_typeof(v_terms) <> 'object'
      or v_agreed_price is null
      or jsonb_typeof(v_terms->'price') <> 'number'
      or (v_terms->>'ships_to' is not null
        and v_terms->>'ships_to' not in ('same_state', 'nationwide')) then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if (v_terms->>'price')::numeric <> v_agreed_price then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if jsonb_typeof(v_terms->'delivery_methods') = 'array'
      and jsonb_array_length(v_terms->'delivery_methods') > 0 then
      select array_agg(x) into v_term_methods
      from jsonb_array_elements_text(v_terms->'delivery_methods') x
      where x in ('meetup', 'shipping');
    end if;
    v_term_ships_to := nullif(v_terms->>'ships_to', '');
    v_term_courier := nullif(btrim(v_terms->>'courier'), '');
  end if;

  -- (F8) The delivery method must be one this listing offers, and a
  -- same_state listing never leaves the seller's state.
  -- (M40) When a snapshot exists, the agreed methods replace
  -- the live listing's: a seller who removed meetup after the
  -- agreement cannot force held payment, and a seller who narrowed
  -- ships-to cannot strand the deal.
  if coalesce(cardinality(v_term_methods), 0) > 0 then
    if not (NEW.delivery_method = any(v_term_methods)) then
      raise exception 'This seller does not offer that delivery method for this item.';
    end if;
  elsif cardinality(v_listing.delivery_methods) > 0
    and not (NEW.delivery_method = any(v_listing.delivery_methods)) then
    raise exception 'This seller does not offer that delivery method for this item.';
  end if;
  -- (M38) Regions are free text for ordinary sellers and
  -- international buyers, so "Greater Accra" vs "greater accra"
  -- is the same place — but the exact comparison above refused a
  -- buyer who WAS in the seller's region (and the app refused it
  -- too, before this fix). Compare trimmed and lowercased, like
  -- pm_shipping_fee (M37 §2) and the app's shippingZone already
  -- do. The country side is normalised the same way for safety,
  -- though both sides come from the country list today.
  -- (M40) The ships-to rule is the snapshot's when one exists
  -- (the state itself is still the live listing's — state is not
  -- a deal field).
  if coalesce(v_term_ships_to, v_listing.ships_to) = 'same_state'
    and NEW.delivery_method = 'shipping'
    and (lower(btrim(NEW.ship_to_state)) is distinct from lower(btrim(v_listing.state))
      or lower(btrim(coalesce(NEW.ship_to_country, v_listing.country))) is distinct from lower(btrim(v_listing.country))) then
    raise exception 'This item only ships within the seller''s state.';
  end if;

  -- (M40) When the deal has an agreed transport, the order must
  -- carry it: the seller changing the transport after the
  -- agreement cannot move the deal. A snapshot with no transport
  -- (older listing) leaves the courier to the app, which passes
  -- the live listing's.
  if NEW.delivery_method = 'shipping'
    and v_term_courier is not null
    and btrim(coalesce(NEW.courier, '')) is distinct from v_term_courier then
    raise exception 'The agreed transport for this item has changed — check the chat and reserve again.';
  end if;

  -- (M26 H2) The fees below are re-derived from NEW.currency,
  -- so the order currency must be the listing's currency:
  -- without this a buyer could pay NGN fees on a GHS-priced
  -- listing (or the reverse) and the total would mix two
  -- currencies. v_listing is already locked + loaded above.
  if coalesce(NEW.currency, 'NGN') is distinct from coalesce(v_listing.currency, 'NGN') then
    raise exception 'The order currency must match the listing currency.';
  end if;

  -- (M25) Fees, mirroring feeBreakdown: cash (or a free item) has
  -- no fees; a held order pays what pm_fee_breakdown() derives
  -- from the order currency (NGN constants flat 150, threshold
  -- 5000, cap 2000, secure flat 100, converted through the
  -- currency rate). NGN is unchanged. The fee-mismatch and
  -- total exceptions below are verbatim.
  select f.service_fee, f.secure_fee into v_service, v_secure
  from public.pm_fee_breakdown(
    NEW.item_price, NEW.payment_method, coalesce(NEW.currency, 'NGN')
  ) as f;
  -- (M42) New-user grace period: an active grace window waives
  -- the SERVICE fee only — the secure fee (the payment cost)
  -- still applies, and cash orders already have no service fee.
  -- The app sends the waived fee from the same grace_periods
  -- row (fees.js reads the cached row), so the two sides agree.
  -- pm_grace_active (§2) reads the buyer's own row; a missing
  -- row, or a window that has not started / has ended, changes
  -- nothing.
  if public.pm_grace_active(NEW.buyer_id) then
    v_service := 0;
  end if;
  if NEW.service_fee <> v_service or NEW.secure_fee <> v_secure then
    raise exception 'The fees on this order do not match the PulseMarket fee rules.';
  end if;
  if NEW.total <> NEW.item_price + NEW.service_fee + NEW.secure_fee + NEW.shipping_fee then
    raise exception 'The order total does not add up.';
  end if;

  if NEW.delivery_method = 'meetup' then
    if NEW.shipping_fee <> 0 then
      raise exception 'A meet-in-person order has no shipping fee.';
    end if;
    if NEW.meetup_spot is null or btrim(NEW.meetup_spot) = '' then
      raise exception 'Choose a safe meetup spot.';
    end if;
    -- (DB-5) The spot must be one of the app's safe meetup spots,
    -- not any string the caller invents. Students pick a campus
    -- spot (SAFE_MEETUP_SPOTS); ordinary users pick a generic
    -- spot (GENERIC_MEETUP_SPOTS) — both lists are allowed here.
    if NEW.meetup_spot not in ('University main gate', 'Student centre / SUG building', 'Campus library entrance', 'Faculty building lobby', 'Hostel common area (daytime)', 'Police station', 'Bank branch', 'Shopping mall', 'Busy public place (daytime only)') then
      raise exception 'Choose a safe meetup spot from the list.';
    end if;
    if NEW.courier is not null or NEW.transport_ref is not null then
      raise exception 'A meet-in-person order has no transport.';
    end if;
  elsif NEW.delivery_method = 'shipping' then
    -- M88 real GIG: carrier rate by parcel weight + station zone,
    -- +5% handling. Known route: client cannot underpay
    -- (shipping_fee >= carrier + handling). Unknown pair/unmapped
    -- state/>50kg/international: shipping_fee must be 0 at insert
    -- and the team sets the exact fee before hold (hold guard in
    -- pm_validate_ledger_insert). Nigeria-domestic with no parcel
    -- weight (old listing) is refused — seller adds weight first.
    v_seller_c := regexp_replace(lower(btrim(coalesce(nullif(btrim(v_listing.country),''),'Nigeria'))), '\s+',' ','g');
    v_ship_c := case when nullif(btrim(coalesce(NEW.ship_to_country,'')),'') is null then null
      else regexp_replace(lower(btrim(NEW.ship_to_country)), '\s+',' ','g') end;
    if v_ship_c = 'nigeria' and v_seller_c = 'nigeria'
       and (v_listing.parcel_weight_kg is null or v_listing.parcel_weight_kg <= 0) then
      raise exception 'The seller has not added this item''s parcel weight yet, so GIG shipping cannot be priced. Ask the seller to edit the listing and add the weight, or meet in person.';
    end if;
    v_gig_carrier := public.pm_gig_carrier_fee(v_listing.state, NEW.ship_to_state,
      v_listing.country, NEW.ship_to_country, coalesce(NEW.currency,'NGN'),
      v_listing.parcel_weight_kg);
    if v_gig_carrier is null then
      if coalesce(NEW.shipping_fee,0) <> 0 then
        raise exception 'Shipping for this route is confirmed by the PulseMarket team — it starts at 0 and the team sets the exact fee before money is held.';
      end if;
    elsif NEW.shipping_fee < v_gig_carrier + round(v_gig_carrier * 0.05)::integer then
      raise exception 'The shipping fee is below the GIG rate for this parcel weight and route.';
    end if;
    if NEW.ship_to_state is null or btrim(NEW.ship_to_state) = '' then
      raise exception 'Choose the state to ship to.';
    end if;
    -- (M25 shipping change) Free-text transport: orders.courier
    -- stores whatever transport name the seller types — any
    -- non-empty text is accepted, there is no allowlist, no
    -- tier and no per-transport rule. Only a missing name is
    -- refused. transport_ref (plate / flight number) is
    -- optional and is never checked here.
    if NEW.courier is null or btrim(NEW.courier) = '' then
      raise exception 'Type the name of the transport for this shipment.';
    end if;
  end if;

  return NEW;
end;
$$;
drop trigger if exists pm_validate_order_insert_trg on public.orders;
create trigger pm_validate_order_insert_trg
  before insert on public.orders
  for each row execute function public.pm_validate_order_insert();

-- Verify after running (read-only, expect 4959/5803/6436/7596 carrier,
-- 5207/6093/6758/7976 with handling, PHC->Lagos 5kg zone3 14045):
--   select pm_gig_rate('Rivers','Rivers',2), pm_gig_rate('Rivers','Bayelsa',2),
--     pm_gig_rate('Rivers','Lagos',2), pm_gig_rate('Rivers','Kano',2);
--   select pm_shipping_fee('Rivers','Rivers',2), pm_shipping_fee('Rivers','Bayelsa',2),
--     pm_shipping_fee('Rivers','Lagos',2), pm_shipping_fee('Rivers','Kano',2);
--   select pm_gig_rate('Rivers','Lagos',5);  -- 14045
--   select pm_gig_rate('Rivers','Kogi',2);   -- null (team confirms)
--   select pm_gig_rate('Delta','Lagos',2);   -- null (ambiguous, team confirms)
