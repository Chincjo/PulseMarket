-- ===========================================================================
-- Milestone 36 — Morning SQL audit 2026-12-04 (fix).
--   Source: the SQL audit findings (1 critical C1, 11 major M1–M11,
--   25 minor m1–m25) plus two follow-ups: the handoff-lock
--   confirmation gap (confirmHandoff never checked handoff_locked)
--   and the full 36-state + FCT shipping neighbour map. Every
--   carried-forward function was taken from its LATEST defining
--   milestone file with ONLY the marked lines changed (verified by
--   diff — see the build log): §1 M22, §5 M23, §6 M26, §7 M24,
--   §8 M34, §11 M24, §12 M33, §13 M28, §14 M35, §16 M35,
--   §17 M16, §18 M25, §21 M15. Triggers are re-created only where
--   the source file re-created them; create or replace keeps the
--   existing binding everywhere else.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run supabase/milestone-32.sql FIRST (still unrun), then
--      supabase/milestone-33.sql, then supabase/milestone-34.sql,
--      then supabase/milestone-35.sql, then this file ONCE in the
--      Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-31.sql (already ran ONCE on
--      2026-12-01), and NEVER re-run milestone-7.sql or
--      milestone-10.sql … milestone-17.sql after later milestones
--      are live. This file itself is idempotent (create or replace
--      / drop if exists / guarded DO blocks — a re-run installs the
--      same bodies again), so a re-run is safe, but run it once
--      and check the verification steps.
--
-- NOT IN THIS FILE (needs Richard's decision first):
--   M10 — team delivery exit for ghosted held-meetup / cash orders.
--   §2 is step 1 of 2 only: orders.delivery_pin is NOT dropped here
--   and the app still reads/writes it until the follow-up switch.
--
-- CHECKED, NO CHANGE NEEDED:
--   m12 — M25 backfilled account_type NOT NULL DEFAULT 'student',
--   so the M35 NULL premise was wrong; nothing to fix.
--   m13 — the seller self-withdrawal allowance in the ledger
--   trigger is unreachable because RLS blocks it first.
--   m18 — review_verification() M35 §3 ALREADY verifies the selfie
--   file exists in storage.objects for the ordinary branch (the
--   student branch checks both ID photos the same way); the
--   function is not re-emitted with zero changes.
--   M6 insert — pm_validate_pickup_insert() (M28) already lists
--   all 9 meetup spots; only the update trigger needed the fix (§5).
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1  §0 guard passed (the file ran past §0 without an exception).
--   V2  auto_release_overdue_orders carries the hold-leg gate and
--         the disputes check:
--         select pg_get_functiondef(oid) from pg_proc where
--         proname = 'auto_release_overdue_orders'; — expect
--         'no hold leg for the order total' and 'under_review'.
--         An overdue delivered order with no hold leg is skipped
--         (notice + security_log 'release_blocked'), not released.
--   V3  delivery_pins exists and verify_delivery_pin works:
--         select verify_delivery_pin(<order>, '000000'); — expect
--         false (no PIN row yet). orders.delivery_pin is untouched.
--   V4  security_log whitelist has 11 actions:
--         select pg_get_constraintdef(oid) from pg_constraint
--         where conname = 'security_log_action_whitelist'; —
--         expect 'paid_order_cancelled' and 'reserved_order_expired'.
--   V5  Boost insert policy requires the caller's own listing:
--         select pg_get_expr(polqual, polrelid) from pg_policy
--         where polname = 'Sellers insert their own boost purchases';
--         — expect the listings EXISTS check.
--   V6  A pickup re-plan at 'Police station' passes; the 9-spot
--         list is in pm_validate_pickup_update():
--         select pg_get_functiondef(oid) from pg_proc where
--         proname = 'pm_validate_pickup_update'; — expect
--         'Busy public place (daytime only)'.
--   V7  A new order carrying waybill_number is refused:
--         insert into orders (...) with waybill_number set must
--         raise 'cannot already carry handoff, shipping or payment
--         history'.
--   V8  A dispute filed with an old video (before the latest
--         resolved_at) is refused; one with the sign-in email
--         mismatched is refused.
--   V9  A shipping_advance leg with a return open is refused; a
--         leg naming the wrong currency for its order is refused.
--         (A leg with no currency still passes and is filled in.)
--   V10 verifications_status_check exists NOT VALID; run
--         select distinct status from public.verifications; — expect
--         only 'pending review', 'approved', 'rejected' — then
--         alter table public.verifications validate constraint
--         verifications_status_check;
--   V11 pickup_tickets_order_id_fk exists NOT VALID; run
--         select count(*) from public.pickup_tickets pt left join
--         public.orders o on o.id = pt.order_id where pt.order_id
--         is not null and o.id is null; — expect 0 — then
--         alter table public.pickup_tickets validate constraint
--         pickup_tickets_order_id_fk;
--   V12 insert_notification refuses an external link:
--         select insert_notification(<uid>, 'order', 't', 'b',
--         'https://example.com/x'); — must raise 'can only link
--         to a page inside this app'. A '/order/<uuid>' link still
--         passes.
--   V13 A refunded order's agreed price clears only for its own
--         buyer (other buyers' agreed prices on the same listing
--         survive).
--   V14 Resolving a return with refund legs priced for the other
--         fault is refused; a team refund while a return is open
--         is refused (unless it IS the resolving update); a return
--         cannot be opened on a cash or meetup order; confirming
--         a handoff while handoff_locked is refused (team unlock
--         still works).
--   V15 A second identical withdrawal within 10 minutes is refused
--         even when the note differs only by case/spacing.
--   V16 wallet_ledger rows always land with created_at = now():
--         insert a row with an old created_at and read it back.
--   V17 respond_offer: a stranger answering an offer gets the
--         participant error, not the stale-offer error; an 8-day-old
--         offer still cannot be accepted; a fresh one still can.
--   V18 A checkpoint on a frozen order is refused.
--   V19 resubmit_verification with the same two photo URLs is
--         refused.
--   V20 An 11th evidence file of one kind for one order is refused
--         (even from two concurrent uploads).
--   V21 pickup_tickets_one_scheduled_norm_idx exists (or the §20
--         notice named the duplicates to clean up first):
--         select indexname from pg_indexes where tablename =
--         'pickup_tickets'; — 'Police station' vs 'police station'
--         cannot double-book.
--   V22 pm_shipping_fee('Oyo', 'Ondo') = 3500 (no longer
--         neighbours); pm_shipping_fee('Cross River', 'Abia') =
--         2500; pm_shipping_fee('Lagos', 'Ogun') = 2500;
--         pm_shipping_fee('Kaduna', 'Bauchi') = 2500;
--         pm_shipping_fee('Kano', 'Plateau') = 2500.
-- ===========================================================================

-- ===========================================================================
-- §0) C1 — Regression-detector guard. Runs FIRST: if any of these
--   checks fails the whole file stops here, before any function is
--   replaced. Each check asserts a fix from an earlier milestone is
--   still present in the LIVE database — a re-run of an old file, or
--   a restore from an old backup, must never silently re-install a
--   version of these functions that pre-dates the fix.
--     (a) auto_release_overdue_orders() still carries the frozen
--         guard (M12/M22: 'coalesce(ord.frozen, false)' in the
--         definition — the bare word 'frozen' is not enough: it
--         could survive in a comment after the guard itself was
--         dropped).
--     (b) insert_notification() still carries the other-party check
--         (the caller may notify only the other party to the order).
--     (c) The "Anyone reads evidence media" policy no longer exists
--         anywhere (it used to let anyone read evidence media).
-- ===========================================================================
do $$
declare
  v_def text;
begin
  select pg_get_functiondef(oid) into v_def
  from pg_proc
  where proname = 'auto_release_overdue_orders'
    and pronamespace = 'public'::regnamespace;
  if v_def is null or position('coalesce(ord.frozen' in v_def) = 0 then
    raise exception 'M36 regression guard: auto_release_overdue_orders() has lost the frozen guard — restore the live definition before running this file.';
  end if;

  select pg_get_functiondef(oid) into v_def
  from pg_proc
  where proname = 'insert_notification'
    and pronamespace = 'public'::regnamespace;
  if v_def is null
    or position('buyer_id = auth.uid() and seller_id = p_user_id' in v_def) = 0 then
    raise exception 'M36 regression guard: insert_notification() has lost the other-party check — restore the live definition before running this file.';
  end if;

  if exists (select 1 from pg_policies where policyname = 'Anyone reads evidence media') then
    raise exception 'M36 regression guard: policy "Anyone reads evidence media" still exists — remove it before running this file.';
  end if;
end $$;

-- ===========================================================================
-- §1) M1+M3 — auto_release_overdue_orders(), carried forward from
--   supabase/milestone-22.sql §1 (the latest definition; M33/M34
--   only mention it in comments) with THREE changes, all marked
--   (M36) below and verified by diff (see the build log):
--     (a) The overdue-order query now also refuses an order with an
--         open / under-review dispute, even when frozen is false.
--     (b) Before any release leg is written, a hold leg must exist
--         (kind 'hold', bucket 'held', amount = order total). If
--         it is missing the order is skipped with a NOTICE and a
--         security_log row ('release_blocked'), and the batch
--         carries on — the per-order exception block is untouched.
--     (c) Both release legs now set created_by to NULL: the buyer
--         did not create an auto-release (no user did — pg_cron
--         did), so stamping the buyer as the creator was wrong.
--   Idempotent: create or replace — a re-run installs the same body.
--   The revoke/grant lines are the M22 ones, unchanged.
-- ===========================================================================
create or replace function public.auto_release_overdue_orders()
returns setof text
language plpgsql
security definer
set search_path = public
as $$
declare
  o record;
  v_advance integer;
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

    v_held_out := greatest(o.total - v_advance, 0);
    v_release_in := greatest(o.item_price + o.shipping_fee - v_advance, 0);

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
revoke execute on function public.auto_release_overdue_orders() from public;
grant execute on function public.auto_release_overdue_orders() to authenticated;

-- ===========================================================================
-- §2) M2 — Delivery PINs move off the orders row, step 1 of 2.
--   NEW table public.delivery_pins: one PIN per order (order_id is
--   the primary key and the foreign key to orders). Only the
--   order's buyer and the team may read it; the seller already
--   knows the PIN they set, so they are deliberately NOT in the
--   read policy. NEW RPC verify_delivery_pin(p_order_id, p_pin)
--   returns true/false (never raises on a wrong PIN, like
--   verify_seller_code) and may only be called by the buyer or
--   the team.
--   STEP 1 OF 2: this file does NOT drop orders.delivery_pin and
--   does NOT change what the app reads or writes. The app switch
--   (stop writing/reading orders.delivery_pin, use this table and
--   RPC instead) is follow-up work AFTER this file has run — until
--   then the orders.delivery_pin column stays live and untouched.
-- ===========================================================================
create table if not exists public.delivery_pins (
  order_id uuid primary key references public.orders (id) on delete cascade,
  pin text not null check (pin ~ '^[0-9]{6}$'),
  created_at timestamptz not null default now()
);

alter table public.delivery_pins enable row level security;

drop policy if exists "Order buyer and team read delivery pins" on public.delivery_pins;
create policy "Order buyer and team read delivery pins"
  on public.delivery_pins for select
  using (
    exists (
      select 1 from public.orders o
      where o.id = delivery_pins.order_id
        and (o.buyer_id = auth.uid()
             or (auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com')
    )
  );

create or replace function public.verify_delivery_pin(p_order_id uuid, p_pin text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_pin text;
begin
  if p_order_id is null then
    return false;
  end if;
  if auth.uid() is null then
    raise exception 'Sign in first to check the delivery PIN.';
  end if;
  -- Only the buyer (who types the PIN at handover) or the team.
  if not exists (
    select 1 from public.orders o
    where o.id = p_order_id
      and (o.buyer_id = auth.uid()
           or (auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com')
  ) then
    raise exception 'Only the buyer of this order can check its delivery PIN.';
  end if;
  select pin into v_pin
  from public.delivery_pins
  where order_id = p_order_id;
  if not found then
    return false;
  end if;
  return v_pin = btrim(coalesce(p_pin, ''));
end;
$$;

revoke execute on function public.verify_delivery_pin(uuid, text) from public;
grant execute on function public.verify_delivery_pin(uuid, text) to authenticated;

-- ===========================================================================
-- §3) M4 — security_log action whitelist, extended from 7 actions to
--   11. The 7 from milestone-20.sql §10 are unchanged
--   ('wrong_code', 'handoff_locked', 'delivery_blocked',
--   'release_blocked', 'handoff_unlocked', 'dispute_filed',
--   'dispute_resolved'); the 4 new ones are all written by the app
--   today and were refused by the old whitelist (a false positive
--   that dropped real security events):
--     'paid_order_cancelled'     (src/lib/orders.js, cancelOrder)
--     'reserved_order_cancelled' (src/lib/orders.js, cancelOrder)
--     'handoff_confirmed'        (src/lib/handoff.js, confirmHandoff)
--     'reserved_order_expired'   (src/lib/autoRelease.js)
--   Same guarded DO-block pattern as M20 (NOT VALID, so
--   pre-existing rows never block the migration; duplicate_object
--   swallowed on a re-run). The rate-limit trigger is untouched.
-- ===========================================================================
do $$
begin
  alter table public.security_log
    drop constraint if exists security_log_action_whitelist;
  alter table public.security_log
    add constraint security_log_action_whitelist
    check (action in (
      'wrong_code', 'handoff_locked',
      'delivery_blocked', 'release_blocked', 'handoff_unlocked',
      'dispute_filed', 'dispute_resolved',
      'paid_order_cancelled', 'reserved_order_cancelled',
      'handoff_confirmed', 'reserved_order_expired'
    )) not valid;
exception when duplicate_object then
  null;
end $$;

-- ===========================================================================
-- §4) M5 — A boost purchase must be for the caller's own listing.
--   The live policy is milestone-21.sql §5 (seller_id = auth.uid()
--   and status = 'pending_payment'); it never checked that the
--   listing_id named a listing the caller actually owns, so a
--   seller could open a boost purchase on someone else's listing.
--   The purchase_boost RPC inserts the row and bypasses RLS, so it
--   is unaffected — this only closes the direct-insert path.
-- ===========================================================================
drop policy if exists "Sellers insert their own boost purchases" on public.boost_purchases;
create policy "Sellers insert their own boost purchases"
  on public.boost_purchases for insert
  with check (
    seller_id = auth.uid()
    and status = 'pending_payment'
    and exists (
      select 1 from public.listings l
      where l.id = boost_purchases.listing_id
        and l.seller_id = auth.uid()
    )
  );

-- ===========================================================================
-- §5) M6 — pm_validate_pickup_update(), carried forward from
--   supabase/milestone-23.sql (the latest definition) with ONE
--   change, marked (M36) and verified by diff: the allowed spot
--   list grows from the 5 campus spots to the same 9 the app
--   accepts — the 5 campus spots from SAFE_MEETUP_SPOTS plus the 4
--   generic spots from GENERIC_MEETUP_SPOTS in src/lib/data.js
--   ('Police station', 'Bank branch', 'Shopping mall',
--   'Busy public place (daytime only)').
--   pm_validate_pickup_insert() is NOT re-emitted: its M28 copy
--   already lists all 9 spots (verified by reading it).
-- ===========================================================================
create or replace function public.pm_validate_pickup_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_other uuid;
  v_buyer uuid;
  v_seller uuid;
  v_d date;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  -- (M20) A ticket belongs to its conversation and order — it can
  -- never be re-pointed at a different chat.
  if NEW.conversation_id is distinct from OLD.conversation_id
    or NEW.order_id is distinct from OLD.order_id then
    raise exception 'A pickup ticket cannot be moved to another conversation or order.';
  end if;
  -- (Milestone 23) The participation check runs BEFORE the
  -- status-only early return below: the old order let a
  -- status-only change (scheduled -> done/cancelled) skip the
  -- participation check entirely, so a stranger could flip a
  -- ticket's status. The M19 comment says status-only changes
  -- skip the *verification* gate; skipping the *participation*
  -- check as well was never the intent.
  if not exists (
    select 1 from public.conversations
    where id = NEW.conversation_id
      and (buyer_id = auth.uid() or seller_id = auth.uid())
  ) then
    raise exception 'You are not part of this conversation.';
  end if;
  if NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.date is not distinct from OLD.date
    and NEW.time is not distinct from OLD.time then
    return NEW;
  end if;
  select case when buyer_id = auth.uid() then seller_id else buyer_id end
    into v_other
    from public.conversations
    where id = NEW.conversation_id;
  if exists (
    select 1 from public.blocked_users
    where (blocker_id = auth.uid() and blocked_id = v_other)
       or (blocker_id = v_other and blocked_id = auth.uid())
  ) then
    raise exception 'You cannot plan a meetup with this student.';
  end if;
  -- (M19) Later-rejected / flagged: a meetup cannot be re-planned
  -- in a chat where either side is no longer an approved,
  -- unflagged student.
  select c.buyer_id, c.seller_id into v_buyer, v_seller
    from public.conversations c
    where c.id = NEW.conversation_id;
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'You cannot plan a meetup with this student — one of the students in this chat is no longer verified.';
  end if;
  -- (M36) Same 9 spots as the insert trigger (M28) and the
  -- order insert (M25): the 4 generic spots were missing here,
  -- so re-planning a pickup at a generic spot was refused.
  if NEW.meetup_spot not in (
    'University main gate',
    'Student centre / SUG building',
    'Campus library entrance',
    'Faculty building lobby',
    'Hostel common area (daytime)',
    'Police station',
    'Bank branch',
    'Shopping mall',
    'Busy public place (daytime only)'
  ) then
    raise exception 'Choose a safe meetup spot from the list.';
  end if;
  if NEW.date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise exception 'Pickup date must look like YYYY-MM-DD.';
  end if;
  begin
    v_d := NEW.date::date;
  exception when others then
    raise exception 'Pickup date must be a real calendar date.';
  end;
  if v_d < CURRENT_DATE or v_d > CURRENT_DATE + interval '90 days' then
    raise exception 'Pickup date must be today or within the next 90 days.';
  end if;
  if NEW.time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then
    raise exception 'Pickup time must look like HH:MM.';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_validate_pickup_update_trg on public.pickup_tickets;
create trigger pm_validate_pickup_update_trg
  before update on public.pickup_tickets
  for each row execute function public.pm_validate_pickup_update();

-- ===========================================================================
-- §6) M7 — pm_validate_order_insert(), carried forward from
--   supabase/milestone-26.sql §3b (the latest definition) with ONE
--   change, marked (M36) and verified by diff: the "new order
--   cannot already carry history" block now also refuses
--   waybill_number, waybill_photo, receipt_photo, driver_phone,
--   shipping_proof_at, rider_name, rider_phone and return_reason.
--   A fresh order starts with none of those set.
-- ===========================================================================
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
    ) then
    raise exception 'The order price must match the listing price or the price you agreed with the seller.';
  end if;

  -- (F8) The delivery method must be one this listing offers, and a
  -- same_state listing never leaves the seller's state.
  if cardinality(v_listing.delivery_methods) > 0
    and not (NEW.delivery_method = any(v_listing.delivery_methods)) then
    raise exception 'This seller does not offer that delivery method for this item.';
  end if;
  if v_listing.ships_to = 'same_state'
    and NEW.delivery_method = 'shipping'
    and (NEW.ship_to_state is distinct from v_listing.state
      or coalesce(NEW.ship_to_country, v_listing.country) is distinct from v_listing.country) then
    raise exception 'This item only ships within the seller''s state.';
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
    -- The fee is priced from the ship-to state, not the buyer's
    -- university state: the parcel goes where ship_to_state says.
    if NEW.shipping_fee <> public.pm_shipping_fee(v_listing.state, NEW.ship_to_state, v_listing.country, NEW.ship_to_country, coalesce(NEW.currency, 'NGN')) then
      raise exception 'The shipping fee does not match the zone for the state to ship to.';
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

-- ===========================================================================
-- §7) M8+m21 — pm_validate_dispute_insert(), carried forward from
--   supabase/milestone-24.sql §15 (the latest definition) with TWO
--   changes, both marked (M36) and verified by diff:
--     (a) The verified dispute video must be by the reporter AND
--         recorded after the latest resolved_at for this order (or
--         no dispute was ever resolved) — an old video cannot be
--         reused for a new report.
--     (b) The contact email must equal the reporter's sign-in
--         email (auth.jwt() ->> 'email'), compared
--         case-insensitively.
--   The trigger is not re-created here (M24 does not re-create it;
--   create or replace keeps the existing binding).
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
-- §8) M9+m19 — pm_validate_ledger_insert(), carried forward from
--   supabase/milestone-34.sql (the latest definition) with TWO
--   changes, both marked (M36) and verified by diff:
--     (a) M9: the shipping_advance branch now refuses when a return
--         is open (coalesce(v_order.return_status,'') = 'opened'),
--         mirroring the release branch's return-open check.
--     (b) m19: when the leg names an order, a named currency must
--         match the order's currency. NOTE on the exact form: the
--         check only fires when NEW.currency is NOT null. Legs
--         with no currency (release_order, auto-release) are still
--         filled in by the M27 rule below — the literal
--         coalesce(NEW.currency,'NGN') form would refuse those on
--         every non-NGN order and break the 48h auto-release.
--         Order-less rows are untouched (the check sits inside the
--         NEW.order_id is not null block).
--   The trigger is not re-created here (M33/M34 do not re-create
--   it; create or replace keeps the existing binding).
-- ===========================================================================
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
begin
  if auth.uid() is null then
    return NEW;
  end if;

  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund')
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
  end if;

  -- Frozen money does not move: the team resolves the dispute first.
  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'debt')
    and NEW.order_id is not null
    and coalesce(v_order.frozen, false) then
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
  elsif NEW.kind = 'release' then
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
              and amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance, 0)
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
      if NEW.amount <> -(v_order.total - v_advance) then
        raise exception 'A release must take exactly what is still held (total minus any advance already paid).';
      end if;
    elsif NEW.bucket = 'available' then
      -- The full release, or the remaining-shipping leg of a
      -- buyer-fault return (the buyer gets the item price back, the
      -- seller keeps the rest of the shipping fee).
      if NEW.amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance, 0)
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
                and amount = -(v_order.total - v_advance)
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
        and NEW.amount = greatest(v_order.shipping_fee - v_advance, 0) then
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
    v_half := v_order.shipping_fee / 2;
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
        or NEW.amount <> -(v_order.total - v_advance) then
        raise exception 'A refund must take exactly what is still held (total minus any advance already paid).';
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
          or NEW.amount <> v_order.item_price + v_order.shipping_fee then
          raise exception 'A team refund pays the buyer the item price plus the shipping fee — the fees stay with PulseMarket.';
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
          if NEW.amount <> v_order.total then
            raise exception 'A seller-fault refund pays the buyer the order total in full.';
          end if;
        elsif v_order.return_reason like 'Buyer fault%' then
          if NEW.amount <> v_order.item_price then
            raise exception 'A buyer-fault refund pays the buyer the item price only.';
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
    if NEW.bucket <> 'settled' or NEW.amount <= 0 then
      raise exception 'A repayment settles a debt without crediting the seller — it lives in the settled bucket.';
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
    -- 'shipping_advance', 'withdrawal', 'debt', 'repayment') and
    -- all seven kinds have a branch above, so no honest insert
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
-- ===========================================================================
-- §9) m1 — verifications.status may only be 'pending review',
--   'approved' or 'rejected'. Added NOT VALID so pre-existing rows
--   never block the migration; the team validates it by hand (see
--   V10 in the header). Only those three values are written
--   anywhere in the app (src/lib/listings.js).
-- ===========================================================================
do $$
begin
  alter table public.verifications
    add constraint verifications_status_check
    check (status in ('pending review', 'approved', 'rejected')) not valid;
exception when duplicate_object then
  null;
end $$;

-- ===========================================================================
-- §10) m2 — pickup_tickets.order_id becomes a real foreign key to
--   orders(id), ON DELETE SET NULL (a ticket survives its order
--   being deleted — the meetup itself still happened). Added NOT
--   VALID so rows pointing at deleted orders never block the
--   migration; the team validates it by hand (see V11). The column
--   stays nullable: a ticket with no order yet is still allowed.
-- ===========================================================================
do $$
begin
  alter table public.pickup_tickets
    add constraint pickup_tickets_order_id_fk
    foreign key (order_id) references public.orders (id)
    on delete set null not valid;
exception when duplicate_object then
  null;
end $$;

-- ===========================================================================
-- §11) m3+m20 — insert_notification(), carried forward from
--   supabase/milestone-24.sql (the latest definition) with ONE
--   change, marked (M36) and verified by diff: p_link must be an
--   in-app route (see the inline comment for the allowed set), with
--   a strict case-insensitive UUID where the route takes one. The
--   existing /order/ regex in the release branch is unchanged —
--   the new check runs first, so its cast can no longer fail.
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
    if p_link is not null and p_link ~ '^/order/[0-9a-fA-F-]{36}$' then
      v_link_order_id := substring(p_link from 8)::uuid;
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
-- §12) m4 — pm_clear_agreed_price_on_order_cancel(), carried forward
--   from supabase/milestone-33.sql §1 (the latest definition) with
--   ONE change, marked (M36) and verified by diff: the clear is
--   narrowed to the cancelled order's own buyer
--   (buyer_id = NEW.buyer_id). The trigger is re-created, as in M33.
-- ===========================================================================
create or replace function public.pm_clear_agreed_price_on_order_cancel()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if OLD.status not in ('cancelled', 'refunded') and NEW.status in ('cancelled', 'refunded') then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = NEW.listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      -- (M36) Clear only THIS buyer's agreed price for the
      -- listing: the old clear wiped every conversation on the
      -- listing, so cancelling one buyer's order destroyed
      -- another buyer's still-live agreement.
      update public.conversations
      set agreed_price = null
      where listing_id = NEW.listing_id
        and buyer_id = NEW.buyer_id
        and agreed_price is not null;
    end if;
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_clear_agreed_price_on_cancel_trg on public.orders;
create trigger pm_clear_agreed_price_on_cancel_trg
  after update on public.orders
  for each row execute function public.pm_clear_agreed_price_on_order_cancel();

-- ===========================================================================
-- §13) m5 + m6 + m23 + handoff-lock — pm_validate_order_update(),
--   carried forward from supabase/milestone-28.sql (the latest
--   definition; the return-open branch it carries supersedes the
--   M17 copy) with SEVEN changes, all marked (M36) and verified by
--   diff:
--     (a) m5: resolving a return re-validates the refund-available
--         leg amount against the CURRENT reason — seller fault =
--         total, buyer fault = item_price. (The remaining-shipping
--         release leg for buyer fault is checked just below, as
--         M28 already does.)
--     (b) m6(a): the three held/shipped/delivered -> refunded
--         branches refuse while a return is open — EXCEPT the
--         resolving update itself (NEW.return_status =
--         'resolved'), because resolveReturn flips status and
--         return_status together and a literal check would refuse
--         the one honest refund that ever happens with a return
--         open. See the inline comment.
--     (c) m6(b): held -> shipped now requires
--         OLD.delivery_method = 'shipping'.
--     (d) m6(c): the team return-reason correction arm now requires
--         a 'Seller fault%' / 'Buyer fault%' prefix on the NEW
--         reason, and 'resolved' is dropped from its allowed new
--         return_status (corrections land in their own update
--         while the return is still open).
--     (e) m6(d): the team shipping-proof correction arm now
--         requires a valid 6-digit delivery PIN and a non-empty
--         waybill number on the NEW row.
--     (f) m23: opening a return is refused on cash orders and on
--         meet-in-person orders (the app already refuses both).
--     (g) handoff-lock: changing buyer_confirmed, seller_confirmed
--         or either handoff photo is refused while OLD.handoff_locked
--         is true — EXCEPT the team unlock update itself (owner
--         setting handoff_locked back to false). The locking update
--         (verify_seller_code) is unaffected: it changes the lock,
--         never a confirm or a photo.
--   The trigger is re-created, as in M28.
-- ===========================================================================
create or replace function public.pm_validate_order_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner boolean := public.pm_is_owner();
  v_is_buyer boolean := v_uid = OLD.buyer_id;
  v_is_seller boolean := v_uid = OLD.seller_id;
  v_via_rpc boolean := coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false);
  -- (Milestone 23) Set (transaction-local) by the dispute triggers
  -- in §2/§9 before THEY flip the frozen flag, so their updates
  -- pass the §6 branch below even when the caller is the buyer.
  v_via_unfreeze boolean := coalesce(current_setting('pulsemarket.unfreeze_rpc', true) = 'true', false);
  v_handoff_ok boolean;
  v_flag_only boolean;
  -- (M25 shipping change) Same-city check for the rider branch:
  -- the listing's state/country, looked up when rider details
  -- change (see §11 below).
  v_listing_state text;
  v_listing_country text;
begin
  if v_uid is null then
    return NEW;
  end if;

  -- (a) Money timestamps are stamped here, from the database clock,
  -- not the phone's clock. A caller-supplied value is overwritten.
  if OLD.status = 'reserved' and NEW.status = 'paid' then
    NEW.paid_at := now();
  end if;
  if OLD.status = 'paid' and NEW.status = 'held' then
    NEW.held_at := now();
  end if;
  if OLD.status is distinct from 'delivered' and NEW.status = 'delivered' then
    NEW.delivered_at := now();
  end if;
  if OLD.status is distinct from 'released' and NEW.status = 'released' then
    NEW.released_at := now();
  end if;

  -- 1) Money and identity fields never change after the order is placed.
  if NEW.id is distinct from OLD.id
    or NEW.code is distinct from OLD.code
    or NEW.listing_id is distinct from OLD.listing_id
    or NEW.buyer_id is distinct from OLD.buyer_id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.item_price is distinct from OLD.item_price
    or NEW.service_fee is distinct from OLD.service_fee
    or NEW.secure_fee is distinct from OLD.secure_fee
    or NEW.shipping_fee is distinct from OLD.shipping_fee
    or NEW.total is distinct from OLD.total
    or NEW.payment_method is distinct from OLD.payment_method
    or NEW.delivery_method is distinct from OLD.delivery_method
    or NEW.created_at is distinct from OLD.created_at
    or NEW.meetup_spot is distinct from OLD.meetup_spot
    or NEW.ship_to_state is distinct from OLD.ship_to_state
    -- (M28) The currency and the ship-to country were missing
    -- here: anyone allowed to update the order could re-denominate
    -- it after the buyer paid, and M27 §8 then priced later ledger
    -- legs in the NEW currency — legs in two currencies, money
    -- released / refunded in the wrong one. (transport_ref is NOT
    -- locked: the seller adds the plate / flight number at shipping
    -- proof time, see shipping.js submitShippingProof.)
    or NEW.currency is distinct from OLD.currency
    or NEW.ship_to_country is distinct from OLD.ship_to_country
  then
    raise exception 'Order details cannot be changed after the order is placed.';
  end if;

  -- (Milestone 26, H4) Courier name may change ONLY on the held -> shipped
  -- move: submitShippingProof always re-sends the transport name and the
  -- seller re-types it, so any difference used to fail the move in §1
  -- above. Any other courier change is still refused, with the §1 message.
  -- Verify: courier change outside held -> shipped is refused; held ->
  -- shipped with a (re-typed) courier name passes.
  if NEW.courier is distinct from OLD.courier
    and not (OLD.status = 'held' and NEW.status = 'shipped') then
    raise exception 'Order details cannot be changed after the order is placed.';
  end if;

  -- The seller code never lives on the order any more (Milestone 14).
  if NEW.seller_code is not null then
    raise exception 'Seller codes are stored in the handoff table, not on the order.';
  end if;

  -- 2) Timestamps only move with the status move they belong to.
  -- (They are stamped above, so a change here means the caller is
  -- trying to move one without its status move.)
  if NEW.paid_at is distinct from OLD.paid_at
    and not (OLD.status = 'reserved' and NEW.status = 'paid') then
    raise exception 'paid_at can only be set when the order is marked paid.';
  end if;
  if NEW.held_at is distinct from OLD.held_at
    and not (OLD.status = 'paid' and NEW.status = 'held') then
    raise exception 'held_at can only be set when the transfer is confirmed.';
  end if;
  if NEW.delivered_at is distinct from OLD.delivered_at
    and not (OLD.status is distinct from 'delivered' and NEW.status = 'delivered') then
    raise exception 'delivered_at can only be set when delivery is confirmed.';
  end if;
  if NEW.released_at is distinct from OLD.released_at
    and not (OLD.status is distinct from 'released' and NEW.status = 'released') then
    raise exception 'released_at can only be set when the money is released.';
  end if;

  -- 3) Frozen money does not move at all until the team resolves the
  -- dispute and unfreezes the order.
  if coalesce(OLD.frozen, false) and NEW.status is distinct from OLD.status then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (DB-15) A return cannot be opened or changed while the order is
  -- frozen — the team resolves the dispute first, then the return.
  -- The unfreeze itself only flips `frozen`, so this never blocks
  -- it. (Handoff confirms are left alone: the status gate above
  -- and the ledger frozen check already stop any money moving.)
  if coalesce(OLD.frozen, false)
    and (NEW.return_status is distinct from OLD.return_status
         or NEW.return_reason is distinct from OLD.return_reason) then
    raise exception 'This order is frozen — a return cannot be opened or changed until the dispute is resolved.';
  end if;

  -- 4) Status moves: only the listed actor may make each move.
  if NEW.status is distinct from OLD.status then
    -- (c) A return that is open stops any release: the money must
    -- stay put until the team resolves the return.
    if NEW.status = 'released' and coalesce(OLD.return_status, '') = 'opened' then
      raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
    end if;

    -- Milestone 17: held -> released is forbidden for EVERYONE,
    -- including the team. Money is only released after delivery is
    -- confirmed (delivered -> released, below). A held order the
    -- seller never ships exits through held -> refunded (team
    -- refund, kept below), never through release — so a buyer can
    -- never release before the item arrives, and the team cannot
    -- do it for them either. Deleting the old branch alone would
    -- have left the generic "cannot move" error; this says why.
    if OLD.status = 'held' and NEW.status = 'released' then
      raise exception 'Money is only released after delivery is confirmed — it cannot be released while the order is still held.';
    end if;

    if OLD.status = 'reserved' and NEW.status = 'paid' and v_is_buyer and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'cash' then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'cancelled' and v_is_buyer then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'cancelled' and v_is_seller then
      -- (M18) The seller may cancel a reserved order the buyer has
      -- ghosted on — the listing goes back to active. Never from
      -- 'paid': the buyer may already have transferred, and only
      -- the team can unwind that.
      null;
    elsif OLD.status = 'paid' and NEW.status = 'held' and v_owner and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'paid' and NEW.status = 'cancelled' and v_is_buyer then
      null;
    elsif OLD.status in ('reserved', 'paid') and NEW.status = 'cancelled' and v_owner then
      -- (M18) The team may cancel a reserved or paid order (a
      -- ghosted buyer, a fraudulent listing). Cancelling a paid
      -- order is a team-only unwind — the transfer is returned by
      -- hand, outside the ledger.
      null;
    elsif OLD.status = 'held' and NEW.status = 'shipped' and v_is_seller and OLD.payment_method = 'held'
      -- (M36) A meet-in-person order never ships: it goes
      -- held -> delivered directly. Shipping proof on a meetup
      -- order used to pass this branch.
      and OLD.delivery_method = 'shipping' then
      null;
    elsif OLD.status = 'held' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and OLD.delivery_method = 'meetup' then
      -- (M21) held -> delivered is the meet-in-person path only. A
      -- shipping order must pass through 'shipped' (waybill + PIN +
      -- tracking) before it can be delivered.
      null;
    elsif OLD.status = 'held' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      -- (F2) Team refund of an order the seller never shipped
      -- (refundHeldOrder, /admin). The refund legs must already
      -- exist — the (b) check below enforces that — and the app
      -- refuses it while a return is open or the order is frozen.
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      null;
    -- (Milestone 26, L8) coalesce(OLD.delivered_at, now()): a NULL
    -- delivered_at now refuses the seller branch explicitly instead of
    -- silently (now() is never <= now() - 48h). Behaviour-identical;
    -- no default that would GRANT the branch is used.
    elsif OLD.status = 'delivered' and NEW.status = 'released'
      and (v_is_buyer or v_owner
           or (v_is_seller and coalesce(OLD.delivered_at, now()) <= now() - interval '48 hours'))
      and OLD.payment_method = 'held' then
      -- The seller branch is the 48h auto-release only: once the
      -- buyer confirmed delivery 48h ago, the release is due
      -- whoever's phone runs the check. A seller can never release
      -- early — that would skip the buyer's return window.
      null;
    elsif OLD.status = 'delivered' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      null;
    else
      raise exception 'Order cannot move from % to %.', OLD.status, NEW.status;
    end if;

    -- Delivery needs the handoff (meet in person) or the verified
    -- unboxing video (shipping). Release of a meet-in-person order
    -- needs the handoff too.
    if NEW.status = 'delivered' or (NEW.status = 'released' and OLD.delivery_method = 'meetup') then
      if OLD.delivery_method = 'meetup' then
        v_handoff_ok := OLD.handoff_scanned_at is not null
          and OLD.handoff_photo_buyer is not null
          and OLD.handoff_photo_seller is not null
          and coalesce(OLD.buyer_confirmed, false)
          and coalesce(OLD.seller_confirmed, false);
        if not v_handoff_ok then
          raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
        end if;
      elsif NEW.status = 'delivered' and OLD.delivery_method = 'shipping' then
        if not public.pm_has_verified_unboxing(OLD.id) then
          raise exception 'Add your unboxing video first — it must be recorded in the app and no longer than 60 seconds.';
        end if;
      end if;
    end if;

    -- (b) The status must have its money behind it already: the
    -- app writes the ledger rows first and then moves the status,
    -- so at this point the rows must exist. A status-only update
    -- (no ledger) used to mark money held / released / refunded
    -- that never moved.
    if OLD.status = 'paid' and NEW.status = 'held' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'hold' and bucket = 'held'
      ) then
        raise exception 'No hold is recorded for this order — the money cannot be marked held.';
      end if;
      -- (Milestone 24) A hold leg alone does not prove the money is
      -- there: a cancel that crashed after writing its reversal
      -- leaves a hold leg AND a refund leg in the held bucket, and
      -- the sum is zero. The whole held bucket must equal the
      -- order total, or the order cannot be marked held (marking
      -- it would resurrect a cancelled order).
      if (select coalesce(sum(amount), 0) from public.wallet_ledger
          where order_id = OLD.id and bucket = 'held') <> OLD.total then
        raise exception 'The held amount does not match this order total — the money cannot be marked held.';
      end if;
    end if;
    if NEW.status = 'released' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'release' and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'release' and bucket = 'available'
      ) then
        raise exception 'No release is recorded for this order — the money cannot be marked released.';
      end if;
    end if;
    if NEW.status = 'refunded' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'refund' and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'refund' and bucket = 'available'
      ) then
        raise exception 'No refund is recorded for this order — it cannot be marked refunded.';
      end if;
    end if;

    -- (d) Shipping needs proof: a held order becomes shipped only
    -- with a waybill number, a waybill photo and a delivery PIN.
    if OLD.status = 'held' and NEW.status = 'shipped' then
      if NEW.waybill_number is null or btrim(NEW.waybill_number) = ''
        or NEW.waybill_photo is null
        or NEW.delivery_pin is null then
        raise exception 'Shipping proof needs a waybill number, a waybill photo and a delivery PIN.';
      end if;
    end if;
  end if;

  -- 5) Handoff scan / attempts / lock: only the server-side code
  -- check (verify_seller_code) or the team may write these. A buyer
  -- typing the code into a direct API call cannot mark their own
  -- handoff scanned.
  if NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
    or NEW.code_attempts is distinct from OLD.code_attempts
    or NEW.handoff_locked is distinct from OLD.handoff_locked
  then
    if not (v_via_rpc or v_owner) then
      raise exception 'The seller code can only be checked through the handoff scan.';
    end if;
  end if;

  -- (M36) A locked handoff cannot be confirmed or re-photographed:
  -- confirmHandoff must check handoff_locked app-side, and this is
  -- the server backstop — either side confirming (or swapping a
  -- handoff photo) while the lock is on is refused, so a locked
  -- handoff can never complete and unblock release. The team
  -- unlock itself is exempt: an owner update that sets
  -- handoff_locked back to false passes (the §5 check above already
  -- lets only the owner / the code-check RPC write the lock).
  if coalesce(OLD.handoff_locked, false)
    and not (v_owner and NEW.handoff_locked = false)
    and (NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller) then
    raise exception 'This handoff is locked after too many wrong codes — ask the PulseMarket team to unlock it before confirming.';
  end if;

  -- 6) Frozen flag: the buyer may freeze (file a dispute); only the
  -- team may unfreeze (resolve it).
  if NEW.frozen is distinct from OLD.frozen then
    if v_owner then
      null;
    elsif v_is_buyer and NEW.frozen = true and coalesce(OLD.frozen, false) = false then
      -- (Milestone 26, M8) A buyer may freeze only while a dispute is open.
      -- Verify: freeze with no open dispute is refused. Safe for real
      -- filings: fileDispute (src/lib/disputes.js) inserts the dispute
      -- (status 'open') BEFORE its follow-up frozen=true update, so the
      -- dispute already exists when this check runs. Team branch untouched.
      if not exists (select 1 from public.disputes d where d.order_id = OLD.id and d.status in ('open', 'under_review')) then
        raise exception 'You can only freeze an order while a dispute is open — file a dispute first and the PulseMarket team will look at it.';
      end if;
      null;
    -- (Milestone 23) The dispute triggers set this flag
    -- (transaction-local) when THEY flip the flag — §2 unfreezing
    -- on delete, §9 re-freezing on re-open — so their updates pass
    -- even when the caller is the buyer deleting their own dispute.
    -- Without it, §2's whole DELETE failed here: the deleter is the
    -- buyer, and only the team may unfreeze. A caller cannot set
    -- the flag through the API (set_config is not exposed there),
    -- and it dies with the transaction — same as handoff_rpc.
    elsif v_via_unfreeze then
      null;
    else
      raise exception 'Only the PulseMarket team can change the frozen flag.';
    end if;
  end if;

  -- (Milestone 26, L9) Handoff fields are blocked while the order is frozen
  -- in EITHER direction: the standalone pm_freeze_handoff_fields() (M23
  -- §13) checks OLD.frozen only, so a single combined update flipping
  -- frozen=true together with a handoff field slipped past it. Non-team
  -- callers only; the team bypasses this, as in M23 §13. The unfreeze
  -- itself only flips `frozen`, so it is never blocked here.
  -- Verify: a handoff change with OLD.frozen or NEW.frozen true is refused
  -- for non-team callers, with the M23 §13 message.
  -- NOTE (not fixed here, recorded): pm_freeze_handoff_fields() itself
  -- still checks OLD.frozen only — it is a third function outside this
  -- section's scope. The bypass is closed in practice because both
  -- triggers fire on the same UPDATE, but a future milestone should
  -- align it to check NEW.frozen too.
  if not v_owner
    and (coalesce(OLD.frozen, false) or coalesce(NEW.frozen, false))
    and (NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller
         or NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed) then
    raise exception 'This order is frozen — the handoff cannot change until the dispute is resolved.';
  end if;

  -- 7) Handoff photos: each side sets only its own, and it must be a
  -- file they uploaded to their own folder in the evidence bucket
  -- (the URL pattern the app's own uploads produce). (e) A photo is
  -- frozen once that side has confirmed — the evidence cannot be
  -- swapped after the handoff is agreed.
  if NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer then
    -- (Milestone 24) The team may correct a handoff photo too —
    -- before this, only the buyer could set it, so a wrong photo
    -- could only be fixed outside the app. The "cannot change
    -- after confirm" rule below still applies to everyone.
    if not (v_is_buyer or v_owner) then
      raise exception 'Only the buyer can set the buyer handoff photo.';
    end if;
    if coalesce(OLD.buyer_confirmed, false) then
      raise exception 'The buyer handoff photo cannot be changed after the buyer confirmed.';
    end if;
    -- (Milestone 26, L16) Checked against the BUYER's folder (OLD.buyer_id),
    -- not the caller's: a team correction of the buyer photo used to fail
    -- because the URL is in the buyer's folder, not the team's.
    -- Verify: team correction of a buyer photo in the buyer's folder passes.
    if NEW.handoff_photo_buyer is not null
      and NEW.handoff_photo_buyer not like '%/storage/v1/object/public/evidence-media/' || OLD.buyer_id::text || '/%' then
      raise exception 'The handoff photo must be a photo uploaded from this app.';
    end if;
  end if;
  if NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller then
    -- (Milestone 24) Same team bypass as the buyer photo above.
    if not (v_is_seller or v_owner) then
      raise exception 'Only the seller can set the seller handoff photo.';
    end if;
    if coalesce(OLD.seller_confirmed, false) then
      raise exception 'The seller handoff photo cannot be changed after the seller confirmed.';
    end if;
    -- (Milestone 26, L16) Checked against the SELLER's folder (OLD.seller_id),
    -- not the caller's — same precedent as the §9 waybill/receipt checks.
    -- Verify: team correction of a seller photo in the seller's folder passes.
    if NEW.handoff_photo_seller is not null
      and NEW.handoff_photo_seller not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
      raise exception 'The handoff photo must be a photo uploaded from this app.';
    end if;
  end if;

  -- 8) Dual confirm: only your own flag, only after the scan and
  -- your own photo, and never un-confirming.
  if NEW.buyer_confirmed is distinct from OLD.buyer_confirmed then
    if not v_is_buyer or NEW.buyer_confirmed is not true
      or OLD.handoff_scanned_at is null or OLD.handoff_photo_buyer is null then
      raise exception 'Only the buyer can confirm, after scanning the code and taking the handoff photo.';
    end if;
  end if;
  if NEW.seller_confirmed is distinct from OLD.seller_confirmed then
    if not v_is_seller or NEW.seller_confirmed is not true
      or OLD.handoff_scanned_at is null or OLD.handoff_photo_seller is null then
      raise exception 'Only the seller can confirm, after the code is scanned and taking the handoff photo.';
    end if;
  end if;

  -- 9) Shipping proof: seller only, only with the held -> shipped move.
  -- (f) One exception: setting ONLY the shipping_advance_released
  -- flag, on a shipped/delivered order whose proof is complete and
  -- whose advance is already in the ledger — the retry step in
  -- submitShippingProof, after the advance was paid but the flag
  -- update was lost.
  if NEW.delivery_pin is distinct from OLD.delivery_pin
    or NEW.waybill_number is distinct from OLD.waybill_number
    or NEW.waybill_photo is distinct from OLD.waybill_photo
    or NEW.receipt_photo is distinct from OLD.receipt_photo
    or NEW.driver_phone is distinct from OLD.driver_phone
    or NEW.shipping_proof_at is distinct from OLD.shipping_proof_at
    or NEW.shipping_advance_released is distinct from OLD.shipping_advance_released
  then
    v_flag_only :=
      NEW.delivery_pin is not distinct from OLD.delivery_pin
      and NEW.waybill_number is not distinct from OLD.waybill_number
      and NEW.waybill_photo is not distinct from OLD.waybill_photo
      and NEW.receipt_photo is not distinct from OLD.receipt_photo
      and NEW.driver_phone is not distinct from OLD.driver_phone
      and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
      and NEW.shipping_advance_released is distinct from OLD.shipping_advance_released;
    if v_flag_only then
      if not (v_is_seller and NEW.shipping_advance_released = true
              and OLD.status in ('shipped', 'delivered') and NEW.status = OLD.status
              and OLD.waybill_number is not null and OLD.receipt_photo is not null
              and exists (
                select 1 from public.wallet_ledger
                where order_id = OLD.id and kind = 'shipping_advance'
                  and bucket = 'available' and amount > 0
              )) then
        raise exception 'The shipping advance flag can only be set once the advance is in the ledger.';
      end if;
    else
      -- (M21) Team correction: a wrong delivery PIN blocks the buyer
      -- at handover and a typo'd waybill number breaks tracking, so
      -- the team may fix the text fields after shipping. Team-only,
      -- no status change, and the photos stay locked (a re-uploaded
      -- photo cannot be re-pointed here).
      -- (Milestone 22) The flag stays locked here too: the old
      -- condition let the team flip shipping_advance_released in
      -- the same update as a PIN fix, even with no advance in the
      -- ledger — which then made the advance retry skip a
      -- legitimate advance. (A flag-only change still goes through
      -- the seller path above, which requires the advance.)
      -- (M36) The team correction must leave the order with a
      -- valid PIN and waybill number: without this the team
      -- could 'correct' a PIN to garbage (or blank the waybill)
      -- after shipping, and the buyer could never complete the
      -- handover.
      if v_owner and NEW.status = OLD.status and OLD.status in ('shipped', 'delivered')
        and NEW.waybill_photo is not distinct from OLD.waybill_photo
        and NEW.receipt_photo is not distinct from OLD.receipt_photo
        and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
        and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released
        and NEW.delivery_pin ~ '^[0-9]{6}$'
        and NEW.waybill_number is not null and btrim(NEW.waybill_number) <> '' then
        null;
      elsif not (v_is_seller and OLD.status = 'held' and NEW.status = 'shipped') then
        raise exception 'Shipping proof can only be submitted by the seller when the money is held.';
      end if;
      if NEW.delivery_pin is not null and NEW.delivery_pin !~ '^[0-9]{6}$' then
        raise exception 'The delivery PIN must be 6 digits.';
      end if;
      if NEW.waybill_number is not null and btrim(NEW.waybill_number) = '' then
        raise exception 'The waybill number cannot be empty.';
      end if;
      -- (M21) Only a photo that actually changed is re-checked, and
      -- it is checked against the seller's folder, not the caller's:
      -- the team correcting a PIN must not trip on the seller's
      -- existing photo.
      if NEW.waybill_photo is distinct from OLD.waybill_photo
        and NEW.waybill_photo is not null
        and NEW.waybill_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
        raise exception 'The waybill photo must be a photo uploaded from this app.';
      end if;
      if NEW.receipt_photo is distinct from OLD.receipt_photo
        and NEW.receipt_photo is not null
        and NEW.receipt_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
        raise exception 'The receipt photo must be a photo uploaded from this app.';
      end if;
    end if;
  end if;

  -- 10) Returns: the buyer opens (after shipping), the team resolves.
  if NEW.return_status is distinct from OLD.return_status then
    if NEW.return_status = 'opened' then
      if not v_is_buyer or OLD.status not in ('shipped', 'delivered') then
        raise exception 'A return can only be opened by the buyer after the item has shipped.';
      end if;
      -- (M36) Cash and meet-in-person orders hold no money, so
      -- there is no held refund to resolve — a return is
      -- sorted out face to face. Refuse the opening here, not
      -- at resolve time, so the order never sits with an open
      -- return the team cannot resolve through the ledger. The
      -- app already refuses both (shipping.js openReturn);
      -- this is the server backstop.
      if OLD.payment_method = 'cash' or OLD.delivery_method = 'meetup' then
        raise exception 'A return can only be opened on a held payment for a shipped order — cash and meet-in-person orders are sorted out face to face.';
      end if;
      -- (M21) A return that was already resolved cannot be opened
      -- again — re-opening stalled every release while it sat open.
      -- Something new after a resolution goes through a dispute.
      -- (Milestone 24) A rejected return is terminal too.
      if OLD.return_status in ('resolved', 'rejected') then
        raise exception 'This return was already resolved or rejected — it cannot be opened again. If something new came up, file a dispute and the PulseMarket team will look at it.';
      end if;
      -- (M20 M-7) The reason must travel with the opening: a
      -- return opened without a fault-prefixed reason can never
      -- be refunded, because the ledger prices the refund from
      -- the stored reason prefix. The app always sets it; this
      -- is the backstop for a direct API call.
      if NEW.return_reason is null
        or (NEW.return_reason not like 'Seller fault%'
            and NEW.return_reason not like 'Buyer fault%') then
        raise exception 'Opening a return needs a reason that starts with "Seller fault" or "Buyer fault".';
      end if;
    elsif NEW.return_status = 'resolved' then
      if not v_owner or OLD.return_status <> 'opened' then
        raise exception 'Only the PulseMarket team can resolve an open return.';
      end if;
      -- (M28) Resolving must follow the money: the refund legs must
      -- already be written (resolveReturn writes them first, then
      -- flips status + return_status together). A return resolved
      -- with no refund unblocks release, and refund legs can never
      -- be written afterwards (they need return_status = 'opened')
      -- so the buyer would lose the refund and the seller could
      -- take a full release. Buyer-fault also needs the
      -- remaining-shipping release leg when anything is owed
      -- (resolveReturn writes it in the same call as the refund
      -- legs). Cash orders hold no money, so they resolve with no
      -- legs (sorted out face to face) and are exempt here.
      if OLD.payment_method = 'held' then
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = OLD.id and kind = 'refund' and bucket = 'held'
        ) or not exists (
          select 1 from public.wallet_ledger
          where order_id = OLD.id and kind = 'refund' and bucket = 'available'
        ) then
          raise exception 'A return can only be resolved after the refund is recorded — resolve it through the return flow, not by hand.';
        end if;
        -- (M36) The refund amount is re-validated against the
        -- CURRENT reason, not the one the return was opened
        -- under: the team may correct the fault label while
        -- the return is open, and the legs are priced from the
        -- stored reason — so a seller-fault-priced refund
        -- resolving under a buyer-fault label (or the reverse)
        -- is refused here. Seller fault pays the buyer the
        -- FULL total; buyer fault pays the item price only
        -- (resolveReturn, src/lib/shipping.js). The
        -- remaining-shipping release leg for buyer fault is
        -- checked just below, as M28 already does. A return
        -- with no fault prefix (opened before M20) is left
        -- unvalidated rather than stranded.
        if OLD.return_reason like 'Seller fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.total then
            raise exception 'A seller-fault return refunds the buyer the order total in full — the recorded refund does not match.';
          end if;
        elsif OLD.return_reason like 'Buyer fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.item_price then
            raise exception 'A buyer-fault return refunds the buyer the item price only — the recorded refund does not match.';
          end if;
        end if;
        if OLD.return_reason like 'Buyer fault%'
          and greatest(OLD.shipping_fee - coalesce((
            select sum(amount) from public.wallet_ledger
            where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available'
          ), 0), 0) > 0
          and not exists (
            select 1 from public.wallet_ledger
            where order_id = OLD.id and kind = 'release' and bucket = 'available'
              and amount = greatest(OLD.shipping_fee - coalesce((
                select sum(amount) from public.wallet_ledger
                where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available'
              ), 0), 0)
          ) then
          raise exception 'A buyer-fault return can only be resolved after the seller''s remaining shipping fee is recorded.';
        end if;
      end if;
    elsif NEW.return_status = 'rejected' then
      -- (Milestone 24) A bogus return can be rejected by the team:
      -- the order carries on as if the return never happened
      -- (release and the 48h auto-release already unblock on
      -- anything but 'opened'), and the buyer's recourse if
      -- something is still wrong is a dispute. Terminal: a
      -- rejected return cannot be re-opened (see above).
      if not v_owner or OLD.return_status <> 'opened' then
        raise exception 'Only the PulseMarket team can reject an open return.';
      end if;
    else
      raise exception 'Unknown return status.';
    end if;
  end if;
  if NEW.return_reason is distinct from OLD.return_reason then
    -- (M20 §12-B, WIDENED — see the file header, note B-2.) The
    -- team may correct the fault label while the return is open
    -- (staying 'opened') or in the same update that resolves it.
    -- The correction MUST land before the refund legs are written:
    -- the ledger prices the refund from the stored reason at
    -- insert time, and once the return is resolved the ledger
    -- refuses refund legs outright — so a correction allowed ONLY
    -- at resolution would always arrive too late to price the
    -- refund. resolveReturn must therefore write the corrected
    -- reason FIRST (its own order update), then the refund legs,
    -- then the resolving update.
    -- (M36) The team correction arm now requires a fault
    -- prefix on the NEW reason and no longer allows 'resolved'
    -- as the new status: a correction that lands with the
    -- resolving update would arrive after the refund legs were
    -- priced from the old reason (the legs are written before
    -- the resolving update), so the correction must be its own
    -- update while the return is still open — exactly what
    -- resolveReturn already does.
    if v_owner and OLD.return_status = 'opened'
      and NEW.return_status = 'opened'
      and (NEW.return_reason like 'Seller fault%' or NEW.return_reason like 'Buyer fault%') then
      null;
    elsif not (v_is_buyer and NEW.return_status = 'opened'
            and OLD.return_status is distinct from 'opened') then
      raise exception 'The return reason can only be set when the return is opened.';
    end if;
  end if;

  -- 11) Rider details (M19 Decision 6). The team may set them
  -- any time, as before. The SELLER may also set them, but ONLY
  -- for their own order, ONLY while the order is held or shipped,
  -- and ONLY when the order is SAME-CITY — ship_to_state equals
  -- the listing's state AND ship_to_country equals the listing's
  -- country (looked up below; a missing ship_to_country on a
  -- pre-M25 order counts as the listing's country, as in
  -- pm_validate_order_insert). The transport name plays no part:
  -- any free-text transport qualifies when the order is
  -- same-city. Every other status or actor is still team-only,
  -- and a rider edit may not smuggle a status change with it.
  if (NEW.rider_name is distinct from OLD.rider_name
      or NEW.rider_phone is distinct from OLD.rider_phone) then
    -- (M25 shipping change) Same-city is judged from the listing,
    -- not from a courier name (see §11 above).
    select state, country into v_listing_state, v_listing_country
      from public.listings where id = OLD.listing_id;
    -- (M20 §12-C) The team may set rider details any time
    -- EXCEPT on a terminal order, and never smuggled with a status
    -- change.
    if v_owner and NEW.status = OLD.status
      and OLD.status not in ('cancelled', 'refunded', 'released') then
      null;
    elsif v_is_seller
      and OLD.status in ('held', 'shipped')
      and OLD.ship_to_state is not distinct from v_listing_state
      and coalesce(OLD.ship_to_country, v_listing_country) is not distinct from v_listing_country
      and NEW.status = OLD.status
      -- (Milestone 24) No rider edits while a dispute is open —
      -- the rider details are part of what the team is reviewing.
      and not coalesce(OLD.frozen, false)
    then
      if NEW.rider_name is not null and btrim(NEW.rider_name) = '' then
        raise exception 'The rider name cannot be empty.';
      end if;
      if NEW.rider_phone is not null
        and NEW.rider_phone !~ '^\+?[0-9][0-9 ()-]{6,14}$' then
        raise exception 'That rider phone number does not look right.';
      end if;
    else
      raise exception 'Only the PulseMarket team can set rider details, except the seller for a held or shipped same-city order.';
    end if;
  end if;

  return NEW;
end;
$$;
drop trigger if exists pm_validate_order_update_trg on public.orders;
create trigger pm_validate_order_update_trg
  before update on public.orders
  for each row execute function public.pm_validate_order_update();

-- ===========================================================================
-- §14) m9+m10 — pm_no_duplicate_withdrawal(), carried forward from
--   supabase/milestone-35.sql §2 with TWO changes, both marked
--   (M36) and verified by diff:
--     (a) the per-user advisory lock is taken inside this function
--         before the EXISTS check (same key the validation trigger
--         uses, 727001 + hashtext(user_id)).
--     (b) notes compare whitespace- and case-insensitively on both
--         sides (lower + regexp_replace '\s').
--   The zz_ trigger is re-created, as in M35 (the 'zz_' prefix keeps
--   it firing after pm_validate_ledger_insert_trg).
-- ===========================================================================
create or replace function public.pm_no_duplicate_withdrawal()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if NEW.kind <> 'withdrawal' then
    return NEW;
  end if;
  -- (M36) Take the per-user advisory lock inside this function
  -- too: the validation trigger already holds it for
  -- withdrawals, but this function must not depend on trigger
  -- order — two concurrent payouts queue here and the second
  -- one sees the first one's row. Re-taking a lock already
  -- held in this transaction is a no-op.
  perform pg_advisory_xact_lock(727001, hashtext(NEW.user_id::text));
  if exists (
    select 1 from public.wallet_ledger
    where user_id = NEW.user_id
      and kind = 'withdrawal'
      and amount = NEW.amount
      and coalesce(currency, 'NGN') = coalesce(NEW.currency, 'NGN')
      -- (M36) Notes compare whitespace- and case-insensitively:
      -- 'Payout 1' and 'payout  1' are the same payout.
      and coalesce(lower(regexp_replace(note, '\s', '', 'g')), '') = coalesce(lower(regexp_replace(NEW.note, '\s', '', 'g')), '')
      and created_at >= now() - interval '10 minutes'
  ) then
    raise exception 'A payout of the same amount was just recorded for this seller — check the ledger before recording it again.';
  end if;
  return NEW;
end;
$$;
drop trigger if exists zz_no_duplicate_withdrawal_trg on public.wallet_ledger;
create trigger zz_no_duplicate_withdrawal_trg
before insert on public.wallet_ledger
for each row execute function public.pm_no_duplicate_withdrawal();

-- ===========================================================================
-- §15) m11 — wallet_ledger.created_at is now stamped by the
--   database, never trusted from the caller. The duplicate-
--   withdrawal check reads created_at (last 10 minutes), so a
--   caller backdating created_at could slip a second identical
--   payout past it. A dedicated BEFORE INSERT trigger (not inside
--   pm_validate_ledger_insert, which returns early when
--   auth.uid() is null — pg_cron / SQL Editor rows would keep a
--   caller-supplied timestamp). No app or RPC code sets created_at
--   on ledger rows today, so stamping it changes nothing honest.
--   Trigger name sorts before pm_validate_ledger_insert_trg, so
--   the stamp lands before the duplicate check reads it.
-- ===========================================================================
create or replace function public.pm_stamp_ledger_created_at()
returns trigger
language plpgsql
as $$
begin
  NEW.created_at := now();
  return NEW;
end;
$$;

drop trigger if exists pm_stamp_ledger_created_at_trg on public.wallet_ledger;
create trigger pm_stamp_ledger_created_at_trg
before insert on public.wallet_ledger
for each row execute function public.pm_stamp_ledger_created_at();

-- ===========================================================================
-- §16) m15 — respond_offer(), carried forward from
--   supabase/milestone-35.sql §1 with ONE change, marked (M36) and
--   verified by diff: the 7-day age check moves to just after the
--   participant check and the self-decline early return, so
--   authorisation errors come first. The check itself is unchanged.
-- ===========================================================================
create or replace function public.respond_offer(p_message_id uuid, p_status text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller uuid := auth.uid();
  v_msg public.messages%rowtype;
  v_buyer uuid;
  v_seller uuid;
  v_conv_id uuid;
  v_listing_id uuid;
  v_listing_status text;
begin
  if p_message_id is null then
    raise exception 'An answer needs an offer.';
  end if;
  if p_status not in ('accepted', 'declined') then
    raise exception 'An offer can only be accepted or declined.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to answer this offer.';
  end if;

  -- (Milestone 23) Lock the conversation row FIRST, then the
  -- message row. The old order (message first, conversation
  -- second) could deadlock on two opposite accepts: each locked a
  -- different message row, then each waited on the other's lock
  -- (one on the conversation row, one on the message row in the
  -- mass-decline below). Locking the conversation first
  -- serialises all answers in one conversation. The message is
  -- still re-checked after its lock below, because another answer
  -- could have landed between the unlocked read here and the
  -- message lock.
  select conversation_id into v_conv_id
  from public.messages
  where id = p_message_id;
  if v_conv_id is null then
    raise exception 'Offer not found.';
  end if;
  select buyer_id, seller_id, listing_id into v_buyer, v_seller, v_listing_id
  from public.conversations
  where id = v_conv_id
  for update;
  if v_buyer is null then
    raise exception 'That offer has no conversation.';
  end if;

  -- Lock the message row: concurrent answers queue here, so
  -- only the first one sees 'pending'.
  select * into v_msg
  from public.messages
  where id = p_message_id
  for update;

  if not found then
    raise exception 'Offer not found.';
  end if;
  if v_msg.kind <> 'offer' then
    raise exception 'Only an offer can be accepted or declined.';
  end if;
  if coalesce(v_msg.offer_status, '') <> 'pending' then
    raise exception 'This offer was already answered.';
  end if;
  if v_msg.offer_amount is null then
    raise exception 'This offer has no amount to accept or decline.';
  end if;
  -- (M21) A ₦0 offer must never be accepted: it would set
  -- agreed_price = 0, which the order insert then refuses, leaving
  -- a stuck agreed price. Declining it is still allowed.
  if p_status = 'accepted' and v_msg.offer_amount <= 0 then
    raise exception 'An offer must be more than ₦0 to accept.';
  end if;
  -- (M28) The above-asking refusal at ACCEPT time is removed. The
  -- app still refuses an above-asking offer when it is SENT
  -- (chat.js sendOffer), and the offer amount is the buyer's own
  -- committed number — but if the seller lowers the price AFTER
  -- the offer, the honest accept was refused even though the offer
  -- was valid when sent. The buyer can never be overcharged by
  -- this: createOrder charges min(agreed price, listing price).
  -- (Milestone 23) The conversation row is already locked above
  -- (before the message row) — see the lock-order note there.
  if v_caller <> v_buyer and v_caller <> v_seller then
    raise exception 'Only a participant of this chat can answer an offer.';
  end if;
  -- (M28) A sender may decline (withdraw) their own offer — the
  -- message-update trigger already allows it, but this RPC refused
  -- both accept and decline, so withdrawing your own offer through
  -- the RPC was impossible. Withdrawal only ever removes an offer,
  -- so it returns early here, before the blocked / verification
  -- gates below (which are for answering someone else's offer).
  -- Accepting your own offer stays refused.
  if v_caller = v_msg.sender_id then
    if p_status = 'accepted' then
      raise exception 'You cannot accept your own offer.';
    end if;
    update public.messages
    set offer_status = 'declined'
    where id = v_msg.id;
    return;
  end if;
  -- (M36, moved from above the participant check — M35 put it
  -- first) Authorisation errors come first: a stranger, or the
  -- offer's own sender, gets their own error, not the stale-offer
  -- one. The check itself is unchanged: a stale offer must never
  -- be accepted — the app refuses offers over 7 days old (chat.js
  -- respondOffer), but a phone clock set back, or a direct RPC
  -- call, could accept a 3-week-old offer on a repriced item and
  -- set agreed_price to the stale discount. Server now() is the
  -- clock here, never the caller's. Declines skip this check
  -- entirely — withdrawing your own offer must always work (the
  -- self-decline early return above runs before this check). A
  -- missing created_at fails open (the comparison is NULL), same
  -- as the app rule.
  if p_status = 'accepted'
    and v_msg.created_at is not null
    and v_msg.created_at < now() - interval '7 days' then
    raise exception 'This offer is over 7 days old — ask for a fresh offer.';
  end if;
  -- Blocked students cannot answer offers (M18 §10, same rule as
  -- the message-update trigger).
  if exists (
    select 1 from public.blocked_users b
    where (b.blocker_id = v_buyer and b.blocked_id = v_seller)
       or (b.blocker_id = v_seller and b.blocked_id = v_buyer)
  ) then
    raise exception 'You cannot answer an offer in a chat with a blocked student.';
  end if;
  -- Offer answers stay gated even when the chat has an open order
  -- (D-1 exempts plain messages only).
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'You cannot answer this offer — one of the students in this chat is no longer verified.';
  end if;

  -- (Milestone 24) A price already agreed cannot be overwritten
  -- by accepting a later offer: the mass-decline below only
  -- declines offers pending AT accept time, so an offer sent after
  -- the agreement (a direct API call — the app refuses them in
  -- sendOffer) could otherwise move the agreed price. The earlier
  -- accepted offer stands; decline the new one instead. (An
  -- already-accepted offer can never reach here: it is not
  -- 'pending', so the check above refuses it.)
  if p_status = 'accepted' then
    if exists (
      select 1 from public.conversations
      where id = v_conv_id and agreed_price is not null
    ) then
      raise exception 'A price was already agreed for this item — no more offers can be accepted.';
    end if;
  end if;

  -- (M30) An offer can only be ACCEPTED while the listing is still
  -- on the market. A second conversation could accept its offer
  -- after buyer A had already reserved the item, and the stale
  -- agreed price became usable if buyer A's order was later
  -- cancelled. The app refuses it first (chat.js respondOffer);
  -- this is the server backstop, including for direct RPC calls.
  -- The listing row is locked FOR UPDATE so a concurrent accept
  -- and a reservation serialise (the order-insert trigger locks
  -- the same row). Declines skip this check entirely — a
  -- withdrawal must always work.
  if p_status = 'accepted' then
    select status into v_listing_status
    from public.listings where id = v_listing_id for update;
    if v_listing_status is null then
      raise exception 'That item no longer exists.';
    end if;
    if v_listing_status <> 'active' then
      raise exception 'This item is no longer available — the offer cannot be accepted.';
    end if;
    if exists (
      select 1 from public.orders o
      where o.listing_id = v_listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      raise exception 'This item already has an open order — the offer cannot be accepted.';
    end if;
  end if;

  -- Flip the offer first: the conversation-update trigger requires
  -- a matching accepted offer before it lets the agreed price move.
  update public.messages
  set offer_status = p_status
  where id = v_msg.id;

  if p_status = 'accepted' then
    update public.conversations
    set agreed_price = v_msg.offer_amount
    where id = v_msg.conversation_id;
    -- (M22) Answer ALL other pending offers in this conversation,
    -- including ones this caller sent, so only one offer can stand
    -- accepted at a time. (M21 declined only the other student's:
    -- your own pending offers stayed open and the other student
    -- could still accept one, leaving two 'accepted' offers. The
    -- message-update trigger now lets a sender decline — withdraw —
    -- their own offer, so this no longer rolls the accept back.)
    update public.messages
    set offer_status = 'declined'
    where conversation_id = v_msg.conversation_id
      and kind = 'offer'
      and coalesce(offer_status, '') = 'pending'
      and id <> v_msg.id;
  end if;
  -- A decline flips the message only (above). A pending offer never
  -- set the agreed price, so nothing is cleared: an agreed price
  -- equal to this amount belongs to a different, still-valid accepted
  -- offer and must stay. Clearing it here would raise 'An agreed
  -- price cannot be removed.' from the conversation trigger and roll
  -- the whole answer back, stranding the offer as pending forever.
end;
$$;
-- ===========================================================================
-- §17) m22 — pm_validate_checkpoint_insert(), carried forward from
--   supabase/milestone-16.sql (the only definition) with ONE change,
--   marked (M36) and verified by diff: a checkpoint is refused
--   while the order is frozen (coalesce(v_order.frozen, false)).
--   The trigger is re-created, as in M16.
-- ===========================================================================
create or replace function public.pm_validate_checkpoint_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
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
  return NEW;
end;
$$;
drop trigger if exists pm_validate_checkpoint_insert_trg on public.shipping_checkpoints;
create trigger pm_validate_checkpoint_insert_trg
  before insert on public.shipping_checkpoints
  for each row execute function public.pm_validate_checkpoint_insert();

-- ===========================================================================
-- §18) m24 — resubmit_verification(), carried forward from
--   supabase/milestone-25.sql (the latest definition) with ONE
--   change, marked (M36) and verified by diff: a resubmit that
--   sends back exactly the same two photo URLs is refused (at
--   least one must differ from the row's current id_front_url /
--   id_back_url). The revoke/grant lines are the M25 ones.
-- ===========================================================================
create or replace function public.resubmit_verification(p_front_url text, p_back_url text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_front text;
  v_back text;
  v_account_type text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to resubmit your verification.';
  end if;
  if p_front_url is null or btrim(p_front_url) = ''
    or p_back_url is null or btrim(p_back_url) = '' then
    raise exception 'Add photos of the front and back of your student ID.';
  end if;
  if p_front_url = p_back_url then
    raise exception 'The front and back photos must be different files.';
  end if;
  -- (M18) CRITICAL FIX: the app stores BARE storage paths
  -- ('<uid>/front-<ms>.jpg'), never public URLs — see
  -- src/lib/listings.js. M17's '%verification-ids/<uid>/%' pattern
  -- could never match a bare path, so EVERY resubmit was refused
  -- and a rejected student could never resubmit. The path must
  -- start with the caller's own uid folder, and the object must
  -- actually exist in the private bucket.
  if split_part(p_front_url, '?', 1) not like auth.uid()::text || '/%'
    or split_part(p_back_url, '?', 1) not like auth.uid()::text || '/%'
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'verification-ids'
        and name = split_part(p_front_url, '?', 1)
    )
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'verification-ids'
        and name = split_part(p_back_url, '?', 1)
    ) then
    raise exception 'The ID photos must be photos you uploaded from this app.';
  end if;
  select status, id_front_url, id_back_url, account_type into v_status, v_front, v_back, v_account_type
    from public.verifications
    where user_id = auth.uid();
  if not found then
    raise exception 'You have no verification to resubmit — submit it first.';
  end if;
  -- (M25) Student RPC only: an ordinary row must use the face
  -- verification flow (resubmit_face_verification in §7).
  if v_account_type = 'ordinary' then
    raise exception 'This is for student verifications — ordinary (non-student) verifications use the face verification flow.';
  end if;
  -- (M20) Rejected rows resubmit as before. A pending row resubmits
  -- ONLY when it is missing a photo — the rows M17 let through
  -- without photos. A pending row with both photos uses Replace
  -- photos instead (and, until APP-1 is fixed, the team rejects it
  -- so the student can resubmit normally).
  if v_status = 'pending review' then
    if nullif(btrim(coalesce(v_front, '')), '') is not null
      and nullif(btrim(coalesce(v_back, '')), '') is not null then
      raise exception 'Your photos are already in — use Replace photos while you wait, or wait for the team review.';
    end if;
  elsif v_status <> 'rejected' then
    raise exception 'Only a rejected verification can be resubmitted.';
  end if;
  -- (M36) A resubmit must actually change a photo: submitting
  -- the same two URLs again is a no-op that would otherwise flip
  -- a rejected row back to 'pending review' with nothing new for
  -- the team to review. v_front / v_back are the row's current
  -- URLs, loaded above.
  if p_front_url = v_front and p_back_url = v_back then
    raise exception 'Submit different ID photos — these are the same photos that were already rejected.';
  end if;
  -- Transaction-local flag (gone at commit) that the update trigger
  -- in section 6 recognises. Set it here, inside the RPC, and
  -- nowhere else: the app cannot set it through PostgREST.
  perform set_config('pulsemarket.verification_resubmit', 'true', true);
  update public.verifications
    set status = 'pending review',
        id_front_url = p_front_url,
        id_back_url = p_back_url,
        -- (M19) A resubmit clears the rejection reason and note.
        rejection_reason = null,
        rejection_note = null
    where user_id = auth.uid();
end;
$$;
revoke execute on function public.resubmit_verification(text, text) from public;
grant execute on function public.resubmit_verification(text, text) to authenticated;

-- ===========================================================================
-- §19) B5 — Evidence 10-per-kind cap, race-proof. The app already
--   refuses a 10th recording of one kind per order
--   (src/lib/evidence.js), but that is a read-then-insert check:
--   two devices uploading at once could both read 9 and both
--   write, landing 11. This BEFORE INSERT trigger takes a
--   transaction advisory lock on the order first (key 727002 —
--   a different keyspace from the 727001 withdrawal lock), then
--   counts the kind and refuses at 10. Kinds are the evidence
--   table's own list (packing, unboxing, dispute, handoff,
--   waybill, receipt, return).
-- ===========================================================================
create or replace function public.pm_cap_evidence_per_kind()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count integer;
begin
  perform pg_advisory_xact_lock(727002, hashtext(NEW.order_id::text));
  select count(*) into v_count
  from public.evidence
  where order_id = NEW.order_id
    and kind = NEW.kind;
  if v_count >= 10 then
    raise exception 'Only 10 evidence files of one kind can be added for one order.';
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_cap_evidence_per_kind_trg on public.evidence;
create trigger pm_cap_evidence_per_kind_trg
before insert on public.evidence
for each row execute function public.pm_cap_evidence_per_kind();

-- ===========================================================================
-- §20) m14 — One scheduled pickup ticket per (chat, spot, date,
--   time), with the spot normalised (btrim + lower) so 'Police
--   station' and 'police station ' cannot double-book the same
--   meetup. M33 §2 already created pickup_tickets_one_scheduled_idx
--   on the raw spot; this adds the normalised index alongside it
--   (the old index is left in place — dropping it is a separate
--   decision). Time-format normalisation stays app-side, as agreed.
--   Same guarded DO-block pattern as M33 §2: if normalised
--   duplicates already exist the index is NOT created and the file
--   carries on with a notice — clean them up by hand and re-run
--   this section.
-- ===========================================================================
do $$
begin
  if exists (
    select 1
    from public.pickup_tickets
    where status = 'scheduled'
    group by conversation_id, btrim(lower(meetup_spot)), date, time
    having count(*) > 1
  ) then
    raise notice 'Duplicate scheduled pickup tickets exist (same chat, spot, date and time) — clean them up by hand first, then re-run this section. Index NOT created.';
  else
    create unique index if not exists pickup_tickets_one_scheduled_norm_idx
      on public.pickup_tickets (conversation_id, btrim(lower(meetup_spot)), date, time)
      where status = 'scheduled';
  end if;
end $$;

-- ===========================================================================
-- §21) Shipping neighbour map — pm_shipping_fee(p_seller_state,
--   p_ship_to_state), carried forward from supabase/milestone-15.sql
--   (the only definition of the 2-arg form; M20/M25 only call it
--   and M26's 5-arg overload delegates to it, so the 5-arg form
--   needs no change) with ONLY the neighbour map replaced, verified
--   by diff (only the map lines differ) and by a symmetry check on
--   the generated SQL (every pair appears in both states' lists).
--   The map is now the full 36-state + FCT list, identical to the
--   NEIGHBOURING_STATES map the app is switching to in
--   src/lib/payments.js — same state names, same pairs (the FCT key
--   is the literal string 'FCT - Abuja', matching NIGERIAN_STATES
--   in src/lib/data.js). Corrections vs the old 17-state map:
--   Cross River was listed with no neighbours at all; Oyo–Ondo and
--   Osun–Edo were listed but share no border and are removed;
--   Plateau, Kano, Enugu, Kaduna, Niger, Anambra, Imo, Delta, Edo,
--   Kwara, Ondo, Ogun and Osun were all incomplete. Fees are
--   unchanged: same state 1500, neighbouring 2500, far 3500.
--   NOTE: validate-m25-tests.sql T26–T30 call the 2-arg form — a
--   neighbouring pair that changed (e.g. Oyo–Ondo, now far) changes
--   those expected fees; re-check T26–T30 before running them.
-- ===========================================================================
create or replace function public.pm_shipping_fee(p_seller_state text, p_ship_to_state text)
returns integer
language sql
immutable
as $$
  select case
    when p_seller_state is null or p_ship_to_state is null
      or p_seller_state = p_ship_to_state then 1500
    when (p_seller_state = 'Abia' and p_ship_to_state in ('Anambra', 'Imo', 'Rivers', 'Akwa Ibom', 'Ebonyi', 'Cross River', 'Enugu'))
      or (p_seller_state = 'Adamawa' and p_ship_to_state in ('Taraba', 'Gombe', 'Borno'))
      or (p_seller_state = 'Akwa Ibom' and p_ship_to_state in ('Abia', 'Cross River', 'Rivers'))
      or (p_seller_state = 'Anambra' and p_ship_to_state in ('Enugu', 'Imo', 'Abia', 'Delta', 'Kogi', 'Edo'))
      or (p_seller_state = 'Bauchi' and p_ship_to_state in ('Kano', 'Jigawa', 'Yobe', 'Gombe', 'Taraba', 'Plateau', 'Kaduna'))
      or (p_seller_state = 'Bayelsa' and p_ship_to_state in ('Rivers', 'Delta'))
      or (p_seller_state = 'Benue' and p_ship_to_state in ('Nasarawa', 'Taraba', 'Cross River', 'Ebonyi', 'Enugu', 'Kogi'))
      or (p_seller_state = 'Borno' and p_ship_to_state in ('Yobe', 'Gombe', 'Adamawa'))
      or (p_seller_state = 'Cross River' and p_ship_to_state in ('Benue', 'Ebonyi', 'Abia', 'Akwa Ibom'))
      or (p_seller_state = 'Delta' and p_ship_to_state in ('Edo', 'Ondo', 'Anambra', 'Imo', 'Rivers', 'Bayelsa'))
      or (p_seller_state = 'Ebonyi' and p_ship_to_state in ('Enugu', 'Abia', 'Cross River', 'Benue'))
      or (p_seller_state = 'Edo' and p_ship_to_state in ('Delta', 'Ondo', 'Kogi', 'Anambra'))
      or (p_seller_state = 'Ekiti' and p_ship_to_state in ('Ondo', 'Osun', 'Kwara', 'Kogi'))
      or (p_seller_state = 'Enugu' and p_ship_to_state in ('Anambra', 'Ebonyi', 'Benue', 'Kogi', 'Abia'))
      or (p_seller_state = 'FCT - Abuja' and p_ship_to_state in ('Niger', 'Kaduna', 'Nasarawa', 'Kogi'))
      or (p_seller_state = 'Gombe' and p_ship_to_state in ('Bauchi', 'Yobe', 'Borno', 'Adamawa', 'Taraba'))
      or (p_seller_state = 'Imo' and p_ship_to_state in ('Anambra', 'Rivers', 'Abia', 'Delta'))
      or (p_seller_state = 'Jigawa' and p_ship_to_state in ('Kano', 'Bauchi', 'Yobe', 'Katsina'))
      or (p_seller_state = 'Kaduna' and p_ship_to_state in ('Niger', 'Katsina', 'Kano', 'Plateau', 'Nasarawa', 'FCT - Abuja', 'Zamfara', 'Bauchi'))
      or (p_seller_state = 'Kano' and p_ship_to_state in ('Kaduna', 'Katsina', 'Jigawa', 'Bauchi', 'Plateau'))
      or (p_seller_state = 'Katsina' and p_ship_to_state in ('Kaduna', 'Kano', 'Jigawa', 'Zamfara'))
      or (p_seller_state = 'Kebbi' and p_ship_to_state in ('Sokoto', 'Zamfara', 'Niger'))
      or (p_seller_state = 'Kogi' and p_ship_to_state in ('Niger', 'Kwara', 'Ekiti', 'Ondo', 'Edo', 'Anambra', 'Enugu', 'Benue', 'Nasarawa', 'FCT - Abuja'))
      or (p_seller_state = 'Kwara' and p_ship_to_state in ('Niger', 'Kogi', 'Ekiti', 'Osun', 'Oyo'))
      or (p_seller_state = 'Lagos' and p_ship_to_state in ('Ogun'))
      or (p_seller_state = 'Nasarawa' and p_ship_to_state in ('Kaduna', 'Plateau', 'Taraba', 'Benue', 'Kogi', 'FCT - Abuja', 'Niger'))
      or (p_seller_state = 'Niger' and p_ship_to_state in ('Kwara', 'Kogi', 'FCT - Abuja', 'Kaduna', 'Zamfara', 'Kebbi', 'Nasarawa', 'Plateau'))
      or (p_seller_state = 'Ogun' and p_ship_to_state in ('Lagos', 'Oyo', 'Osun', 'Ondo'))
      or (p_seller_state = 'Ondo' and p_ship_to_state in ('Edo', 'Delta', 'Ogun', 'Osun', 'Ekiti', 'Kogi'))
      or (p_seller_state = 'Osun' and p_ship_to_state in ('Oyo', 'Kwara', 'Ekiti', 'Ondo', 'Ogun'))
      or (p_seller_state = 'Oyo' and p_ship_to_state in ('Kwara', 'Osun', 'Ogun'))
      or (p_seller_state = 'Plateau' and p_ship_to_state in ('Kaduna', 'Kano', 'Bauchi', 'Taraba', 'Nasarawa', 'Niger'))
      or (p_seller_state = 'Rivers' and p_ship_to_state in ('Imo', 'Abia', 'Akwa Ibom', 'Delta', 'Bayelsa'))
      or (p_seller_state = 'Sokoto' and p_ship_to_state in ('Zamfara', 'Kebbi'))
      or (p_seller_state = 'Taraba' and p_ship_to_state in ('Adamawa', 'Gombe', 'Bauchi', 'Plateau', 'Nasarawa', 'Benue'))
      or (p_seller_state = 'Yobe' and p_ship_to_state in ('Bauchi', 'Gombe', 'Borno', 'Jigawa'))
      or (p_seller_state = 'Zamfara' and p_ship_to_state in ('Sokoto', 'Katsina', 'Kaduna', 'Niger', 'Kebbi'))
    then 2500
    else 3500
  end;
$$;
-- End of milestone-36.sql. Verify with V1–V22 in the header,
-- then record the run (date + who ran it) in the milestone log as usual.
