-- PulseMarket Milestone 61 — /admin Export user report (Richard, 2026-12-13).
-- Run ONCE, only on Richard's approval, AFTER milestone-60.sql
-- (references swap_offers + seller_plans from 59/60).
-- Owner-only RPCs: search a user, export their full record for a
-- police/court case or their own dispute. Nothing here is readable
-- by normal users: both functions refuse unless pm_is_owner().

create or replace function public.admin_search_users(p_query text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.pm_is_owner() then raise exception 'not allowed'; end if;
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

-- ===========================================================================
-- Fix 2 (Richard, 2026-12-13): delete the old test listing for good.
-- "TEST LISTING - DELETE ME" was kept for the two-account test; Richard
-- ordered it removed completely. The app already hides it in every feed
-- (src/lib/listings.js TEST_LISTING_ID); this removes the row itself.
-- ===========================================================================
delete from public.listings
where id = '7e7ba0ac-c895-41d7-896e-0a572e0b7a42';
