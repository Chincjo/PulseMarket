-- ===========================================================================
-- Milestone 39 — Morning deep check 2026-12-06 (fix).
--   Source: the morning deep check 2026-12-06. Every carried-forward
--   function was taken from its LATEST defining milestone file
--   (milestone-38.sql) with ONLY the marked lines changed
--   (verified by diff — see the build log): §1 M38 §2, §2 M38 §1,
--   §3 M38 §5. create or replace keeps the existing trigger
--   bindings everywhere except §3, where the trigger is re-created
--   exactly as in the source (same name, same timing).
--
--   §1 — insert_notification's release-branch regex gets its hyphen
--     back: M38 changed it to case-insensitive (~*) but dropped the
--     '-' from [0-9a-f-]{36}, so it matched NO real link — a UUID
--     is 36 characters including 4 hyphens. Every link-only release
--     notice would have been refused, the exact fix M38 claimed to
--     make. (M38 never ran, so no live notice was affected.) The
--     app always passes p_order_id, so only a direct-API caller
--     could hit it — but M38's own V2 could not pass as written.
--   §2 — pm_validate_dispute_insert now also requires the reporter
--     to BE the caller (reporter_id = auth.uid()): the M38 check
--     only compared reporter_id to the order's buyer, so a seller
--     could insert a dispute naming the buyer as reporter and — if
--     a fresh verified dispute video by the buyer exists — pass the
--     video check and freeze the order. The app always files as the
--     caller (fileDispute), so this cannot break a legit flow.
--   §3 — pm_validate_checkpoint_insert now also refuses an exact
--     repeat of the latest update (same status, location and note)
--     at ANY age: the M38 60s rule only catches fast repeats, so a
--     direct-API caller could re-send the same update after a
--     minute and fire the buyer a duplicate notification. Same rule
--     and same message as the app's addCheckpoint.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run ONLY this file, ONCE, in the Supabase SQL Editor, top
--      to bottom. (Correction, night deep check 2026-12-06: the
--      step 2 below used to say "run milestone-32.sql FIRST, then
--      … milestone-38.sql, then this file" — that chain is DEAD.
--      M31–M38 are all live now (M39 ran 2026-12-06 07:29 WAT);
--      following it today would re-run M38 after M40/M42 and
--      downgrade pm_validate_order_insert to the pre-grace version,
--      refusing every grace order — and re-running M33 after
--      M34/M36 would downgrade pm_validate_ledger_insert. Run
--      nothing before this file.)
--   3) NEVER re-run milestone-31.sql (already ran ONCE on
--      2026-12-01), and NEVER re-run milestone-7.sql or
--      milestone-10.sql … milestone-17.sql after later milestones
--      are live. NEVER re-run milestone-33.sql after milestone-34.sql
--      or milestone-36.sql have run (it would downgrade
--      pm_validate_ledger_insert). NEVER re-run milestone-38.sql
--      after milestone-40.sql or milestone-42.sql have run (it
--      would downgrade pm_validate_order_insert to the pre-grace
--      version). Re-running THIS file alone installs the same
--      three bodies again — none of them was redefined by M40–M43
--      — but NEVER re-run it after a later milestone redefines one
--      of its functions; check the latest milestone first. Run it
--      once and check the verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   The triggers below run as the SIGNED-IN user when called from
--   the app, but in the SQL Editor there is no signed-in user
--   (auth.uid() is null), so a raw test would skip every check.
--   For EVERY step below, act as a user first, in the SAME session,
--   with:
--     select set_config('request.jwt.claims',
--       '{"sub":"<user-uuid>","email":"<that-user-email>"}', false);
--   and reset it afterwards with:
--     select set_config('request.jwt.claims', '', false);
--   (Correction to the M38 header: its 'V3–V5 need no JWT' is
--   wrong — all three M38 triggers return NEW when auth.uid() is
--   null, so without the preamble V3/V4 pass vacuously and V5
--   fails outright. Use the preamble for M38's V3–V5 too.)
--   V1  Reporter must be the buyer AND the caller: as the SELLER
--         of a delivered held order, insert a dispute with
--         reporter_id = the seller AND email = the seller's own
--         sign-in email (the email check runs first, so any other
--         email gives 'Use the email address you signed in
--         with…' instead) — expect 'Only the buyer of this order
--         can report a problem with it.' Then the same insert
--         with reporter_id = the buyer (still signed in as the
--         seller) — expect 'The reporter must be the signed-in
--         user.' (The buyer filing the same report still passes
--         both checks and may still fail on the video check —
--         that is the other rules working.)
--   V2  Release link works, either case: as the buyer or seller of
--         a released order, call insert_notification(<own id>,
--         'release', 'Money released', '…', '/ORDER/<uuid>')
--         with NO p_order_id — expect a uuid back (before M39 it
--         raised 'A release notification needs a release that
--         already happened.'). Repeat with the lowercase link —
--         expect a uuid back too.
--   V3  Checkpoint exact repeat refused: on a shipped order,
--         insert a checkpoint (status, location, note), then
--         insert the IDENTICAL one again — expect 'That update is
--         already on the tracking page.' A same-status checkpoint
--         with a different location within the minute still gets
--         'Wait a moment before adding the same update again.',
--         and a different status still passes.
-- ===========================================================================
-- ===========================================================================
-- §1) M38 §2 — insert_notification(), carried forward from
--   supabase/milestone-38.sql §2 (the latest definition)
--   with ONE change, marked (M39) and verified by diff: the
--   release-branch link regex gets its hyphen back.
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

-- ===========================================================================
-- §2) M38 §1 — pm_validate_dispute_insert(), carried forward
--   from supabase/milestone-38.sql §1 (the latest definition)
--   with ONE change, marked (M39) and verified by diff: the
--   reporter must also be the caller (auth.uid()). The
--   trigger is not re-created here (create or replace keeps
--   the existing binding).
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
  -- (M38) The reporter must be the order's buyer. The app refuses
  -- anyone else in fileDispute, and only the buyer can ever satisfy
  -- the verified-video check below — but the trigger is the last
  -- line of defence and should state the rule itself, so a future
  -- evidence change cannot reopen it.
  if not exists (
    select 1 from public.orders
    where id = NEW.order_id
      and buyer_id = NEW.reporter_id
  ) then
    raise exception 'Only the buyer of this order can report a problem with it.';
  end if;
  -- (M39) The reporter must also BE the caller: the check above
  -- only compares reporter_id to the order's buyer, so a seller
  -- could insert a dispute naming the buyer as reporter and — if
  -- a fresh verified dispute video by the buyer exists — pass the
  -- video check below and freeze the order. The app always files
  -- as the caller (fileDispute), so requiring reporter =
  -- auth.uid() cannot break a legit flow.
  if NEW.reporter_id is distinct from auth.uid() then
    raise exception 'The reporter must be the signed-in user.';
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
-- §3) M38 §5 — pm_validate_checkpoint_insert(), carried
--   forward from supabase/milestone-38.sql §5 (the latest
--   definition) with ONE change, marked (M39) and verified
--   by diff: an exact repeat of the latest checkpoint is
--   refused at any age. The trigger is re-created, as
--   in M38.
-- ===========================================================================
create or replace function public.pm_validate_checkpoint_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_last_status text;
  v_last_location text;
  v_last_note text;
  v_last_at timestamptz;
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  select * into v_order from public.orders where id = NEW.order_id;
  if not found then
    raise exception 'That order does not exist.';
  end if;
  if v_order.status not in ('shipped', 'delivered') then
    raise exception 'Checkpoints start once the parcel has shipped.';
  end if;
  -- (M36) No checkpoints while the order is frozen: the parcel
  -- is not moving while a dispute is open, so a checkpoint
  -- would be a lie about where it is.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — checkpoints stop until the dispute is resolved.';
  end if;
  -- (M38) Same-status spam guard, on the server clock: the app's
  -- 60s throttle compares the device clock, so a fast clock
  -- bypasses it and each repeat fires the buyer a notification.
  -- Refuse a checkpoint with the same status as the latest one on
  -- this order when that one is under 60 seconds old — the same
  -- rule the app enforces, so no honest update is ever refused.
  select status, location, note, created_at into v_last_status, v_last_location, v_last_note, v_last_at
  from public.shipping_checkpoints
  where order_id = NEW.order_id
  order by created_at desc, id desc
  limit 1;
  -- (M39) Exact repeat, at any age: the app refuses an update
  -- identical to the latest one (same status, location and note)
  -- — the 60s rule below only catches fast repeats, so a
  -- direct-API caller could re-send the same update after a
  -- minute and fire the buyer a duplicate notification. (E2,
  -- night deep check 2026-12-06: the comparison is NOT identical
  -- to the app's after all — SQL coalesces null, blank and
  -- whitespace-only to '' on both sides, while the app compares a
  -- whitespace-only new value ('') against a stored blank (null)
  -- as different. The SQL check is slightly stricter: it can refuse
  -- a repeat the app would have allowed, which is fail-closed and
  -- cannot break a legit distinct update.)
  if v_last_status = NEW.status
    and coalesce(btrim(v_last_location), '') = coalesce(btrim(NEW.location), '')
    and coalesce(btrim(v_last_note), '') = coalesce(btrim(NEW.note), '') then
    raise exception 'That update is already on the tracking page.';
  end if;
  if v_last_status = NEW.status
    and v_last_at is not null
    and v_last_at > now() - interval '60 seconds' then
    raise exception 'Wait a moment before adding the same update again.';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_validate_checkpoint_insert_trg on public.shipping_checkpoints;
create trigger pm_validate_checkpoint_insert_trg
  before insert on public.shipping_checkpoints
  for each row execute function public.pm_validate_checkpoint_insert();

-- End of milestone-39.sql. Verify with V1–V3 in the header,
-- then record the run (date + who ran it) in the milestone log as usual.
