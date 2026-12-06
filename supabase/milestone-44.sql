-- ===========================================================================
-- Milestone 44 — Night deep check 2026-12-06 (fix): owner-email
--   normalisation. Gmail ignores dots in the local part, so
--   'pulse.market.support@gmail.com' is the SAME mailbox as
--   'pulsemarketsupport@gmail.com' — but the app and the database
--   both compared the raw string, so signing in with the dotted
--   spelling locked the owner out of every owner-only check (the
--   /admin gate, the team notification paths, the money helpers).
--   The app side is fixed in code (src/lib/payments.js
--   isOwnerEmail, same rule); this file fixes the database side.
--
--   THIS IS NOT THE PARKED M44 FEE REDESIGN. The fee redesign is
--   parked at Richard's correction 2026-12-06 (transport first,
--   Nigeria first, worldwide later — do NOT build it until
--   transport is sorted). The fee redesign takes the next free
--   number when it is built; this file only normalises the owner
--   email and must not be confused with it.
--
--   §0 — pm_normalize_email(p_email text), NEW: lowercase, trim;
--     for gmail.com / googlemail.com strip dots from the local part
--     and fold googlemail.com to gmail.com. Any other domain is
--     just lowercased and trimmed. A null email stays null.
--   §1 — pm_is_owner(), carried forward from milestone-14.sql
--     (its only definition) with ONLY the email comparison changed
--     (verified by diff — see the build log): the caller's email is
--     normalised before it is compared to the team mailbox.
--   §2 — insert_notification(), carried forward from
--     milestone-39.sql §1 (the latest definition) with ONLY the (d)
--     team-email check changed (verified by diff): the caller's
--     email is normalised before it is compared. The pm_is_owner()
--     calls elsewhere in this function need no change — they inherit
--     the fix through §1. No other direct email comparison exists
--     in this function (checked by grep before the build).
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to
--      bottom, AFTER milestone-43.sql is live (M43 ran
--      2026-12-06 15:11 WAT). M31–M43 are ALL live — NEVER re-run
--      any of them. NEVER re-run milestone-7.sql or
--      milestone-10.sql … milestone-17.sql after later milestones
--      are live. NEVER re-run milestone-33.sql after
--      milestone-34.sql or milestone-36.sql have run (it would
--      downgrade pm_validate_ledger_insert). NEVER re-run
--      milestone-38.sql after milestone-40.sql or
--      milestone-42.sql have run (it would downgrade
--      pm_validate_order_insert to the pre-grace version and refuse
--      every grace order). NEVER re-run milestone-40.sql after
--      milestone-42.sql ran, and NEVER re-run milestone-42.sql
--      after milestone-43.sql ran (it would downgrade
--      pm_fee_breakdown's foreign flat fee from $2 back to $1 and
--      refuse every foreign checkout). This file itself is
--      idempotent (create or replace — a re-run installs the same
--      bodies again), but NEVER re-run it after a later milestone
--      redefines one of its functions — check the latest milestone
--      first. Run it once and check the verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   The functions below read the caller's email from the JWT, so
--   a raw test without one proves nothing. For EVERY step below,
--   act as a user first, in the SAME session, with:
--     select set_config('request.jwt.claims',
--       '{"sub":"<user-uuid>","email":"<that-user-email>"}', false);
--   and reset it afterwards with:
--     select set_config('request.jwt.claims', '', false);
--   V1  pm_is_owner() matches every spelling of the team mailbox:
--         select public.pm_is_owner(); — expect true with the
--         JWT email 'pulsemarketsupport@gmail.com', and true
--         again with 'pulse.market.support@gmail.com', true again
--         with 'pulsemarketsupport@googlemail.com', and true again
--         with 'PULSEMarketSupport@GMAIL.COM'. Then with any
--         other email (for example a student address) — expect
--         false. (Before M44 the dotted and googlemail spellings
--         returned false.)
--   V2  The team check in insert_notification follows the same
--         rule: with the JWT email 'pulse.market.support@gmail.com'
--         (dotted team spelling, a non-participant caller),
--         call insert_notification(<a test user id>, 'order',
--         'Test', 'test', null, null, null) — expect a uuid back
--         (the team may notify anyone). Delete that test
--         notification afterwards. Then the same call with a
--         non-team JWT email and no order or conversation — expect
--         'not allowed to notify this user'.
--   V3  Nothing else changed: with the dotted team JWT email,
--         call insert_notification as a non-team user would for a
--         kind that needs an order (for example kind 'dispute'
--         with no order) — expect the same refusal as before
--         ('A dispute notification needs an open dispute or an
--         open return on that order.').
-- ===========================================================================
-- ===========================================================================
-- §0) NEW — pm_normalize_email(): one rule for both sides.
--   Gmail ignores dots in the local part of the address, and
--   googlemail.com is the same mailbox as gmail.com. The app
--   (src/lib/payments.js isOwnerEmail) applies exactly this rule;
--   the database must agree, or the owner is the team in the app
--   and a stranger in SQL. Any other domain is just lowercased
--   and trimmed — dots matter there, so they are kept.
-- ===========================================================================
create or replace function public.pm_normalize_email(p_email text)
returns text
language sql
immutable
as $$
  select case
    when p_email is null then null
    when split_part(lower(btrim(p_email)), '@', 2) in ('gmail.com', 'googlemail.com')
    then replace(split_part(lower(btrim(p_email)), '@', 1), '.', '') || '@gmail.com'
    else lower(btrim(p_email))
  end;
$$;

-- ===========================================================================
-- §1) M14 — pm_is_owner(), carried forward from
--   supabase/milestone-14.sql (its only definition)
--   with ONE change, marked (M44) and verified by diff:
--   the caller's email is normalised before comparison.
-- ===========================================================================
-- (M44) The comparison below is the only change in this
-- function: the caller's email is normalised first (see
-- §0), so the dotted spelling of the team mailbox matches.
create or replace function public.pm_is_owner()
returns boolean
language sql
stable
as $$
  select coalesce(public.pm_normalize_email(auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com', false);
$$;

-- ===========================================================================
-- §2) M39 §1 — insert_notification(), carried forward
--   from supabase/milestone-39.sql §1 (the latest
--   definition) with ONE change, marked (M44) and
--   verified by diff: the (d) team-email check
--   normalises the caller's email first.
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
    -- (M38) The regex is case-insensitive now, like the gate
    -- above: '/ORDER/<uuid>' passed the gate but the release
    -- branch could not read the order out of it, so a link-only
    -- release notice was refused even though the release had
    -- happened — the same class of bug §3 just fixed, for
    -- uppercase links. The app only ever sends lowercase links,
    -- so only a direct-API caller could hit it.
    -- (M39) The (M38) change dropped the hyphen from the class
    -- ([0-9a-f]{36} instead of [0-9a-f-]{36}), so the regex
    -- matched NO real link — a UUID is 36 characters including
    -- 4 hyphens. Every link-only release notice was refused, the
    -- exact fix §2 claimed to make (M38 was never run, so no
    -- live notice was affected). The hyphen is back; ~* still
    -- covers A–F.
    if p_link is not null and btrim(p_link) ~* '^/order/[0-9a-f-]{36}$' then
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
  -- (M44) The email is normalised first (see §0), so the
  -- dotted spelling of the team mailbox matches here too.
  -- The pm_is_owner() calls elsewhere in this function need
  -- no change — they inherit the fix through §1.
  if not v_allowed and public.pm_normalize_email(auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com' then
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

-- End of milestone-44.sql. Verify with V1–V3 in the header,
-- then record the run (date + who ran it) in the milestone log as usual.
