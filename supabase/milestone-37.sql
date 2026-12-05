-- ===========================================================================
-- Milestone 37 — Night deep check 2026-12-04 (fix).
--   Source: the night deep check 2026-12-04. Every carried-forward
--   function was taken from its LATEST defining milestone file
--   with ONLY the marked lines changed (verified by diff — see the
--   build log): §1 M36 §7, §2 M36 §21 (regenerated from the JS map
--   in src/lib/payments.js), §3 M36 §11. create or replace keeps
--   the existing trigger bindings everywhere (no trigger is
--   re-created here).
--
--   §1 — a dispute can no longer be filed on a CASH order. The app
--     already refuses these (Dispute.jsx gate + disputes.js
--     fileDispute), but the morning fix was only in the app: the
--     database trigger still accepted the insert, so a delivered
--     cash order could be disputed and frozen by a direct insert.
--     Cash is settled face to face — there is no held money to
--     freeze — so the trigger now refuses with a message that
--     points at the team email.
--   §2 — pm_shipping_fee() now compares states trimmed and
--     lowercased, matching the app (payments.js shippingZone).
--     Sellers type their region free-text at Sell and buyers type
--     the ship-to state free-text at Checkout, so 'ogun' / 'Lagos'
--     used to price as far (₦3,500) in the database while the app
--     priced the neighbour fee (₦2,500) — and a mixed-case pair
--     could even fail the order insert. The neighbour map itself
--     is unchanged (same 37 states, same 178 directed pairs,
--     verified against the JS map and M36 §21).
--   §3 — insert_notification() trims the link in the release
--     branch, matching the gate above it. The gate already checked
--     btrim(p_link), so a link with a stray space passed the gate
--     but failed this branch's regex — a release notice with a
--     padded link and no p_order_id was refused even though the
--     release had happened.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run supabase/milestone-32.sql FIRST (still unrun), then
--      supabase/milestone-33.sql, then supabase/milestone-34.sql,
--      then supabase/milestone-35.sql, then supabase/milestone-36.sql,
--      then this file ONCE, then supabase/milestone-38.sql ONCE
--      (morning deep check 2026-12-05), in the Supabase SQL Editor,
--      top to bottom.
--   3) NEVER re-run milestone-31.sql (already ran ONCE on
--      2026-12-01), and NEVER re-run milestone-7.sql or
--      milestone-10.sql … milestone-17.sql after later milestones
--      are live. NEVER re-run milestone-33.sql after milestone-34.sql
--      or milestone-36.sql have run (it would downgrade
--      pm_validate_ledger_insert). This file itself is idempotent
--      (create or replace — a re-run installs the same bodies
--      again), so a re-run is safe, but run it once and check the
--      verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   The triggers below run as the SIGNED-IN user when called from
--   the app, but in the SQL Editor there is no signed-in user
--   (auth.uid() is null), so a raw test would skip every check:
--   the dispute trigger returns NEW at once for a null caller,
--   and insert_notification refuses a link-only call. For V1
--   and V3, act as a user first, in the SAME session, with:
--     select set_config('request.jwt.claims',
--       '{"sub":"<user-uuid>","email":"<that-user-email>"}', false);
--   (auth.uid() reads the sub claim; auth.jwt()->>'email' reads
--   the email claim.) Reset it afterwards with:
--     select set_config('request.jwt.claims', '', false);
--   The same flaw is in milestone-36.sql's V8 — use the same
--   set_config line there. V2 needs no JWT (pm_shipping_fee
--   checks no caller).
--   V1  A dispute on a delivered cash order is refused — as the
--         BUYER of that order (set_config first, above):
--         insert into disputes (order_id, reporter_id, category,
--         explanation, email, status) values (<a delivered cash
--         order>, <its buyer>, 'Item not as described',
--         '<20+ chars>', '<buyer email>', 'open'); — expect
--         'Cash orders are settled face to face…'. A dispute on a
--         delivered non-cash order with a fresh verified video
--         still passes the trigger (it may still fail on the
--         video/email checks — that is the other rules working).
--   V2  Shipping fees ignore case and spaces:
--         select pm_shipping_fee('ogun', 'Lagos'),
--           pm_shipping_fee('OGUN', 'lagos'),
--           pm_shipping_fee(' ogun ', ' Lagos '),
--           pm_shipping_fee('Ogun', 'Ogun'),
--           pm_shipping_fee('Benue', 'Taraba'),
--           pm_shipping_fee('Oyo', 'Ondo'); — expect 2500, 2500,
--         2500, 1500, 2500, 3500. The 5-arg form needs no change
--         (M26 delegates to this 2-arg form).
--   V3  A release notice with a padded link works — as the buyer
--         or seller of a released order (set_config first, above),
--         with a released order's id, call
--         insert_notification(<seller or buyer>,
--         'release', 'Money released', '…', ' /order/<uuid> ')
--         with NO p_order_id — expect a uuid back (before M37 it
--         raised 'A release notification needs a release that
--         already happened.'). The stored link is trimmed.
-- ===========================================================================
-- ===========================================================================
-- §1) M9+m20+m24+m36 — pm_validate_dispute_insert(), carried forward
--   from supabase/milestone-36.sql §7 (the latest definition) with
--   ONE change, marked (M37) and verified by diff: a cash order
--   cannot be disputed (see the inline comment). The trigger is
--   not re-created here (M24 does not re-create it; create or
--   replace keeps the existing binding).
-- ===========================================================================
create or replace function public.pm_validate_dispute_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.status is distinct from 'open' then
    raise exception 'A new report always starts as open.';
  end if;
  if NEW.category not in (
    'Item not as described',
    'Item never arrived',
    'Item damaged',
    'Wrong item',
    'Seller unresponsive',
    'Payment problem',
    'Other'
  ) then
    raise exception 'Choose what went wrong from the list.';
  end if;
  if NEW.explanation is null
    or char_length(btrim(NEW.explanation)) < 20
    or char_length(btrim(NEW.explanation)) > 2000 then
    raise exception 'Explain what happened in at least 20 characters (under 2,000).';
  end if;
  if NEW.email is null
    or char_length(btrim(NEW.email)) > 120
    or btrim(NEW.email) !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then
    raise exception 'Enter a valid email address so the team can reach you.';
  end if;
  -- (M36) The contact email must be the reporter's own sign-in
  -- email (case-insensitive): a report filed with someone
  -- else's email would send the team's reply to a stranger.
  if lower(btrim(NEW.email)) <> lower(btrim(coalesce(auth.jwt() ->> 'email', ''))) then
    raise exception 'Use the email address you signed in with so the team can reach you.';
  end if;
  -- (M20) A report can only be filed on an order that has been paid,
  -- held, shipped or delivered. A 'reserved' order has no money in
  -- it — filing there only freezes an order the buyer should be free
  -- to cancel.
  if not exists (
    select 1 from public.orders
    where id = NEW.order_id
      and status in ('paid', 'held', 'shipped', 'delivered')
  ) then
    raise exception 'A report can only be filed on an order that has been paid, held, shipped or delivered.';
  end if;
  -- (M37) Cash orders are settled face to face — there is no held
  -- money to freeze, so there is nothing for a dispute to do. The
  -- app refuses these before the form (Dispute.jsx) and the lib
  -- refuses them too (disputes.js fileDispute); this is the
  -- database backstop, so a direct insert cannot freeze a
  -- delivered cash order.
  if exists (
    select 1 from public.orders
    where id = NEW.order_id
      and payment_method = 'cash'
  ) then
    raise exception 'Cash orders are settled face to face — there is no held money to freeze. Email pulsemarketsupport@gmail.com with the order code and the team will look into it.';
  end if;
  -- (Milestone 24) The video must be the REPORTER's: the old
  -- check accepted any verified dispute video on the order, so a
  -- report could ride on the other party's evidence.
  -- (M36) The video must be FRESH: recorded after the latest
  -- resolved dispute on this order (if any). A video from
  -- before the last resolution cannot be reused for a new
  -- report — the problem it shows was already dealt with.
  -- With no resolved dispute the max is NULL and any verified
  -- video by the reporter passes, exactly as before.
  if not exists (
    select 1 from public.evidence
    where order_id = NEW.order_id
      and kind = 'dispute'
      and verified = true
      and user_id = NEW.reporter_id
      and evidence.created_at > coalesce((
        select max(resolved_at) from public.disputes
        where order_id = NEW.order_id
      ), '-infinity'::timestamptz)
  ) then
    raise exception 'Add evidence first — record a short video of the problem in the app (dispute evidence, 10–20 seconds) before reporting it.';
  end if;
  return NEW;
end;
$$;
-- ===========================================================================
-- §2) Shipping neighbour map — pm_shipping_fee(p_seller_state,
--   p_ship_to_state), carried forward from supabase/milestone-36.sql
--   §21 (the latest definition) with ONLY the comparison
--   normalised, marked (M37) and verified by diff + pair check:
--   the same-state test and all 37 neighbour clauses now compare
--   lower(btrim(...)) on both sides with lowercased literals, so
--   'ogun', 'Ogun' and ' Ogun ' all price the same. The map itself
--   is unchanged: 37 states incl. FCT, 178 directed pairs,
--   identical to the NEIGHBOURING_STATES map in
--   src/lib/payments.js and to M36 §21. Fees are unchanged: same
--   state 1500, neighbouring 2500, far 3500. M26's 5-arg overload
--   delegates to this 2-arg form, so it needs no change.
-- ===========================================================================
create or replace function public.pm_shipping_fee(p_seller_state text, p_ship_to_state text)
returns integer
language sql
immutable
as $$
  select case
    when p_seller_state is null or p_ship_to_state is null
      or lower(btrim(p_seller_state)) = lower(btrim(p_ship_to_state)) then 1500
    when (lower(btrim(p_seller_state)) = 'abia' and lower(btrim(p_ship_to_state)) in ('anambra', 'imo', 'rivers', 'akwa ibom', 'ebonyi', 'cross river', 'enugu'))
      or (lower(btrim(p_seller_state)) = 'adamawa' and lower(btrim(p_ship_to_state)) in ('taraba', 'gombe', 'borno'))
      or (lower(btrim(p_seller_state)) = 'akwa ibom' and lower(btrim(p_ship_to_state)) in ('abia', 'cross river', 'rivers'))
      or (lower(btrim(p_seller_state)) = 'anambra' and lower(btrim(p_ship_to_state)) in ('enugu', 'imo', 'abia', 'delta', 'kogi', 'edo'))
      or (lower(btrim(p_seller_state)) = 'bauchi' and lower(btrim(p_ship_to_state)) in ('kano', 'jigawa', 'yobe', 'gombe', 'taraba', 'plateau', 'kaduna'))
      or (lower(btrim(p_seller_state)) = 'bayelsa' and lower(btrim(p_ship_to_state)) in ('rivers', 'delta'))
      or (lower(btrim(p_seller_state)) = 'benue' and lower(btrim(p_ship_to_state)) in ('nasarawa', 'taraba', 'cross river', 'ebonyi', 'enugu', 'kogi'))
      or (lower(btrim(p_seller_state)) = 'borno' and lower(btrim(p_ship_to_state)) in ('yobe', 'gombe', 'adamawa'))
      or (lower(btrim(p_seller_state)) = 'cross river' and lower(btrim(p_ship_to_state)) in ('benue', 'ebonyi', 'abia', 'akwa ibom'))
      or (lower(btrim(p_seller_state)) = 'delta' and lower(btrim(p_ship_to_state)) in ('edo', 'ondo', 'anambra', 'imo', 'rivers', 'bayelsa'))
      or (lower(btrim(p_seller_state)) = 'ebonyi' and lower(btrim(p_ship_to_state)) in ('enugu', 'abia', 'cross river', 'benue'))
      or (lower(btrim(p_seller_state)) = 'edo' and lower(btrim(p_ship_to_state)) in ('delta', 'ondo', 'kogi', 'anambra'))
      or (lower(btrim(p_seller_state)) = 'ekiti' and lower(btrim(p_ship_to_state)) in ('ondo', 'osun', 'kwara', 'kogi'))
      or (lower(btrim(p_seller_state)) = 'enugu' and lower(btrim(p_ship_to_state)) in ('anambra', 'ebonyi', 'benue', 'kogi', 'abia'))
      or (lower(btrim(p_seller_state)) = 'fct - abuja' and lower(btrim(p_ship_to_state)) in ('niger', 'kaduna', 'nasarawa', 'kogi'))
      or (lower(btrim(p_seller_state)) = 'gombe' and lower(btrim(p_ship_to_state)) in ('bauchi', 'yobe', 'borno', 'adamawa', 'taraba'))
      or (lower(btrim(p_seller_state)) = 'imo' and lower(btrim(p_ship_to_state)) in ('anambra', 'rivers', 'abia', 'delta'))
      or (lower(btrim(p_seller_state)) = 'jigawa' and lower(btrim(p_ship_to_state)) in ('kano', 'bauchi', 'yobe', 'katsina'))
      or (lower(btrim(p_seller_state)) = 'kaduna' and lower(btrim(p_ship_to_state)) in ('niger', 'katsina', 'kano', 'plateau', 'nasarawa', 'fct - abuja', 'zamfara', 'bauchi'))
      or (lower(btrim(p_seller_state)) = 'kano' and lower(btrim(p_ship_to_state)) in ('kaduna', 'katsina', 'jigawa', 'bauchi', 'plateau'))
      or (lower(btrim(p_seller_state)) = 'katsina' and lower(btrim(p_ship_to_state)) in ('kaduna', 'kano', 'jigawa', 'zamfara'))
      or (lower(btrim(p_seller_state)) = 'kebbi' and lower(btrim(p_ship_to_state)) in ('sokoto', 'zamfara', 'niger'))
      or (lower(btrim(p_seller_state)) = 'kogi' and lower(btrim(p_ship_to_state)) in ('niger', 'kwara', 'ekiti', 'ondo', 'edo', 'anambra', 'enugu', 'benue', 'nasarawa', 'fct - abuja'))
      or (lower(btrim(p_seller_state)) = 'kwara' and lower(btrim(p_ship_to_state)) in ('niger', 'kogi', 'ekiti', 'osun', 'oyo'))
      or (lower(btrim(p_seller_state)) = 'lagos' and lower(btrim(p_ship_to_state)) in ('ogun'))
      or (lower(btrim(p_seller_state)) = 'nasarawa' and lower(btrim(p_ship_to_state)) in ('kaduna', 'plateau', 'taraba', 'benue', 'kogi', 'fct - abuja', 'niger'))
      or (lower(btrim(p_seller_state)) = 'niger' and lower(btrim(p_ship_to_state)) in ('kwara', 'kogi', 'fct - abuja', 'kaduna', 'zamfara', 'kebbi', 'nasarawa', 'plateau'))
      or (lower(btrim(p_seller_state)) = 'ogun' and lower(btrim(p_ship_to_state)) in ('lagos', 'oyo', 'osun', 'ondo'))
      or (lower(btrim(p_seller_state)) = 'ondo' and lower(btrim(p_ship_to_state)) in ('edo', 'delta', 'ogun', 'osun', 'ekiti', 'kogi'))
      or (lower(btrim(p_seller_state)) = 'osun' and lower(btrim(p_ship_to_state)) in ('oyo', 'kwara', 'ekiti', 'ondo', 'ogun'))
      or (lower(btrim(p_seller_state)) = 'oyo' and lower(btrim(p_ship_to_state)) in ('kwara', 'osun', 'ogun'))
      or (lower(btrim(p_seller_state)) = 'plateau' and lower(btrim(p_ship_to_state)) in ('kaduna', 'kano', 'bauchi', 'taraba', 'nasarawa', 'niger'))
      or (lower(btrim(p_seller_state)) = 'rivers' and lower(btrim(p_ship_to_state)) in ('imo', 'abia', 'akwa ibom', 'delta', 'bayelsa'))
      or (lower(btrim(p_seller_state)) = 'sokoto' and lower(btrim(p_ship_to_state)) in ('zamfara', 'kebbi'))
      or (lower(btrim(p_seller_state)) = 'taraba' and lower(btrim(p_ship_to_state)) in ('adamawa', 'gombe', 'bauchi', 'plateau', 'nasarawa', 'benue'))
      or (lower(btrim(p_seller_state)) = 'yobe' and lower(btrim(p_ship_to_state)) in ('bauchi', 'gombe', 'borno', 'jigawa'))
      or (lower(btrim(p_seller_state)) = 'zamfara' and lower(btrim(p_ship_to_state)) in ('sokoto', 'katsina', 'kaduna', 'niger', 'kebbi'))
    then 2500
    else 3500
  end;
$$;
-- ===========================================================================
-- §3) m3+m20+m36 — insert_notification(), carried forward from
--   supabase/milestone-36.sql §11 (the latest definition) with ONE
--   change, marked (M37) and verified by diff: the release branch
--   now trims p_link before the /order/ regex and substring (see
--   the inline comment). The gate above already trims, so a padded
--   link used to pass the gate and fail here.
-- ===========================================================================
create or replace function public.insert_notification(
  p_user_id uuid,
  p_kind text,
  p_title text,
  p_body text default null,
  p_link text default null,
  p_order_id uuid default null,
  p_conversation_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_allowed boolean := false;
  v_kind_on boolean;
  v_link_order_id uuid;
  v_release_order_id uuid;
begin
  if p_user_id is null then
    raise exception 'notification needs a recipient';
  end if;
  if p_kind not in ('order', 'message', 'checkpoint', 'dispute', 'rating', 'boost', 'release', 'system') then
    raise exception 'unknown notification kind %', p_kind;
  end if;
  if p_title is null or btrim(p_title) = '' then
    raise exception 'notification needs a title';
  end if;
  if char_length(btrim(p_title)) > 200 then
    raise exception 'notification title too long';
  end if;
  if p_body is not null and char_length(p_body) > 500 then
    raise exception 'notification body too long';
  end if;
  if p_link is not null and char_length(p_link) > 500 then
    raise exception 'notification link too long';
  end if;

  -- (M36) Links stay in-app only. The Notifications page
  -- navigates to item.link, so an external URL stored here
  -- would be followed as if PulseMarket sent it. Only real
  -- app routes are allowed, with a strict UUID where the route
  -- takes one (case-insensitive hex, the same shape as the
  -- /order/ check below). The app only ever sends
  -- /order/<uuid>, /chat/<uuid> and /tracking/<uuid>
  -- (src/lib/notifications.js); /wallet, /dispute/<uuid> and
  -- /listing/<uuid> are real routes too, so they are allowed
  -- as well. Anything else — an external URL, a // host, a
  -- made-up path, a malformed UUID — is refused. With this
  -- check in place the release branch's
  -- substring(p_link from 8)::uuid cast can no longer fail on
  -- a bad link, so it needs no wrapping.
  if p_link is not null and btrim(p_link) <> '' then
    if btrim(p_link) ~* '^/(order|chat|tracking|dispute|listing)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      or btrim(p_link) ~* '^/chat$'
      or btrim(p_link) ~* '^/wallet$' then
      null;
    else
      raise exception 'A notification can only link to a page inside this app.';
    end if;
  end if;

  -- (M20 M-16) Fake 'system' / 'release' notices: only the team
  -- may send kind 'system'. kind 'release' may be sent by the
  -- team, or by a caller when the order already has a release
  -- leg — the app sends the release notice through notifyUser()
  -- AFTER release_order returns (src/lib/orders.js
  -- finishRelease), so the legs exist by then; auto-release
  -- writes its notices straight to the table and never calls
  -- this function, and release_order itself sends no
  -- notification at all. A matching leg is looked up from
  -- p_order_id first, else from a '/order/<uuid>' link.
  if p_kind = 'system' and not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can send a system notification.';
  end if;
  if p_kind = 'release' and not public.pm_is_owner() then
    -- (M37) Trim the link here too: the gate above checks
    -- btrim(p_link), so a link with a stray space passed the gate
    -- but failed this regex, and a release notice with a padded
    -- link and no p_order_id was refused even though the release
    -- had happened.
    if p_link is not null and btrim(p_link) ~ '^/order/[0-9a-fA-F-]{36}$' then
      v_link_order_id := substring(btrim(p_link) from 8)::uuid;
    end if;
    -- (Milestone 24) Both legs, not just the held one: a
    -- half-written release (held leg only) is not a completed
    -- release. And when both an order id and a link name an order,
    -- they must agree — silently preferring one used to let a
    -- notice about order A ride on order B's release.
    if p_order_id is not null and v_link_order_id is not null
      and p_order_id <> v_link_order_id then
      raise exception 'A release notification cannot name two different orders.';
    end if;
    v_release_order_id := coalesce(p_order_id, v_link_order_id);
    if v_release_order_id is null
      or not exists (
        select 1 from public.wallet_ledger
        where order_id = v_release_order_id
          and kind = 'release'
          and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = v_release_order_id
          and kind = 'release'
          and bucket = 'available'
      ) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
  end if;

  -- (Milestone 23) Fake 'dispute' notices: kind 'dispute' used to
  -- need no order state at all — any order/chat participant could
  -- send a 'dispute' notification with arbitrary title/body to the
  -- other party, and the D-2 prefs bypass below meant it landed
  -- even when the recipient turned dispute notices off. A buyer or
  -- seller could send "Your money is frozen" notices that are
  -- indistinguishable from real ones. A non-team caller must now
  -- point at an order with a genuinely open dispute or an open
  -- return. The team stays exempt (refund / resolve notices).
  -- Legit non-team sends, both checked: the buyer's "Return
  -- opened" notice (shipping.js openReturn, sent after the return
  -- opens) and any 'dispute' notice sent with an open dispute on
  -- the order. A notification with no order at all is refused.
  if p_kind = 'dispute' and not public.pm_is_owner() then
    if p_order_id is null
      or not exists (
        select 1 from public.orders o
        where o.id = p_order_id
          and (coalesce(o.return_status, '') = 'opened'
               or exists (
                 select 1 from public.disputes d
                 where d.order_id = o.id
                   and d.status in ('open', 'under_review')
               ))
      ) then
      raise exception 'A dispute notification needs an open dispute or an open return on that order.';
    end if;
  end if;

  -- (a) notifying yourself is always allowed.
  if auth.uid() = p_user_id then
    v_allowed := true;
  end if;

  -- (b) a participant of the order may notify ONLY the other party
  -- to that order — not any user they pick.
  if not v_allowed and p_order_id is not null then
    select exists (
      select 1 from public.orders
      where id = p_order_id
        and ((buyer_id = auth.uid() and seller_id = p_user_id)
             or (seller_id = auth.uid() and buyer_id = p_user_id))
    ) into v_allowed;
  end if;

  -- (c) a participant of the conversation may notify ONLY the other
  -- party to that conversation.
  if not v_allowed and p_conversation_id is not null then
    select exists (
      select 1 from public.conversations
      where id = p_conversation_id
        and ((buyer_id = auth.uid() and seller_id = p_user_id)
             or (seller_id = auth.uid() and buyer_id = p_user_id))
    ) into v_allowed;
  end if;

  -- (d) the PulseMarket team account may notify anyone.
  if not v_allowed and (auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com' then
    v_allowed := true;
  end if;

  if not v_allowed then
    raise exception 'not allowed to notify this user';
  end if;

  -- (M19) RECIPIENT'S PREFS ARE THE REAL GATE. If the recipient
  -- turned this kind off, the notification is silently dropped:
  -- return null, raise nothing, write nothing. No prefs row means
  -- everything on (defaults), so students who never touched
  -- Settings keep getting every notification, exactly as today.
  -- (M20 D-2) Two kinds bypass the gate: 'dispute' always (a
  -- student who switched dispute notices off still hears about a
  -- frozen order), and 'system' when the caller is the team.
  -- Every other kind keeps the gate exactly as before.
  if p_kind <> 'dispute'
    and not (p_kind = 'system' and public.pm_is_owner()) then
    select case p_kind
      when 'order' then order_enabled
      when 'message' then message_enabled
      when 'checkpoint' then checkpoint_enabled
      when 'dispute' then dispute_enabled
      when 'rating' then rating_enabled
      when 'boost' then boost_enabled
      when 'release' then release_enabled
      when 'system' then system_enabled
    end into v_kind_on
    from public.notification_prefs
    where user_id = p_user_id;

    if found and coalesce(v_kind_on, true) = false then
      return null;
    end if;
  end if;

  -- (e) rate limit: at most 120 notifications per caller per hour.
  if (select count(*) from public.notifications
      where sender_id = auth.uid()
        and created_at > now() - interval '1 hour') >= 120 then
    raise exception 'Too many notifications — try again later.';
  end if;

  insert into public.notifications (user_id, kind, title, body, link, sender_id)
  values (p_user_id, p_kind, btrim(p_title), nullif(btrim(coalesce(p_body, '')), ''), nullif(btrim(coalesce(p_link, '')), ''), auth.uid())
  returning id into v_id;

  return v_id;
end;
$$;
-- End of milestone-37.sql. Verify with V1–V3 in the header,
-- then record the run (date + who ran it) in the milestone log as usual.
