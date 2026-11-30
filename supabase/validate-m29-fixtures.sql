-- Fixtures for supabase/milestone-29.sql validation.
-- Run AFTER the chain (3-4..28), BEFORE milestone-29.sql.
-- All seeding with auth.uid() NULL so the triggers step aside.
-- These fixtures simulate the state M29 must correct:
--   * a delivered order so the buyer may flip the listing to 'sold'
--     (the §1 status-flip path) but may NOT smuggle country/currency;
--   * paid boost rows the M27 §3 backfill stamped — one on a listing
--     with NO boost trace (never applied — M29 §3 must clear it) and
--     one on a listing WITH a boost trace (applied — M29 §3 must keep
--     it); plus an unpaid row that must stay untouched.
-- The boost_purchases apply triggers are disabled while seeding:
-- inserting a stamped paid row would otherwise make the trigger
-- refuse (stamp present) or apply a boost to the fixture listing.

select set_config('app.test_uid', '', false);
select set_config('app.test_email', '', false);

insert into auth.users (id, email) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'seller29@test.local'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'buyer29@test.local')
  on conflict (id) do nothing;

insert into public.verifications (user_id, university, student_id, student_email, invite_code, status, flagged) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'University of Port Harcourt', 'U2026/901', 'seller29@uniport.edu.ng', 'PM-S29SELL', 'approved', false),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'University of Port Harcourt', 'U2026/902', 'buyer29@uniport.edu.ng', 'PM-S29BUY', 'approved', false)
  on conflict (user_id) do nothing;

insert into public.listings (id, seller_id, title, description, price, condition, category, university, state, ships_to, delivery_methods, meetup_spot, photos, country, currency, status) values
  ('a0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'M29 test listing', 'M29 validation fixture listing for testing.', 5000, 'Good', 'Phones', 'University of Port Harcourt', 'Rivers', 'same_state', array['meetup'], 'University main gate', array['https://example.com/photo.jpg'], 'Nigeria', 'NGN', 'reserved'),
  ('a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'M29 boost-less listing', 'M29 validation fixture listing for testing.', 5000, 'Good', 'Phones', 'University of Port Harcourt', 'Rivers', 'same_state', array['meetup'], 'University main gate', array['https://example.com/photo.jpg'], 'Nigeria', 'NGN', 'active'),
  ('a0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'M29 boosted listing', 'M29 validation fixture listing for testing.', 5000, 'Good', 'Phones', 'University of Port Harcourt', 'Rivers', 'same_state', array['meetup'], 'University main gate', array['https://example.com/photo.jpg'], 'Nigeria', 'NGN', 'active'),
  ('a0000000-0000-0000-0000-000000000004', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'M29 seller edit listing', 'M29 validation fixture listing for testing.', 5000, 'Good', 'Phones', 'University of Port Harcourt', 'Rivers', 'same_state', array['meetup'], 'University main gate', array['https://example.com/photo.jpg'], 'Nigeria', 'NGN', 'active');

-- Delivered order on listing ...001 (buyer29 bought from seller29).
insert into public.orders (id, code, listing_id, buyer_id, seller_id, item_price, service_fee, secure_fee, shipping_fee, total, payment_method, delivery_method, status, currency, ship_to_country) values
  ('b0000000-0000-0000-0000-000000000001', 'PM-ORD-M29001', 'a0000000-0000-0000-0000-000000000001', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 5000, 250, 175, 0, 5425, 'held', 'meetup', 'delivered', 'NGN', 'Nigeria');

-- Listing ...003 carries a live boost (the trace of a genuinely applied purchase).
update public.listings
  set boost_tier = 500, boosted_until = now() + interval '24 hours'
  where id = 'a0000000-0000-0000-0000-000000000003';

-- Boost purchases: stamped paid rows as the M27 §3 backfill left them.
alter table public.boost_purchases disable trigger pm_apply_paid_boost_trg;
alter table public.boost_purchases disable trigger pm_apply_paid_boost_insert_trg;
insert into public.boost_purchases (id, listing_id, seller_id, tier, status, boost_applied_at) values
  ('c0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 500, 'paid', now()),
  ('c0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 500, 'paid', now()),
  ('c0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 500, 'pending_payment', null);
alter table public.boost_purchases enable trigger pm_apply_paid_boost_trg;
alter table public.boost_purchases enable trigger pm_apply_paid_boost_insert_trg;

\echo '--- M29 fixtures seeded ---'
select count(*) as m29_fixture_listings from public.listings where id in ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000004');
select count(*) as m29_fixture_boost_rows from public.boost_purchases where id in ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000002', 'c0000000-0000-0000-0000-000000000003');
