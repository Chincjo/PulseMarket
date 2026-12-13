-- Milestone 64 — buyer-fault return resolve stranded by M62 split
-- Audit run-2 HIGH: pm_validate_order_update (M56) demanded the
-- FULL shipping_fee (carrier base + 5% handling) for the buyer-fault
-- refund/remainder, while the M62 ledger prices carrier BASE only
-- (shipping_fee - handling_fee). Legs moved, status flip raised,
-- return unclosable on every new shipping order.
-- Fix: carry pm_validate_order_update verbatim from M56 (latest
-- definition; M57-M63 do not redefine it), patching only the three
-- buyer-fault formulas to carrier base. Seller keeps item + base,
-- PulseMarket keeps handling, buyer refund = item price less any
-- partial/advance that ate into it. Pre-M62 orders handling_fee=0,
-- unchanged. Seller-fault full-total refund untouched.
-- Verify: V1 function contains handling_fee x3; V2 buyer-fault
-- example item 5000 ship 7807 handling 372 advance 3717:
-- refund 5000, remainder leg 3718, resolve allowed.
begin;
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
  -- (M52) Partial release + shipping advance already paid, for
  -- the partial-aware §10 checks below.
  v_partial integer := 0;
  v_advance integer := 0;
  -- (M55) M2: true only while the team re-price RPC is running
  -- (see the assignment before §1 below).
  v_shipfee_ok boolean := false;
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

  -- (M55) M2: the team re-price step — set_confirmed_shipping_fee
  -- sets the transaction-local 'pulsemarket.shipping_fee_rpc'
  -- flag, then changes ONLY shipping_fee and total, with total =
  -- old total - old fee + new fee. v_shipfee_ok is true only when
  -- the flag is set, the arithmetic holds, and NO other §1 field
  -- changed — any other field change in the same update still hits
  -- the §1 refusal below. Same pattern as 'pulsemarket.handoff_rpc'.
  v_shipfee_ok := coalesce(current_setting('pulsemarket.shipping_fee_rpc', true) = 'true', false)
    and NEW.shipping_fee is distinct from OLD.shipping_fee
    and NEW.total = OLD.total - coalesce(OLD.shipping_fee, 0) + NEW.shipping_fee
    and NEW.id is not distinct from OLD.id
    and NEW.code is not distinct from OLD.code
    and NEW.listing_id is not distinct from OLD.listing_id
    and NEW.buyer_id is not distinct from OLD.buyer_id
    and NEW.seller_id is not distinct from OLD.seller_id
    and NEW.item_price is not distinct from OLD.item_price
    and NEW.service_fee is not distinct from OLD.service_fee
    and NEW.secure_fee is not distinct from OLD.secure_fee
    and NEW.payment_method is not distinct from OLD.payment_method
    and NEW.delivery_method is not distinct from OLD.delivery_method
    and NEW.created_at is not distinct from OLD.created_at
    and NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.ship_to_state is not distinct from OLD.ship_to_state
    and NEW.currency is not distinct from OLD.currency
    and NEW.ship_to_country is not distinct from OLD.ship_to_country
    and coalesce(OLD.frozen, false) = false; -- (M56) F10: never re-price a frozen order

  -- 1) Money and identity fields never change after the order is placed.
  if not v_shipfee_ok and (NEW.id is distinct from OLD.id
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
    or NEW.ship_to_country is distinct from OLD.ship_to_country)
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
    -- (M45) It also stops any delivery confirmation: confirming
    -- would start the 48-hour clock under the team's feet,
    -- and if the return were then rejected the money could
    -- auto-release immediately, possibly before the buyer
    -- files a dispute. The app refuses it (confirmDelivery)
    -- but the three ->delivered branches below had no such
    -- check. No honest flow moves to delivered with a return
    -- open — resolveReturn only ever moves to refunded (with
    -- return_status resolved, together) and rejectReturn only
    -- flips return_status — so the guard needs no
    -- resolving-update exception, unlike the refund branches.
    -- (M46) The four guards below used to test
    -- OLD.return_status — the return as it stood BEFORE
    -- this update. One combined UPDATE could therefore
    -- move the order to delivered or released AND open a
    -- return at the same time, and every guard read the
    -- old (closed) return and let it through: delivered
    -- with an open return (the 48-hour clock running under
    -- the team) or released with an open return (the money
    -- gone, the team unable to refund). They now test
    -- NEW.return_status — the return as this update leaves
    -- it. No honest flow moves to delivered or released
    -- with a return open, so the guards still need no
    -- resolving-update exception. The refund branches keep
    -- their OLD test with the NEW = 'resolved' exception
    -- (the resolveReturn path) — untouched.
    if NEW.status = 'released' and coalesce(NEW.return_status, '') = 'opened' then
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
    elsif OLD.status = 'reserved' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'cash' and coalesce(NEW.return_status, '') <> 'opened' then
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
    elsif OLD.status = 'held' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and OLD.delivery_method = 'meetup' and coalesce(NEW.return_status, '') <> 'opened' then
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
    elsif OLD.status = 'shipped' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and coalesce(NEW.return_status, '') <> 'opened' then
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
  -- NOTE (M49 §6, fixed here — see §6 below): pm_freeze_handoff_fields()
  -- itself now checks NEW.frozen too, so the bypass is closed in both
  -- triggers, not only in this one.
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
    -- (M49) HIGH 2, same hole as the waybill/receipt photos in §9
    -- below: the folder check alone let a buyer complete a meetup
    -- handoff with a photo from ANOTHER order (or the same photo
    -- for both sides) — the photo is the meetup proof, and a
    -- recycled one says nothing about this handover. The app
    -- uploads handoff photos to
    -- '<user>/handoff-<orderId>-buyer-<timestamp>.jpg'
    -- (handoff.js uploadHandoffPhoto), so the bound pattern below
    -- is the check — the same shape as the M47 §9 binding, and a
    -- URL in the right shape with no file behind it does not pass.
    -- Only a photo that actually changed is re-checked.
    if NEW.handoff_photo_buyer is not null
      and (
        NEW.handoff_photo_buyer not like '%/storage/v1/object/public/evidence-media/' || OLD.buyer_id::text || '/handoff-' || OLD.id::text || '-buyer-%'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id = 'evidence-media'
            and o.name = split_part(NEW.handoff_photo_buyer, '/evidence-media/', 2)
        )
      ) then
      raise exception 'The handoff photo must be a photo uploaded from this app for this order.';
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
    -- (M49) Same binding as the buyer photo above, for the seller
    -- side: '<user>/handoff-<orderId>-seller-<timestamp>.jpg'.
    if NEW.handoff_photo_seller is not null
      and (
        NEW.handoff_photo_seller not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/handoff-' || OLD.id::text || '-seller-%'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id = 'evidence-media'
            and o.name = split_part(NEW.handoff_photo_seller, '/evidence-media/', 2)
        )
      ) then
      raise exception 'The handoff photo must be a photo uploaded from this app for this order.';
    end if;
  end if;
  -- (M49) The two handoff photos must differ: one recycled photo
  -- cannot stand in for both sides of the handover — the same
  -- backstop M47 §9 put on the waybill/receipt pair. Only
  -- checked when a photo changed, so a team correction of an
  -- unrelated field on an already-photographed order never trips it.
  if (NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
      or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller)
    and NEW.handoff_photo_buyer is not null
    and NEW.handoff_photo_seller is not null
    and NEW.handoff_photo_buyer = NEW.handoff_photo_seller then
    raise exception 'The buyer and seller handoff photos must be different photos.';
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

  -- (M52) A spent PIN is cleared by the server the moment delivery
  -- confirms: a PIN that stays on the row for ever could be reused
  -- if any path re-opens a confirmable state later. The §9 proof
  -- block below would refuse the change (a PIN change outside
  -- held -> shipped), so its condition exempts exactly this change.
  if OLD.status = 'shipped' and NEW.status = 'delivered'
    and OLD.delivery_method = 'shipping'
    and OLD.delivery_pin is not null then
    NEW.delivery_pin := null;
  end if;


  -- 9) Shipping proof: seller only, only with the held -> shipped move.
  -- (f) One exception: setting ONLY the shipping_advance_released
  -- flag, on a shipped/delivered order whose proof is complete and
  -- whose advance is already in the ledger — the retry step in
  -- submitShippingProof, after the advance was paid but the flag
  -- update was lost.
  -- (M52) The PIN-clear on delivery (just above) is exempted
  -- here: the PIN goes null in the same update that flips the
  -- order to 'delivered', with every other proof field unchanged.
  if (NEW.delivery_pin is distinct from OLD.delivery_pin
    or NEW.waybill_number is distinct from OLD.waybill_number
    or NEW.waybill_photo is distinct from OLD.waybill_photo
    or NEW.receipt_photo is distinct from OLD.receipt_photo
    or NEW.driver_phone is distinct from OLD.driver_phone
    or NEW.shipping_proof_at is distinct from OLD.shipping_proof_at
    or NEW.shipping_advance_released is distinct from OLD.shipping_advance_released)
    and not (OLD.status = 'shipped' and NEW.status = 'delivered'
      and OLD.delivery_method = 'shipping'
      and OLD.delivery_pin is not null and NEW.delivery_pin is null
      and NEW.waybill_number is not distinct from OLD.waybill_number
      and NEW.waybill_photo is not distinct from OLD.waybill_photo
      and NEW.receipt_photo is not distinct from OLD.receipt_photo
      and NEW.driver_phone is not distinct from OLD.driver_phone
      and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
      and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released)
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
        and (NEW.delivery_pin ~ '^[0-9]{6}$'
          or (OLD.status = 'delivered' and NEW.delivery_pin is null)) -- (M54) (a)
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
      -- (M47) HIGH 2 — the waybill photo must be THIS order's
      -- waybill photo, and the receipt photo THIS order's receipt
      -- photo. The app uploads shipping proof to
      -- '<seller>/shipping/<orderId>-waybill-<timestamp>.jpg' and
      -- '...-<orderId>-receipt-<timestamp>.jpg'
      -- (shipping.js uploadEvidencePhoto), so the bound pattern
      -- below is the check — the old seller-folder substring let
      -- a seller ship order B with order A's photos and collect
      -- the 50% advance for a parcel never sent. No legacy
      -- folder-only fallback is kept: there are no pre-existing
      -- orders in production (orders 0 when M47 was built), so no
      -- old-pattern photo needs grandfathering. Only a photo that
      -- actually changed is re-checked (a team PIN/waybill
      -- correction must not trip on the seller's existing photo),
      -- and the object must exist in storage — a URL string in
      -- the right shape with no file behind it does not pass.
      if NEW.waybill_photo is distinct from OLD.waybill_photo
        and NEW.waybill_photo is not null
        and (
          NEW.waybill_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/shipping/' || OLD.id::text || '-waybill-%'
          or not exists (
            select 1 from storage.objects o
            where o.bucket_id = 'evidence-media'
              and o.name = split_part(NEW.waybill_photo, '/evidence-media/', 2)
          )
        ) then
        raise exception 'The waybill photo must be a photo uploaded from this app for this order.';
      end if;
      if NEW.receipt_photo is distinct from OLD.receipt_photo
        and NEW.receipt_photo is not null
        and (
          NEW.receipt_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/shipping/' || OLD.id::text || '-receipt-%'
          or not exists (
            select 1 from storage.objects o
            where o.bucket_id = 'evidence-media'
              and o.name = split_part(NEW.receipt_photo, '/evidence-media/', 2)
          )
        ) then
        raise exception 'The receipt photo must be a photo uploaded from this app for this order.';
      end if;
      -- (M47) The two photos must differ: one recycled photo
      -- cannot stand in for both the waybill and the receipt.
      -- The app already refuses identical bytes
      -- (submitShippingProof, shipping.js); this is the server
      -- backstop for a direct API call. Only checked when a photo
      -- changed, so a team PIN/waybill correction on an
      -- already-proofed order never trips it.
      if (NEW.waybill_photo is distinct from OLD.waybill_photo
          or NEW.receipt_photo is distinct from OLD.receipt_photo)
        and NEW.waybill_photo is not null
        and NEW.receipt_photo is not null
        and NEW.waybill_photo = NEW.receipt_photo then
        raise exception 'The receipt photo must be a photo of the receipt itself, not the waybill photo again.';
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
      -- (M53) L9: a return could open while a dispute was open —
      -- the branch only checked the frozen flag, and frozen can
      -- be false with a dispute open (the ledger trigger's
      -- dispute guard only bites when frozen). The dispute
      -- resolves first; a return after that is filed fresh.
      if exists (
        select 1 from public.disputes d
        where d.order_id = OLD.id
          and d.status in ('open', 'under_review')
      ) then
        raise exception 'This order has an open dispute — the PulseMarket team resolves it first.';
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
      if not v_owner or OLD.return_status <> 'opened' or NEW.status <> 'refunded' then -- (M54) (b)
        raise exception 'Only the PulseMarket team can resolve an open return, and only together with the refund.';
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
        -- (M52) A partial release already paid to the seller comes
        -- out of every refund amount below. M51 taught the ledger
        -- trigger and resolveReturn, but this order trigger still
        -- demanded the FULL total / item price — so resolving a
        -- return after any partial release was refused AFTER the
        -- refund legs were written, and the order could never
        -- close (no app path can finish it; only direct SQL).
        select coalesce(sum(amount), 0) into v_partial
        from public.wallet_ledger
        where order_id = OLD.id and kind = 'partial_release' and bucket = 'available';
        select coalesce(sum(amount), 0) into v_advance
        from public.wallet_ledger
        where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available';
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
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.total - v_partial then
            raise exception 'A seller-fault return refunds the buyer the order total in full — the recorded refund does not match.';
          end if;
        elsif OLD.return_reason like 'Buyer fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> greatest(OLD.item_price - greatest(v_partial + v_advance - (OLD.shipping_fee - coalesce(OLD.handling_fee,0)), 0), 0) then
            raise exception 'A buyer-fault return refunds the buyer the item price only — the recorded refund does not match.';
          end if;
        end if;
        if OLD.return_reason like 'Buyer fault%'
          and greatest((OLD.shipping_fee - coalesce(OLD.handling_fee,0)) - v_advance - v_partial, 0) > 0
          and not exists (
            select 1 from public.wallet_ledger
            where order_id = OLD.id and kind = 'release' and bucket = 'available'
              and amount = greatest((OLD.shipping_fee - coalesce(OLD.handling_fee,0)) - v_advance - v_partial, 0)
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
      -- (M38) Regions are free text for ordinary sellers, so
      -- the same-city check compares trimmed and lowercased, like
      -- the app's rider check (shipping.js updateRiderDetails) —
      -- the exact comparison refused a same-city rider edit
      -- whenever the buyer typed the region with different case
      -- or spaces, and the app had already passed it.
      and lower(btrim(coalesce(OLD.ship_to_state, ''))) = lower(btrim(coalesce(v_listing_state, '')))
      and lower(btrim(coalesce(OLD.ship_to_country, v_listing_country))) = lower(btrim(coalesce(v_listing_country, '')))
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

commit;
