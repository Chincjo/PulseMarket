-- ===========================================================================
-- MILESTONE 92 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (morning deep check
-- 2026-12-27). REQUIRES M82-M91 already live. Idempotent; whole file
-- one transaction. Never re-run M31-M91.
-- Fixes: (a) fake "Delivery check" / handoff-ready notifications were
-- whitelisted (M78 guard) but unbound — any order participant could
-- dress a contact lure as a team/handoff notice; (b) assign_gig_delivery
-- had no frozen/open-dispute guard; (c) save_gig_delivery accepted blank
-- address / unusable phone via direct API; (d) seller-handle leetspeak
-- (@adm1n, @0fficial, @pu1semarket) walked past the reserved rule.
-- Night 2026-12-27 amendments (still unrun): (d) also concatenation
-- (@adminshop/@helpdesk), phone-in-ID, leet+trailing-digit; (e) the
-- remaining whitelisted notice titles bound to exact app templates
-- (Delivery confirmed / Order cancelled / Parcel update / Your parcel
-- shipped / Return opened / A problem was reported / You got a rating
-- carried arbitrary bodies — contact lures under app titles);
-- assign_gig_delivery locks the order row + requires gig_direct_pay.
-- Run whole file once in Supabase SQL editor after Richard approves
-- the code push, then approves this SQL separately.
-- ===========================================================================
begin;

-- (a) Notification binding for delivery-check + handoff-ready titles.
-- Extends the M82 pm_m81_bind_order_notices pattern as its own trigger
-- (that function is not re-issued, so nothing it binds can regress).
-- Whitelist check (M78 pm_guard_notification_insert): both handoff
-- titles and the delivery-check title are already whitelisted pairs
-- ('order', title), so genuine sends pass that guard; this trigger
-- binds them to the real event. sender_id is stamped auth.uid() by
-- insert_notification (M58) and there is no direct-insert policy
-- (M70), so sender_id null = genuine system row, exempt as elsewhere.
-- Genuine sends: Admin.jsx handleNudgeBuyer (owner, delivery check);
-- handoff.js ensureSellerCode (seller -> self + buyer, exact bodies).
create or replace function public.pm_m92_bind_handoff_delivery_notices()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_order public.orders%rowtype;
begin
  if new.sender_id is null then return new; end if;
  if new.title = 'Delivery check — did your parcel arrive?' then
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team sends delivery checks.';
    end if;
    return new;
  end if;
  if new.title in ('Your handoff code is ready', 'The seller''s handoff code is ready') then
    if coalesce(new.link, '') !~ '^/handoff/[0-9a-f-]{36}$' then
      raise exception 'That notification does not match a real handoff.';
    end if;
    v_id := substring(new.link from 10)::uuid;
    select * into v_order from public.orders where id = v_id;
    if not found
       or v_order.seller_id <> new.sender_id
       or v_order.status in ('cancelled', 'refunded', 'released')
       or coalesce(v_order.frozen, false)
       or not exists (select 1 from public.handoff_codes h where h.order_id = v_id)
       or (new.title = 'Your handoff code is ready' and (
             new.user_id <> v_order.seller_id
             or coalesce(new.body, '') <>
                'Show the code on your phone to the buyer at the meetup for order '
                || v_order.code || ' — they scan it to confirm the handoff.'))
       or (new.title = 'The seller''s handoff code is ready' and (
             new.user_id <> v_order.buyer_id
             or coalesce(new.body, '') <>
                'The seller has a code for order ' || v_order.code
                || ' — scan it from their phone at the meetup to confirm the handoff.')) then
      raise exception 'That notification does not match a real handoff.';
    end if;
  end if;
  return new;
end $$;
revoke all on function public.pm_m92_bind_handoff_delivery_notices() from public, anon, authenticated;
drop trigger if exists pm_m92_bind_handoff_delivery_notices on public.notifications;
create trigger pm_m92_bind_handoff_delivery_notices
  before insert on public.notifications
  for each row execute function public.pm_m92_bind_handoff_delivery_notices();

-- (b)+(c) GIG buyer delivery: M90 bodies carried, M92 guards marked.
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
  -- M92: mirror client validBuyerDelivery() — a direct-API save with
  -- a blank address / unusable phone left GIG shipping blind.
  if char_length(btrim(coalesce(p_city,''))) < 2
     or char_length(btrim(coalesce(p_area,''))) < 2
     or char_length(btrim(coalesce(p_address,''))) < 2
     or regexp_replace(coalesce(p_phone,''), '[\s-]', '', 'g') !~ '^\+?[0-9]{7,15}$' then
    raise exception 'Add your city, area, full delivery address and a valid phone number.';
  end if;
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
declare r public.gig_deliveries; o public.orders;
begin
  if not public.pm_is_owner() then raise exception 'Only the PulseMarket team can assign the buyer delivery place.'; end if;
  select * into o from public.orders where id=p_order_id for update; -- night 2026-12-27 lock
  if o.id is null or not coalesce(o.gig_direct_pay,false) then
    raise exception 'Buyer delivery place is only for GIG direct-pay orders.'; end if;
  if coalesce(o.return_status,'')='opened' then
    raise exception 'A return is open for this order — resolve it first.'; end if;
  if p_mode not in ('pickup','home') then raise exception 'Choose pickup or home delivery.'; end if;
  if p_mode='pickup' and (nullif(btrim(coalesce(p_park_name,'')),'') is null
     or nullif(btrim(coalesce(p_park_address,'')),'') is null
     or nullif(btrim(coalesce(p_park_city,'')),'') is null) then
    raise exception 'Add the buyer GIG park name, address and city.'; end if;
  if exists (select 1 from public.orders o where o.id=p_order_id
             and o.status not in ('held','shipped')) then
    raise exception 'Buyer delivery can only be assigned on a held or shipped order.'; end if; -- M90
  -- M92: never assign/mark-ready while frozen or a dispute is open
  -- (seller queue already refused; buyer side did not).
  if exists (select 1 from public.orders o where o.id=p_order_id
             and (coalesce(o.frozen,false)
               or exists (select 1 from public.disputes d
                          where d.order_id=o.id and d.status in ('open','under_review')))) then
    raise exception 'This order is frozen — a dispute is open. Resolve it before assigning the buyer delivery place.';
  end if;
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

-- (d) Seller-handle leetspeak fold (client twin: sellerHandle.js).
-- Reserved test = M91 rule, factored so the raw handle and both
-- leet folds (1 as i: @adm1n/@ver1fied; 1 as l: @pu1semarket) share it.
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
     or p_handle ~ '(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|rio|richard)(ng|s|official|team|support)?[0-9]*($|_)';
end $$;
revoke all on function public.pm_m92_handle_reserved(text) from public;
grant execute on function public.pm_m92_handle_reserved(text) to anon, authenticated;

create or replace function public.pm_seller_handle_problem(p_handle text)
returns text language plpgsql immutable set search_path = public as $$
declare v_handle text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if v_handle !~ '^[a-z0-9_]{3,24}$' then
    return 'Use 3 to 24 letters, numbers or _ only.';
  end if;
  if v_handle ~ '^[0-9_]+$'
     or replace(v_handle,'_','') ~ '((0|234)[789][01][0-9]{8}|[789][01][0-9]{8})' then
    return 'Seller ID cannot look like a phone number.';
  end if;
  -- M92 leet folds: 0->o 3->e 4->a 5->s 6->g 7->t 8->b, 1->i/l;
  -- also on the trailing-digit-stripped base (@r1chard1, @adm1n1).
  if public.pm_m92_handle_reserved(v_handle)
     or public.pm_m92_handle_reserved(regexp_replace(v_handle, '[0-9]+$', ''))
     or public.pm_m92_handle_reserved(translate(v_handle, '01345678', 'oieastgb'))
     or public.pm_m92_handle_reserved(translate(v_handle, '01345678', 'oleastgb'))
     or public.pm_m92_handle_reserved(translate(regexp_replace(v_handle, '[0-9]+$', ''), '01345678', 'oieastgb'))
     or public.pm_m92_handle_reserved(translate(regexp_replace(v_handle, '[0-9]+$', ''), '01345678', 'oleastgb')) then
    return 'That Seller ID is reserved or looks like PulseMarket.';
  end if;
  return null;
end $$;

-- (e) Night 2026-12-27: bind remaining whitelisted titles to the exact
-- app templates + direction + real state. Owner/system rows exempt
-- (team variants). Genuine senders: orders.js confirmDelivery/cancel,
-- shipping.js proof/checkpoint/return, disputes.js file, ratings.js.
create or replace function public.pm_m92_bind_order_notices2()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_order public.orders%rowtype; v_ok boolean;
begin
  if new.sender_id is null or public.pm_is_owner() then return new; end if;
  if new.title not in ('Delivery confirmed','Order cancelled','Parcel update',
      'Your parcel shipped','Return opened','A problem was reported','You got a rating') then
    return new;
  end if;
  if coalesce(new.link, '') !~ '^/(order|tracking)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'That notification does not match a real order.';
  end if;
  v_id := right(new.link, 36)::uuid;
  select * into v_order from public.orders where id = v_id;
  if not found then raise exception 'That notification does not match a real order.'; end if;
  v_ok := case new.title
    when 'Delivery confirmed' then
      v_order.buyer_id = new.sender_id and v_order.seller_id = new.user_id
      and v_order.status in ('delivered','released')
      and coalesce(new.body,'') in (
        'The buyer confirmed delivery for order ' || v_order.code || ' — the sale is complete.',
        'The buyer confirmed delivery for order ' || v_order.code || ' — the money releases in 48 hours unless a return is opened.')
    when 'Order cancelled' then
      v_order.status = 'cancelled' and (
        (v_order.buyer_id = new.sender_id and v_order.seller_id = new.user_id
         and coalesce(new.body,'') = 'The buyer cancelled order ' || v_order.code || ' — the item is listed again.')
        or (v_order.seller_id = new.sender_id and v_order.buyer_id = new.user_id
         and coalesce(new.body,'') = 'The seller cancelled order ' || v_order.code || ' — the item is listed again.'))
    when 'Your parcel shipped' then
      v_order.seller_id = new.sender_id and v_order.buyer_id = new.user_id
      and v_order.status in ('shipped','delivered','released')
      and coalesce(new.body,'') = 'Order ' || v_order.code
        || ' is on its way — your delivery PIN is on the tracking page. You will need it when the parcel arrives.'
    when 'Parcel update' then
      v_order.seller_id = new.sender_id and v_order.buyer_id = new.user_id
      and exists (select 1 from public.shipping_checkpoints c
        where c.order_id = v_id and c.created_at > now() - interval '1 hour'
          and coalesce(new.body,'') = (case c.status
              when 'picked_up' then 'Picked up' when 'left_origin' then 'Left origin'
              when 'stopped' then 'Stopped on the way' when 'arrived_terminal' then 'Arrived at terminal'
              when 'out_for_delivery' then 'Out for delivery' when 'ready_for_pickup' then 'Ready for pickup'
              when 'delivered' then 'Delivered' else '' end)
            || case when coalesce(btrim(c.location),'') <> '' then ' — ' || btrim(c.location) else '' end)
    when 'Return opened' then
      v_order.buyer_id = new.sender_id
      and new.user_id in (v_order.buyer_id, v_order.seller_id)
      and coalesce(v_order.return_status,'') = 'opened'
      and coalesce(new.body,'') = 'A return was opened for order ' || v_order.code
        || ': ' || substring(coalesce(v_order.return_reason,'') from position(': ' in coalesce(v_order.return_reason,'')) + 2) || '.'
    when 'A problem was reported' then
      v_order.buyer_id = new.sender_id and v_order.seller_id = new.user_id
      and exists (select 1 from public.disputes d
        where d.order_id = v_id and d.status in ('open','under_review')
          and coalesce(new.body,'') = 'The buyer reported a problem with order ' || v_order.code
            || ' (' || d.category || ') — the money is frozen while the PulseMarket team reviews it.')
    when 'You got a rating' then
      v_order.buyer_id = new.sender_id and v_order.seller_id = new.user_id
      and exists (select 1 from public.ratings r
        where r.order_id = v_id and r.rater_id = new.sender_id and r.rated_id = new.user_id
          and coalesce(new.body,'') = 'The buyer of order ' || v_order.code || ' rated you '
            || r.stars || ' star' || case when r.stars = 1 then '' else 's' end || '.')
    else false end;
  if not coalesce(v_ok, false) then
    raise exception 'That notification does not match a real order event.';
  end if;
  return new;
end $$;
revoke all on function public.pm_m92_bind_order_notices2() from public, anon, authenticated;
drop trigger if exists pm_m92_bind_order_notices2 on public.notifications;
create trigger pm_m92_bind_order_notices2
  before insert on public.notifications
  for each row execute function public.pm_m92_bind_order_notices2();

commit;
