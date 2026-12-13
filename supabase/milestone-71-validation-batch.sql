-- =====================================================================
-- Milestone 71 (PART A) — audit run-2 needs-validation items:
--   §A Owner privilege bound to a UID, not the JWT email claim
--      (jwt-email-claim-trusted-without-confirmed-email,
--       pm-normalize-email-multi-at-owner-bypass)
--   §B Shipping advance capped by partial releases already paid
--      (ledger.advance-after-partial-double-count, M62:522)
--   §C Country compared normalised in the shipping fee
--      (orders.shipping-country-case-free-shipping, M62:122)
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M70.
-- NEVER re-run M31-M70 or pin-lock.sql.
--
-- PRE-CHECK for §A (run this SELECT first, by itself):
--   select id, email, email_confirmed_at from auth.users
--    where public.pm_normalize_email(email)
--          = 'pulsemarketsupport@gmail.com';
--   -- Expect EXACTLY ONE row and email_confirmed_at NOT NULL.
--   -- Zero rows = the owner account does not exist yet / is not
--   -- confirmed: STOP, create + confirm it first, then run M71.
--   -- More than one confirmed row = STOP and review by hand.
--   -- (§A raises and binds nobody in both cases; if the runner
--   -- continues past the error, pm_is_owner() then returns false
--   -- for everyone — fail-closed, owner locked out until the
--   -- binding row is inserted from the SQL editor. That is why
--   -- the pre-check comes first.)
--
-- Verify after running:
--   select * from public.pm_owner_binding;            -- 1 row
--   select public.pm_normalize_email(
--     'pulsemarketsupport@gmail.com@evil.com');       -- null
--   select public.pm_normalize_email(
--     'PulseMarket.Support@googlemail.com');
--     -- pulsemarketsupport@gmail.com
--   select public.pm_shipping_fee(
--     'Rivers','Lagos','Nigeria',' nigeria ','NGN');  -- 3675, not 0
--   select public.pm_shipping_fee(
--     'Rivers','Lagos','Nigeria','Ghana','NGN');      -- 0 (intl)
--   -- Signed in as the owner: select public.pm_is_owner(); -- true
--   -- Signed in as anyone else:                       -- false
-- =====================================================================

-- =====================================================================
-- §A1) pm_normalize_email(): reject anything that is not exactly
-- one '@' with non-empty sides (M44 §0 carried, guard added).
-- The old body used split_part(email,'@',2) as the domain, so
-- 'pulsemarketsupport@gmail.com@evil.com' normalised to the owner
-- address. Whether GoTrue would ever issue a session for such an
-- address is unproven — the SQL must not rely on it. Returning
-- null makes every comparison against it false.
-- =====================================================================
create or replace function public.pm_normalize_email(p_email text)
returns text
language sql
immutable
as $$
  select case
    when p_email is null then null
    when (length(btrim(p_email)) - length(replace(btrim(p_email), '@', ''))) <> 1
      then null
    when split_part(lower(btrim(p_email)), '@', 1) = ''
      or split_part(lower(btrim(p_email)), '@', 2) = ''
      then null
    when split_part(lower(btrim(p_email)), '@', 2) in ('gmail.com', 'googlemail.com')
    then replace(split_part(lower(btrim(p_email)), '@', 1), '.', '') || '@gmail.com'
    else lower(btrim(p_email))
  end;
$$;

-- =====================================================================
-- §A2) Owner UID binding. pm_is_owner() used to trust the JWT
-- 'email' claim (M44 §1): anyone who could get a session whose
-- email normalises to the team mailbox — e.g. a dotted Gmail
-- variant registered while email confirmation was off — was the
-- team, with full admin/export/money rights. The fix binds the
-- privilege to ONE auth user id, looked up HERE, at run time,
-- from auth.users by confirmed normalised email. No first-claim
-- RPC: a claim endpoint would race exactly the attacker this
-- closes, and the SQL editor (postgres role) is already the
-- trusted path. After this runs, the email claim is irrelevant:
-- dotted variants, multi-@, email changes and confirmation
-- settings can neither grant nor revoke owner rights. Re-binding
-- (new owner account) is a deliberate SQL-editor update of this
-- one row.
-- =====================================================================
create table if not exists public.pm_owner_binding (
  id boolean primary key default true check (id),
  user_id uuid not null unique,
  bound_email text not null,
  bound_at timestamptz not null default now()
);
alter table public.pm_owner_binding enable row level security;
-- No policies: no API role can read or write the binding.
-- pm_is_owner() below is security definer so it can read it.
revoke all on public.pm_owner_binding from public, anon, authenticated;

do $$
declare
  v_ids uuid[];
  v_bound uuid;
begin
  select array_agg(u.id) into v_ids
    from auth.users u
   where public.pm_normalize_email(u.email)
         = 'pulsemarketsupport@gmail.com'
     and u.email_confirmed_at is not null
     and u.deleted_at is null;
  select user_id into v_bound from public.pm_owner_binding where id;

  if v_bound is not null then
    if v_ids is null or not (v_bound = any (v_ids)) then
      raise notice 'M71: owner already bound to %; confirmed-email lookup no longer matches it (email changed?). Keeping the existing binding.', v_bound;
    end if;
    return;
  end if;

  if coalesce(array_length(v_ids, 1), 0) <> 1 then
    raise exception 'M71 STOP: expected exactly 1 confirmed auth user for the owner email, found %. Create/confirm the owner account (or review duplicates), then re-run. Nobody was bound.', coalesce(array_length(v_ids, 1), 0);
  end if;

  insert into public.pm_owner_binding (id, user_id, bound_email)
  values (true, v_ids[1], 'pulsemarketsupport@gmail.com');
end $$;

-- =====================================================================
-- §A3) pm_is_owner(): UID only (M44 §1 replaced). security
-- definer so the RLS-locked binding table can be read; auth.uid()
-- still comes from the caller's JWT. Anon / service-role calls
-- (uid null) return false, exactly as the email version did.
-- =====================================================================
create or replace function public.pm_is_owner()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    auth.uid() is not null
    and exists (select 1 from public.pm_owner_binding b
                 where b.user_id = auth.uid()),
    false);
$$;
revoke execute on function public.pm_is_owner() from public;
grant execute on function public.pm_is_owner() to anon, authenticated;

-- =====================================================================
-- §A4) Sweep the places that compare the JWT email DIRECTLY
-- instead of calling pm_is_owner() — known: insert_notification
-- (latest M58, team-notify check) and any RLS policy still
-- carrying the pre-M44 literal. Rather than carrying ~350 lines
-- of insert_notification forward (downgrade risk), rewrite the
-- live definitions in place: only the exact comparison pattern
-- is replaced, everything else is the database's own deparsed
-- definition. Anything still containing the owner address after
-- the sweep is reported by NOTICE for hand review (message
-- strings mentioning the support inbox are expected and fine).
-- =====================================================================
do $$
declare
  r record;
  v_def text;
  v_new text;
  -- 'x <> owner' first, then the two '=' shapes (normalised, raw).
  v_pat_neq text := '(public\.)?pm_normalize_email\(\s*auth\.jwt\(\)\s*->>\s*''email''(::text)?\s*\)\s*<>\s*''pulsemarketsupport@gmail\.com''(::text)?'
                 || '|\(?\s*auth\.jwt\(\)\s*->>\s*''email''(::text)?\s*\)?\s*<>\s*''pulsemarketsupport@gmail\.com''(::text)?';
  v_pat_eq  text := '(public\.)?pm_normalize_email\(\s*auth\.jwt\(\)\s*->>\s*''email''(::text)?\s*\)\s*=\s*''pulsemarketsupport@gmail\.com''(::text)?'
                 || '|\(?\s*auth\.jwt\(\)\s*->>\s*''email''(::text)?\s*\)?\s*=\s*''pulsemarketsupport@gmail\.com''(::text)?';
begin
  -- Functions in public whose body mentions the owner address.
  for r in
    select p.oid, p.proname
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prosrc like '%pulsemarketsupport@gmail.com%'
       and p.proname not in ('pm_is_owner', 'pm_normalize_email')
  loop
    v_def := pg_get_functiondef(r.oid);
    v_new := regexp_replace(v_def, v_pat_neq, 'not public.pm_is_owner()', 'g');
    v_new := regexp_replace(v_new, v_pat_eq, 'public.pm_is_owner()', 'g');
    if v_new <> v_def then
      execute v_new;
      raise notice 'M71: rewrote direct owner-email check in function %', r.proname;
    else
      raise notice 'M71: function % mentions the owner email but no comparison pattern matched — review by hand (may be a message string)', r.proname;
    end if;
  end loop;

  -- RLS policies in public with the literal in USING/WITH CHECK.
  for r in
    select schemaname, tablename, policyname, qual, with_check
      from pg_policies
     where schemaname = 'public'
       and (qual like '%pulsemarketsupport@gmail.com%'
            or with_check like '%pulsemarketsupport@gmail.com%')
  loop
    v_new := 'alter policy ' || quote_ident(r.policyname)
          || ' on ' || quote_ident(r.schemaname) || '.' || quote_ident(r.tablename);
    if r.qual like '%pulsemarketsupport@gmail.com%' then
      v_new := v_new || ' using ('
        || regexp_replace(regexp_replace(r.qual, v_pat_neq, 'not public.pm_is_owner()', 'g'),
                          v_pat_eq, 'public.pm_is_owner()', 'g') || ')';
    end if;
    if r.with_check like '%pulsemarketsupport@gmail.com%' then
      v_new := v_new || ' with check ('
        || regexp_replace(regexp_replace(r.with_check, v_pat_neq, 'not public.pm_is_owner()', 'g'),
                          v_pat_eq, 'public.pm_is_owner()', 'g') || ')';
    end if;
    execute v_new;
    raise notice 'M71: rewrote direct owner-email check in policy % on %', r.policyname, r.tablename;
  end loop;
end $$;

-- =====================================================================
-- §B) Advance after a partial release cannot overpay.
-- The partial_release branch (M62) caps a partial at
-- item + carrier-base - advance - partials-so-far, but the
-- shipping_advance branch (M62:522) always pays exactly half the
-- carrier base and never looks at v_partial. Sequence: dispute
-- open -> team partial-releases (nearly) the whole payout ->
-- dispute closes -> seller claims the advance -> seller has
-- payout + half-base, held bucket goes negative, and the later
-- release prices the remainder at greatest(...,0) so nothing
-- claws it back. This guard caps the advance leg at what of the
-- payout is still unpaid. It refuses (rather than reducing) an
-- advance that no longer fits, because M62 requires the advance
-- to be exactly half the base — the seller loses nothing: the
-- unpaid remainder still arrives in the final release.
-- Partial counted as max(available sum, -held sum) so an
-- unpaired held partial leg cannot be spent twice either.
-- Separate zz trigger instead of carrying the whole M62 ledger
-- guard forward (same pattern as M69 §F). The order row lock
-- serialises against concurrent partial/advance inserts; the
-- M62 guard locks it too, re-locking in one txn is a no-op.
-- auth.uid() null (service role / SQL editor) mirrors M62.
-- =====================================================================
create or replace function public.pm_guard_advance_after_partial()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_partial integer := 0;
  v_remaining integer := 0;
begin
  if NEW.kind <> 'shipping_advance' or NEW.order_id is null
     or auth.uid() is null then
    return NEW;
  end if;
  select * into v_order from public.orders
   where id = NEW.order_id for update;
  if not found then
    return NEW; -- the M62 guard raises 'That order does not exist.'
  end if;
  select coalesce(sum(amount), 0) into v_advance
    from public.wallet_ledger
   where order_id = NEW.order_id
     and kind = 'shipping_advance' and bucket = 'available';
  select greatest(
           coalesce(sum(amount) filter (where bucket = 'available'), 0),
           coalesce(-sum(amount) filter (where bucket = 'held'), 0))
    into v_partial
    from public.wallet_ledger
   where order_id = NEW.order_id and kind = 'partial_release';
  v_remaining := greatest(
    v_order.item_price
    + (v_order.shipping_fee - coalesce(v_order.handling_fee, 0))
    - v_advance - v_partial, 0);
  if abs(NEW.amount) > v_remaining then
    raise exception 'A shipping advance cannot pay more than the seller is still owed after any partial release (still owed: %).', v_remaining;
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_guard_advance_after_partial()
  from public, anon, authenticated;
drop trigger if exists pm_zz_guard_advance_after_partial_trg
  on public.wallet_ledger;
create trigger pm_zz_guard_advance_after_partial_trg
  before insert on public.wallet_ledger
  for each row execute function public.pm_guard_advance_after_partial();

-- =====================================================================
-- §C) Country compared normalised (M62 §2, 5-arg base fee).
-- The old test was exact text: ship_to_country 'nigeria' (or
-- ' Nigeria ') is distinct from listing country 'Nigeria', so
-- the order priced as international = shipping 0, and the
-- order-insert guard (M42) accepted shipping_fee 0 because it
-- re-derives the fee with this same function. A direct-API buyer
-- got free domestic shipping unless the team repriced by hand.
-- Now both sides are trimmed, lowercased and inner whitespace
-- collapsed. Preserved on purpose: a NULL ship-to still means
-- the seller's country, and an EMPTY ship-to still prices 0
-- (unknown country = team confirms, as the app's shippingZone
-- treats ''), and a genuinely different country still prices 0.
-- pm_shipping_fee (5-arg) calls this and needs no change.
-- =====================================================================
create or replace function public.pm_shipping_base_fee(
  p_seller_state text, p_ship_to_state text,
  p_seller_country text, p_ship_to_country text, p_currency text
)
returns integer language sql stable as $$
  with norm as (
    select
      regexp_replace(lower(btrim(coalesce(
        nullif(btrim(p_seller_country), ''), 'Nigeria'))), '\s+', ' ', 'g')
        as seller_c,
      case
        when p_ship_to_country is null then null  -- filled below
        when btrim(p_ship_to_country) = '' then ''
        else regexp_replace(lower(btrim(p_ship_to_country)), '\s+', ' ', 'g')
      end as ship_c
  )
  select case
    when coalesce(ship_c, seller_c) is distinct from seller_c then 0
    else greatest(1, round(
      public.pm_shipping_base_fee(p_seller_state, p_ship_to_state)
      / public.pm_currency_rate(coalesce(p_currency, 'NGN')))::integer)
  end
  from norm;
$$;
revoke execute on function public.pm_shipping_base_fee(text, text, text, text, text) from public;
grant execute on function public.pm_shipping_base_fee(text, text, text, text, text) to authenticated;

-- End of milestone 71 part A.
-- =====================================================================
-- Milestone 71 (PART B) — Audit run-2 needs-validation fixes:
-- pg_cron sweeps. DO NOT RUN until Richard approves. Run ONCE.
-- NEVER re-run M31-M70 after this.
--
-- Source-only design (2026-12-13). Nothing here was run live.
--
-- What exists today (inspected):
--   * public.auto_release_overdue_orders() — latest body M62,
--     execute revoked from authenticated in M53 (M62's
--     create-or-replace preserves that ACL). No pg_cron schedule
--     exists in any milestone; release depends on a party opening
--     the app (App.jsx sign-in + hourly, src/lib/autoRelease.js).
--     M63's ledger guard still blocks release inside a restarted
--     48h rejected-return window, so cron cannot release early:
--     the per-order exception block skips and retries next hour.
--   * public.sweep_listing_expiry_warnings() — M60, granted to
--     authenticated, but returns 0 when auth.uid() is null, so a
--     cron call would silently do nothing. Fixed in §2.
--   * Reservation expiry — NO server function exists; app-only
--     (runReservationExpirySweep, own orders only). §3 adds the
--     server twin mirroring the app rules exactly.
--   * Swap-offer / bargain expiry need no sweep: read-time guards
--     (M65/M66) already refuse expired accepts.
--
-- NOT SQL (dashboard, Richard): Auth > Providers > Email —
-- enable "Secure password change" and "Require current password"
-- ONLY together with the SignIn.jsx reauth change described in
-- the M71 report (enabling first would break password reset for
-- signed-out recovery users if current_password is demanded).
-- =====================================================================

-- §1) pg_cron extension. On Supabase this may need enabling in
-- Dashboard > Database > Extensions first; the create below is
-- the documented SQL equivalent and is idempotent.
create extension if not exists pg_cron;


-- §2) Listing-expiry warnings: M60 body carried verbatim with
-- ONLY the auth.uid() guard removed (see mark inside), then
-- locked to cron-only like auto_release (M53 pattern). The app
-- call (src/lib/plans.js sweepExpiryWarnings) fails soft on the
-- resulting permission error and returns 0; cron is the runner.
create or replace function public.sweep_listing_expiry_warnings()
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record; v_threshold integer; v_id uuid; v_count integer := 0;
  v_when text; v_body text; v_system_on boolean;
begin
  -- (M71) The M60 guard `if auth.uid() is null then return 0`
  -- made pg_cron a no-op (cron has no auth user). Removed: the
  -- function is revoked from authenticated below, so only
  -- pg_cron / SQL Editor (auth.uid() null) can call it, and the
  -- unique (listing_id, threshold_days, expires_at) key keeps
  -- repeat runs harmless.
  for r in
    select l.id, l.seller_id, l.title, l.expires_at, u.email
      from public.listings l
      join auth.users u on u.id = l.seller_id
     where l.status = 'active'
       and l.expires_at is not null
       and l.expires_at > now()
       and l.expires_at <= now() + interval '7 days'
     order by l.expires_at asc
     limit 200
  loop
    v_threshold := case
      when r.expires_at <= now() + interval '1 day' then 1
      when r.expires_at <= now() + interval '3 days' then 3
      else 7 end;
    v_when := to_char(r.expires_at at time zone 'Africa/Lagos',
                      'DD Mon YYYY, HH12:MI AM');
    v_body := 'Your PulseMarket listing "' || left(coalesce(r.title, ''), 80)
      || '" expires on ' || v_when || ' ('
      || v_threshold || case when v_threshold = 1 then ' day' else ' days' end
      || ' left). Renew free for 30 more days from My listings, '
      || 'boost it for ₦500 (7 days at the top), or get a plan '
      || '(from ₦1,500) to keep it live longer with boosts included. '
      || 'Open PulseMarket > My listings to renew.';
    insert into public.listing_expiry_warnings
      (listing_id, seller_id, threshold_days, expires_at,
       email_to, email_subject, email_body)
    values (r.id, r.seller_id, v_threshold, r.expires_at, r.email,
            'Your PulseMarket listing expires in ' || v_threshold
              || case when v_threshold = 1 then ' day' else ' days' end
              || ': ' || left(coalesce(r.title, ''), 80),
            v_body)
    on conflict (listing_id, threshold_days, expires_at) do nothing
    returning id into v_id;
    if v_id is not null then
      v_count := v_count + 1;
      select system_enabled into v_system_on
        from public.notification_prefs where user_id = r.seller_id;
      if not found or coalesce(v_system_on, true) then
        insert into public.notifications (user_id, kind, title, body, link)
        values (r.seller_id, 'system',
                'Listing expires in ' || v_threshold
                  || case when v_threshold = 1 then ' day' else ' days' end,
                v_body, '/listing/' || r.id::text);
      end if;
    end if;
    v_id := null;
  end loop;
  return v_count;
end $$;
revoke execute on function public.sweep_listing_expiry_warnings() from public, anon, authenticated;


-- §3) Reservation expiry, server twin of runReservationExpirySweep
-- (src/lib/autoRelease.js:235) + cancelOrder's reserved rules
-- (src/lib/orders.js:2963). Same windows: held/other 48h, cash
-- 7 days. Skips frozen orders and any order whose meetup handoff
-- has started (cancelOrder refuses those for non-team; cash may
-- already have changed hands). One deliberate divergence: an
-- anomalous hold leg on a still-'reserved' order (hold legs are
-- only written at paid->held) is NOT auto-reversed by cron; the
-- order is skipped and logged for the team, instead of cron
-- writing refund legs unattended. Cron-only: revoked from
-- authenticated, so no user can invoke it against others' orders.
-- Order/listing update triggers pass auth.uid() null (cron) by
-- design (M64 pm_validate_order_update, M60 listing trigger);
-- every rule those triggers would enforce is restated here.
create or replace function public.expire_stale_reservations()
returns setof text
language plpgsql
security definer
set search_path = public
as $$
declare
  o record;
  v_is_cash boolean;
begin
  for o in
    select * from public.orders ord
    where ord.status = 'reserved'
      and not coalesce(ord.frozen, false)
      and ord.handoff_scanned_at is null
      and not coalesce(ord.buyer_confirmed, false)
      and not coalesce(ord.seller_confirmed, false)
      and ord.created_at <= now() - case
            when ord.payment_method = 'cash' then interval '7 days'
            else interval '48 hours' end
    order by ord.created_at asc
    for update skip locked
  loop
    begin
      v_is_cash := o.payment_method = 'cash';
      if exists (select 1 from public.wallet_ledger
                 where order_id = o.id and kind = 'hold'
                   and bucket = 'held') then
        insert into public.security_log (user_id, order_id, action, detail)
        values (null, o.id, 'reserved_order_expired',
                'Reserved order ' || o.code || ' is past its expiry window but carries a hold leg — NOT auto-cancelled. Team: check whether the buyer transferred off-app.');
        continue;
      end if;
      update public.orders
         set status = 'cancelled', updated_at = now()
       where id = o.id and status = 'reserved';
      if not found then continue; end if;
      update public.listings
         set status = 'active'
       where id = o.listing_id and status = 'reserved';
      insert into public.security_log (user_id, order_id, action, detail)
      values (null, o.id, 'reserved_order_expired',
              case when v_is_cash
                then 'Reserved order ' || o.code || ' expired after 7 days without the meetup happening and was cancelled.'
                else 'Reserved order ' || o.code || ' expired after 48 hours without payment and was cancelled. Check whether the buyer transferred off-app before treating it as unpaid.' end);
      -- Tell both parties (sender_id null = genuine system row,
      -- exempt from the M70 notification guard; prefs: order
      -- notices are not release/system, app cancel tells both too).
      insert into public.notifications (user_id, kind, title, body, link)
      values
        (o.buyer_id, 'order', 'Order cancelled',
         'Order ' || o.code || ' was cancelled because the reservation expired. The item is listed again.',
         '/order/' || o.id::text),
        (o.seller_id, 'order', 'Order cancelled',
         'Order ' || o.code || ' was cancelled because the reservation expired. The item is listed again.',
         '/order/' || o.id::text);
      return next o.code;
    exception when others then
      raise notice 'Reservation expiry skipped order %: %', o.code, sqlerrm;
    end;
  end loop;
  return;
end;
$$;
revoke execute on function public.expire_stale_reservations() from public, anon, authenticated;


-- §4) Schedules. cron.schedule(name, ...) upserts by job name on
-- Supabase pg_cron, so re-running this file replaces, never
-- duplicates. Times are UTC (pg_cron server time); offsets avoid
-- the top-of-hour pile-up and the app's hourly sweep.
--   auto-release: hourly at :07 (48h money window; hourly is the
--     cadence M10 designed for).
--   reservation expiry: hourly at :17.
--   listing-expiry warnings: daily 06:23 UTC = 07:23 WAT, so the
--     7/3/1-day warning lands in the morning; thresholds are
--     day-granular, hourly would add nothing.
select cron.schedule('pm-auto-release', '7 * * * *',
  $$select public.auto_release_overdue_orders()$$);
select cron.schedule('pm-reservation-expiry', '17 * * * *',
  $$select public.expire_stale_reservations()$$);
select cron.schedule('pm-listing-expiry-warnings', '23 6 * * *',
  $$select public.sweep_listing_expiry_warnings()$$);

-- Verify after running (read-only):
--   select jobname, schedule, active from cron.job
--    where jobname like 'pm-%';
--   select * from cron.job_run_details
--    order by start_time desc limit 10;  -- after the first hour
-- Rollback (per job): select cron.unschedule('pm-auto-release');
-- App-side sweeps stay as harmless backup: every path is
-- idempotent (release legs checked, unique warning key,
-- reserved->cancelled only once).

-- End of milestone-71 part B (SQL sections only; SignIn.jsx app
-- changes are described in the M71 report, not in this file).
