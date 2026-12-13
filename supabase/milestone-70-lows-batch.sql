-- =====================================================================
-- Milestone 70 BATCH — audit run-2, the 22 LOW findings.
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M69.
-- NEVER re-run M31-M69, M68 (replaced by M69) or pin-lock.sql.
--
-- §A Admin export/search: audit log + rate limit (M61 carried)
-- §B Boost direct insert must pass the same checks as the RPC
-- §C Conversation buyer is always the caller (M14 already fixed
--    the policy; this trigger is the backstop)
-- §D Listing insert: seller-debt gate + 20/day cap, server-side
-- §E Reporter cannot read disputes.resolution_note (column grant;
--    team reads it through admin_disputes RPC)
-- §F Handoff code is server-generated, unique, state-gated
-- §G Notifications: no direct insert, is_read-only update,
--    rate-limit lock, kind/title allowlist for non-team senders
-- §H Price-drop alerts server-side + save-count RPCs
-- §I Return cannot open after refund/release money moved
-- §J security_log: user_id forced, per-action authorisation
-- §K Checkpoints carry source (seller/team) for honest labelling
-- §L Swap-offer caps (expiry-on-accept already fixed in M65)
-- §M Trust ladder RPCs (released sales, distinct buyers)
-- §N Verifications: timestamps forced, photo distinctness by
--    canonical path + storage etag/size, duplicate warnings RPC
-- (App-side, no SQL: CSP in vercel.json; verification PII no
--  longer persisted in localStorage, src/lib/store.js; status
--  card shows real verification, src/lib/ideas.js.)
--
-- Already fixed before this batch, skipped/noted: conversation
-- buyer policy (M14), swap expired-accept + one-accept (M65),
-- agreed-price (M66), evidence duration (M67), PIN/mediums (M69).
--
-- Verify after running:
--   select proname from pg_proc where proname in
--     ('admin_disputes','listing_save_count','seller_trust',
--      'admin_duplicate_warnings','pm_guard_notification_insert');
--   -- expect 5 rows
--   select count(*) from pg_policies
--    where tablename = 'notifications' and cmd = 'INSERT';
--   -- expect 0 (RPC/trigger inserts only)
--   select has_column_privilege('authenticated',
--     'public.disputes', 'resolution_note', 'SELECT');
--   -- expect false
--   select count(*) from pg_indexes
--    where indexname = 'handoff_codes_code_unique_idx';
--   -- expect 1
-- =====================================================================

-- =====================================================================
-- §A) Admin export/search audit + rate limit. Both functions are
-- carried verbatim from milestone-61.sql (latest definition) with
-- ONLY the (M70) audit/rate blocks added.
-- =====================================================================
create table if not exists public.pm_admin_access_log (
  id bigint generated always as identity primary key,
  actor_id uuid,
  action text not null,
  target_user_id uuid,
  created_at timestamptz not null default now()
);
alter table public.pm_admin_access_log enable row level security;
revoke all on public.pm_admin_access_log from public, anon, authenticated;
create index if not exists pm_admin_access_log_idx
  on public.pm_admin_access_log (action, created_at desc);

create or replace function public.admin_search_users(p_query text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.pm_is_owner() then raise exception 'not allowed'; end if;
  -- (M70) Audit + cap: a stolen owner session cannot quietly
  -- scrape the user list. 60 searches/hour is far above real use.
  perform pg_advisory_xact_lock(hashtext('pm_admin_search'));
  if (select count(*) from public.pm_admin_access_log
      where action = 'search' and created_at > now() - interval '1 hour') >= 60 then
    raise exception 'Too many searches — try again later.';
  end if;
  insert into public.pm_admin_access_log (actor_id, action)
  values (auth.uid(), 'search');
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v from (
    select u.id, u.email, u.phone, u.created_at as joined_at,
           ver.full_name, ver.status as verification_status,
           ver.university, ver.student_id
    from auth.users u
    left join public.verifications ver on ver.user_id = u.id
    where coalesce(trim(p_query), '') = ''
       or u.email ilike '%' || trim(p_query) || '%'
       or u.id::text = trim(p_query)
       or ver.full_name ilike '%' || trim(p_query) || '%'
       or ver.student_id ilike '%' || trim(p_query) || '%'
    order by u.created_at desc limit 20
  ) t;
  return v;
end $$;

create or replace function public.export_user_report(p_user_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.pm_is_owner() then raise exception 'not allowed'; end if;
  -- (M70) Audit + cap: every bulk PII/chat export leaves a row
  -- naming who exported whom, max 10/hour.
  perform pg_advisory_xact_lock(hashtext('pm_admin_export'));
  if (select count(*) from public.pm_admin_access_log
      where action = 'export' and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'Too many exports — try again later.';
  end if;
  insert into public.pm_admin_access_log (actor_id, action, target_user_id)
  values (auth.uid(), 'export', p_user_id);
  select jsonb_build_object(
    'generated_at', now(),
    'profile', (select jsonb_build_object(
        'id', u.id, 'email', u.email, 'phone', u.phone,
        'joined_at', u.created_at, 'last_sign_in_at', u.last_sign_in_at,
        'verification', (select to_jsonb(ver) from public.verifications ver where ver.user_id = u.id))
      from auth.users u where u.id = p_user_id),
    'listings', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at desc)
      from (select * from public.listings where seller_id = p_user_id
            order by created_at desc limit 200) l), '[]'::jsonb),
    'orders_as_buyer', coalesce((select jsonb_agg(to_jsonb(o) - 'delivery_pin' - 'seller_code' order by o.created_at desc)
      from (select * from public.orders where buyer_id = p_user_id
            order by created_at desc limit 200) o), '[]'::jsonb),
    'orders_as_seller', coalesce((select jsonb_agg(to_jsonb(o) - 'delivery_pin' - 'seller_code' order by o.created_at desc)
      from (select * from public.orders where seller_id = p_user_id
            order by created_at desc limit 200) o), '[]'::jsonb),
    'swap_offers', coalesce((select jsonb_agg(to_jsonb(s) order by s.created_at desc)
      from (select s.* from public.swap_offers s
            join public.listings l on l.id = s.listing_id
            where s.offerer_id = p_user_id or l.seller_id = p_user_id
            order by s.created_at desc limit 200) s), '[]'::jsonb),
    'disputes', coalesce((select jsonb_agg(to_jsonb(d) order by d.created_at desc)
      from (select d.* from public.disputes d
            join public.orders o on o.id = d.order_id
            where o.buyer_id = p_user_id or o.seller_id = p_user_id
            order by d.created_at desc limit 200) d), '[]'::jsonb),
    'conversations', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc)
      from (select * from public.conversations
            where buyer_id = p_user_id or seller_id = p_user_id
            order by created_at desc limit 200) c), '[]'::jsonb),
    'messages', coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at)
      from (select m.* from public.messages m
            join public.conversations c on c.id = m.conversation_id
            where c.buyer_id = p_user_id or c.seller_id = p_user_id
            order by m.created_at desc limit 500) m), '[]'::jsonb),
    'notifications_count', (select count(*) from public.notifications where user_id = p_user_id),
    'boost_purchases', coalesce((select jsonb_agg(to_jsonb(b) order by b.created_at desc)
      from (select * from public.boost_purchases where seller_id = p_user_id
            order by created_at desc limit 200) b), '[]'::jsonb),
    'seller_plans', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at desc)
      from (select * from public.seller_plans where user_id = p_user_id
            order by created_at desc limit 200) p), '[]'::jsonb),
    'wallet_ledger', coalesce((select jsonb_agg(to_jsonb(w) order by w.created_at desc)
      from (select * from public.wallet_ledger where user_id = p_user_id
            order by created_at desc limit 200) w), '[]'::jsonb)
  ) into v;
  if v -> 'profile' is null then raise exception 'user not found'; end if;
  return v;
end $$;

revoke all on function public.admin_search_users(text) from public, anon;
revoke all on function public.export_user_report(uuid) from public, anon;
grant execute on function public.admin_search_users(text) to authenticated;
grant execute on function public.export_user_report(uuid) to authenticated;

-- =====================================================================
-- §B) Boost direct insert: same checks as purchase_boost (M60) —
-- own, active, unexpired, unboosted listing; flat 500 tier (the
-- legacy 1000 tier queued a 72h boost); pending only; honest
-- timestamps. Fires for the RPC too, which passes by construction.
-- =====================================================================
create or replace function public.pm_guard_boost_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare v public.listings%rowtype;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.seller_id <> auth.uid() or NEW.status <> 'pending_payment'
     or NEW.tier <> 500 or NEW.boost_applied_at is not null then
    raise exception 'A boost purchase starts pending, at the flat boost price, in your own name.';
  end if;
  select * into v from public.listings where id = NEW.listing_id;
  if not found or v.seller_id <> auth.uid() then
    raise exception 'Only the seller can boost this listing.';
  end if;
  if v.status <> 'active' or (v.expires_at is not null and v.expires_at <= now()) then
    raise exception 'Only a live, unexpired listing can be boosted — renew it first.';
  end if;
  if v.boosted_until is not null and v.boosted_until > now() then
    raise exception 'This listing is already boosted.';
  end if;
  if exists (select 1 from public.boost_purchases
             where listing_id = NEW.listing_id and status = 'pending_payment') then
    raise exception 'This listing already has a boost waiting for payment.';
  end if;
  NEW.created_at := now();
  NEW.updated_at := now();
  return NEW;
end $$;
drop trigger if exists pm_guard_boost_insert_trg on public.boost_purchases;
create trigger pm_guard_boost_insert_trg before insert on public.boost_purchases
  for each row execute function public.pm_guard_boost_insert();

-- =====================================================================
-- §C) Conversation buyer is the caller. The M14 insert policy
-- already requires auth.uid() = buyer_id (audit cited the M5
-- policy); this trigger keeps it true even if a policy changes.
-- =====================================================================
create or replace function public.pm_guard_conversation_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.buyer_id <> auth.uid() or NEW.seller_id = auth.uid() then
    raise exception 'You can only start a chat as the buyer, never naming someone else.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_conversation_insert_trg on public.conversations;
create trigger pm_guard_conversation_insert_trg before insert on public.conversations
  for each row execute function public.pm_guard_conversation_insert();

-- =====================================================================
-- §D) Listing insert: seller-debt gate (was app-only) + rate cap.
-- Debt math mirrors src/lib/shipping.js sellerDebtByCurrency:
-- per currency, sum(abs(debt)) - sum(repayment) > 0 means owed.
-- Cap: 20 new listings per seller per day (feed flood guard).
-- =====================================================================
create or replace function public.pm_guard_listing_insert_m70()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  perform pg_advisory_xact_lock(hashtext('pm_listing:' || auth.uid()::text));
  if exists (
    select 1 from public.wallet_ledger
    where user_id = auth.uid() and kind in ('debt', 'repayment')
    group by coalesce(currency, 'NGN')
    having sum(case when kind = 'debt' then abs(amount) else -amount end) > 0
  ) then
    raise exception 'You owe PulseMarket money from an earlier order — settle it with the team first, then list again.';
  end if;
  if (select count(*) from public.listings
      where seller_id = auth.uid()
        and created_at > now() - interval '1 day') >= 20 then
    raise exception 'Too many new listings today — try again tomorrow.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_listing_insert_m70_trg on public.listings;
create trigger pm_guard_listing_insert_m70_trg before insert on public.listings
  for each row execute function public.pm_guard_listing_insert_m70();

-- =====================================================================
-- §E) resolution_note is team-internal. Column-level grant: the
-- reporter (and everyone signed in) can select every disputes
-- column EXCEPT resolution_note. The team reads full rows through
-- admin_disputes() (owner-only). App updated to match: admin
-- fetches use the RPC, resolve returns explicit columns.
-- =====================================================================
revoke select on public.disputes from public, anon, authenticated;
grant select (id, ticket_id, order_id, reporter_id, category,
  explanation, email, status, created_at, resolved_at,
  resolution_outcome, agreement_accepted_at)
  on public.disputes to authenticated;

create or replace function public.admin_disputes(
  p_status text default null, p_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.pm_is_owner() then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(to_jsonb(d) order by d.created_at desc), '[]'::jsonb)
    into v
  from (select * from public.disputes
        where (p_id is null or id = p_id)
          and (p_status is null
               or (p_status = 'open' and status in ('open', 'under_review'))
               or status = p_status)
        order by created_at desc limit 5000) d;
  return v;
end $$;
revoke all on function public.admin_disputes(text, uuid) from public, anon;
grant execute on function public.admin_disputes(text, uuid) to authenticated;

-- =====================================================================
-- §F) Handoff code: server-generated (caller's value is replaced),
-- unique across orders, creation state-gated like the app
-- (seller, meetup, not frozen/locked/closed, money held unless
-- cash). App reads the stored code back after insert.
-- =====================================================================
-- One code, one order, ever. If old duplicates exist this index
-- fails loudly — resolve them by hand, never weaken the rule.
create unique index if not exists handoff_codes_code_unique_idx
  on public.handoff_codes (code);

create or replace function public.pm_guard_handoff_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v public.orders%rowtype;
  v_chars constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code text;
  i integer;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  select * into v from public.orders where id = NEW.order_id;
  if not found or v.seller_id <> auth.uid() then
    raise exception 'Only the seller can open the seller code for this order.';
  end if;
  if v.delivery_method <> 'meetup' then
    raise exception 'This handoff is only for meet-in-person orders.';
  end if;
  if v.frozen or coalesce(v.handoff_locked, false)
     or v.status in ('cancelled', 'refunded', 'released') then
    raise exception 'This handoff cannot be opened right now.';
  end if;
  if v.payment_method <> 'cash' and v.status <> 'held' then
    raise exception 'The money has not been held yet — the handoff code appears once the team confirms the transfer arrived.';
  end if;
  -- Server picks the code: PM- + 6 unambiguous chars, fresh random.
  loop
    v_code := 'PM-';
    for i in 1..6 loop
      v_code := v_code || substr(v_chars,
        1 + floor(random() * length(v_chars))::integer, 1);
    end loop;
    exit when not exists (
      select 1 from public.handoff_codes where code = v_code);
  end loop;
  NEW.code := v_code;
  NEW.created_at := now();
  return NEW;
end $$;
drop trigger if exists pm_guard_handoff_insert_trg on public.handoff_codes;
create trigger pm_guard_handoff_insert_trg before insert on public.handoff_codes
  for each row execute function public.pm_guard_handoff_insert();

-- =====================================================================
-- §G) Notifications.
-- 1. No direct insert policy: rows come only from
--    insert_notification() or server triggers (both definer).
--    A forged own-inbox "system" notice is now impossible.
-- 2. Update guard: a non-team user may only flip is_read.
-- 3. Insert guard: per-sender advisory lock makes the 120/hour
--    cap race-proof on every path (RPC, swap trigger, direct);
--    non-team senders may only use genuine kind/title pairs, so
--    synonym titles ("Funds secured") cannot impersonate team
--    notices. Server rows with sender_id null (auto-release,
--    expiry, price-drop) are genuine system events, exempt.
-- =====================================================================
drop policy if exists "Users insert their own notifications" on public.notifications;

create or replace function public.pm_guard_notification_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.id is distinct from OLD.id
     or NEW.user_id is distinct from OLD.user_id
     or NEW.kind is distinct from OLD.kind
     or NEW.title is distinct from OLD.title
     or NEW.body is distinct from OLD.body
     or NEW.link is distinct from OLD.link
     or NEW.sender_id is distinct from OLD.sender_id
     or NEW.created_at is distinct from OLD.created_at then
    raise exception 'A notification can only be marked read.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_notification_update_trg on public.notifications;
create trigger pm_guard_notification_update_trg before update on public.notifications
  for each row execute function public.pm_guard_notification_update();

create or replace function public.pm_guard_notification_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner()
     or NEW.sender_id is null or NEW.sender_id <> auth.uid() then
    return NEW;
  end if;
  perform pg_advisory_xact_lock(hashtext('pm_notify:' || auth.uid()::text));
  if (select count(*) from public.notifications
      where sender_id = auth.uid()
        and created_at > now() - interval '1 hour') >= 120 then
    raise exception 'Too many notifications — try again later.';
  end if;
  if (NEW.kind, NEW.title) not in (
    ('message', 'New message'), ('message', 'New offer'),
    ('message', 'Bargain price'), ('message', 'Offer accepted'),
    ('message', 'Offer declined'), ('message', 'Bargain confirmed'),
    ('message', 'Bargain declined'), ('message', 'Meetup planned'),
    ('message', 'Meetup cancelled'), ('message', 'New swap offer'),
    ('order', 'New order'),
    ('order', 'Buyer marked this order as paid'),
    ('order', 'Delivery confirmed'), ('order', 'Order cancelled'),
    ('order', 'Rider assigned'),
    ('order', 'Your handoff code is ready'),
    ('order', 'The seller''s handoff code is ready'),
    ('order', 'Shipping fee confirmed'),
    ('order', 'Delivery check — did your parcel arrive?'),
    ('checkpoint', 'Parcel update'),
    ('checkpoint', 'Your parcel shipped'),
    ('dispute', 'Return opened'),
    ('dispute', 'A problem was reported'),
    ('rating', 'You got a rating'),
    ('release', 'Money released')
  ) then
    raise exception 'That notification wording is not one the app sends.';
  end if;
  NEW.created_at := now();
  NEW.is_read := false;
  return NEW;
end $$;
drop trigger if exists pm_guard_notification_insert_trg on public.notifications;
create trigger pm_guard_notification_insert_trg before insert on public.notifications
  for each row execute function public.pm_guard_notification_insert();

-- =====================================================================
-- §H) Price-drop alerts + save counts, server-side. The seller
-- cannot read other people's watchlist rows, so the old app path
-- never fired. Now a price drop notifies savers directly
-- (respecting their system pref), and counts come from RPCs.
-- =====================================================================
create or replace function public.pm_notify_price_drop()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.price < OLD.price and NEW.status = 'active' then
    insert into public.notifications (user_id, kind, title, body, link)
    select w.user_id, 'system', 'Price drop on a saved item',
      NEW.title || ': ' || OLD.price::text || ' → ' || NEW.price::text
        || ' ' || coalesce(NEW.currency, 'NGN'),
      '/listing/' || NEW.id::text
    from public.watchlist w
    left join public.notification_prefs p on p.user_id = w.user_id
    where w.listing_id = NEW.id
      and w.user_id <> NEW.seller_id
      and coalesce(p.system_enabled, true)
    limit 500;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_notify_price_drop_trg on public.listings;
create trigger pm_notify_price_drop_trg after update of price on public.listings
  for each row execute function public.pm_notify_price_drop();

create or replace function public.listing_save_count(p_listing_id uuid)
returns integer language sql security definer set search_path = public as $$
  select count(*)::integer from public.watchlist
  where listing_id = p_listing_id;
$$;
create or replace function public.listing_save_counts(p_ids uuid[])
returns table (listing_id uuid, saves integer)
language sql security definer set search_path = public as $$
  select w.listing_id, count(*)::integer from public.watchlist w
  where w.listing_id = any (p_ids[1:100]) group by w.listing_id;
$$;
revoke all on function public.listing_save_count(uuid) from public;
revoke all on function public.listing_save_counts(uuid[]) from public;
grant execute on function public.listing_save_count(uuid) to anon, authenticated;
grant execute on function public.listing_save_counts(uuid[]) to anon, authenticated;

-- =====================================================================
-- §I) A return cannot open after refund/release money already
-- moved (app-only guard before; a direct update stranded the
-- order half-moved with no exit).
-- =====================================================================
create or replace function public.pm_guard_return_open()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if coalesce(NEW.return_status, '') = 'opened'
     and coalesce(OLD.return_status, '') <> 'opened'
     and exists (select 1 from public.wallet_ledger
                 where order_id = NEW.id
                   and kind in ('refund', 'release')) then
    raise exception 'This order was already refunded or released — the money has already moved. Email pulsemarketsupport@gmail.com with the order code.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_return_open_trg on public.orders;
create trigger pm_guard_return_open_trg before update on public.orders
  for each row execute function public.pm_guard_return_open();

-- =====================================================================
-- §J) security_log: user_id is always the caller, and each action
-- needs its real author + state. Team-only: dispute_resolved,
-- handoff_unlocked, seller_flagged/unflagged, partial_release,
-- shipping_fee_set, return_* splits, every *_notified marker
-- (M55 already guarded markers; this covers the rest).
-- Participant actions must match the order's real state.
-- =====================================================================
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
  else
    raise exception 'Only the PulseMarket team can log that action.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_security_log_trg on public.security_log;
create trigger pm_guard_security_log_trg before insert on public.security_log
  for each row execute function public.pm_guard_security_log();

-- =====================================================================
-- §K) Checkpoints say who reported them. Seller checkpoints are
-- labelled seller-reported in the app — never carrier-confirmed
-- until a real carrier feed exists. Tracking flow unchanged.
-- =====================================================================
alter table public.shipping_checkpoints
  add column if not exists source text not null default 'seller';
do $$ begin
  alter table public.shipping_checkpoints
    add constraint shipping_checkpoints_source_check
    check (source in ('seller', 'team', 'carrier'));
exception when duplicate_object then null; end $$;

create or replace function public.pm_stamp_checkpoint_source()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  NEW.source := case when public.pm_is_owner() then 'team' else 'seller' end;
  NEW.created_at := now();
  return NEW;
end $$;
drop trigger if exists pm_stamp_checkpoint_source_trg on public.shipping_checkpoints;
create trigger pm_stamp_checkpoint_source_trg before insert on public.shipping_checkpoints
  for each row execute function public.pm_stamp_checkpoint_source();

-- =====================================================================
-- §L) Swap-offer caps: 20 offers/day per offerer, at most 3
-- pending offers from one person on one item. (Accepting an
-- expired offer was already fixed in M65.)
-- =====================================================================
create or replace function public.pm_guard_swap_offer_caps()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  perform pg_advisory_xact_lock(hashtext('pm_swap:' || auth.uid()::text));
  if (select count(*) from public.swap_offers
      where offerer_id = auth.uid()
        and created_at > now() - interval '1 day') >= 20 then
    raise exception 'Too many swap offers today — try again tomorrow.';
  end if;
  if (select count(*) from public.swap_offers
      where offerer_id = auth.uid() and listing_id = NEW.listing_id
        and status = 'pending') >= 3 then
    raise exception 'You already have offers waiting on this item.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_swap_offer_caps_trg on public.swap_offers;
create trigger pm_guard_swap_offer_caps_trg before insert on public.swap_offers
  for each row execute function public.pm_guard_swap_offer_caps();

-- =====================================================================
-- §M) Trust ladder, server-counted: completed sales = released
-- orders, counted per DISTINCT buyer (wash sales to one alt
-- account count once; returned/refunded never released). Also
-- returns real verification so badges/cards stop guessing.
-- =====================================================================
create or replace function public.seller_trust(p_seller_id uuid)
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'verified', exists (select 1 from public.verifications
      where user_id = p_seller_id and status = 'approved'
        and coalesce(flagged, false) = false),
    'sales', (select count(distinct buyer_id) from public.orders
      where seller_id = p_seller_id and status = 'released'
        and buyer_id <> seller_id));
$$;
create or replace function public.seller_sales_counts(p_ids uuid[])
returns table (seller_id uuid, sales integer, verified boolean)
language sql security definer set search_path = public as $$
  select s.id,
    (select count(distinct o.buyer_id)::integer from public.orders o
     where o.seller_id = s.id and o.status = 'released'
       and o.buyer_id <> o.seller_id),
    exists (select 1 from public.verifications v
      where v.user_id = s.id and v.status = 'approved'
        and coalesce(v.flagged, false) = false)
  from unnest(p_ids[1:200]) as s(id);
$$;
revoke all on function public.seller_trust(uuid) from public;
revoke all on function public.seller_sales_counts(uuid[]) from public;
grant execute on function public.seller_trust(uuid) to anon, authenticated;
grant execute on function public.seller_sales_counts(uuid[]) to anon, authenticated;

-- =====================================================================
-- §N) Verifications.
-- 1. Timestamps: created_at/updated_at are server-stamped;
--    created_at never moves after insert (queue order is honest).
-- 2. Photo distinctness: canonical paths (query/fragment stripped)
--    must differ, and the two stored files must not be the same
--    bytes (same size AND same storage etag = same upload).
-- 3. Duplicate warnings for the team queue: same student ID /
--    student email / name+country on another account, especially
--    a flagged or rejected one (evasion check). Warning only —
--    the team still decides.
-- =====================================================================
create or replace function public.pm_guard_verification_m70()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_a text; v_b text;
  v_ma jsonb; v_mb jsonb;
begin
  if tg_op = 'INSERT' then
    NEW.created_at := now();
    NEW.updated_at := now();
  else
    NEW.created_at := OLD.created_at;
    if auth.uid() is not null then NEW.updated_at := now(); end if;
  end if;
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  -- Canonical path: strip any ?query / #fragment suffix tricks.
  v_a := split_part(split_part(coalesce(
    case when coalesce(NEW.account_type, 'student') = 'ordinary'
         then NEW.face_photo_url else NEW.id_front_url end, ''), '?', 1), '#', 1);
  v_b := split_part(split_part(coalesce(
    case when coalesce(NEW.account_type, 'student') = 'ordinary'
         then NEW.gov_id_front_url else NEW.id_back_url end, ''), '?', 1), '#', 1);
  if v_a <> '' and v_b <> '' then
    if v_a = v_b then
      raise exception 'The two verification photos must be different files.';
    end if;
    select metadata into v_ma from storage.objects
      where bucket_id = 'verification-ids' and name = v_a;
    select metadata into v_mb from storage.objects
      where bucket_id = 'verification-ids' and name = v_b;
    if v_ma is not null and v_mb is not null
       and coalesce(v_ma ->> 'size', '') <> ''
       and v_ma ->> 'size' = v_mb ->> 'size'
       and coalesce(v_ma ->> 'eTag', v_ma ->> 'etag', '') <> ''
       and coalesce(v_ma ->> 'eTag', v_ma ->> 'etag')
           = coalesce(v_mb ->> 'eTag', v_mb ->> 'etag') then
      raise exception 'The two verification photos are the same file — take two different photos.';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_verification_m70_trg on public.verifications;
create trigger pm_guard_verification_m70_trg
  before insert or update on public.verifications
  for each row execute function public.pm_guard_verification_m70();

create or replace function public.admin_duplicate_warnings()
returns table (user_id uuid, warning text)
language plpgsql security definer set search_path = public as $$
begin
  if not public.pm_is_owner() then raise exception 'not allowed'; end if;
  return query
  select p.user_id,
    'Possible duplicate: same ' ||
    case when o.student_id is not null and p.student_id is not null
           and lower(trim(o.student_id)) = lower(trim(p.student_id))
           and coalesce(o.university, '') = coalesce(p.university, '')
         then 'student ID'
         when o.student_email is not null and p.student_email is not null
           and lower(trim(o.student_email)) = lower(trim(p.student_email))
         then 'student email'
         else 'name and country' end ||
    ' as another account (' || o.status ||
    case when coalesce(o.flagged, false) then ', flagged' else '' end ||
    '). Check before approving.'
  from public.verifications p
  join public.verifications o on o.user_id <> p.user_id
  where p.status = 'pending review'
    and ((o.student_id is not null and p.student_id is not null
          and lower(trim(o.student_id)) = lower(trim(p.student_id))
          and coalesce(o.university, '') = coalesce(p.university, ''))
      or (o.student_email is not null and p.student_email is not null
          and lower(trim(o.student_email)) = lower(trim(p.student_email)))
      or (o.full_name is not null and p.full_name is not null
          and lower(trim(o.full_name)) = lower(trim(p.full_name))
          and coalesce(o.country, '') = coalesce(p.country, '')
          and (coalesce(o.flagged, false) or o.status = 'rejected')));
end $$;
revoke all on function public.admin_duplicate_warnings() from public, anon;
grant execute on function public.admin_duplicate_warnings() to authenticated;

-- End of milestone-70-lows-batch.sql
