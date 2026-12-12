-- ===========================================================================
-- PIN LOCK — delivery PIN locks after 2 wrong tries (Richard's choice,
-- 2026-12-11; NOT 5 like the handoff code).
--
-- Why this file exists: the delivery PIN is still checked in the
-- browser, not by the server — orders.js confirmDelivery and
-- shipping.js confirmDeliveryWithPin compare the typed PIN against
-- order.delivery_pin client-side, and the app never calls the
-- verify_delivery_pin RPC (milestone-36.sql §2 built the table and
-- the RPC; the app switch, step 2 of 2, was never done). A
-- server-side lock alone would never see a wrong guess, so this
-- file does BOTH halves together: the app switch (see the app
-- changes in ~/workspace/pulsemarket-pin-lock-push/) and the lock.
--
-- What it does, smallest that actually locks:
--   §1  delivery_pins gains attempts + locked (the table exists
--       live since M36; nothing writes to it yet).
--   §2  record_delivery_pin() — the seller records the PIN in the
--       table when shipping proof lands (submitShippingProof calls
--       it with the same PIN it saves on the order row).
--   §3  verify_delivery_pin() rewritten — atomic count, lock at 2,
--       same pattern as verify_seller_code (milestone-15.sql), plus
--       a legacy fallback that seeds the row from orders.delivery_pin
--       for orders shipped before this fix.
--   §4  unlock_delivery_pin() — team-only unlock, same shape as
--       unlockHandoff (handoff.js).
--   §5  security_log whitelist + 'wrong_pin', 'pin_locked',
--       'pin_unlocked' (carried from milestone-55.sql).
--   §6  pm_rate_limit_security_log() carried from milestone-55.sql
--       §5 + the PIN exemption (same flag shape as the handoff
--       exemption, M54 M3 / M55 L1).
--
-- What it does NOT do (Richard's open pick, stays open): the PIN
-- storage question — buyer-only PIN table vs a server right/wrong
-- check. This fix uses the existing delivery_pins table + RPC.
-- orders.delivery_pin is NOT dropped and NOT changed (M36 step 2
-- says so); the PIN is still cleared server-side on delivery by
-- the order trigger (M52 §9, carried in M54 §6).
--
-- RUN ORDER: after the M54 fix and the M55 run (see
-- ~/workspace/pulsemarket-pin-lock-push/README.md — if this file
-- runs BEFORE M54/M55, their §5 trigger + whitelist sections must
-- be rebuilt first to carry the PIN exemption and the three new
-- actions, or M54/M55 would wipe them).
--
-- Idempotent: run twice, no error. Every section guards itself.
-- ===========================================================================

-- ===========================================================================
-- §1) delivery_pins: attempt counter + lock flag.
-- The table exists live since M36 §2 (order_id PK/FK, pin 6-digit
-- CHECK, created_at). Nothing writes to it yet — no app path and no
-- later milestone touches it — so the columns land empty and every
-- live row (none) starts at 0 attempts, unlocked.
-- ===========================================================================
do $$
begin
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'delivery_pins'
      and column_name = 'attempts'
  ) then
    alter table public.delivery_pins
      add column attempts integer not null default 0;
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'delivery_pins'
      and column_name = 'locked'
  ) then
    alter table public.delivery_pins
      add column locked boolean not null default false;
  end if;
end $$;

-- ===========================================================================
-- §2) record_delivery_pin(p_order_id, p_pin) — NEW.
-- The seller records the PIN in delivery_pins at shipping-proof
-- time. submitShippingProof calls this right after the order flips
-- to 'shipped', with the same PIN it just saved on the order row.
-- The PIN must match the order row: the mirror can never disagree
-- with what the buyer must type. A re-record writes the same PIN
-- again and must NOT reset the count or clear a lock (2026-12-12
-- morning check — see the note at the insert below).
-- ===========================================================================
create or replace function public.record_delivery_pin(p_order_id uuid, p_pin text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
begin
  if p_order_id is null then
    return false;
  end if;
  if auth.uid() is null then
    raise exception 'Sign in first to record the delivery PIN.';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then
    raise exception 'Order not found.';
  end if;
  -- Only the seller who set the PIN, on a shipped shipping order.
  if v_order.seller_id <> auth.uid() then
    raise exception 'Only the seller of this order can record its delivery PIN.';
  end if;
  if v_order.delivery_method <> 'shipping' then
    raise exception 'A delivery PIN is only for shipped orders.';
  end if;
  if v_order.status <> 'shipped' then
    raise exception 'The delivery PIN can only be recorded once the order has shipped.';
  end if;
  if btrim(coalesce(p_pin, '')) !~ '^[0-9]{6}$' then
    raise exception 'The delivery PIN must be 6 digits.';
  end if;
  -- Bind the mirror to the order row: the recorded PIN must be the
  -- one the seller already saved on the order, so the two can never
  -- disagree about what the buyer must type.
  if v_order.delivery_pin is null then
    raise exception 'This order has no delivery PIN yet — the seller has not submitted shipping proof.';
  end if;
  if btrim(p_pin) <> v_order.delivery_pin then
    raise exception 'The delivery PIN does not match the one saved on this order.';
  end if;
  -- (2026-12-12 morning check) Re-recording must NOT reset the
  -- counter or the lock: the seller could call this after every
  -- 2 wrong guesses and quietly un-lock the PIN, bypassing the
  -- team-only unlock. The PIN is bound to the order row above,
  -- so a re-record can only ever write the same PIN.
  insert into public.delivery_pins (order_id, pin, attempts, locked)
  values (p_order_id, btrim(p_pin), 0, false)
  on conflict (order_id) do update
    set pin = excluded.pin;
  return true;
end;
$$;

revoke execute on function public.record_delivery_pin(uuid, text) from public;
grant execute on function public.record_delivery_pin(uuid, text) to authenticated;

-- ===========================================================================
-- §3) verify_delivery_pin(p_order_id, p_pin) — REWRITTEN.
-- Was milestone-36.sql §2: a plain comparison, no counter, no lock,
-- and nothing ever called it. Now the handoff pattern
-- (verify_seller_code, milestone-15.sql), lock at 2:
--   * the PIN row is locked FOR UPDATE first, so parallel guesses
--     queue and each one sees the fresh count;
--   * a wrong guess increments attempts in ONE update and locks at
--     >= 2, then returns false (never raises: an exception would
--     undo the counting);
--   * a correct guess resets attempts to 0. The handoff never
--     resets — a scanned handoff is done — but a PIN check is a
--     gate before the delivery flip, and a failed flip must be
--     retryable, so a stale count must not lock a buyer who typed
--     it right after one slip;
--   * a locked PIN raises (same as a locked handoff in
--     verify_seller_code), so the app can tell "locked, call the
--     team" apart from "wrong, 1 try left";
--   * a malformed PIN (not 6 digits) returns false and never
--     counts — a typo is not a guess (the app refuses one before
--     calling, as scanSellerCode does for the seller code; this
--     is the backstop for a direct API call).
-- Legacy fallback: an order shipped before this fix has its PIN
-- only on the order row, so there is no delivery_pins row to lock.
-- The first check seeds the row from orders.delivery_pin — a
-- correct guess opens it clean, a wrong guess counts as the first
-- of 2. Without this, buyers on pre-fix orders could never confirm
-- delivery at all.
-- Logging: 'wrong_pin' on every wrong guess, 'pin_locked' on the
-- locking guess, both written by this RPC under the
-- 'pulsemarket.pin_rpc' flag (same shape as 'pulsemarket.handoff_rpc'
-- for verify_seller_code — §6 exempts flagged rows). The inserts
-- are best-effort: a logging failure must never roll back the
-- count and the lock.
-- ===========================================================================
create or replace function public.verify_delivery_pin(p_order_id uuid, p_pin text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_row public.delivery_pins%rowtype;
  v_attempts integer;
  v_typed text;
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
  -- A malformed PIN is not a guess: it never reaches the count.
  v_typed := btrim(coalesce(p_pin, ''));
  if v_typed !~ '^[0-9]{6}$' then
    return false;
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then
    raise exception 'Order not found.';
  end if;
  -- A closed order has no delivery to confirm.
  if v_order.status in ('delivered', 'released', 'cancelled', 'refunded', 'returned') then
    raise exception 'This order is closed — there is no delivery to confirm.';
  end if;
  -- (2026-12-12 morning check) Guesses only count at handover:
  -- before shipping (reserved/paid/held) or while frozen in a
  -- dispute, a wrong PIN used to count and lock, so the buyer
  -- could arrive at handover already locked.
  if v_order.status <> 'shipped' then
    raise exception 'The delivery PIN is checked once the parcel has shipped.';
  end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;
  -- Lock the PIN row first: concurrent guesses for this order queue
  -- here, so each one sees the fresh attempt count (same pattern as
  -- verify_seller_code, milestone-15.sql).
  select * into v_row from public.delivery_pins where order_id = p_order_id for update;
  if not found then
    -- No PIN row yet — the order shipped before this fix, so the
    -- PIN lives only on the order row. Seed the row from it. The
    -- ON CONFLICT arm covers two guesses landing at once: the
    -- loser re-reads the row the winner seeded and carries on
    -- down the normal path below.
    if v_order.delivery_pin is null then
      return false;
    end if;
    insert into public.delivery_pins (order_id, pin, attempts, locked)
    values (p_order_id, v_order.delivery_pin, 0, false)
    on conflict (order_id) do nothing;
    select * into v_row from public.delivery_pins where order_id = p_order_id for update;
  end if;
  if v_row.locked then
    raise exception 'This delivery PIN is locked after 2 wrong tries — ask the PulseMarket team to unlock it.';
  end if;
  -- From here on the log rows below are written by this RPC, so the
  -- flag tells the rate-limit trigger they are exempt (same shape
  -- as 'pulsemarket.handoff_rpc' for verify_seller_code). The flag
  -- is transaction-local and cannot be set through the API.
  perform set_config('pulsemarket.pin_rpc', 'true', true);
  if v_typed = v_row.pin then
    -- Correct PIN: the count resets, so a buyer who typed it right
    -- after one slip is never locked by a stale count.
    update public.delivery_pins set attempts = 0 where order_id = p_order_id;
    return true;
  end if;
  -- Wrong PIN: count it atomically, lock at 2 — then return false
  -- (never raise here: an exception would undo the counting).
  update public.delivery_pins
  set attempts = attempts + 1
  where order_id = p_order_id
  returning attempts into v_attempts;
  if v_attempts >= 2 then
    update public.delivery_pins set locked = true where order_id = p_order_id;
  end if;
  -- Logging must never roll back the count: the inserts below are
  -- best-effort, so a throttled log still leaves the lock standing.
  begin
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'wrong_pin',
            'Wrong delivery PIN attempt ' || v_attempts || ' of 2 for order ' || v_order.code || '.');
    if v_attempts >= 2 then
      insert into public.security_log (user_id, order_id, action, detail)
      values (auth.uid(), p_order_id, 'pin_locked',
              'Delivery PIN locked after ' || v_attempts || ' wrong PINs for order ' || v_order.code || '.');
    end if;
  exception when others then
    null;
  end;
  return false;
end;
$$;

revoke execute on function public.verify_delivery_pin(uuid, text) from public;
grant execute on function public.verify_delivery_pin(uuid, text) to authenticated;

-- ===========================================================================
-- §4) unlock_delivery_pin(p_order_id) — NEW, team-only.
-- Same shape as unlockHandoff (handoff.js): only the PulseMarket
-- team unlocks it, unlocking resets the attempt count so the buyer
-- can try the PIN again. It must be an RPC (not a direct update
-- like unlockHandoff) because delivery_pins has no UPDATE policy —
-- only the SELECT policy from M36 §2 — so no app user can write
-- the row directly. Returns true when a row was reset, false when
-- there was nothing locked to unlock. The log row is best-effort
-- like §3 (a logging failure must never roll back the unlock).
-- ===========================================================================
create or replace function public.unlock_delivery_pin(p_order_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_updated integer;
begin
  if p_order_id is null then
    return false;
  end if;
  if auth.uid() is null then
    raise exception 'Sign in first to unlock a delivery PIN.';
  end if;
  -- Team only: the owner email, same as unlockHandoff's app-side
  -- check (handoff.js) and the delivery_pins read policy (M36 §2).
  if (auth.jwt() ->> 'email') <> 'pulsemarketsupport@gmail.com' then
    raise exception 'Only the PulseMarket team can unlock a delivery PIN.';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then
    raise exception 'Order not found.';
  end if;
  update public.delivery_pins
  set attempts = 0, locked = false
  where order_id = p_order_id and (locked = true or attempts > 0);
  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    return false;
  end if;
  perform set_config('pulsemarket.pin_rpc', 'true', true);
  begin
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'pin_unlocked',
            'Delivery PIN unlocked by the PulseMarket team for order ' || v_order.code || ' — the buyer can try the PIN again.');
  exception when others then
    null;
  end;
  return true;
end;
$$;

revoke execute on function public.unlock_delivery_pin(uuid) from public;
grant execute on function public.unlock_delivery_pin(uuid) to authenticated;

-- ===========================================================================
-- §5) security_log action whitelist + the three PIN actions.
-- Carried from milestone-55.sql (the latest list) with ONLY the
-- three additions. Same guarded DO-block pattern (NOT VALID, so
-- pre-existing rows never block it; duplicate_object swallowed on
-- a re-run). Without this, the §3/§4 log rows are refused by the
-- CHECK and — because the inserts sit inside best-effort blocks —
-- silently lost; with it, wrong guesses and locks stay auditable.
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
      'handoff_confirmed', 'reserved_order_expired',
      'dispute_resolved_notified', 'release_notified',
      'partial_release', 'seller_flagged', 'seller_unflagged',
      'return_shipping_set', 'return_share_paid', 'return_booked',
      'confirm_notified', 'paid_notified', 'delivery_notified',
      'shipping_fee_set',
      'wrong_pin', 'pin_locked', 'pin_unlocked'
    )) not valid;
exception when duplicate_object then
  null;
end $$;

-- ===========================================================================
-- §6) pm_rate_limit_security_log() — carried forward from
-- milestone-55.sql §5 (the latest definition) with ONLY the (PIN
-- LOCK) change — see the mark inside. The trigger caps security_log
-- at 20 rows per caller per minute, and the RPCs in §3/§4 write
-- their own log rows inside the same transaction as the count, so
-- without an exemption a throttled log would roll back the attempt
-- count and the lock with it — the exact trap M54 M3 fixed for the
-- handoff. The exemption is flag-gated (only rows the PIN RPCs
-- write) and capped at 60 per caller per minute, mirroring M55 L1.
-- ===========================================================================
create or replace function public.pm_rate_limit_security_log()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count integer;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  -- (M54) M3: 'wrong_code' / 'handoff_locked' were FULLY exempt
  -- from the rate limit, so an order participant could flood
  -- security_log with those actions forever and drown the audit
  -- trail. Only rows written by the verify_seller_code RPC stay
  -- exempt: the RPC sets the transaction-local flag
  -- 'pulsemarket.handoff_rpc' = 'true' before it logs (M23 §10),
  -- and the flag cannot be set through the API. NOTE the value
  -- is 'true', not 'on' — the flag is set with set_config(...,
  -- 'true', true); gating on 'on' would never match and the
  -- rate limit would refuse the RPC's own logging, rolling back
  -- the attempt count and breaking the 5-attempt lock. A direct
  -- insert of these actions (no flag) now counts against the
  -- caller's 20/minute bucket like any other action.
  if NEW.action in ('wrong_code', 'handoff_locked')
    and coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false) then
    -- (M55) L1: the exemption was per-order, not per-caller — a
    -- buyer on N meetup orders could write ~6N exempt rows (5
    -- attempts + lock per order) and flood the audit trail. Cap
    -- exempt rows per caller per minute (60 — twelve orders'
    -- worth of full attempt runs); past that, fall through to
    -- the normal 20/minute bucket below, which refuses.
    select count(*) into v_count
      from public.security_log
      where user_id = auth.uid()
        and action in ('wrong_code', 'handoff_locked')
        and created_at >= now() - interval '1 minute';
    if v_count < 60 then
      return NEW;
    end if;
  end if;
  -- (PIN LOCK) Same shape for the PIN RPCs: 'wrong_pin' /
  -- 'pin_locked' / 'pin_unlocked' rows written by verify_delivery_pin
  -- and unlock_delivery_pin stay exempt, but only while the
  -- 'pulsemarket.pin_rpc' flag is set (the RPCs set it before they
  -- log) and only up to 60 per caller per minute — a caller with
  -- many shipped orders could otherwise flood the audit trail two
  -- guesses at a time. A direct insert of these actions (no flag)
  -- counts against the caller's 20/minute bucket like any other
  -- action. The RPCs also swallow log failures (§3/§4), so even a
  -- refused log row can never roll back the count or the lock.
  if NEW.action in ('wrong_pin', 'pin_locked', 'pin_unlocked')
    and coalesce(current_setting('pulsemarket.pin_rpc', true) = 'true', false) then
    select count(*) into v_count
      from public.security_log
      where user_id = auth.uid()
        and action in ('wrong_pin', 'pin_locked', 'pin_unlocked')
        and created_at >= now() - interval '1 minute';
    if v_count < 60 then
      return NEW;
    end if;
  end if;
  -- (Milestone 26, M13) NULL-user_id rows have their OWN bucket
  -- now — they no longer count against any attributed caller's
  -- 20/minute limit. Milestone 24 scoped the NULL rows per
  -- order, but a NULL flood for one order still denied audit
  -- logging to that order's buyer and seller (shared fate within
  -- the order). A NULL row now counts only against the NULL
  -- bucket for its own order (20/minute, same cap), and an
  -- attributed row counts only against its own caller's bucket
  -- (user_id = auth.uid(), 20/minute). A NULL flood can still
  -- only block NULL logging for that order — never an attributed
  -- caller's logging. The `>= 20` cap from Milestone 24 is
  -- unchanged: the cap is enforced at 20, not 21.
  if NEW.user_id is null then
    select count(*) into v_count
      from public.security_log
      where user_id is null
        and order_id is not distinct from NEW.order_id
        and created_at >= now() - interval '1 minute';
  else
    select count(*) into v_count
      from public.security_log
      where user_id = auth.uid()
        and created_at >= now() - interval '1 minute';
  end if;
  if v_count >= 20 then
    raise exception 'Too many security events — wait a minute before logging another.';
  end if;
  return NEW;
end;
$$;

-- ===========================================================================
-- MANUAL V-TESTS (run after pin-lock, in the SQL Editor, as a signed-in
-- test user — replace the ids with real ones from the live tables;
-- the buyer is the order's buyer, the seller the order's seller).
--   V1 — Wrong PIN once: select verify_delivery_pin(order, '000000')
--     on a shipped order with a recorded PIN — expect false, and
--     delivery_pins shows attempts = 1, locked = false.
--   V2 — Wrong PIN twice: a second wrong guess — expect false,
--     attempts = 2, locked = true; a third call raises 'This
--     delivery PIN is locked after 2 wrong tries'.
--   V3 — Correct PIN after 1 wrong: wrong once, then the real PIN
--     — expect true, attempts back to 0, locked = false.
--   V4 — Malformed PIN: '123', 'abcdef', '' — expect false, and
--     attempts unchanged (no count burned).
--   V5 — Legacy row: delete the delivery_pins row for a shipped
--     order, then the real PIN — expect true and the row re-seeded
--     with attempts = 0.
--   V6 — Legacy wrong guess: no row, wrong PIN — expect false and
--     the row seeded with attempts = 1.
--   V7 — Team unlock: lock a PIN (V2), then as the team select
--     unlock_delivery_pin(order) — expect true, attempts = 0,
--     locked = false; the real PIN works again after.
--   V8 — Unlock with nothing locked: select unlock_delivery_pin
--     on an unlocked order — expect false, nothing changes.
--   V9 — Non-buyer verify: as the seller or a stranger, select
--     verify_delivery_pin(order, '000000') — expect 'Only the buyer
--     of this order can check its delivery PIN.'
--   V10 — Record guards: record_delivery_pin as a non-seller —
--     expect 'Only the seller…'; as the seller with a PIN that
--     differs from orders.delivery_pin — expect 'does not match
--     the one saved on this order'; as the seller on an order with
--     no PIN — expect 'no delivery PIN yet'; on a not-yet-shipped
--     order — expect 'has shipped'; with a malformed PIN — expect
--     'must be 6 digits'.
--   V11 — Record twice: record the same PIN again — expect true,
--     and attempts/locked UNCHANGED (re-record never un-locks).
--   V12 — Rate-limit cap: with the pin_rpc flag set, 60 pin rows
--     in a minute land; the 61st falls through to the 20/minute
--     bucket and is refused.
--   V13 — Idempotency: run this whole file a second time — expect
--     it to complete with no error and no change.
-- ===========================================================================
