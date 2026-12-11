-- ===========================================================================
-- Milestone 51 — Dispute & return flow (Richard's design, 2026-12-09):
--   the buyer agrees to the dispute terms before a dispute opens,
--   both sides show evidence, return shipping is split equally, and
--   the team can pay the seller part of the held money and pause a
--   seller's account when a side does not cooperate.
--
--   STATUS: UNRUN. Run ONCE in the Supabase SQL Editor, top to
--   bottom, AFTER M49 and M50 have both run. Code first, then SQL
--   is the rule — the app code for this milestone is pushed first
--   (agreement page, 48h window, return-shipping panel, partial
--   release, pause account); this file is the database half.
--   NEVER re-run any of M31–M50 after this file runs:
--     milestone-50.sql — it would downgrade release_order (§7) to
--       the pre-partial version, so a later release would pay the
--       seller the full amount on top of a partial release.
--     milestone-36.sql — it would downgrade the ledger trigger
--       (§4) and auto_release_overdue_orders (§8) the same way.
--     milestone-49.sql / milestone-47.sql — same downgrade rule
--       as M50 (see its header). The earlier never-re-run rules
--       still stand (M31–M46, M7, M10–M17, M44 after M47, M45
--       after M46, M46 after M47, M48 after M49 is NOT a rule).
--   This file itself is idempotent (create or replace, add column
--   if not exists, guarded DO blocks), but NEVER re-run it after a
--   later milestone redefines one of its functions — check the
--   latest milestone first.
--
--   §1 — disputes gains two columns: agreement_accepted_at (when
--     the buyer tapped "I agree" on the dispute agreement page)
--     and resolution_outcome (what the team decided: refund_return,
--     release_full, release_part, other). The app writes both; the
--     team-only update policy already covers them.
--   §2 — NEW table public.return_shipping: one row per order. The
--     team sets the return shipping cost and any GIG discount; the
--     shares are equal (buyer takes the odd naira when the net is
--     odd — buyer_share = floor(net/2), seller_share = the rest).
--     Each side pays their share by hand into the PulseMarket
--     account (Moniepoint bridge — the app never moves this money);
--     the team marks each share paid, then books the return. RLS:
--     team only writes; buyer/seller read their own order's row.
--   §3 — wallet_ledger kind CHECK gains 'partial_release' (same
--     guarded drop/re-add pattern as M22's bucket check), and the
--     security_log action whitelist gains the new team actions
--     (partial_release, seller_flagged, seller_unflagged,
--     return_shipping_set, return_share_paid, return_booked) plus
--     'dispute_resolved_notified' and 'release_notified' — the app
--     has written those two markers since M20/M19 and the M36
--     whitelist refused them, so the dedup markers never landed
--     (best-effort writes hid it).
--   §4 — pm_validate_ledger_insert(), carried forward from
--     milestone-36.sql (the latest definition) with ONLY the
--     (M51) changes: a new 'partial_release' branch (team only,
--     only while a dispute is open, only on a shipped/delivered
--     order, capped at the seller's remaining payout), and every
--     release / refund amount prices the remainder after partial
--     releases (v_partial). With no partial releases v_partial is
--     0 and every amount is byte-identical to M36.
--   §5 — NEW partial_release_order(p_order_id, p_amount, p_reason):
--     team only, locks the order, pays part of the held money to
--     the seller as two 'partial_release' legs (held -amount,
--     available +amount) and returns the seller's remaining payout.
--     Refuses a cash order, an order that has not shipped, no open
--     dispute, an open return, an already released/refunded order,
--     and an amount over the remainder. Deliberately allowed while
--     the order is frozen — the dispute is the reason it exists.
--   §6 — NEW set_verification_flagged(p_user_id, p_flagged,
--     p_reason): team only. Pauses (flagged=true) or unpauses a
--     seller's account — flagged already blocks new chats and new
--     listings (M19/M25) — and logs it. The money stays frozen
--     through the dispute itself; this is the account half of
--     "withhold the seller's account and money".
--   §7 — release_order(), carried forward from
--     milestone-50.sql §3 (the latest definition) with ONLY the
--     (M51) change: v_held_out / v_avail_in subtract partial
--     releases already paid. The half-move completion checks
--     compare against the same amounts, so they inherit it.
--   §8 — auto_release_overdue_orders(), carried forward from
--     milestone-36.sql (the latest definition) with ONLY the
--     (M51) change: v_held_out / v_release_in subtract partial
--     releases already paid, so the 48h sweep pays the remainder
--     only. A dispute still blocks it outright (M36 guard).
--
--   NOT built here (needs Richard's decision — do not build):
--     * The release-blocking refund-due flag (the open HIGH):
--       after a dispute is RESOLVED the order unfreezes with
--       delivered_at already 48h+ old, so release can pay the
--       seller before the team's manual refund. This milestone
--       records the team's decision (resolution_outcome) and the
--       return-shipping split so the flag can be added later as
--       one guard on release_order / auto_release: refuse while a
--       refund is due on the order. Until then the team must send
--       the refund by hand right after resolving refund_return,
--       before anyone releases.
--     * The standalone return flow (openReturn/resolveReturn in
--       src/lib/shipping.js) keeps its fault-based return-shipping
--       rule (seller fault: seller pays; buyer fault: buyer pays).
--       The equal split in §2 applies to dispute outcomes only.
--       Whether standalone returns should also split equally is
--       an open question for Richard.
--
--   VERIFY AFTER RUNNING (V1 needs no test data; V2–V5 need the
--   two-account test — the scratch tests in
--   ~/workspace/pulsemarket-m51-scratch/ already prove the SQL
--   logic on a local database):
--   V1  Installation evidence: the live bodies contain the new
--         markers —
--           select pg_get_functiondef('public.pm_validate_ledger_insert()'::regprocedure);
--         expect 'partial_release' and 'A partial release needs
--         an open dispute on this order.' in the body.
--           select pg_get_functiondef('public.partial_release_order(uuid, integer, text)'::regprocedure);
--         expect 'Partial release — team paid the seller part of
--         the held money' in the body.
--           select pg_get_functiondef('public.release_order(uuid)'::regprocedure);
--         expect 'v_partial' in the body (and the M50 marker
--         'and d.status in ('open', 'under_review')' still there).
--           select pg_get_functiondef('public.auto_release_overdue_orders()'::regprocedure);
--         expect 'v_partial' in the body.
--           select * from public.return_shipping; — expect 0 rows,
--         no error (table exists, RLS on).
--   V2  Return shipping split (§2): as the team, on a delivered
--         order resolved refund_return, set cost 7000, GIG
--         discount 500 — expect buyer_share 3250, seller_share
--         3250. Set cost 7001, discount 0 — expect buyer 3500,
--         seller 3501. Mark one share paid, try to book — expect
--         a refusal (both shares must be in first).
--   V3  Partial release (§5): on a delivered order with an open
--         dispute, as the team, pay part of the seller's payout —
--         expect the two 'partial_release' legs and the remaining
--         payout returned. Pay more than the remainder — expect a
--         refusal. Pay with no open dispute — expect a refusal.
--         Pay as a non-team caller — expect a refusal.
--   V4  Remainder math (§4/§7/§8): after a partial release,
--         release the order — expect the seller to get the
--         remainder only (item + shipping - advance - partial),
--         not the full amount. Refund instead on a second order —
--         expect the buyer to get item + shipping less the
--         partial. A second partial over the remainder — expect a
--         refusal.
--   V5  Nothing else changed: repeat the M50 V1–V7 checks —
--         expect the same results as before M51. A release with
--         no partial releases must pay exactly what M50 paid.
--
-- End of milestone-51.sql. Verify with V1–V5 above, then record the
-- run (date + who ran it) in the milestone log as usual.
-- ===========================================================================

-- ===========================================================================
-- §1) disputes: record the agreement and the outcome.
--   agreement_accepted_at — when the buyer tapped "I agree" on the
--   dispute agreement page (the dispute cannot be filed without it).
--   resolution_outcome — what the team decided when resolving:
--   'refund_return' (refund + parcel goes back), 'release_full'
--   (release the held money to the seller), 'release_part' (part of
--   the held money to the seller), 'other' (decided another way).
--   The team-only update policy already covers both columns.
-- ===========================================================================
alter table public.disputes
  add column if not exists agreement_accepted_at timestamptz;

alter table public.disputes
  add column if not exists resolution_outcome text
    check (resolution_outcome in ('refund_return', 'release_full', 'release_part', 'other'));

-- ===========================================================================
-- §2) NEW table public.return_shipping — the equal split for a
--   dispute that ends in refund + return. One row per order. The
--   team sets the cost (the GIG quote) and any GIG discount; the
--   net (cost - discount) is split equally — buyer_share is
--   floor(net/2), seller_share is the rest, so the odd naira goes
--   to the seller. Each side pays their share BY HAND into the
--   PulseMarket account (Moniepoint bridge); the team marks each
--   share paid once the transfer lands, then books the return and
--   records the booking reference. The app never moves this money.
--   The CHECK on the shares is the backstop: the two shares must
--   always add up to the net cost.
-- ===========================================================================
create table if not exists public.return_shipping (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders (id) on delete cascade,
  dispute_id uuid references public.disputes (id) on delete set null,
  cost integer not null check (cost > 0),
  gig_discount integer not null default 0 check (gig_discount >= 0),
  buyer_share integer not null check (buyer_share >= 0),
  seller_share integer not null check (seller_share >= 0),
  buyer_paid_at timestamptz,
  seller_paid_at timestamptz,
  booked_at timestamptz,
  booking_ref text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (gig_discount < cost),
  check (buyer_share + seller_share = cost - gig_discount)
);

create index if not exists return_shipping_order_idx
  on public.return_shipping (order_id);

alter table public.return_shipping enable row level security;

-- The buyer, the seller, or the team reads the split for an order.
drop policy if exists "Return shipping readable by order parties" on public.return_shipping;
create policy "Return shipping readable by order parties"
  on public.return_shipping for select
  using (
    (auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com'
    or exists (
      select 1 from public.orders o
      where o.id = return_shipping.order_id
        and (o.buyer_id = auth.uid() or o.seller_id = auth.uid())
    )
  );

-- Only the team writes the split (set cost, mark shares paid, book).
drop policy if exists "Only the team writes return shipping" on public.return_shipping;
create policy "Only the team writes return shipping"
  on public.return_shipping for insert
  with check ((auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com');

drop policy if exists "Only the team updates return shipping" on public.return_shipping;
create policy "Only the team updates return shipping"
  on public.return_shipping for update
  using ((auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com')
  with check ((auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com');

-- No delete policy: a split is never deleted, only superseded by a
-- corrected one (the app refuses edits once the return is booked).

-- ===========================================================================
-- §3) Ledger kind CHECK gains 'partial_release' (same guarded
--   drop/re-add pattern as M22's bucket check: the old constraint
--   is found by matching its definition, so a renamed constraint
--   never blocks the migration), and the security_log action
--   whitelist gains the new team actions. The whitelist is
--   re-created whole (M36 pattern): the old list plus
--   'partial_release', 'seller_flagged', 'seller_unflagged',
--   'return_shipping_set', 'return_share_paid', 'return_booked',
--   and 'dispute_resolved_notified' + 'release_notified' — the app
--   has written those two markers since M20/M19 and the M36
--   whitelist refused them, so the dedup markers never landed
--   (the writes are best-effort, which hid it).
-- ===========================================================================
do $$
declare
  v_conname text;
begin
  select conname into v_conname
  from pg_constraint
  where conrelid = 'public.wallet_ledger'::regclass
    and contype = 'c'
    and pg_get_constraintdef(oid) ilike '%kind%';
  if v_conname is not null then
    execute format('alter table public.wallet_ledger drop constraint %I', v_conname);
  end if;
end $$;
alter table public.wallet_ledger
  add constraint wallet_ledger_kind_check
  check (kind in ('hold', 'release', 'refund', 'shipping_advance', 'withdrawal', 'debt', 'repayment', 'partial_release'));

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
      'return_shipping_set', 'return_share_paid', 'return_booked'
    )) not valid;
exception when duplicate_object then
  null;
end $$;

-- ===========================================================================
-- §4) pm_validate_ledger_insert(), carried forward from milestone-36.sql (the latest definition) with ONLY the (M51) changes — see the (M51) marks inside.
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
  v_partial integer := 0;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'partial_release')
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
    -- (M51) Partial releases already paid to the seller on this
    -- order (kind 'partial_release', bucket 'available') — the
    -- seller's payout already taken. Every amount below that
    -- prices the seller's remaining payout subtracts it, so a
    -- later release or refund can never pay the same money twice.
    select coalesce(sum(amount), 0) into v_partial
    from public.wallet_ledger
    where order_id = NEW.order_id
      and kind = 'partial_release'
      and bucket = 'available';
  end if;

  -- Frozen money does not move: the team resolves the dispute first.
  -- (M51) 'partial_release' is deliberately NOT in this list: a
  -- partial release is paid WHILE the dispute is open, so the order
  -- is frozen by design. The partial_release branch below only ever
  -- lets the team write it, and only while a dispute is open.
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
              and amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0)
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
      if NEW.amount <> -(v_order.total - v_advance - v_partial) then
        raise exception 'A release must take exactly what is still held (total minus any advance and any partial release already paid).';
      end if;
    elsif NEW.bucket = 'available' then
      -- The full release, or the remaining-shipping leg of a
      -- buyer-fault return (the buyer gets the item price back, the
      -- seller keeps the rest of the shipping fee).
      if NEW.amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0)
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
                and amount = -(v_order.total - v_advance - v_partial)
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
        and NEW.amount = greatest(v_order.shipping_fee - v_advance - v_partial, 0) then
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
        or NEW.amount <> -(v_order.total - v_advance - v_partial) then
        raise exception 'A refund must take exactly what is still held (total minus any advance and any partial release already paid).';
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
          or NEW.amount <> v_order.item_price + v_order.shipping_fee - v_partial then
          raise exception 'A team refund pays the buyer the item price plus the shipping fee, less any partial release already paid to the seller — the fees stay with PulseMarket.';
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
          if NEW.amount <> v_order.total - v_partial then
            raise exception 'A seller-fault refund pays the buyer the order total in full, less any partial release already paid to the seller.';
          end if;
        elsif v_order.return_reason like 'Buyer fault%' then
          if NEW.amount <> v_order.item_price - greatest(v_partial + v_advance - v_order.shipping_fee, 0) then
            raise exception 'A buyer-fault refund pays the buyer the item price only, less any partial release that already ate into it.';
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
  elsif NEW.kind = 'partial_release' then
    -- (M51) Part of the held money paid to the seller early, by the
    -- team, while a dispute is open (the buyer is not cooperating).
    -- The partial comes out of the seller's payout — item price +
    -- shipping fee, minus the advance already paid — so every later
    -- release / refund above prices the remainder (v_partial).
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can pay the seller part of the held money.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never release held money.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A partial release pays the seller of the order.';
    end if;
    if v_order.status not in ('shipped', 'delivered') then
      raise exception 'A partial release needs an order that has shipped.';
    end if;
    -- A partial release only ever happens while a dispute is open
    -- on this order — and never after the money already moved in
    -- full (release / refund legs) or while a return owns it.
    if not exists (
      select 1 from public.disputes d
      where d.order_id = NEW.order_id
        and d.status in ('open', 'under_review')
    ) then
      raise exception 'A partial release needs an open dispute on this order.';
    end if;
    if coalesce(v_order.return_status, '') = 'opened' then
      raise exception 'A return is open — the held money cannot be partly released.';
    end if;
    if exists (
      select 1 from public.wallet_ledger
      where order_id = NEW.order_id and kind in ('release', 'refund')
    ) then
      raise exception 'This order was already released or refunded — there is no held money left to partly release.';
    end if;
    if NEW.bucket = 'held' then
      if NEW.amount >= 0
        or NEW.amount < -greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0) then
        raise exception 'A partial release must take part of what the seller is still owed.';
      end if;
    elsif NEW.bucket = 'available' then
      if NEW.amount <= 0
        or NEW.amount > greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0) then
        raise exception 'A partial release must pay the seller part of what they are still owed.';
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'partial_release' and bucket = 'held'
      ) then
        raise exception 'A partial release to the seller needs its held leg first.';
      end if;
    else
      raise exception 'A partial release moves money between held and available only.';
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
    -- 'shipping_advance', 'withdrawal', 'debt', 'repayment',
    -- 'partial_release') and all eight kinds have a branch above,
    -- so no honest insert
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
-- §5) NEW partial_release_order(p_order_id, p_amount, p_reason).
--   Team only. Pays part of the held money to the seller as two
--   'partial_release' legs (held -amount, available +amount) and
--   returns the seller's remaining payout. Deliberately allowed
--   while the order is frozen — the dispute is the reason it
--   exists. The ledger trigger (§4) re-checks every bound below,
--   so a direct leg insert cannot bypass them either.
-- ===========================================================================
create or replace function public.partial_release_order(p_order_id uuid, p_amount integer, p_reason text)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller uuid := auth.uid();
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_partial integer := 0;
  v_remaining integer;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can pay the seller part of the held money.';
  end if;
  if p_order_id is null then
    raise exception 'A partial release needs an order.';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'A partial release needs an amount over 0.';
  end if;
  if v_reason is null then
    raise exception 'Say why the seller is being paid part of the money.';
  end if;
  if char_length(v_reason) > 280 then
    raise exception 'Keep the reason under 280 characters.';
  end if;

  -- Lock the order row first: concurrent partial releases queue
  -- here, and the sums below are read after the lock.
  select * into v_order
  from public.orders
  where id = p_order_id
  for update;
  if not found then
    raise exception 'Order not found.';
  end if;

  if v_order.payment_method <> 'held' then
    raise exception 'Cash orders are settled face to face — there is no held money to partly release.';
  end if;
  if v_order.status not in ('shipped', 'delivered') then
    raise exception 'This order is % — there is no held money to partly release.', v_order.status;
  end if;
  -- The dispute is the reason: the buyer is not cooperating, so
  -- the team pays the seller part of the money now. No open
  -- dispute, no partial release.
  if not exists (
    select 1 from public.disputes d
    where d.order_id = v_order.id
      and d.status in ('open', 'under_review')
  ) then
    raise exception 'A partial release needs an open dispute on this order.';
  end if;
  if coalesce(v_order.return_status, '') = 'opened' then
    raise exception 'A return is open — the held money cannot be partly released.';
  end if;
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind in ('release', 'refund')
  ) then
    raise exception 'This order was already released or refunded — there is no held money left to partly release.';
  end if;

  select coalesce(sum(amount), 0) into v_advance
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'shipping_advance'
    and bucket = 'available';

  select coalesce(sum(amount), 0) into v_partial
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'partial_release'
    and bucket = 'available';

  -- The seller's remaining payout: item price + shipping fee,
  -- minus the advance already paid and minus partial releases
  -- already paid. A partial can never be more than that.
  v_remaining := greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0);
  if p_amount > v_remaining then
    raise exception 'The seller is only owed % more on this order — a partial release cannot be more than that.', v_remaining;
  end if;

  -- Held leg first, then the available leg (the ledger trigger
  -- requires the held leg to exist before the available leg).
  insert into public.wallet_ledger
    (order_id, user_id, bucket, kind, amount, note, created_by)
  values
    (v_order.id, v_order.seller_id, 'held', 'partial_release', -p_amount,
     'Partial release — team paid the seller part of the held money for order ' || v_order.code || ': ' || v_reason,
     v_caller);

  insert into public.wallet_ledger
    (order_id, user_id, bucket, kind, amount, note, created_by)
  values
    (v_order.id, v_order.seller_id, 'available', 'partial_release', p_amount,
     'Partial release — team paid the seller part of the held money for order ' || v_order.code || ': ' || v_reason,
     v_caller);

  insert into public.security_log (user_id, order_id, action, detail)
  values (v_caller, v_order.id, 'partial_release',
          'Partial release of ' || p_amount || ' to the seller for order ' || v_order.code || ': ' || v_reason);

  return v_remaining - p_amount;
end;
$$;

revoke execute on function public.partial_release_order(uuid, integer, text) from public;
grant execute on function public.partial_release_order(uuid, integer, text) to authenticated;

-- ===========================================================================
-- §6) NEW set_verification_flagged(p_user_id, p_flagged, p_reason).
--   Team only. Pauses (flagged=true) or unpauses a seller's
--   account. Flagged already blocks new chats (M19) and new
--   listings (M25) — so pausing is the account half of "withhold
--   the seller's account and money". The money half is the dispute
--   freeze itself: the order stays frozen while the dispute is
--   open. The reason is required and logged.
-- ===========================================================================
create or replace function public.set_verification_flagged(p_user_id uuid, p_flagged boolean, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can pause or unpause an account.';
  end if;
  if p_user_id is null then
    raise exception 'Pausing an account needs a student.';
  end if;
  if p_flagged is null then
    raise exception 'Say whether to pause or unpause this account.';
  end if;
  if v_reason is null then
    raise exception 'Say why this account is being paused or unpaused.';
  end if;
  if char_length(v_reason) > 280 then
    raise exception 'Keep the reason under 280 characters.';
  end if;

  update public.verifications
  set flagged = p_flagged
  where user_id = p_user_id;
  if not found then
    raise exception 'That student has no verification record.';
  end if;

  insert into public.security_log (user_id, order_id, action, detail)
  values (p_user_id, null,
          case when p_flagged then 'seller_flagged' else 'seller_unflagged' end,
          'Account ' || case when p_flagged then 'paused' else 'unpaused' end
          || ' by the PulseMarket team: ' || v_reason);
end;
$$;

revoke execute on function public.set_verification_flagged(uuid, boolean, text) from public;
grant execute on function public.set_verification_flagged(uuid, boolean, text) to authenticated;

-- ===========================================================================
-- §7) release_order(), carried forward from milestone-50.sql §3 (the latest definition) with ONLY the (M51) change — see the (M51) marks inside.
-- ===========================================================================
create or replace function public.release_order(p_order_id uuid)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  -- Captured ONCE, up front: every check below uses v_caller (and
  -- pm_is_owner(), which reads the caller's JWT email), never a
  -- re-read after a trigger could have run.
  v_caller uuid := auth.uid();
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_held_out integer;
  v_avail_in integer;
  v_has_held_leg boolean := false;
  v_has_avail_leg boolean := false;
  v_held_amount integer;
  v_avail_amount integer;
  v_partial integer := 0;
begin
  if p_order_id is null then
    raise exception 'A release needs an order.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to release this order.';
  end if;

  -- Lock the order row first: concurrent releases queue here, and
  -- the sums below are read after the lock (same pattern as the
  -- ledger trigger and auto_release_overdue_orders()).
  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found.';
  end if;

  if v_order.payment_method <> 'held' then
    raise exception 'Cash orders are settled face to face — there is no held money to release.';
  end if;

  -- (M20-a) Party check FIRST: nobody who is not the buyer, the
  -- seller or the team learns anything about this order — not even
  -- whether it is already released. (The full actor check with the
  -- seller's 48h rule still runs below, before any money moves.)
  if not (v_caller = v_order.buyer_id
          or v_caller = v_order.seller_id
          or public.pm_is_owner()) then
    raise exception 'Only the buyer, the seller or the PulseMarket team can release this order.';
  end if;

  -- Which release legs, if any, are already written? Read now so
  -- the idempotency branches below and the inserts both use the
  -- same picture.
  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held'
  ) into v_has_held_leg;

  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available'
  ) into v_has_avail_leg;

  -- Money math, re-derived from the order: the shipping advance
  -- already paid is subtracted from both legs so the seller is
  -- never paid the same money twice. An advance can never exceed
  -- the shipping fee (the ledger trigger's held-sum backstop
  -- refuses it), so total - advance stays positive for any real
  -- order; a negative value here means corrupt data, so refuse
  -- instead of writing a nonsense leg.
  -- (M51) Partial releases already paid to the seller are
  -- subtracted the same way: the seller is only ever paid the
  -- remainder of item price + shipping fee. The half-move
  -- completion checks below compare against these same amounts,
  -- so they inherit the subtraction with no further change.
  -- (M20-b) Computed here, before the early return, so the leg
  -- amounts below can be verified against it.
  select coalesce(sum(amount), 0) into v_advance
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'shipping_advance'
    and bucket = 'available';

  select coalesce(sum(amount), 0) into v_partial
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'partial_release'
    and bucket = 'available';

  v_held_out := v_order.total - v_advance - v_partial;
  v_avail_in := v_order.item_price + v_order.shipping_fee - v_advance - v_partial;

  if v_held_out < 0 then
    raise exception 'There is nothing left held for this order — the advance already covered it.';
  end if;
  if v_avail_in < 0 then
    raise exception 'There is nothing left to release for this order.';
  end if;

  -- Already released, money already moved: return the order
  -- as-is, never pay twice. (A 'released' order with NO release
  -- legs cannot exist — the order-update trigger refuses it — so
  -- one that is ever found is refused loudly instead of papered
  -- over.)
  if v_order.status = 'released' then
    if v_has_held_leg and v_has_avail_leg then
      -- (M20-b) A half-move leg with a WRONG amount must never be
      -- papered over by returning the order as-is.
      select amount into v_held_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'held';
      if v_held_amount <> -v_held_out then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      select amount into v_avail_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'available';
      if v_avail_amount <> v_avail_in then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      return v_order;
    end if;
    -- (Milestone 23) A released order missing ONE leg is a pre-M19
    -- half-move (or a crash between the two leg writes): complete
    -- the missing leg instead of stranding the seller's money with
    -- no repair path. The existing leg is verified against the
    -- expected amount first, and only the missing leg is written.
    -- Buyer or team only. The ledger trigger (§4b) accepts a
    -- release leg on a released order only when it completes a
    -- missing leg, so no other path can use this to pay twice.
    if v_has_held_leg or v_has_avail_leg then
      -- (Milestone 24) A refunded order must never be completed:
      -- if the money was already refunded, finishing the release
      -- would pay the seller too. And the seller may complete
      -- their own half-move after 48h (same time gate as a normal
      -- release) — the old check excluded them, so a half-released
      -- order could only be completed by the buyer or the team.
      if exists (
        select 1 from public.wallet_ledger
        where order_id = v_order.id and kind = 'refund'
      ) then
        raise exception 'This order was already refunded — the release cannot be completed.';
      end if;
      -- (Milestone 26, M9) The half-move completion must refuse a frozen
      -- order and an open return, exactly like the main release path
      -- below — completing a half-move would otherwise pay the seller
      -- while a dispute or return is open. Checks and messages copied
      -- verbatim from the main path.
      -- Verify: frozen or open-return half-move completion is refused.
      if coalesce(v_order.frozen, false) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      -- (M50) A dispute can be open without the frozen flag set
      -- (the flag is flipped by a separate update) — the dispute
      -- row itself is the guard, so an open or under-review
      -- dispute blocks release even when frozen is false. Same
      -- guard M36 put on auto_release_overdue_orders.
      if exists (
        select 1 from public.disputes d
        where d.order_id = v_order.id
          and d.status in ('open', 'under_review')
      ) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      if coalesce(v_order.return_status, '') = 'opened' then
        raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
      end if;
      if not (v_caller = v_order.buyer_id or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and v_order.delivered_at <= now() - interval '48 hours')) then
        raise exception 'Only the buyer, the PulseMarket team, or the seller after 48 hours can complete this release.';
      end if;
      if v_has_held_leg then
        select amount into v_held_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'held';
        if v_held_amount <> -v_held_out then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if v_has_avail_leg then
        select amount into v_avail_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'available';
        if v_avail_amount <> v_avail_in then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if not v_has_held_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
           'Released from hold for order ' || v_order.code, v_order.buyer_id);
      end if;
      if not v_has_avail_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
           'Released to seller for order ' || v_order.code, v_order.buyer_id);
      end if;
      update public.listings
      set status = 'sold'
      where id = v_order.listing_id
        and status = 'reserved';
      return v_order;
    end if;
    -- (Milestone 26, H6) Wording only: this branch runs when the order is
    -- marked released but NO release legs exist, so no money moved — the old
    -- message claimed the opposite. (The ledger-trigger repair is another
    -- worker's section.)
    -- Verify: zero-leg released order reports no money moved.
    raise exception 'This order is marked released but no release legs exist — no money moved. Ask the PulseMarket team to repair it.';
  end if;

  -- Milestone 17: release opens only after delivery is confirmed.
  if v_order.status = 'held' then
    raise exception 'The money is still held — release opens once delivery is confirmed. Confirm delivery first, then release the money to the seller.';
  end if;
  if v_order.status <> 'delivered' then
    raise exception 'This order is % — there is no held money to release.', v_order.status;
  end if;

  -- Milestone 12: a frozen order (open dispute) cannot release
  -- until the team resolves it.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (M50) A dispute can be open without the frozen flag set (the
  -- flag is flipped by a separate update) — the dispute row
  -- itself is the guard, so an open or under-review dispute
  -- blocks release even when frozen is false. Same guard M36 put
  -- on auto_release_overdue_orders. The app auto-release sweep
  -- calls this function, so it inherits the guard — no app
  -- change needed.
  if exists (
    select 1 from public.disputes d
    where d.order_id = v_order.id
      and d.status in ('open', 'under_review')
  ) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- A return that is open stops any release: the money must stay
  -- put until the team resolves the return.
  if coalesce(v_order.return_status, '') = 'opened' then
    raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
  end if;

  -- A refund already drained the hold (a return was resolved, or
  -- the team refunded a held order): there is nothing left to
  -- release. This cannot happen for a 'delivered' order through
  -- the app — resolving a return always moves the order to
  -- 'refunded' — but a direct API write could leave the rows
  -- behind, so refuse in plain words instead of letting the
  -- ledger trigger's held-sum backstop refuse it cryptically.
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'refund' and bucket = 'held'
  ) then
    raise exception 'This order was already refunded — there is no held money to release.';
  end if;

  -- Actor: buyer any time; team any time; seller only once 48h
  -- have passed since delivery (the auto-release branch — a
  -- seller releasing early would skip the buyer's return window).
  if not (v_caller = v_order.buyer_id
          or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and v_order.delivered_at <= now() - interval '48 hours')) then
    if v_caller = v_order.seller_id then
      raise exception 'The seller can only release 48 hours after delivery — the buyer still has time to check the item.';
    end if;
    raise exception 'Only the buyer or the PulseMarket team can release this order.';
  end if;

  -- Milestone 7: a meet-in-person order releases only after the
  -- handoff is complete — code scanned, both photos, both sides
  -- confirmed. (Shipping orders were gated on the verified
  -- unboxing video at delivery, not at release — same as the
  -- order-update trigger, which checks the handoff only for a
  -- meet-in-person release.)
  if v_order.delivery_method = 'meetup' then
    if not (v_order.handoff_scanned_at is not null
            and v_order.handoff_photo_buyer is not null
            and v_order.handoff_photo_seller is not null
            and coalesce(v_order.buyer_confirmed, false)
            and coalesce(v_order.seller_confirmed, false)) then
      raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
    end if;
  end if;

  -- (M20-b) Any release leg already written must equal the expected
  -- amount — a retried call or a pre-M19 half-move with a wrong
  -- amount is refused loudly instead of completed blindly.
  if v_has_held_leg then
    select amount into v_held_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held';
    if v_held_amount <> -v_held_out then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;
  if v_has_avail_leg then
    select amount into v_avail_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available';
    if v_avail_amount <> v_avail_in then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;

  -- Ledger legs first, held leg before available leg (the ledger
  -- trigger requires the held leg to exist before the available
  -- leg). Each leg is skipped when it already exists, so a retried
  -- call or a pre-M19 half-move never pays twice. created_by is
  -- the buyer, matching the app-side release and M10's
  -- auto-release.
  if not v_has_held_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
       'Released from hold for order ' || v_order.code, v_order.buyer_id);
  end if;

  if not v_has_avail_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
       'Released to seller for order ' || v_order.code, v_order.buyer_id);
  end if;

  -- Status second, in the SAME transaction: either the money and
  -- the status move together, or neither does. The order-update
  -- trigger re-checks the same gates and stamps released_at from
  -- the database clock, so only the status is set here.
  update public.orders
  set status = 'released',
      updated_at = now()
  where id = v_order.id
  returning * into v_order;

  -- (M20-c) The listing flips to sold in the same transaction.
  -- The old code left it to the app's best-effort follow-up, so an
  -- app crash after the RPC left a released order's listing
  -- buyable again. (The app may still set it — setting 'sold'
  -- twice is harmless.)
  -- (M21) Only flip a listing that is still 'reserved'. The seller
  -- may have flipped it back to 'active' mid-order, and an active
  -- listing can only be reserved — so an unconditional flip failed
  -- the whole release and stranded the money. The money move must
  -- never fail over a listing label.
  update public.listings
  set status = 'sold'
  where id = v_order.listing_id
    and status = 'reserved';

  return v_order;
end;
$$;

-- ===========================================================================
-- §8) auto_release_overdue_orders(), carried forward from milestone-36.sql (the latest definition) with ONLY the (M51) change — see the (M51) marks inside.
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
  v_partial integer;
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

    -- (M51) Partial releases already paid to the seller — the
    -- auto-release pays the remainder only, like release_order().
    select coalesce(sum(amount), 0) into v_partial
    from public.wallet_ledger
    where order_id = o.id
      and kind = 'partial_release'
      and bucket = 'available';

    v_held_out := greatest(o.total - v_advance - v_partial, 0);
    v_release_in := greatest(o.item_price + o.shipping_fee - v_advance - v_partial, 0);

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

-- End of milestone-51.sql. Verify with V1–V5 above, then record the
-- run (date + who ran it) in the milestone log as usual.
