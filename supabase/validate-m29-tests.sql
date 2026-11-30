-- Functional tests for supabase/milestone-29.sql (§1–§3).
-- Run against the scratch pm29_test database AFTER the chain (3-4..28)
-- + validate-m29-fixtures.sql + milestone-29.sql x2.
-- Every test prints T29-n PASS or T29-n FAIL. Run with ON_ERROR_STOP off;
-- each test catches its own errors inside a DO block.
--
-- Fixture users (uuids):
--   seller29 aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa  student seller (UNIPORT)
--   buyer29  bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb  student buyer (UNIPORT)
--   team     44444444-4444-4444-4444-444444444444  pulsemarketsupport@gmail.com
-- Fixture listing a0000000-...001 (seller29, Nigeria/NGN, active) with a
-- delivered order b0000000-...001 (buyer29 bought it).
-- Fixture boost rows: c0000000-...001 paid+stamped on boost-less listing
-- ...002 (M29 §3 must CLEAR the stamp); c0000000-...002 paid+stamped on
-- boosted listing ...003 (must KEEP the stamp); c0000000-...003 unpaid
-- (must stay untouched).

\echo '--- M29 §1: non-seller branch locks country + currency ---'

-- T29-1: buyer smuggling a country change with a status flip must fail.
do $$
begin
  perform set_config('app.test_uid', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', false);
  perform set_config('app.test_email', 'buyer29@test.local', false);
  update public.listings set status = 'sold', country = 'Ghana'
    where id = 'a0000000-0000-0000-0000-000000000001';
  raise notice 'T29-1 FAIL: buyer country smuggle passed';
exception when others then
  if sqlerrm like '%Only the seller can edit this listing%' then
    raise notice 'T29-1 PASS: buyer country smuggle refused';
  else raise notice 'T29-1 FAIL: wrong error: %', sqlerrm; end if;
end $$;

-- T29-2: the same buyer flipping status to 'sold' WITHOUT a country
-- change must pass (delivered order, so 'sold' is their legal move).
do $$
declare v_status text;
begin
  perform set_config('app.test_uid', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', false);
  perform set_config('app.test_email', 'buyer29@test.local', false);
  update public.listings set status = 'sold'
    where id = 'a0000000-0000-0000-0000-000000000001';
  select status into v_status from public.listings where id = 'a0000000-0000-0000-0000-000000000001';
  if v_status = 'sold' then
    raise notice 'T29-2 PASS: buyer plain status flip to sold works';
  else raise notice 'T29-2 FAIL: status is % after flip', v_status; end if;
exception when others then raise notice 'T29-2 FAIL: %', sqlerrm;
end $$;

-- T29-3: the seller changing country (and currency) must fail.
do $$
begin
  perform set_config('app.test_uid', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', false);
  perform set_config('app.test_email', 'seller29@test.local', false);
  update public.listings set country = 'Ghana'
    where id = 'a0000000-0000-0000-0000-000000000004';
  raise notice 'T29-3 FAIL: seller country change passed';
exception when others then
  if sqlerrm like '%country, currency%' then
    raise notice 'T29-3 PASS: seller country change refused';
  else raise notice 'T29-3 FAIL: wrong error: %', sqlerrm; end if;
end $$;

do $$
begin
  perform set_config('app.test_uid', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', false);
  perform set_config('app.test_email', 'seller29@test.local', false);
  update public.listings set currency = 'USD'
    where id = 'a0000000-0000-0000-0000-000000000004';
  raise notice 'T29-3b FAIL: seller currency change passed';
exception when others then
  if sqlerrm like '%country, currency%' then
    raise notice 'T29-3b PASS: seller currency change refused';
  else raise notice 'T29-3b FAIL: wrong error: %', sqlerrm; end if;
end $$;

-- T29-4: the seller editing the title (ordinary edit) must pass.
do $$
declare v_title text;
begin
  perform set_config('app.test_uid', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', false);
  perform set_config('app.test_email', 'seller29@test.local', false);
  update public.listings set title = 'M29 seller edit listing (edited)'
    where id = 'a0000000-0000-0000-0000-000000000004';
  select title into v_title from public.listings where id = 'a0000000-0000-0000-0000-000000000004';
  if v_title = 'M29 seller edit listing (edited)' then
    raise notice 'T29-4 PASS: seller ordinary title edit works';
  else raise notice 'T29-4 FAIL: title is % after edit', v_title; end if;
exception when others then raise notice 'T29-4 FAIL: %', sqlerrm;
end $$;

-- T29-5: buyer smuggling a currency change with a status flip must fail.
-- (Listing is 'sold' after T29-2; the flip sets the same status, so only
-- the currency change is new — the immutable list must still refuse it.)
do $$
begin
  perform set_config('app.test_uid', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', false);
  perform set_config('app.test_email', 'buyer29@test.local', false);
  update public.listings set status = 'sold', currency = 'USD'
    where id = 'a0000000-0000-0000-0000-000000000001';
  raise notice 'T29-5 FAIL: buyer currency smuggle passed';
exception when others then
  if sqlerrm like '%Only the seller can edit this listing%' then
    raise notice 'T29-5 PASS: buyer currency smuggle refused';
  else raise notice 'T29-5 FAIL: wrong error: %', sqlerrm; end if;
end $$;

\echo '--- M29 §2: LYD rate 210, fees match the app ---'

-- T29-6: the seed rate is now 210.
do $$
declare v_rate numeric;
begin
  select ngn_per_unit into v_rate from public.currency_rates where currency = 'LYD';
  if v_rate = 210 then
    raise notice 'T29-6 PASS: LYD rate is 210';
  else raise notice 'T29-6 FAIL: LYD rate is %', v_rate; end if;
end $$;

-- T29-7: pm_fee_breakdown for 100 LYD held must equal the app's
-- feeBreakdown with rate 210, computed by hand: flat = max(1,
-- round(150/210)) = 1; threshold = max(1, round(5000/210)) = 24;
-- cap = max(1, ceil(2000/210)) = 10; secureFlat = max(1,
-- round(100/210)) = 1. Price 100 >= 24: service = min(round(5), 10)
-- = 5; secure = round(1.5) + 1 = 3.
do $$
declare r record;
begin
  select * into r from public.pm_fee_breakdown(100, 'held', 'LYD');
  if r.service_fee = 5 and r.secure_fee = 3 then
    raise notice 'T29-7 PASS: 100 LYD held fee is service 5 + secure 3';
  else raise notice 'T29-7 FAIL: 100 LYD held fee is service % + secure %', r.service_fee, r.secure_fee; end if;
end $$;

-- T29-8: below the threshold, 10 LYD held: service = flat 1;
-- secure = round(0.15) + 1 = 1.
do $$
declare r record;
begin
  select * into r from public.pm_fee_breakdown(10, 'held', 'LYD');
  if r.service_fee = 1 and r.secure_fee = 1 then
    raise notice 'T29-8 PASS: 10 LYD held fee is service 1 + secure 1';
  else raise notice 'T29-8 FAIL: 10 LYD held fee is service % + secure %', r.service_fee, r.secure_fee; end if;
end $$;

\echo '--- M29 §3: backfill correction ---'

-- T29-9: paid + stamped row on a boost-less listing: stamp cleared.
do $$
declare v_stamp timestamptz;
begin
  select boost_applied_at into v_stamp from public.boost_purchases where id = 'c0000000-0000-0000-0000-000000000001';
  if v_stamp is null then
    raise notice 'T29-9 PASS: stamp cleared on paid row with no boost trace';
  else raise notice 'T29-9 FAIL: stamp still set (%)', v_stamp; end if;
end $$;

-- T29-10: paid + stamped row on a boosted listing: stamp kept.
do $$
declare v_stamp timestamptz;
begin
  select boost_applied_at into v_stamp from public.boost_purchases where id = 'c0000000-0000-0000-0000-000000000002';
  if v_stamp is not null then
    raise notice 'T29-10 PASS: stamp kept on paid row with a boost trace';
  else raise notice 'T29-10 FAIL: stamp wrongly cleared on boosted row'; end if;
end $$;

-- T29-11: unpaid row untouched (still pending_payment, still unstamped).
do $$
declare v_status text; v_stamp timestamptz;
begin
  select status, boost_applied_at into v_status, v_stamp from public.boost_purchases where id = 'c0000000-0000-0000-0000-000000000003';
  if v_status = 'pending_payment' and v_stamp is null then
    raise notice 'T29-11 PASS: unpaid row untouched';
  else raise notice 'T29-11 FAIL: unpaid row is status % stamp %', v_status, v_stamp; end if;
end $$;

-- T29-12: the §3 post-check — no paid stamped row on a boost-less listing remains.
do $$
declare v_n integer;
begin
  select count(*) into v_n from public.boost_purchases bp
    join public.listings l on l.id = bp.listing_id
    where bp.status = 'paid' and bp.boost_applied_at is not null
      and l.boost_tier is null and l.boosted_until is null;
  if v_n = 0 then
    raise notice 'T29-12 PASS: post-check count is 0';
  else raise notice 'T29-12 FAIL: post-check count is %', v_n; end if;
end $$;
