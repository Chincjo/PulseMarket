-- ===========================================================================
-- Milestone 33 — Night deep check 2026-12-02 (fixes).
--   Source: the night deep check 2026-12-02. Every finding below was
--   re-verified claim by claim against the live files before building
--   (including two corrections to the sweep reports — see §4 notes).
--   The app-code fixes for the same check ship in the working tree
--   with this change (orders.js stranded-hold reconcile + cancel
--   re-read + refund release guard, wallet.js withdrawal recording +
--   Admin record-payout form, disputes.js unfreeze read errors,
--   listings.js photo-owner check + boosted fetch, chat.js offer
--   expiry + pickup cancel + duplicate fail-closed, evidence.js
--   duration seek check, App.jsx checked push-up re-read + foreign
--   device-copy gate, and the page fixes).
--
--   §1 — agreed price is now also cleared when an order is REFUNDED.
--     M31's trigger only fires on the transition into 'cancelled',
--     but refundHeldOrder flips held/shipped/delivered -> 'refunded'
--     and puts the listing back to active — with nothing clearing
--     agreed_price. After a team refund the pair was then locked at
--     the dead deal's price: Checkout kept charging it and sendOffer
--     refuses any new offer while one is set, so the pair could
--     never renegotiate in that chat. Same no-other-open-order guard
--     as the cancel branch.
--   §2 — one scheduled pickup ticket per (chat, spot, date, time).
--     The app refuses exact duplicates, but the check is read-then-
--     insert, so two devices/tabs can still race past it. A partial
--     unique index is the backstop. Skipped with a notice (not an
--     error) when duplicate scheduled tickets already exist — the
--     team cleans those up by hand first, then runs ONLY this
--     section's DO block alone (never the whole file again — see
--     the run warning below).
--   §3 — the team can now record a hand withdrawal payout in the
--     ledger. The M28 ledger trigger already supports withdrawal
--     legs (per-user advisory lock + per-currency balance check) but
--     required NEW.user_id = auth.uid(), so only the seller
--     themselves could write one — and the app never wrote any, so
--     a paid-out seller still showed the full available balance and
--     could be paid twice. The owner bypass (pm_is_owner(), the
--     same JWT-email check the rest of the system uses) lets the
--     team record a payout for the seller. The RLS insert policy
--     ("Order participants write ledger", milestone-6.sql) already
--     allows the owner email, so no policy change is needed. The
--     app-side recordWithdrawalPayout refuses when the seller's
--     available balance is short; the trigger remains the hard
--     backstop.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule — the
--      withdrawal record function fails plainly until §3 runs, and
--      the agreed-price clear needs the app's refund flow, which
--      is already live).
--   2) Run supabase/milestone-32.sql FIRST (still unrun), then
--      this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-32.sql.
--      milestone-31.sql already ran ONCE on 2026-12-01 (~21:02 UTC,
--      verified live: LYD = 210, both M31 functions exist) — do NOT
--      run it again. NEVER re-run THIS file after milestone-34.sql
--      or milestone-36.sql have run: a re-run would silently
--      DOWNGRADE pm_validate_ledger_insert to the M33 version,
--      losing the 'cancelled' + currency + return-open checks M34
--      and M36 added. Run it once and check the verification
--      steps. (Only §2's DO block may ever be run alone — see §2.)
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1  A refunded order clears its agreed price:
--         update orders set status='refunded' where id='<a test
--         order in held>' returning ... — check conversations for
--         that listing show agreed_price null afterwards. (Or trust
--         the trigger body: select pg_get_functiondef(oid) from
--         pg_proc where proname =
--         'pm_clear_agreed_price_on_order_cancel' — expect the
--         'cancelled', 'refunded' condition.)
--   V2  The pickup index exists:
--         select indexname from pg_indexes where indexname =
--         'pickup_tickets_one_scheduled_idx'; — expect 1 row (or a
--         notice at run time if duplicates blocked it).
--   V3  The ledger trigger allows an owner withdrawal:
--         select pg_get_functiondef(oid) from pg_proc where
--         proname = 'pm_validate_ledger_insert' — expect the
--         pm_is_owner() bypass in the withdrawal branch.
--   V4  Ordinary flows still work: a seller withdrawal still needs
--         their own available balance (trigger refuses otherwise),
--         and a non-owner still cannot write a withdrawal for
--         someone else.
-- ===========================================================================

-- ===========================================================================
-- Milestone 33, §1: clear agreed_price on refund as well as cancel.
--   Carried forward from supabase/milestone-31.sql:186-212 — the ONLY
--   change is the transition condition (verified by diff: one line).
--   The trigger fires AFTER UPDATE, so the order is already
--   'refunded' when the guard runs; the no-other-open-order check
--   keeps the conversation gate from refusing the clear and rolling
--   the refund back. A second refund of the same order cannot
--   re-fire (OLD.status is already 'refunded').
--   Verify: V1 above.
--   Idempotent: create or replace + drop/create trigger — a re-run
--   installs the same body again.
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
      update public.conversations
      set agreed_price = null
      where listing_id = NEW.listing_id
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
-- Milestone 33, §2: one scheduled pickup ticket per (chat, spot,
--   date, time). Backstop for the app's read-then-insert duplicate
--   check (chat.js schedulePickup), which races across devices.
--   A failed insert comes back as error code 23505, which the app
--   maps to "already planned" (chat.js schedulePickup maps the
--   23505 insert error to that reason) — the team never has to
--   clean up a double-booked meetup from a race.
--   Verify: V2 above.
--   Idempotent: the DO block skips index creation when duplicates
--   exist (notice, not error) and `if not exists` skips a re-run.
-- ===========================================================================

do $$
begin
  if exists (
    select 1
    from public.pickup_tickets
    where status = 'scheduled'
    group by conversation_id, meetup_spot, date, time
    having count(*) > 1
  ) then
    raise notice 'Duplicate scheduled pickup tickets exist — clean them up by hand first, then run ONLY this section''s DO block again (never the whole file — a full re-run after M34/M36 would downgrade pm_validate_ledger_insert). Index NOT created.';
  else
    create unique index if not exists pickup_tickets_one_scheduled_idx
      on public.pickup_tickets (conversation_id, meetup_spot, date, time)
      where status = 'scheduled';
  end if;
end $$;

-- ===========================================================================
-- Milestone 33, §3: team (owner) may record a withdrawal payout for
--   a seller. Carried forward from supabase/milestone-28.sql:862-
--   1391 (pm_validate_ledger_insert, the LIVE version — no later
--   file redefines it) — the ONLY change is the withdrawal user
--   check (verified by diff: one line). The per-currency balance
--   check and the per-user advisory lock below it are untouched, so
--   an owner payout still cannot exceed the seller's available
--   balance in that currency, and two concurrent payouts still
--   serialise. The owner email check is pm_is_owner() (JWT email =
--   'pulsemarketsupport@gmail.com', milestone-14.sql).
--   Verify: V3 + V4 above.
--   Idempotent: create or replace — a re-run installs the same body
--   again. The trigger on wallet_ledger already exists and is not
--   re-created here.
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
      -- the seller never shipped, with no return open.
      if coalesce(v_order.return_status, '') <> 'opened'
        and v_order.status not in ('reserved', 'paid')
        and not (public.pm_is_owner() and v_order.status in ('held', 'shipped', 'delivered')) then
        raise exception 'A refund out of hold needs an open return, or a team refund of a held, shipped or delivered order.';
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
-- Milestone 33 — end. Notes on sweep claims checked and NOT fixed:
--   * verify_seller_code frozen check: already live. The sweep read
--     the milestone-15 version, but the LIVE version (milestone-24
--     §9, carried from M23) already refuses frozen orders before
--     the code comparison, so a frozen handoff cannot be scanned
--     and no security-log gap exists. No change made here.
--   * Evidence 10-per-kind cap + status list (evidence.js) and the
--     2s chat throttle: both still app-only with no DB backstop.
--     A trigger for the evidence cap needs the role-per-kind
--     mapping nailed down first, and a server throttle needs a
--     decision on which send paths it covers — both left as known
--     open items, not guessed at here.
--   * Shipped-order ghost exit (a shipped order whose buyer never
--     confirms sits held for ever): still needs Richard's decision
--     on what the exit should be. No sweep touches 'shipped'.
-- ===========================================================================
