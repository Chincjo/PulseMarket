// Milestone 6 — Orders + manual escrow. Every function returns null / []
// and logs the error when the tables do not exist yet (owner has not run
// supabase/milestone-6.sql), so the app says so honestly instead of
// crashing. Money functions re-read the order first and refuse invalid
// transitions with a clear Error.
//
// Money model (manual escrow):
//   - Cash orders are settled face to face. No money ever touches the
//     ledger for them: reserved -> delivered (buyer confirms the meetup
//     happened) and the listing becomes sold. Nothing is held, nothing
//     is released.
//   - Held orders: buyer transfers to PulseMarket (reference = order
//     code). The owner confirms the transfer arrived: reserved -> paid
//     -> held, and one ledger entry puts the full total in the seller's
//     "held" bucket. Buyer confirms delivery: held/shipped -> delivered.
//     Release (buyer or owner, Milestone 17): delivered -> available
//     only — a held order cannot release, so money never moves
//     before the buyer confirms delivery. The seller's available
//     balance gains the item price + the shipping fee; the service and
//     secure fees stay with PulseMarket, so they never enter "available".
//     If a shipping advance was already released (Milestone 8), the
//     release subtracts it from both legs, so the seller is never paid
//     the advance twice — same math as the Milestone 10 SQL function
//     auto_release_overdue_orders(). A frozen order (open dispute,
//     Milestone 12) cannot be confirmed or released until the team
//     resolves it.
import { supabase } from "./supabase";
import { feeBreakdown, formatMoney } from "./fees";
import { graceFeeWaived, refreshGraceCache } from "./grace";
import { fetchListing, fetchVerificationRowChecked, agreedPriceLive, liveAgreedTerms, updateListing } from "./listings";
import { isListingExpired } from "./plans";
import { ngnRateFor, universityState } from "./data";
import { handoffComplete, logSecurityEvent } from "./handoff";
import { notifyUser } from "./notifications";
import { saveGigDelivery, validBuyerDelivery } from "./gigDropoff";
import {
  OWNER_EMAIL,
  PAYMENTS_MODE,
  isOwnerEmail,
  shippingZone,
} from "./payments";

export { PAYMENTS_MODE };

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

// Order codes: PM-ORD- + 6 uppercase letters/digits. The buyer uses the
// code as the bank-transfer reference, so it must be unique and readable.
export function generateOrderCode() {
  const chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  const bytes = new Uint32Array(6);
  if (typeof crypto !== "undefined" && crypto.getRandomValues) {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 6; i++) bytes[i] = Math.floor(Math.random() * 0xffffffff);
  }
  let code = "";
  for (let i = 0; i < 6; i++) {
    code += chars[bytes[i] % chars.length];
  }
  return `PM-ORD-${code}`;
}

function isOwner(user) {
  return isOwnerEmail(user?.email);
}

// Single internal helper for every ledger write. `moves` is an array of
// { userId, bucket, kind, amount, note } — paired entries (e.g. release:
// -total out of "held", +item+shipping into "available") are written in
// one insert so the ledger can never hold half a move. Milestone 20
// (APP-17): created_by is the ACTING user — the user who made the move
// (buyer, seller or team) — not always the buyer. Pass the actor's id
// as the third argument; when there is no actor id (a timed system
// call with no signed-in user behind it) it falls back to the buyer,
// matching the old convention and the Milestone 19 release_order RPC.
async function recordLedgerMove(order, moves, actorId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const createdBy =
    (typeof actorId === "string" && actorId) ||
    actorId?.id ||
    order.buyer_id;
  const rows = moves.map((m) => ({
    order_id: order.id,
    user_id: m.userId,
    bucket: m.bucket,
    kind: m.kind,
    amount: m.amount,
    // Night deep check 2026-11-29: the currency was never written,
    // so every ledger row defaulted to 'NGN' even on a USD/GHS
    // order — the Wallet then added dollars to naira. The database
    // backstops it too (milestone-27 §8), but the app writes the
    // truth here so the row is right from the start.
    currency: order.currency || "NGN",
    note: m.note || null,
    created_by: createdBy,
    // M77 draft: real column + unique index, so one transfer cannot
    // back two holds even in a parallel confirm race.
    ...(m.transferRef ? { transfer_ref: m.transferRef } : {}),
  }));
  let { error } = await supabase.from("wallet_ledger").insert(rows);
  if (error && (error.code === "PGRST204" || error.code === "42703")) {
    // Column not switched on yet — retry without it (note still has it).
    ({ error } = await supabase.from("wallet_ledger")
      .insert(rows.map((r) => { const { transfer_ref: _ref, ...rest } = r; return rest; })));
  }
  if (error) throw error;
}

async function readOrder(id) {
  if (!supabase || !id) return null;
  const { data, error } = await supabase
    .from("orders")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  if (error) return dbError(error, "fetch order");
  return data;
}

// Night deep check 2026-12-04: the plain readOrder returns null
// for a failed read AND for a missing order, so every money
// action said "Order not found." on a network blip. The checked
// variant tells them apart: a failed read is a connection
// problem, not a missing order.
async function readOrderChecked(id) {
  if (!supabase || !id) return { order: null, failed: true };
  const { data, error } = await supabase
    .from("orders")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch order");
    return { order: null, failed: true };
  }
  return { order: data || null, failed: false };
}

// Shipping advance already paid out for this order (Milestone 8:
// kind 'shipping_advance' in the seller's available bucket). The
// release subtracts it so the seller is never paid the same money
// twice. Returns 0 when the ledger table is missing.
async function advanceAlreadyReleased(orderId) {
  if (!supabase || !orderId) return 0;
  const { data, error } = await supabase
    .from("wallet_ledger")
    .select("amount")
    .eq("order_id", orderId)
    .eq("kind", "shipping_advance")
    .eq("bucket", "available");
  if (error) {
    // Night deep check 2026-12-01: fail closed — returning 0 on a
    // failed read let release / refund math proceed as if no
    // advance was ever paid. Throw a plain error instead; every
    // caller surfaces it (releaseOrder, refundHeldOrder,
    // resolveReturn in shipping.js), except submitShippingProof,
    // which reports the advance as pending and lets the seller
    // retry it from the tracking page.
    dbError(error, "read shipping advance");
    throw new Error("Could not check the shipping advance already paid — check your connection and try again.");
  }
  return (data || []).reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
}

// Milestone 51: part of the held money already sent to the seller
// while a dispute was open (kind 'partial_release' in the seller's
// available bucket). Release and refund subtract it so the seller
// is never paid the same money twice. Same fail-closed read as
// advanceAlreadyReleased above.
async function partialAlreadyReleased(orderId) {
  if (!supabase || !orderId) return 0;
  const { data, error } = await supabase
    .from("wallet_ledger")
    .select("amount")
    .eq("order_id", orderId)
    .eq("kind", "partial_release")
    .eq("bucket", "available");
  if (error) {
    dbError(error, "read partial release");
    throw new Error("Could not check the money already sent to the seller — check your connection and try again.");
  }
  return (data || []).reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
}

// Milestone 51 — what the team already sent the seller on this
// order, for the /admin partial-release form.
export async function partialReleased(orderId) {
  return partialAlreadyReleased(orderId);
}

// Morning 2026-12-31: release confirm/notice read the advance from
// the ledger, not the shipping_advance_released flag — the flag
// update is best-effort, so flag-based text overstated the amount
// when money had moved but the flag had not.
export async function shippingAdvanceReleased(orderId) {
  return advanceAlreadyReleased(orderId);
}

// Night deep check 2026-12-29: a delayed second device finishing an
// old order used to flip the listing unconditionally — un-reserving
// a NEW buyer's reservation (back to 'active') or marking their
// reserved item 'sold'. Same guard as finishRelease, plus the
// open-order check (status alone cannot tell whose reservation it
// is): flip only while the listing is still 'reserved' for this
// deal and no other order is open on it. Returns false when the
// flip is skipped because the listing already moved on.
async function flipListingIfStillReserved(order, status) {
  const cur = await fetchListing(order.listing_id).catch(() => null);
  if (cur && cur.status !== "reserved") return false;
  if (cur && (await hasOpenOrderOnListing(order.listing_id, order.id))) return false;
  await updateListing(order.listing_id, { status }, { system: true });
  return true;
}

// Latest resolved dispute outcome for an order, checked: a failed
// read is reported as failed, never as "no dispute" — money paths
// (releaseOrder) and the Release button fail closed on it.
export async function fetchLatestDisputeOutcomeChecked(orderId) {
  if (!supabase || !orderId) return { outcome: null, failed: true };
  // Morning 2026-12-31: null resolved_at sorts FIRST on DESC in
  // Postgres, so a legacy resolved row masked the real latest
  // outcome. Filter null outcomes and sort by coalesce like the DB.
  // 2027-01-01: server-side newest first, one row (see autoRelease).
  const { data, error } = await supabase.from("disputes")
    .select("resolution_outcome, resolved_at, created_at").eq("order_id", orderId).eq("status", "resolved")
    .not("resolution_outcome", "is", null)
    .order("resolved_at", { ascending: false, nullsFirst: false })
    .order("created_at", { ascending: false })
    .limit(1);
  if (error) return { outcome: null, failed: true };
  return { outcome: data?.[0]?.resolution_outcome || null, failed: false };
}

// Fail-soft wrapper for display-only callers (Tracking): a failed
// read returns null so the page keeps its normal UI.
export async function fetchLatestDisputeOutcome(orderId) {
  const { outcome } = await fetchLatestDisputeOutcomeChecked(orderId);
  return outcome;
}

// Morning deep check 2026-12-11 (M55 M2): the team confirms the
// real shipping fee for an international order (no fee shown at
// checkout) or a domestic "far" estimate — and the order total
// grows by the fee, so the buyer tops up the difference before
// the team confirms the transfer. Before this, the fee could not
// be booked anywhere: shipping_fee is set once at insert and
// confirmReceipt refuses any amount above the order total, so the
// extra sat off-ledger. Team-only; the server (RPC
// set_confirmed_shipping_fee) re-checks the status and the
// arithmetic — this is only the plain-English front gate. Returns
// the new order total.
export async function setConfirmedShippingFee(orderId, fee, user) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");
  if (!isOwner(user)) {
    throw new Error("Only the PulseMarket team can set the shipping fee.");
  }
  const rawFee = String(fee ?? "").trim();
  if (!/^\d+$/.test(rawFee)) throw new Error("Enter a whole shipping fee over 0.");
  const n = Number(rawFee);
  if (n <= 0) throw new Error("Enter a shipping fee over 0.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.delivery_method !== "shipping") {
    throw new Error("Only shipping orders have a shipping fee to confirm.");
  }
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are settled face to face — there is no shipping fee to confirm.");
  }
  // Night check 2026-12-14: cap in the order's currency — a flat
  // 100,000 blocked legit NGN carrier quotes over ₦100k forever.
  // Night check 2026-12-26: match the DB cap round(2000000/rate)
  // in every currency — flat 100,000 blocked legit low-value-
  // currency fees and allowed what the RPC rejects elsewhere.
  const feeCap = Math.round(2000000 / (ngnRateFor(order.currency || "NGN") || 1));
  if (n > feeCap) {
    throw new Error("That shipping fee looks too high — check the amount and try again.");
  }
  if (!["reserved", "paid"].includes(order.status)) {
    throw new Error("The shipping fee can only be set before the money is held — this order is already past that.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. Resolve it first.");
  }
  // n is the CARRIER fee; stored shipping_fee includes 5% handling.
  if (n === (order.shipping_fee || 0) - (order.handling_fee || 0)) {
    throw new Error("That is already the shipping fee on this order.");
  }
  const { data, error } = await supabase.rpc("set_confirmed_shipping_fee", {
    p_order_id: orderId,
    p_fee: n,
  });
  if (error) throw error;
  return data;
}

// Has a money move of this kind already been written for the order?
// The database also enforces it (one-per-order unique indexes in
// supabase/milestone-14.sql), but checking first gives the buyer a
// plain-English error instead of a database error, and stops a
// double-click from ever reaching the ledger.
// Morning deep check 2026-12-02: this used to return false on a
// read error — fail-open. It guards the confirmReceipt resurrection
// fix, so a transient failure let a retry resurrect a cancelled
// order to 'held'. A failed check now throws: the money guards
// fail closed, and the debt-check callers run inside best-effort
// try blocks that surface (not swallow) the error.
async function ledgerMoveExists(orderId, kind, bucket) {
  if (!supabase || !orderId) return false;
  let query = supabase
    .from("wallet_ledger")
    .select("id")
    .eq("order_id", orderId)
    .eq("kind", kind)
    .limit(1);
  if (bucket) query = query.eq("bucket", bucket);
  const { data, error } = await query;
  if (error) {
    dbError(error, "check ledger move");
    throw new Error("Could not check the ledger — check your connection and try again.");
  }
  return (data || []).length > 0;
}

// Morning deep check 2026-11-28: the summed amount of one ledger
// leg (kind + bucket) for an order, or null when no such leg exists
// — null matters: a 0-amount leg is a real leg, a missing leg is a
// half-written pair. The paired-leg recoveries below use this to
// prove the SECOND leg exists, for the right amount, before they
// declare a move complete (a 23505 or a held-leg hit only proves
// the FIRST leg exists).
async function ledgerMoveAmount(orderId, kind, bucket) {
  if (!supabase || !orderId) return null;
  const { data, error } = await supabase
    .from("wallet_ledger")
    .select("amount")
    .eq("order_id", orderId)
    .eq("kind", kind)
    .eq("bucket", bucket);
  if (error) {
    // Night deep check 2026-12-04: a failed read used to return
    // null — the same as "no such leg" — so every recovery path
    // reported a completed refund/release as half-recorded and
    // blocked the retry. Fail closed instead: a read failure is a
    // connection problem, not a missing leg.
    throw new Error("Could not check the ledger — check your connection and try again.");
  }
  if (!data || data.length === 0) return null;
  return data.reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
}

async function updateOrder(id, patch) {
  const { data, error } = await supabase
    .from("orders")
    .update({ ...patch, updated_at: new Date().toISOString() })
    .eq("id", id)
    .select()
    .single();
  if (error) throw error;
  return data;
}

// Night deep check 2026-12-06: two devices tapping at once both read
// the old status and both write; the second write hits the trigger's
// timestamp guard with a raw database error even though the move
// already happened. Re-read: if the order already sits at the target
// status, return it as a quiet success instead of showing a cryptic
// error for a move that is done. Any other failure (or a re-read
// that fails) still throws the original error.
async function updateOrderQuietIfAlready(orderId, patch, targetStatus) {
  try {
    return await updateOrder(orderId, patch);
  } catch (err) {
    const { order } = await readOrderChecked(orderId);
    if (order && order.status === targetStatus) return order;
    throw err;
  }
}

async function currentUserId() {
  if (!supabase) return null;
  const { data } = await supabase.auth.getUser();
  return data?.user?.id || null;
}

// (M56) L19: the .or() filters below are built by string
// interpolation, so the id must be a plain UUID first — a value
// containing ',' or ')' would rewrite the filter. Supabase auth ids
// are always UUIDs; anything else is refused, never sent.
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
function isUuid(v) {
  return typeof v === "string" && UUID_RE.test(v);
}

// The delivery PIN belongs to the buyer only (they share it with the
// driver at handover). Page-facing reads strip it from any order
// the signed-in user did not buy — the PIN never sits in a seller's
// or the team's page state. Internal money functions keep using
// readOrder() (full row); only the buyer-only PIN check
// (confirmDeliveryWithPin, in shipping.js) ever reads the PIN, and
// it reads it through its own readOrder(). A direct API call still
// returns the full row (see the coordinator's report: hiding it
// from a determined caller needs a server-side fetch), and the
// order-update trigger already refuses any delivery confirmation
// that is not the buyer's.
function withoutPin(order, viewerId) {
  if (!order || !("delivery_pin" in order)) return order;
  if (viewerId && order.buyer_id === viewerId) return order;
  const { delivery_pin: _delivery_pin, ...rest } = order;
  return rest;
}

// ---------------------------------------------------------------------------
// Create + read
// ---------------------------------------------------------------------------

// buyerState comes from the buyer's verification record (their
// university's state) and decides the shipping zone. Pass "" when it is
// unknown — the zone then defaults to same-state and the team confirms
// the real shipping fee when the parcel is booked.
export async function createOrder({
  listing,
  buyerId,
  paymentMethod,
  deliveryMethod,
  meetupSpot,
  shipToState,
  courier,
  transportRef,
  buyerState,
  buyerCountry,
  shipToCountry,
  agreedPrice,
  conversationId,
  buyerDelivery,
}) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!listing || !buyerId) throw new Error("Missing listing or buyer.");
  // Night deep check 2026-11-29: the listing used to be trusted
  // exactly as the caller passed it — a stale copy could charge an
  // old higher price after the seller lowered it, or order a
  // listing that was already reserved. Re-read the row first, like
  // startConversation does in chat.js; the order-insert trigger is
  // the backstop, but a stale read must never reach it.
  const freshListing = await fetchListing(listing.id);
  if (!freshListing) {
    throw new Error("Could not check this item — try again.");
  }
  listing = freshListing;
  if (listing.seller_id === buyerId) {
    throw new Error("You cannot buy your own listing.");
  }
  if (listing.status !== "active" || isListingExpired(listing)) {
    throw new Error("This item is no longer available.");
  }
  if (!["cash", "held"].includes(paymentMethod)) {
    throw new Error("Choose cash or pay through the app.");
  }
  // Cash is paid face to face, so it always means meeting in
  // person: the app has no shipped path for a cash order (shipping
  // proof needs status 'held', which a cash order never reaches),
  // so a cash + shipping order could never ship or complete.
  if (paymentMethod === "cash" && deliveryMethod === "shipping") {
    throw new Error("Cash is paid face to face — choose meet in person for cash orders.");
  }
  if (!["meetup", "shipping"].includes(deliveryMethod)) {
    throw new Error("Choose meet in person or shipping.");
  }
  if (deliveryMethod === "meetup" && !meetupSpot) {
    throw new Error("Choose a safe meetup spot.");
  }
  if (deliveryMethod === "shipping" && !shipToState) {
    throw new Error("Choose the state to ship to.");
  }
  if (deliveryMethod === "shipping" && !validBuyerDelivery(buyerDelivery)) {
    throw new Error("Add your delivery city, area, address and phone, and choose GIG park pickup or home delivery.");
  }
  // A shipping order needs a transport name — free text the seller
  // typed (a courier, bus company, airline or cargo company). There
  // is no courier list and no tier that restricts which transport a
  // parcel may travel with, at any price or distance.
  if (deliveryMethod === "shipping" && !String(courier || "").trim()) {
    throw new Error("Type the name of the transport you will send it with.");
  }
  // Night deep check 2026-11-27: only a verified student may buy.
  // The database (DB-5 trigger) is the backstop, but without this
  // plain check an unverified buyer got a raw database error.
  // A failed verification read refuses too — it must never look
  // like "not verified" (see fetchVerificationRowChecked).
  const { row: buyerRow, failed: buyerCheckFailed } =
    await fetchVerificationRowChecked(buyerId);
  if (buyerCheckFailed) {
    throw new Error("Could not check your verification — try again.");
  }
  if (!buyerRow || buyerRow.status !== "approved") {
    throw new Error("Only verified users can buy — finish verification first.");
  }
  // Milestone 40 (D-M3): the agreed-terms snapshot is the deal.
  // When an offer was accepted, the delivery details on record are
  // the ones from accept time — a seller changing them afterwards
  // cannot move the deal. The snapshot is re-read here, from the
  // conversation itself (the Milestone 22 pattern: a deal on
  // record is always honoured, and a read failure refuses the
  // order instead of silently charging full price). It is read
  // BEFORE the delivery checks below, so they can use it, and the
  // price block further down reuses this same row — never a second
  // read that could disagree. Each snapshot field applies only
  // when present; a missing field falls back to the live listing,
  // so an older listing with no courier never becomes
  // un-orderable.
  // (Milestone 40b) A snapshot older than 48 hours is treated as
  // absent (liveAgreedTerms) — the deal has lapsed, so the
  // delivery checks below fall back to the live listing and the
  // price block further down charges the listing price. A fresh
  // offer is needed after expiry.
  let agreedTerms = null;
  let agreedConv = null;
  if (conversationId) {
    const { data: conv, error: convError } = await supabase
      .from("conversations")
      .select("agreed_price, agreed_terms, buyer_id, seller_id, listing_id")
      .eq("id", conversationId)
      .maybeSingle();
    if (convError) {
      throw new Error("Could not check the agreed price — try again.");
    }
    // Night deep check 2026-11-27: a conversationId with no
    // conversation behind it used to fall through to the full
    // listing price (serverAgreed came back NaN) — the exact
    // silent-discount-loss the Milestone 22 fix was meant to kill.
    // Refuse instead of charging full price.
    if (!conv) {
      throw new Error("That agreed price could not be found — try again.");
    }
    // The deal must be this buyer, this seller and this listing —
    // another chat's agreed price is never this order's price (the
    // order-insert trigger re-checks the same thing server-side).
    if (
      conv.buyer_id !== buyerId ||
      conv.seller_id !== listing.seller_id ||
      conv.listing_id !== listing.id
    ) {
      throw new Error("That agreed price belongs to a different item — try again.");
    }
    agreedConv = conv;
    agreedTerms = liveAgreedTerms(conv.agreed_terms);
  }
  // The delivery method must be one the seller actually offers — a
  // direct call used to be able to order shipping on a meetup-only
  // listing (and vice versa). (Milestone 40) When a deal was
  // agreed, the offered methods are the snapshot's, not the live
  // listing's: a seller who removed meetup after the agreement
  // cannot force held payment on a cash deal.
  const dealMethods = agreedTerms?.deliveryMethods ?? listing.delivery_methods;
  if (Array.isArray(dealMethods) && dealMethods.length > 0) {
    if (!dealMethods.includes(deliveryMethod)) {
      throw new Error(
        deliveryMethod === "shipping"
          ? "This seller does not ship this item — meet in person instead."
          : "This seller does not offer meet-in-person for this item — choose shipping instead."
      );
    }
  }
  // (Milestone 40) When the deal has an agreed transport, the order
  // must carry it — the seller changing the transport after the
  // agreement cannot move the deal. A snapshot with no transport
  // (older listing) falls back to the live one, which Checkout
  // passes and the non-empty check above already enforced.
  if (deliveryMethod === "shipping" && agreedTerms?.courier) {
    if (String(courier || "").trim() !== agreedTerms.courier) {
      throw new Error("The seller changed the transport since you agreed — go back to the chat and check the agreed details.");
    }
  }
  // A same-state-only listing never leaves the seller's state, and a
  // meetup only makes sense in the seller's state either.
  // Morning deep check 2026-11-28: the buyer's state used to come
  // from Checkout's own verification read, passed in as `buyerState`
  // — when that read failed the value arrived empty and both checks
  // below silently passed (`buyerState && ...`), so an out-of-state
  // buyer could order a same-state-only listing. The state now comes
  // from the checked verification row read just above (the same row
  // that proved the buyer is approved); the passed value is only a
  // fallback for a row with no university on file.
  // Milestone 25: the buyer's country comes from their own checked
  // verification row (ordinary users have no university state); the
  // passed value is only a fallback. A same-state-only listing never
  // leaves the seller's country either.
  const checkedBuyerCountry = buyerRow?.country || buyerCountry || "Nigeria";
  const checkedBuyerState = universityState(buyerRow?.university) || buyerState;
  const sellerCountry = listing.country || "Nigeria";
  // (Milestone 40) The ships-to rule comes from the snapshot when
  // a deal was agreed: a seller who narrowed it after the
  // agreement cannot strand the deal. The state itself is still
  // the live listing's (state is not a deal field).
  const dealShipsTo = agreedTerms?.shipsTo ?? listing.ships_to;
  if (dealShipsTo === "same_state" && checkedBuyerCountry !== sellerCountry) {
    throw new Error("This item only sells within the seller's country.");
  }
  if (dealShipsTo === "same_state" && listing.state) {
    // Morning deep check 2026-12-05: the state / region is free
    // text for ordinary sellers and international buyers, so
    // "Greater Accra" vs "greater accra" is the same place — but
    // the exact comparison below refused a buyer who was in the
    // seller's region, and the database trigger (M36 §6) refused
    // it too. Compare trimmed and lowercased, like shippingZone
    // and the rider check already do. (Student states come from
    // the university list, so they already match exactly.)
    const sameRegion = (a, b) =>
      String(a || "").trim().toLowerCase() === String(b || "").trim().toLowerCase();
    if (deliveryMethod === "shipping" && shipToState && !sameRegion(shipToState, listing.state)) {
      throw new Error(`This item only ships within ${listing.state}.`);
    }
    if (deliveryMethod === "meetup" && checkedBuyerState && !sameRegion(checkedBuyerState, listing.state)) {
      throw new Error(`This item is only for buyers in ${listing.state}.`);
    }
  }

  // An agreed price from an accepted offer replaces the listed
  // price — the buyer pays what was agreed, not the original
  // asking price. It must be a real number, above zero and never
  // above the listed price (an offer above asking is not a deal).
  // NOTE — deploy coupling: the order-insert trigger in
  // supabase/milestone-16.sql still refuses any item_price that
  // differs from the listing price. This code path only works live
  // once the Milestone 20 SQL runs (it teaches the trigger to
  // accept the conversation's agreed price). Until then an
  // agreed-price order is refused with a plain error instead of
  // charging the wrong price.
  // Milestone 22: the conversation is the source of truth. Checkout
  // used to pass whatever agreed price it had read — and when that
  // read failed it passed nothing, so the buyer silently paid the
  // full listing price and lost the whole negotiated discount with
  // no sign anything went wrong. Now the agreed price is re-read
  // from the conversation itself: a deal on record is always
  // charged, and a read failure refuses the order instead of
  // charging full price. A passed agreed price that is missing or
  // invalid is also refused now, never silently replaced with the
  // full price. (A seller who lowered the asking price below the
  // agreed price still charges the lower listed price — that
  // direction only ever helps the buyer.)
  let price;
  if (conversationId) {
    // (Milestone 40) The conversation was already re-read above
    // (the snapshot read, with the same checks this block used to
    // do); the agreed price comes from that same row, never from
    // a second read that could disagree.
    // (Milestone 40b) The agreed price is charged only while the
    // deal is live: 48 hours after acceptance it lapses and the
    // buyer pays the listing price. A price with no snapshot is
    // dead too (M66) — it cannot be revived after expiry/cancel.
    const serverAgreed = agreedPriceLive(agreedConv?.agreed_price, agreedConv?.agreed_terms)
      ? Number(agreedConv?.agreed_price)
      : NaN;
    price =
      Number.isFinite(serverAgreed) && serverAgreed > 0
        ? Math.min(serverAgreed, listing.price)
        : listing.price;
  } else if (agreedPrice !== null && agreedPrice !== undefined) {
    // Morning deep check 2026-12-14: a caller-supplied agreed
    // price with no conversation behind it is not a bargain —
    // refuse it (the DB guard M66 does too; fail plainly here).
    throw new Error("The agreed price could not be checked — open the chat deal and try again.");
  } else {
    price = listing.price;
  }
  // Milestone 25: fees in the seller's (listing's) currency.
  // Morning deep check 2026-12-07: record what the DEVICE judged
  // the grace waiver to be, and pass it explicitly — the retry in
  // the insert loop below needs to know which way to flip it.
  // Passing it explicitly changes nothing: feeBreakdown reads the
  // same cached row when the option is left out.
  const deviceWaived = graceFeeWaived();
  const fees = feeBreakdown(
    price,
    paymentMethod === "cash" ? "cash" : "held",
    listing.currency || "NGN",
    { serviceFeeWaived: deviceWaived }
  );
  // The shipping zone is priced from the ship-to state — the parcel
  // goes where ship_to_state says, not where the buyer's university
  // is. (Pricing it from buyerState charged the wrong zone whenever
  // the two differed, and the total shown at checkout did not match
  // the total charged. The server re-derives the same fee in the
  // currency-aware pm_shipping_fee overload, milestone-26 §3a.)
  // The fee is priced in the listing's currency — pass it, or a
  // foreign-currency order would charge the raw NGN zone fee.
  const zone =
    deliveryMethod === "shipping"
      ? shippingZone(
          shipToState || buyerState,
          listing.state,
          shipToCountry || checkedBuyerCountry,
          sellerCountry,
          listing.currency || "NGN",
          listing.parcel_weight_kg
        )
      : null;
  // Old listing with no parcel weight: never guess a GIG price.
  // Shipping is blocked until the seller adds the weight (edit
  // listing); meetup/cash on the same listing still work.
  if (zone?.blocked) {
    throw new Error("The seller has not added this item's parcel weight yet, so GIG shipping cannot be priced. Ask the seller to edit the listing and add the weight, or meet in person.");
  }
  // Shipping = real GIG carrier rate (weight + station zone) + 5%
  // handling, shown openly. Unknown zone pair / international:
  // zone.fee is 0 and teamConfirmed — the team sets the exact
  // carrier fee (setConfirmedShippingFee) before money can be
  // held. Handling split is stamped server-side (SQL88).
  const shippingFee = zone ? zone.shippingTotal : 0;
  const total = fees.total + shippingFee;

  const orderRow = {
    code: generateOrderCode(),
    listing_id: listing.id,
    buyer_id: buyerId,
    seller_id: listing.seller_id,
    item_price: fees.price,
    service_fee: fees.serviceFee,
    secure_fee: fees.secureFee,
    shipping_fee: shippingFee,
    total,
    payment_method: paymentMethod,
    delivery_method: deliveryMethod,
    status: "reserved",
    meetup_spot: deliveryMethod === "meetup" ? meetupSpot : null,
    ship_to_state: deliveryMethod === "shipping" ? shipToState : null,
    ship_to_country:
      deliveryMethod === "shipping"
        ? shipToCountry || checkedBuyerCountry
        : null,
    country: sellerCountry,
    currency: listing.currency || "NGN",
    // `courier` keeps its column name by design — it now stores
    // the free-text transport name, and transport_ref the plate /
    // flight number (null until the seller adds it at shipping
    // proof time).
    courier:
      deliveryMethod === "shipping" ? String(courier || "").trim() || null : null,
    transport_ref:
      deliveryMethod === "shipping"
        ? String(transportRef || "").trim() || null
        : null,
  };
  let data = null;
  let error = null;
  // Morning deep check 2026-12-04: orders.code is unique, so a
  // duplicate PM-ORD-XXXXXX (~1 in 1.07B per order) used to surface
  // a raw database error. Retry with a fresh code, like
  // ensureSellerCode already does for seller codes. The
  // one-open-order-per-listing refusal is never retried — it means
  // someone else just reserved the item.
  // Morning deep check 2026-12-07: the grace waiver is judged on
  // the DEVICE clock (fees.js reads the cached grace row against
  // Date.now()), while the server judges it on ITS clock
  // (pm_grace_active in the order-insert trigger). A device clock
  // set fast makes the app charge the service fee while the server
  // waives it — the trigger then refuses the order with 'The fees
  // on this order do not match the PulseMarket fee rules.' and a
  // legit in-grace order becomes unplaceable until the clock is
  // fixed. The server is the authority: on exactly that refusal,
  // retry once with the fee waived. The retry can only ever charge
  // LESS than the total shown at checkout (the waived fee is
  // dropped), and if the server does not waive either, the retry
  // fails the same way and the original error is thrown. The other
  // direction is deliberately NOT retried: it would charge MORE
  // than the total the buyer saw.
  let feeRetried = false;
  for (let attempt = 0; attempt < 3; attempt++) {
    orderRow.code = generateOrderCode();
    ({ data, error } = await supabase
      .from("orders")
      .insert(orderRow)
      .select()
      .single());
    if (!error) break;
    if (
      !feeRetried &&
      !deviceWaived &&
      paymentMethod !== "cash" &&
      String(error.message || "").includes(
        "The fees on this order do not match the PulseMarket fee rules."
      )
    ) {
      feeRetried = true;
      const waivedFees = feeBreakdown(
        price,
        paymentMethod === "cash" ? "cash" : "held",
        listing.currency || "NGN",
        { serviceFeeWaived: true }
      );
      orderRow.service_fee = waivedFees.serviceFee;
      orderRow.secure_fee = waivedFees.secureFee;
      orderRow.total = waivedFees.total + shippingFee;
      continue;
    }
    // Night deep check 2026-12-08: the other direction — the
    // device still thinks the grace waiver is live (free days) but
    // the server's clock says it ended. The app showed ₦0 service
    // fee and the trigger refused the order, and this direction
    // has no retry (retrying would charge MORE than the total the
    // buyer saw). Refresh the grace cache so the next load shows
    // the real total, and say so plainly instead of surfacing the
    // raw trigger message.
    if (
      !feeRetried &&
      deviceWaived &&
      paymentMethod !== "cash" &&
      String(error.message || "").includes(
        "The fees on this order do not match the PulseMarket fee rules."
      )
    ) {
      feeRetried = true;
      try {
        await refreshGraceCache(buyerId);
      } catch {
        // Cache refresh is best effort — the message below tells
        // the buyer to reload, which re-reads the grace row anyway.
      }
      throw new Error("Your free days just ended — reload to see the updated total and try again.");
    }
    const isCodeCollision =
      error?.code === "23505" &&
      !String(error.message || "").includes(
        "orders_one_open_order_per_listing_idx"
      );
    if (!isCodeCollision || attempt === 2) break;
  }
  if (error) {
    // Two buyers reserving the same item at the same time: the
    // second insert hits the one-open-order-per-listing index
    // (supabase/milestone-15.sql) — say so plainly.
    if (
      error?.code === "23505" &&
      String(error.message || "").includes("orders_one_open_order_per_listing_idx")
    ) {
      throw new Error("This item was just reserved by someone else — try another item.");
    }
    // (M56) L18: the fee retry above can still lose (the retry
    // fails the same way, or the grace state changed between the
    // two attempts) — never surface the raw trigger text
    // ('The fees on this order do not match the PulseMarket fee
    // rules.') to the buyer; say the total changed and to reload.
    if (
      String(error.message || "").includes(
        "The fees on this order do not match the PulseMarket fee rules."
      )
    ) {
      throw new Error("The total changed while you were checking out — reload to see the updated total and try again.");
    }
    throw error;
  }

  // Hold the listing so nobody else can buy it while this order is open.
  // If that fails, remove the order again rather than leaving a stray.
  // There is no DELETE policy on orders, so a direct delete is refused
  // by the database — fall back to cancelling the order instead, which
  // the order rules do allow (reserved -> cancelled, buyer).
  try {
    await updateListing(listing.id, { status: "reserved" }, { system: true });
  } catch (err) {
    try {
      const { error: delError } = await supabase
        .from("orders")
        .delete()
        .eq("id", data.id);
      if (delError) {
        await supabase
          .from("orders")
          .update({ status: "cancelled", updated_at: new Date().toISOString() })
          .eq("id", data.id);
      }
    } catch {
      // Best effort only — the order is still 'reserved' and the
      // listing was never held, so the buyer sees the error and the
      // team can cancel the stray order by hand.
    }
    throw err;
  }
  // Morning deep check 2026-12-05: the seller was never told a new
  // order exists — they only found it by opening the Dashboard, so
  // the transfer / ship / meetup could sit waiting. Tell them now.
  // notifyUser never throws, so a failed notice cannot undo the
  // order that was just placed.
  // Private buyer location goes to gig_deliveries (buyer+team RLS),
  // never orders. Pre-SQL88 it safe-fails; buyer re-adds on tracking.
  if (deliveryMethod === "shipping") {
    try { await saveGigDelivery(data.id, buyerDelivery); }
    catch { data = { ...data, buyerDeliveryPending: true }; }
  }
  notifyUser(listing.seller_id, {
    kind: "order",
    title: "New order",
    body:
      paymentMethod === "cash"
        ? `Order ${data.code} was reserved for ${listing.title} — cash, paid face to face when you meet.`
        : `Order ${data.code} was reserved for ${listing.title} — the buyer will transfer the money to PulseMarket.`,
    link: `/order/${data.id}`,
    orderId: data.id,
  });
  return data;
}

export async function fetchOrder(id) {
  const order = await readOrder(id);
  if (!order) return null;
  return withoutPin(order, await currentUserId());
}

// Morning deep check 2026-12-01: checked version of fetchOrder —
// the caller can tell a FAILED read apart from a missing order
// (the plain version returns null for both, so OrderDetail showed
// "Order not found" on a network blip). Same shape as
// fetchEvidenceForOrderChecked.
export async function fetchOrderChecked(id) {
  if (!supabase || !id) return { row: null, failed: true };
  const { data, error } = await supabase
    .from("orders")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch order");
    return { row: null, failed: true };
  }
  if (!data) return { row: null, failed: false };
  return { row: withoutPin(data, await currentUserId()), failed: false };
}

// Newest first, at most 200 rows per page. Pass `before` (a
// created_at value from the last row) to fetch the next page —
// without it a student with more than 200 orders silently sees
// only the newest 200. The returned array carries `hasMore`
// (true when a full page came back, so another page may exist).

// Morning deep check 2026-12-28: composite (created_at,id) cursor.
// A timestamp-only <= cursor repeats the same full page forever when
// more than one page shares an instant, hiding every older row.
function beforeCursor(query, before) {
  if (!before) return query;
  const ts = typeof before === "object" ? before.created_at : before;
  const id = typeof before === "object" ? before.id : null;
  if (id && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id)
      && /^[0-9T:.+Z-]+$/.test(ts || "")) {
    return query.or(`created_at.lt.${ts},and(created_at.eq.${ts},id.lt.${id})`);
  }
  return query.lte("created_at", ts);
}

export async function fetchMyOrders(userId, { before } = {}) {
  if (!supabase || !userId || !isUuid(userId)) return [];
  let query = supabase
    .from("orders")
    .select("*")
    .or(`buyer_id.eq.${userId},seller_id.eq.${userId}`)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  // Night deep check 2026-11-29: `<=` (not `<`) — two rows stamped
  // in the same instant straddled the page boundary and the second
  // one was never returned, so a delivered order could silently
  // never auto-release. Callers dedupe by id.
  query = beforeCursor(query, before);
  const { data, error } = await query.limit(200);
  if (error) {
    dbError(error, "fetch my orders");
    return [];
  }
  const rows = (data || []).map((o) => withoutPin(o, userId));
  rows.hasMore = (data || []).length === 200;
  return rows;
}

// Morning deep check 2026-12-01: checked version of fetchMyOrders
// — the caller can tell a FAILED read apart from "no orders" (the
// plain version returns [] on error). Same shape as
// fetchNotificationsChecked.
export async function fetchMyOrdersChecked(userId, { before } = {}) {
  if (!supabase || !userId || !isUuid(userId)) return { rows: [], failed: true };
  let query = supabase
    .from("orders")
    .select("*")
    .or(`buyer_id.eq.${userId},seller_id.eq.${userId}`)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  query = beforeCursor(query, before);
  const { data, error } = await query.limit(200);
  if (error) {
    dbError(error, "fetch my orders");
    return { rows: [], failed: true };
  }
  const rows = (data || []).map((o) => withoutPin(o, userId));
  rows.hasMore = (data || []).length === 200;
  return { rows, failed: false };
}

// Morning deep check 2026-12-08: the orders that can produce a
// "Needs your attention" card on the Notifications page — delivered
// held orders (48h countdown), frozen orders (open dispute) and
// open returns. Notifications used to read fetchMyOrdersChecked,
// capped at the newest 200 rows with no paging, so an attention
// order past the cap lost its card. A status-filtered read has no
// such cap problem: only these orders can ever produce a card, so
// 200 of them is far more than any student will have at once.
export async function fetchAttentionOrdersChecked(userId) {
  if (!supabase || !userId || !isUuid(userId)) return { rows: [], failed: true };
  const { data, error } = await supabase
    .from("orders")
    .select("*")
    .or(`buyer_id.eq.${userId},seller_id.eq.${userId}`)
    .or("status.eq.delivered,frozen.eq.true,return_status.eq.opened")
    .order("created_at", { ascending: false })
    .order("id", { ascending: false })
    .limit(200);
  if (error) {
    dbError(error, "fetch attention orders");
    return { rows: [], failed: true };
  }
  const rows = (data || []).map((o) => withoutPin(o, userId));
  return { rows, failed: false };
}

// ---------------------------------------------------------------------------
// Money transitions — each re-reads the order and refuses bad transitions.
// ---------------------------------------------------------------------------

// Buyer says "I have transferred" (held orders only). The money is NOT
// held yet — the owner must still confirm the transfer arrived.
export async function markPaid(orderId, userId) {
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are paid face to face — nothing to transfer.");
  }
  // Night deep check 2026-11-30: the buyer check used to be skipped
  // when no userId was passed — every page caller passes user.id and
  // the M28 trigger is the backstop, but a direct lib call without
  // one bypassed the app-side check. Require it.
  if (!userId) {
    throw new Error("Missing buyer — sign in and try again.");
  }
  if (order.buyer_id !== userId) {
    throw new Error("Only the buyer can mark this order as paid.");
  }
  if (order.status !== "reserved") {
    throw new Error(`This order is ${order.status} — it cannot be marked as paid.`);
  }
  const marked = await updateOrderQuietIfAlready(
    orderId,
    { status: "paid", paid_at: new Date().toISOString() },
    "paid"
  );
  // Morning deep check 2026-12-06: the seller was never told the
  // buyer had transferred — the first notice was the team's
  // confirm. Tell the seller now, so they know the money is on
  // its way to being held. notifyUser never throws.
  // Morning deep check 2026-12-10: two devices marking paid at
  // once both sent "Buyer marked this order as paid" — the second
  // status write is a quiet no-op but the notice still went out
  // twice. Same security_log marker dedup as the confirm path.
  let paidNotified = false;
  try {
    const { data } = await supabase
      .from("security_log")
      .select("id")
      .eq("order_id", order.id)
      .eq("action", "paid_notified")
      .like("detail", `%${order.code}%`)
      .limit(1);
    paidNotified = (data || []).length > 0;
  } catch {
    paidNotified = false;
  }
  if (!paidNotified) {
    notifyUser(order.seller_id, {
      kind: "order",
      title: "Buyer marked this order as paid",
      body: `The buyer says they transferred ${formatMoney(order.total, order.currency || "NGN")} for order ${order.code} — the PulseMarket team confirms the transfer arrived before the money is held.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
    try {
      await logSecurityEvent(
        order.id,
        userId,
        "paid_notified",
        `Buyer marked order ${order.code} as paid — paid notice sent.`
      );
    } catch {
      // Marker lost — a retry may re-notify. Benign.
    }
  }
  return marked;
}

// Owner only: the bank transfer arrived, so the money is now HELD for
// the seller. One ledger entry puts the full total in the seller's
// "held" bucket.
// Night deep check 2026-12-09: the team used to confirm on a tap
// alone, with no record of what actually arrived in the bank — a
// short transfer (₦5,000 of a ₦5,425 total) was still booked as
// ₦5,425 held and later paid in full, with PulseMarket silently
// absorbing the shortfall. The confirm now takes the amount that
// actually arrived (and the transfer reference), refuses a shortfall,
// and writes both onto the hold leg's note so the ledger can be
// reconciled against the bank. The check sits AFTER the hold-leg
// early return above, so a recovery retry (Reconcile, or a second
// tap after the hold already landed) never needs the amounts again.
export async function confirmReceipt(orderId, user, opts = {}) {
  let { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (!isOwner(user)) {
    throw new Error("Only the PulseMarket team can confirm a bank transfer arrived.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // The double-confirm check comes before the status check on purpose:
  // a retry after a completed confirm (status already 'held', hold row
  // already written) must return the order, not throw "there is no
  // transfer to confirm" for a transfer that was already confirmed.
  // Night deep check 2026-12-01: a refund leg in the held bucket
  // means the hold was already reversed — a cancel crashed after
  // writing the reversal but before the status flip. A confirm retry
  // must not resurrect the order to 'held': the money is not held
  // any more. Refuse and send the team to reconcile instead.
  // (The leg can come from a cancel OR a resolved return — the
  // wording stays generic so the team checks the order, not the
  // wrong trail.)
  if (await ledgerMoveExists(order.id, "refund", "held")) {
    throw new Error(
      "This order was already refunded or returned — run Reconcile on this order (or check with the PulseMarket team) instead of confirming it."
    );
  }
  if (await ledgerMoveExists(order.id, "hold", "held")) {
    return finishHeld();
  }
  if (order.status !== "paid") {
    throw new Error(`This order is ${order.status} — there is no transfer to confirm.`);
  }
  const rawReceived = Number(opts?.receivedAmount) || 0;
  // Morning 2026-12-28: the form allows kobo decimals. Judge in
  // minor units so 5,425.50 against a 5,425 total is an overpayment
  // to return, never silently floored into an exact confirm.
  const receivedCents = Math.round(rawReceived * 100);
  if (!Number.isFinite(rawReceived) || Math.abs(rawReceived * 100 - receivedCents) > 0.001)
    throw new Error("Enter the transfer amount with at most two decimal places.");
  const receivedAmount = receivedCents / 100;
  const transferRef = String(opts?.transferRef || "").trim().slice(0, 120).replace(/[^A-Za-z0-9]/g, "").toUpperCase(); // 2026-12-13: ABC-123 = abc123
  if (receivedAmount <= 0) {
    throw new Error("Enter the amount that actually arrived in the bank transfer before confirming.");
  }
  // Night 2026-12-30: a blank reference used to skip the duplicate
  // check entirely, so one transfer could back two holds. The
  // reference is required now (a retry on an already-held order
  // still returns quietly above, before this check).
  if (!transferRef) {
    throw new Error("Type the bank transfer reference first — it stops one transfer backing two orders. Nothing was confirmed.");
  }
  if (receivedCents < order.total * 100) {
    throw new Error(
      `Only ${formatMoney(receivedAmount, order.currency || "NGN")} arrived, but this order needs ${formatMoney(order.total, order.currency || "NGN")} held — do not confirm until the buyer tops up the ${formatMoney(order.total - receivedAmount, order.currency || "NGN")} shortfall.`
    );
  }
  // Morning deep check 2026-12-10: an overpayment used to be
  // booked as hold = total, and the extra sat in PulseMarket's
  // bank with no ledger leg — only the note recorded what arrived,
  // so there was nothing to refund the excess from. Refuse it:
  // the team returns the extra by hand first, then confirms the
  // exact total.
  if (receivedCents > order.total * 100) {
    throw new Error(
      `More than needed arrived — ${formatMoney(receivedAmount, order.currency || "NGN")} came in, but this order needs ${formatMoney(order.total, order.currency || "NGN")} held. Return the ${formatMoney(receivedAmount - order.total, order.currency || "NGN")} extra to the buyer by hand first, then confirm the exact total.`
    );
  }
  // Double-confirm guard: the money must enter hold exactly once.
  // The database refuses a second hold row too (unique index in
  // supabase/milestone-14.sql); this check gives the plain error.
  // BUT a hold row can exist while the order still says 'paid' — the
  // money moved, then the status update never landed (network
  // dropped). Throwing "already confirmed" then would leave the
  // order stuck in 'paid' for ever, so finish the move instead.
  async function finishHeld() {
    // Night deep check 2026-12-21: two team devices confirming at
    // once — the loser decided from its stale 'paid' copy and wrote
    // held->held with a fresh held_at, which the trigger refused,
    // so a correct hold reported failure. Judge the fresh row.
    const { order: fresh } = await readOrderChecked(orderId);
    if (fresh && fresh.status !== order.status) {
      if (["held", "shipped", "delivered", "released"].includes(fresh.status)) return fresh;
      order = fresh;
    }
    if (order.status === "held") return order;
    // The money was held and the order has since moved on
    // (shipped / delivered / released) — a retry of the confirm
    // is a no-op, not an error. Before this fix a retry on a
    // delivered order threw "already confirmed" even though
    // nothing was wrong.
    if (["shipped", "delivered", "released"].includes(order.status)) {
      return order;
    }
    if (order.status !== "paid") {
      // Night deep check 2026-11-29: a retry on a refunded or
      // cancelled order used to say "the money is already held"
      // when the money had actually been refunded / the order
      // cancelled. Say what the order really is.
      if (order.status === "refunded") {
        throw new Error("This order was already refunded — the money is not held any more.");
      }
      if (order.status === "cancelled") {
        // Night deep check 2026-12-03: a hold leg on a cancelled
        // order IS the stranded-hold case — the money is still held
        // until Reconcile reverses it. The old wording said the
        // money "is not held any more" and sent the team away from
        // the fix.
        throw new Error("This order was cancelled — the money may still be held. Run Reconcile on this order instead of confirming it.");
      }
      // Night deep check 2026-12-01: a hold leg existing does NOT
      // prove the money is still held — the cancel may have written
      // the reversal and crashed before the status flipped. Never
      // claim the money is held here; send the team to check.
      throw new Error("This transfer was already processed — it may have been reversed when the order was cancelled, so the money is not necessarily held any more. Check with the PulseMarket team before moving any money.");
    }
    const updated = await updateOrder(orderId, { status: "held", held_at: new Date().toISOString() });
    // The first attempt moved the money but never sent these (it died
    // before the status update), so send them on the recovery run.
    // Morning deep check 2026-12-08: two devices confirming at once
    // BOTH sent "Payment confirmed" — the winner writes the hold leg
    // and notifies, the loser hits the 23505, falls into finishHeld
    // and notifies again. Same dedup as the release path: skip the
    // pair when this order already has a confirm marker. The caller
    // here is always the team (confirmReceipt is team-only), so the
    // notifications link check the release path uses cannot see the
    // pair — the security_log marker is the operative check (the
    // team can read it). Best effort, not airtight: two calls in
    // the same instant can still both pass, and a failed check
    // still notifies (a duplicate notice beats a missing one).
    if (!(await hasConfirmNotice(order.id))) {
      notifyUser(order.buyer_id, {
        kind: "order",
        title: "Payment confirmed",
        body: `Your transfer for order ${order.code} arrived — the money is now held.`,
        link: `/order/${order.id}`,
        orderId: order.id,
      });
      notifyUser(order.seller_id, {
        kind: "order",
        title: "Money held",
        body: `The buyer paid for order ${order.code} — the money is held until delivery.`,
        link: `/order/${order.id}`,
        orderId: order.id,
      });
      try {
        await logSecurityEvent(
          order.id,
          user?.id,
          "confirm_notified",
          `Payment confirmed for order ${order.code} — confirm notices sent.`
        );
      } catch {
        // Marker lost — a retry may re-notify. Benign.
      }
    }
    return updated;
  }

  // Morning deep check 2026-12-08: has a confirm notice already
  // been recorded for this order? Best effort — a failed read is
  // "no" (a duplicate notice beats a missing one). See finishHeld
  // above for why only the marker is checked here.
  async function hasConfirmNotice(orderId) {
    try {
      const { data } = await supabase
        .from("security_log")
        .select("id")
        .eq("order_id", orderId)
        .eq("action", "confirm_notified")
        .like("detail", `%${order.code}%`)
        .limit(1);
      return (data || []).length > 0;
    } catch {
      return false;
    }
  }
  try {
    // Morning deep check 2026-12-02: re-read the order immediately
    // before the money moves — cancelOrder can flip paid -> cancelled
    // in the window after the first read above, and a hold leg written
    // after that strands money on a cancelled order (the status flip
    // would be refused by the trigger, but the leg would stay). A
    // failed re-read refuses the confirm instead of guessing.
    const { row: fresh, failed: freshFailed } = await fetchOrderChecked(orderId);
    if (freshFailed) {
      throw new Error("Could not check this order — check your connection and try again.");
    }
    if (!fresh) throw new Error("Order not found.");
    if (fresh.status !== "paid") {
      throw new Error(`This order is ${fresh.status} — there is no transfer to confirm.`);
    }
    order = fresh;
    // Deep check 2026-12-21: international/estimate shipping starts
    // at 0 and can only be priced while reserved/paid. Confirming
    // the hold first stranded the shipping fee forever (advance 0,
    // release item-only). Price the shipping first, then confirm.
    if (fresh.delivery_method === "shipping" && !(Number(fresh.shipping_fee) > 0)) {
      throw new Error("Shipping for this order is not priced yet — set the confirmed shipping fee first, then confirm the hold. Confirming now would lock shipping at 0.");
    }
    // 2026-12-18: a shipping re-price between the first read and
    // this one changed the total — never book a larger hold than
    // the transfer that actually arrived.
    if (receivedAmount !== fresh.total) {
      throw new Error(
        `This order now needs ${formatMoney(fresh.total, fresh.currency || "NGN")} held, but ${formatMoney(receivedAmount, fresh.currency || "NGN")} arrived — the shipping fee changed. Do not confirm until the difference is settled.`
      );
    }
    // Morning deep check 2026-12-10: the reference used to live
    // only as text in the hold leg's note and was never looked up
    // — the same bank reference could confirm two different
    // orders, so one real transfer backed two holds. Refuse a
    // reference already on another order's hold leg. (Longer term:
    // a transfer_ref column with a unique index — needs SQL.)
    // 2026-12-30: blank no longer skips this — it is refused above.
    {
      const escapedRef = transferRef.replace(/[%_\\]/g, "\\$&");
      const { data: refLegs, error: refError } = await supabase
        .from("wallet_ledger")
        .select("order_id")
        .eq("kind", "hold")
        .eq("bucket", "held")
        .like("note", `%(ref ${escapedRef})%`)
        .neq("order_id", order.id)
        .limit(1);
      if (refError) {
        throw new Error("Could not check this transfer reference — check your connection and try again.");
      }
      if ((refLegs || []).length > 0) {
        throw new Error(
          "This transfer reference is already on another order's hold — one transfer cannot back two orders. Check the reference on the bank alert and type the correct one."
        );
      }
    }
    await recordLedgerMove(order, [
      {
        userId: order.seller_id,
        bucket: "held",
        kind: "hold",
        amount: order.total,
        note: `Held for order ${order.code} — received ${formatMoney(receivedAmount, order.currency || "NGN")}${transferRef ? ` (ref ${transferRef})` : ""}`,
        transferRef: transferRef || null,
      },
    ], user);
  } catch (err) {
    if (err?.code === "23505" && /transfer_ref/.test(err?.message || "")) {
      throw new Error("This transfer reference is already on another order's hold — one transfer cannot back two orders.");
    }
    if (err?.code === "23505") {
      return finishHeld();
    }
    throw err;
  }
  const updated = await updateOrder(orderId, { status: "held", held_at: new Date().toISOString() });
  notifyUser(order.buyer_id, {
    kind: "order",
    title: "Payment confirmed",
    body: `Your transfer for order ${order.code} arrived — the money is now held.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  notifyUser(order.seller_id, {
    kind: "order",
    title: "Money held",
    body: `The buyer paid for order ${order.code} — the money is held until delivery.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  return updated;
}

// Milestone 9 gate: a shipping order is confirmed delivered only
// when the buyer has a verified unboxing video for it (kind
// 'unboxing', media_type 'video', verified=true). Meet-in-person
// orders are gated by the Milestone 7 handoff instead, so this
// helper does nothing for them. Night deep check 2026-12-09: a
// missing evidence table used to FAIL OPEN (delivery proceeded with
// no unboxing video). Milestone 9 is live, so the table exists —
// a missing table now means the setup is broken, and a money gate
// must fail closed, not open.
async function requireUnboxingEvidence(order) {
  if (!order || order.delivery_method !== "shipping") return;
  if (!supabase) return;
  // The unboxing video must be the BUYER's — a seller's own
  // "unboxing" clip used to satisfy the buyer's delivery gate,
  // because the check looked at kind + verified only, never who
  // recorded it.
  const { data, error } = await supabase
    .from("evidence")
    .select("id")
    .eq("order_id", order.id)
    .eq("user_id", order.buyer_id)
    .eq("kind", "unboxing")
    .eq("media_type", "video")
    .eq("verified", true)
    .limit(1);
  if (error) {
    const code = String(error.code || "");
    const message = String(error.message || "");
    const missingTable =
      code === "42P01" ||
      code === "PGRST205" ||
      /relation .* does not exist|Could not find the table/i.test(message);
    if (missingTable) {
      throw new Error(
        "The evidence records are not set up — delivery cannot be confirmed without an unboxing video. Ask the PulseMarket team to check the setup."
      );
    }
    dbError(error, "check unboxing evidence");
    // Night deep check 2026-12-04: a failed read used to blame the
    // buyer ("Add your unboxing video first") even when the video
    // was already recorded and verified. The gate still fails
    // closed — delivery is refused — but the reason is now the
    // read itself.
    throw new Error(
      "Could not check your unboxing video — check your connection and try again."
    );
  }
  if (!data || data.length === 0) {
    throw new Error(
      "Add your unboxing video first — it must be recorded in the app and no longer than 60 seconds."
    );
  }
}

// Buyer confirms the item arrived. NOTE: Milestone 9 adds the photo/video
// evidence requirement to this step. Milestone 7 gate: for meet-in-person
// orders the buyer confirms delivery only after the handoff — the code
// scanned, both handover photos taken and both sides confirmed.
// Night deep check 2026-12-09: for shipping orders the 6-digit
// PIN lock 2026-12-11: the delivery PIN is checked server-side now
// (verify_delivery_pin RPC, supabase/pin-lock.sql) — never compared
// in the browser, so a wrong guess actually reaches the server and
// counts. 2 wrong tries lock the PIN. A malformed PIN is refused
// here before any attempt is counted, as scanSellerCode does for
// the seller code. The RPC raises when the PIN is already locked.
export async function checkDeliveryPin(orderId, pin) {
  const typed = String(pin || "").trim();
  if (!/^[0-9]{6}$/.test(typed)) {
    throw new Error("Enter the 6-digit delivery PIN from the Tracking page — delivery cannot be confirmed without it.");
  }
  const { data, error } = await supabase.rpc("verify_delivery_pin", {
    p_order_id: orderId,
    p_pin: typed,
  });
  if (error) throw new Error(error.message || "Could not check the delivery PIN — check your connection and try again.");
  if (data) return true;
  // Wrong PIN: the RPC counted it. Re-read the PIN row (the buyer
  // can read attempts/locked only — never the PIN itself) to say
  // how many tries are left, or that the PIN just locked.
  let row = null;
  try {
    const { data: pinRow } = await supabase
      .from("delivery_pins")
      .select("attempts, locked")
      .eq("order_id", orderId)
      .single();
    row = pinRow;
  } catch {
    // Row read failed — fall through to the generic wrong-PIN message.
  }
  if (row?.locked) {
    throw new Error("This delivery PIN is locked after 2 wrong tries — ask the PulseMarket team to unlock it.");
  }
  const left = Math.max(0, 2 - (row?.attempts || 0));
  if (left === 1) {
    throw new Error("Wrong PIN — 1 try left before this PIN locks. Check the PIN on the Tracking page and try again.");
  }
  throw new Error("That PIN does not match. Check the PIN on this page and try again — nothing has been marked as delivered.");
}

// delivery PIN is required here too — the OrderDetail button used to
// call this directly with no PIN, so a buyer who never opened the
// Tracking page confirmed delivery with no handover at all. The PIN
// is the proof the parcel changed hands; meetup orders have no PIN
// (the handoff is their proof) and cash orders never ship.
export async function confirmDelivery(orderId, userId, pin) {
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  // Night deep check 2026-11-30: same as markPaid — the buyer check
  // used to be skipped when no userId was passed. Require it.
  if (!userId) {
    throw new Error("Missing buyer — sign in and try again.");
  }
  if (order.buyer_id !== userId) {
    throw new Error("Only the buyer can confirm delivery.");
  }
  // A frozen order (open dispute) cannot be confirmed delivered
  // until the PulseMarket team resolves it — same rule as release.
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // Night deep check 2026-11-28: an open return also stops delivery
  // confirmation. Confirming while a return is open would move the
  // order to 'delivered' (and start the 48h clock) under the team's
  // feet — the return must be resolved first, like a dispute.
  if (order.return_status === "opened") {
    throw new Error("A return is open for this order — the PulseMarket team resolves it first.");
  }
  // Morning deep check 2026-12-10: the first read above can go
  // stale while the unboxing check runs — a team refund landing in
  // that window left a refunded order carrying delivered_at plus a
  // "Delivery confirmed" notice. Re-read right before the flip and
  // refuse when the order moved on. An order already 'delivered'
  // is a quiet success (a second tap, or two devices at once).
  async function recheckBeforeFlip() {
    const { order: fresh, failed } = await readOrderChecked(orderId);
    if (failed) throw new Error("Could not check this order — check your connection and try again.");
    if (!fresh) throw new Error("Order not found.");
    if (fresh.status === "delivered") return fresh;
    if (order.payment_method === "cash") {
      if (fresh.status !== "reserved") {
        throw new Error(`This order is now ${fresh.status} — check it and try again.`);
      }
    } else if (!["held", "shipped"].includes(fresh.status)) {
      throw new Error(`This order is now ${fresh.status} — check it and try again.`);
    }
    if (fresh.frozen) {
      throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
    }
    if (fresh.return_status === "opened") {
      throw new Error("A return is open for this order — the PulseMarket team resolves it first.");
    }
    return null;
  }
  // Morning deep check 2026-12-10: two devices confirming at once
  // both passed the checks and both sent "Delivery confirmed" —
  // the second status write is a quiet no-op but the notice still
  // went out twice. Same security_log marker dedup as the confirm
  // path: skip the notice when this order already has one.
  async function hasDeliveryNotice() {
    try {
      const { data } = await supabase
        .from("security_log")
        .select("id")
        .eq("order_id", order.id)
        .eq("action", "delivery_notified")
        .like("detail", `%${order.code}%`)
        .limit(1);
      return (data || []).length > 0;
    } catch {
      return false;
    }
  }
  async function notifyDeliveryOnce(body) {
    if (await hasDeliveryNotice()) return;
    notifyUser(order.seller_id, {
      kind: "order",
      title: "Delivery confirmed",
      body,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
    try {
      await logSecurityEvent(
        order.id,
        userId,
        "delivery_notified",
        `Delivery confirmed for order ${order.code} — delivery notice sent.`
      );
    } catch {
      // Marker lost — a retry may re-notify. Benign.
    }
  }
  const now = new Date().toISOString();
  if (order.payment_method === "cash") {
    // Cash was settled face to face, so there is no held money to
    // release. Confirming the meetup closes the order and sells the item.
    if (order.status !== "reserved") {
      throw new Error(`This order is ${order.status} — delivery cannot be confirmed.`);
    }
    if (order.delivery_method === "meetup" && !handoffComplete(order)) {
      await logSecurityEvent(orderId, userId, "delivery_blocked", `Delivery confirmation blocked — handoff not complete for order ${order.code}.`);
      throw new Error("Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.");
    }
    await requireUnboxingEvidence(order);
    const alreadyCash = await recheckBeforeFlip();
    if (alreadyCash) return alreadyCash;
    const updated = await updateOrderQuietIfAlready(
      orderId,
      { status: "delivered", delivered_at: now },
      "delivered"
    );
    // Night deep check 2026-12-10: this flip used to be swallowed
    // with console.error only — a failed flip left the listing stuck
    // 'reserved' with a closed cash order, and the seller could not
    // fix it (delivered counts as an open order) while no team scan
    // listed it. Retry once, then flag it on the returned order so
    // the page says so plainly; the team repairs it from Reconcile.
    let listingFlipFailed = false;
    try {
      await flipListingIfStillReserved(order, "sold");
    } catch {
      try {
        await flipListingIfStillReserved(order, "sold");
      } catch (err2) {
        listingFlipFailed = true;
        console.error(
          "[PulseMarket] delivery: could not mark listing sold:",
          err2?.message || err2
        );
      }
    }
    // Morning deep check 2026-12-05: the seller was never told the
    // buyer confirmed delivery — for a cash order this is the sale
    // completing. notifyUser never throws.
    await notifyDeliveryOnce(
      `The buyer confirmed delivery for order ${order.code} — the sale is complete.`
    );
    return listingFlipFailed ? { ...updated, listingFlipFailed: true } : updated;
  }
  if (!["held", "shipped"].includes(order.status)) {
    throw new Error(`This order is ${order.status} — delivery cannot be confirmed yet.`);
  }
  // Morning deep check 2026-11-28: a shipping order in 'held' used
  // to pass this check, then hit the database trigger (M21/M23:
  // held -> delivered is the meet-in-person path only) and the buyer
  // got a raw database error. A shipping order must pass through
  // 'shipped' (waybill + PIN + tracking) before delivery can be
  // confirmed — refuse here, in plain words, first.
  if (order.delivery_method === "shipping" && order.status !== "shipped") {
    throw new Error("This order has not shipped yet — delivery can only be confirmed once the seller ships it.");
  }
  if (order.delivery_method === "meetup" && !handoffComplete(order)) {
    await logSecurityEvent(orderId, userId, "delivery_blocked", `Delivery confirmation blocked — handoff not complete for order ${order.code}.`);
    throw new Error("Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.");
  }
  // Night deep check 2026-12-09: the delivery PIN (set when the
  // seller submits shipping proof) is the handover proof for a
  // shipping order — the buyer types the PIN the driver says back
  // (or the one on the Tracking page). Without it, delivery could
  // be confirmed on a parcel nobody handed over.
  // PIN lock 2026-12-11: checked server-side now (checkDeliveryPin
  // above) — never compared in the browser, so a wrong guess
  // reaches the server, counts, and locks at 2.
  if (order.delivery_method === "shipping") {
    if (!order.delivery_pin) {
      throw new Error("This order has no delivery PIN yet — the seller has not submitted shipping proof.");
    }
  }
  await requireUnboxingEvidence(order);
  const alreadyHeld = await recheckBeforeFlip();
  if (alreadyHeld) return alreadyHeld;
  // (M56) M1: the PIN is checked LAST, right before the flip — a
  // wrong guess used to count (and lock at 2) even when delivery
  // could not confirm anyway (unboxing evidence missing, or the
  // order already delivered by another tap).
  if (order.delivery_method === "shipping") {
    await checkDeliveryPin(orderId, pin);
  }
  // Morning deep check 2026-12-05: the seller was never told the
  // buyer confirmed delivery — so they never knew the 48-hour
  // release clock had started. Tell them now. notifyUser never
  // throws, so a failed notice cannot undo the confirmation.
  const delivered = await updateOrderQuietIfAlready(
    orderId,
    // Night deep check 2026-12-09: the PIN is cleared server-side
    // the moment delivery confirms (milestone-52.sql §9) — clearing
    // it here would be refused by the live trigger until that SQL
    // runs, which would break delivery confirmation itself.
    { status: "delivered", delivered_at: now },
    "delivered"
  );
  await notifyDeliveryOnce(
    `The buyer confirmed delivery for order ${order.code} — the money releases in 48 hours unless a return is opened.`
  );
  return delivered;
}

// True when a Supabase RPC call failed only because the function does
// not exist yet (the Milestone 19 SQL has not been run). PostgREST
// reports it as PGRST202; Postgres itself as 42883. Any other error
// — including a gate the RPC refused — is NOT a missing function and
// must never fall back to the legacy path below.
function isMissingRpc(err) {
  if (!err) return false;
  if (err.code === "PGRST202" || err.code === "42883") return true;
  const message = String(err.message || "");
  return (
    /could not find the function/i.test(message) ||
    /function .* does not exist/i.test(message)
  );
}

// Buyer confirming, or the owner: release the held money to the seller.
// Milestone 19: the money move is now one server-side transaction —
// release_order() (supabase/m19/04-notifications-release.sql) writes
// both ledger legs AND the order status update together, so the
// half-move window the old two-step path left open (money moved,
// status update lost) is gone. Every gate below is re-checked
// explicitly inside the RPC; the app-side checks here only give a
// faster, plain-English error (and log a blocked handoff attempt)
// before the call. finishRelease() runs after the RPC returns: it
// flips the listing to sold (best effort) and tells both parties.
// The old two-step path survives as legacyReleaseOrder() below and
// runs ONLY when the Milestone 19 SQL has not been run yet (the RPC
// does not exist) — once the SQL is live, the RPC path is the only
// one used.
// Milestone 17: only from 'delivered' — a held order cannot release,
// so money never moves before the buyer confirms delivery.
// Two ledger entries: the full total leaves "held", and the item price +
// shipping fee enters "available". The service and secure fees stay with
// PulseMarket and never enter the seller's available balance.
export async function releaseOrder(orderId, user) {
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are settled face to face — there is no held money to release.");
  }
  const allowed =
    (user && order.buyer_id === user.id) || isOwner(user);
  if (!allowed) {
    throw new Error("Only the buyer or the PulseMarket team can release this order.");
  }
  // Night 2026-12-30: already released = quiet success, even if a
  // later dispute froze the row — the money already moved.
  if (order.status === "released") return order;
  // Plain-English gates before the call. The RPC re-checks every one
  // of these server-side — it is the real gate. A 'released' order
  // passes through: the RPC returns it as-is, so a retry after a
  // completed release finishes quietly instead of throwing.
  if (order.status === "held") {
    throw new Error(
      "The money is still held — release opens once delivery is confirmed. Confirm delivery first, then release the money to the seller."
    );
  }
  if (order.status !== "delivered" && order.status !== "released") {
    throw new Error(`This order is ${order.status} — there is no held money to release.`);
  }
  // Milestone 12 gate: a frozen order (open dispute) cannot release
  // until the PulseMarket team resolves it.
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // A return that is open stops any release: the money must stay
  // put until the team resolves the return.
  if (order.return_status === "opened") {
    throw new Error("A return is open for this order — the PulseMarket team resolves it first.");
  }
  // Manual-finish dispute outcomes: resolving unfreezes the order so
  // the team can finish the money by hand, but that must not let the
  // buyer release it first. Fail closed on the outcome read.
  // refund_return money goes back to the buyer, so nobody releases
  // it to the seller; release_part / other remainder is owner-only
  // (the OrderDetail manual-finish path). Auto-release already
  // skips all three before calling here.
  {
    const { outcome, failed } = await fetchLatestDisputeOutcomeChecked(orderId);
    if (failed) {
      throw new Error("Could not check the dispute outcome — check your connection and try again. The money has not moved.");
    }
    if (outcome === "refund_return") {
      throw new Error("This dispute was resolved as refund and return — the held money must be refunded by the PulseMarket team, not released to the seller.");
    }
    if (["release_part", "other"].includes(outcome) && !(isOwner(user) && user?.id)) {
      throw new Error("The PulseMarket team is finishing this money by hand after the dispute — only the team can release the remainder.");
    }
  }
  // Milestone 7 gate: a meet-in-person order releases only after the
  // handoff is complete — code scanned, both photos, both confirmations.
  if (order.delivery_method === "meetup" && !handoffComplete(order)) {
    await logSecurityEvent(orderId, user?.id, "release_blocked", `Release blocked — handoff not complete for order ${order.code}.`);
    throw new Error("Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.");
  }
  // Primary path: the server-side release RPC (Milestone 19) moves
  // the money and the status in one transaction.
  try {
    if (!supabase) throw new Error("Supabase is not configured.");
    const { data, error } = await supabase.rpc("release_order", {
      p_order_id: orderId,
    });
    if (error) throw error;
    const released = Array.isArray(data) ? data[0] : data;
    return finishRelease(released && released.id ? released : order);
  } catch (err) {
    if (isMissingRpc(err)) {
      console.warn(
        "[PulseMarket] release_order RPC is not live yet — using the app-side release. Run supabase/m19/04-notifications-release.sql to switch on the server-side release."
      );
      return legacyReleaseOrder(order, user);
    }
    throw err;
  }

  // Runs after the RPC moved the money and the status in one
  // transaction. Flips the listing to sold (best effort) and tells
  // both parties — the same tail the old two-step path had. When the
  // order was already 'released' before this call (a retry), no
  // notifications are sent again.
  async function finishRelease(releasedOrder) {
    const wasDelivered = order.status === "delivered";
    // Morning deep check 2026-12-08: the RPC is the authority —
    // never claim a release the server did not record. The RPC
    // returns the released row, but a void / empty return used to
    // fall back to the stale pre-call order (still 'delivered')
    // and the listing was marked sold with "Money released"
    // notices sent anyway. Re-read when the returned row does
    // not already say 'released'; if the order is still not
    // released, refuse instead of claiming it.
    let confirmed = releasedOrder;
    if (!confirmed || confirmed.status !== "released") {
      const { row: fresh, failed: freshFailed } = await fetchOrderChecked(orderId);
      if (freshFailed) {
        throw new Error("Could not confirm the release — check your connection and reload before trying again.");
      }
      confirmed = fresh;
    }
    if (!confirmed || confirmed.status !== "released") {
      throw new Error("The release did not go through — the money is still held. Check with the PulseMarket team before trying again.");
    }
    try {
      // Morning deep check 2026-12-29: a release retry on an old
      // order used to re-mark a legitimately relisted (active)
      // item sold. Only flip a listing still reserved for this deal.
      await flipListingIfStillReserved(order, "sold");
    } catch (err) {
      console.error("[PulseMarket] release: could not mark listing sold:", err?.message || err);
    }
    if (wasDelivered) {
      // Night deep check 2026-12-04: two devices releasing at once
      // both read 'delivered' before the RPC, so both would send
      // the pair of "Money released" notices. The RPC moves the
      // money once, but the notices are app-side — skip them when
      // this order already has a release notice.
      // Morning deep check 2026-12-05 (C-1): the Dec 4 dedup
      // queried notifications.order_id — a column that does not
      // exist (milestone-10.sql defines id, user_id, kind, title,
      // body, link, is_read, created_at; later migrations only add
      // sender_id). PostgREST errored, the catch swallowed it, and
      // the duplicate notices still went out — the fix never
      // worked. Dedup on the link instead: every release notice
      // links to /order/<uuid>. The RLS select policy only ever
      // shows the caller their own rows, so this answers "do I
      // already have a release notice for this order?" — and both
      // notices always go out together, so a row here proves the
      // pair was already sent. Best effort, not airtight: two
      // calls in the same instant can still both pass, and a
      // caller whose 'release' notices are switched off never
      // sees their own row, so a retried release can still
      // re-notify the other side. A failed check still notifies
      // (a duplicate notice beats a missing one).
      // Morning deep check 2026-12-07: the link check never works
      // for a TEAM release — release notices go to the buyer and
      // the seller, so the owner never has a row of their own and
      // alreadyNotified is always false for an Admin manual
      // release (or auto-release running on the owner's device).
      // A security_log marker (same pattern as
      // dispute_resolved_notified) is readable by the team, so
      // it dedups the owner case; buyer/seller callers keep the
      // link check, which works for them.
      let alreadyNotified = false;
      try {
        const { data: sent } = await supabase
          .from("notifications")
          .select("id")
          .eq("link", `/order/${order.id}`)
          .eq("kind", "release")
          .limit(1);
        alreadyNotified = (sent || []).length > 0;
      } catch {
        // Fall through and notify.
      }
      if (!alreadyNotified) {
        alreadyNotified = await hasReleaseNotice(order.id);
      }
      if (!alreadyNotified) {
        notifyUser(order.buyer_id, {
          kind: "release",
          title: "Money released",
          body: `The held money for order ${order.code} was released to the seller.`,
          link: `/order/${order.id}`,
          orderId: order.id,
        });
        notifyUser(order.seller_id, {
          kind: "release",
          title: "Money released",
          body: `The held money for order ${order.code} is now in your available balance.`,
          link: `/order/${order.id}`,
          orderId: order.id,
        });
        try {
          await logSecurityEvent(
            order.id,
            user?.id,
            "release_notified",
            `Money released for order ${order.code} — release notices sent.`
          );
        } catch {
          // Marker lost — a retry may re-notify. Benign.
        }
      }
    }
    // Night deep check 2026-12-08: return the confirmed row, not
    // the stale pre-call one — when the RPC returned void/empty the
    // caller got an order still saying 'delivered' even though the
    // release had landed.
    return confirmed;
  }

  // Morning deep check 2026-12-07: has a release notice already
  // been recorded for this order? Best effort — a failed read is
  // "no" (a duplicate notice beats a missing one). Only the team
  // can read the security log, so this dedups owner-initiated
  // releases; buyer/seller callers rely on the link check above.
  async function hasReleaseNotice(orderId) {
    try {
      const { data } = await supabase
        .from("security_log")
        .select("id")
        .eq("order_id", orderId)
        .eq("action", "release_notified")
        .like("detail", `%${order.code}%`)
        .limit(1);
      return (data || []).length > 0;
    } catch {
      return false;
    }
  }
}

// Legacy two-step release — runs ONLY when the Milestone 19 SQL has
// not been run yet (no release_order RPC). Ledger first, status
// second, exactly as releaseOrder did before Milestone 19, with the
// same half-move recovery in its finishRelease(). Once the SQL is
// live this is never called. Kept (not deleted) so a release still
// works in the window between the code push and the SQL run.
async function legacyReleaseOrder(order, user) {
  if (!order) throw new Error("Order not found.");
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are settled face to face — there is no held money to release.");
  }
  const allowed =
    (user && order.buyer_id === user.id) || isOwner(user);
  if (!allowed) {
    throw new Error("Only the buyer or the PulseMarket team can release this order.");
  }
  // Morning deep check 2026-11-30: this legacy path has NO 48h
  // check. A buyer or the team may release any time (that is the
  // rule), but the SYSTEM caller (auto-release, email only, no user
  // id) stands in for the seller's 48h window — and the only 48h
  // gate then was the device clock in autoRelease.js, which a seller
  // could set ahead. Refuse a system release unless the SERVER
  // clock says 48h have passed since delivery, and fail closed
  // when the server clock cannot be read.
  if (!user?.id) {
    let serverNowMs = null;
    try {
      const { data, error } = await supabase.rpc("pm_server_now");
      if (!error && data) {
        const ms = new Date(data).getTime();
        if (!Number.isNaN(ms)) serverNowMs = ms;
      }
    } catch {
      serverNowMs = null;
    }
    if (serverNowMs === null) {
      throw new Error("Auto-release needs the server clock — try again when you are back online.");
    }
    const deliveredAt = Math.max(order.delivered_at?new Date(order.delivered_at).getTime()||0:0, order.return_rejected_at?new Date(order.return_rejected_at).getTime()||0:0) || NaN; // 2026-12-13 M57 restart
    if (Number.isNaN(deliveredAt) || serverNowMs - deliveredAt < 48 * 60 * 60 * 1000) {
      throw new Error("The 48 hours after delivery are not up yet — the money releases automatically once they are.");
    }
  }
  // Milestone 8 advance: part of the shipping fee may already sit in
  // the seller's available bucket. Release only what is still held,
  // so the seller is never paid the advance twice — same math as the
  // Milestone 10 SQL function auto_release_overdue_orders(). These
  // amounts are computed BEFORE the double-release guard below: the
  // guard must prove the seller's available leg exists for exactly
  // this amount, not just that a held leg exists.
  // Milestone 51: a partial release already paid to the seller
  // comes out of both amounts too — same money, never paid twice.
  const advance = await advanceAlreadyReleased(order.id);
  const partial = await partialAlreadyReleased(order.id);
  const heldAmount = -Math.max(0, order.total - advance - partial);
  const availableAmount = Math.max(0, order.item_price + ((order.gig_direct_pay ? 0 : (order.shipping_fee || 0) - (order.handling_fee || 0)) - advance - partial)); // M88 GIG seller gets item only
  // The double-release check comes before the status / frozen /
  // handoff gates on purpose: a retry after a completed release
  // (money moved, order already 'released') must finish quietly —
  // including marking the listing sold — not throw "there is no held
  // money to release" for money that was already released.
  // Morning deep check 2026-11-28: a held leg alone only proves the
  // FIRST leg exists. A half-written pair (held leg only, no
  // available leg) used to be finished as a completed release here,
  // closing the order while the seller was never paid. Verify the
  // available leg too, for the right amount — otherwise say plainly
  // that the release is only half recorded and the team must check it.
  if (await ledgerMoveExists(order.id, "release", "held")) {
    const paid = await ledgerMoveAmount(order.id, "release", "available");
    if (paid === null || paid !== availableAmount) {
      throw new Error(
        "This release is only half recorded — the seller has not been paid yet. Ask the PulseMarket team to check it."
      );
    }
    return finishRelease();
  }
  // Milestone 17: release opens only after delivery is confirmed.
  // A held order cannot release — the money stays held until the
  // buyer confirms the item arrived, so a buyer can never release
  // before the item ships. The buyer is told what to do next
  // instead of getting a cryptic refusal.
  if (order.status === "held") {
    throw new Error(
      "The money is still held — release opens once delivery is confirmed. Confirm delivery first, then release the money to the seller."
    );
  }
  if (order.status !== "delivered") {
    throw new Error(`This order is ${order.status} — there is no held money to release.`);
  }
  // Milestone 12 gate: a frozen order (open dispute) cannot release
  // until the PulseMarket team resolves it. `frozen` is undefined
  // until supabase/milestone-12.sql is run, which is safely falsy.
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // A return that is open stops any release: the money must stay
  // put until the team resolves the return, or the refund would
  // have nothing left to pay from.
  if (order.return_status === "opened") {
    throw new Error("A return is open for this order — the PulseMarket team resolves it first.");
  }
  // Night deep check 2026-11-27: a refund already drained the hold
  // (a return was resolved, or the team refunded a held order).
  // The live RPC path checks this; this legacy fallback did not,
  // so it could write release legs on top of a refund and the
  // ledger trigger's held-sum backstop would refuse it cryptically.
  if (await ledgerMoveExists(order.id, "refund", "held")) {
    throw new Error("This order was already refunded — there is no held money to release.");
  }
  // Milestone 7 gate: a meet-in-person order releases only after the
  // handoff is complete — code scanned, both photos, both confirmations.
  if (order.delivery_method === "meetup" && !handoffComplete(order)) {
    await logSecurityEvent(order.id, user?.id, "release_blocked", `Release blocked — handoff not complete for order ${order.code}.`);
    throw new Error("Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.");
  }
  // (The advance amounts were computed above, before the
  // double-release guard, so the guard could verify the pair.)
  // Double-release guard: the money must leave hold exactly once.
  // The database refuses a second release pair too (unique indexes
  // in supabase/milestone-14.sql); this check gives the plain error
  // and stops a double-click or two racing devices from paying twice.
  // BUT a release pair can exist while the order still says
  // 'delivered' — the money moved, then the status update never
  // landed (network dropped). Throwing "already released" then would
  // leave the order stuck for ever, so finish the move instead.
  // (A pair with the order still 'held' is a pre-Milestone-17
  // leftover — finishRelease refuses it in plain words; the team
  // closes it out by hand.)
  async function finishRelease() {
    // A frozen order never completes its release — same rule as
    // the first attempt. Without this check a retry after a
    // completed release (money moved, status not updated) would
    // surface the database's frozen error instead of a plain one.
    if (order.frozen) {
      throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
    }
    // A return opened after the money moved still stops the
    // release from completing — the team resolves the return first.
    if (order.return_status === "opened") {
      throw new Error("A return is open for this order — the PulseMarket team resolves it first.");
    }
    // The listing flip is best effort: if it fails the money has
    // still moved and the order is still closed out — the seller can
    // mark the listing sold by hand, and the next load retries it.
    async function markSold() {
      try {
        await flipListingIfStillReserved(order, "sold");
      } catch (err) {
        console.error("[PulseMarket] release: could not mark listing sold:", err?.message || err);
      }
    }
    if (order.status === "released") {
      await markSold();
      return order;
    }
    // Milestone 17: same rule as the first attempt — only a
    // delivered order completes its release. A held order with a
    // release pair is a leftover from before this rule (the money
    // already moved, but the status update never landed); it cannot
    // close out here, because the database refuses held -> released
    // — the team closes it out by hand instead of stranding it
    // silently, and the buyer is told so in plain words.
    if (order.status === "held") {
      throw new Error(
        "This order's release already went through while it was held — the PulseMarket team will close the order out. Nothing more was charged."
      );
    }
    if (order.status !== "delivered") {
      throw new Error("This order was already released — the money moved once.");
    }
    const updated = await updateOrder(order.id, {
      status: "released",
      released_at: new Date().toISOString(),
    });
    await markSold();
    notifyUser(order.buyer_id, {
      kind: "release",
      title: "Money released",
      body: `The held money for order ${order.code} was released to the seller.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
    notifyUser(order.seller_id, {
      kind: "release",
      title: "Money released",
      body: `The held money for order ${order.code} is now in your available balance.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
    return updated;
  }
  try {
    await recordLedgerMove(order, [
      {
        userId: order.seller_id,
        bucket: "held",
        kind: "release",
        amount: heldAmount,
        note: `Released from hold for order ${order.code}`,
      },
      {
        userId: order.seller_id,
        bucket: "available",
        kind: "release",
        amount: availableAmount,
        note: `Released to seller for order ${order.code}`,
      },
    ], user);
  } catch (err) {
    if (err?.code === "23505") {
      // Another device paid it a moment ago — but a 23505 only
      // proves ONE leg collided. A half-written pair (held leg
      // only) must not be finished as a completed release: verify
      // the seller's available leg, for the right amount, first.
      const paid = await ledgerMoveAmount(order.id, "release", "available");
      if (paid === null || paid !== availableAmount) {
        throw new Error(
          "This release is only half recorded — the seller has not been paid yet. Ask the PulseMarket team to check it."
        );
      }
      return finishRelease();
    }
    throw err;
  }
  const updated = await updateOrder(order.id, {
    status: "released",
    released_at: new Date().toISOString(),
  });
  try {
    await flipListingIfStillReserved(order, "sold");
  } catch (err) {
    console.error("[PulseMarket] release: could not mark listing sold:", err?.message || err);
  }
  notifyUser(order.buyer_id, {
    kind: "release",
    title: "Money released",
    body: `The held money for order ${order.code} was released to the seller.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  notifyUser(order.seller_id, {
    kind: "release",
    title: "Money released",
    body: `The held money for order ${order.code} is now in your available balance.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  return updated;
}

// Owner only: refund a HELD order whose seller never ships — or a
// SHIPPED / DELIVERED order whose buyer never confirms (Milestone
// 20 SQL-1: the team refund carve-out now covers shipped and
// delivered too, so a ghosting buyer no longer strands the money
// for ever). The buyer gets the item price + shipping fee back;
// the service + secure fees stay with PulseMarket (owner decision
// 2026-11-26: team refunds keep the fee — D-3's full-total refund
// applies to seller-fault RETURNS only, not to team refunds).
// The listing goes back to active. A shipping advance can exist
// on a shipped/delivered order, so when one was paid it is
// recorded as a seller debt — the seller does not keep money the
// buyer was refunded.
// NOTE: this needs supabase/milestone-20.sql — until it runs, the
// database refuses a refund from a held order with no open return
// (pm_validate_ledger_insert + pm_validate_order_update), and this
// throws that database error. The team resolves any open dispute
// first: a frozen order cannot be refunded.
export async function refundHeldOrder(orderId, user) {
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (!isOwner(user)) {
    throw new Error("Only the PulseMarket team can refund a held order.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  if (order.payment_method !== "held") {
    throw new Error("Only held orders can be refunded this way — cash orders are settled face to face.");
  }
  if (order.return_status === "opened") {
    throw new Error("A return is open for this order — resolve the return instead.");
  }
  if (!["held", "shipped", "delivered"].includes(order.status)) {
    throw new Error(
      `This order is ${order.status} — only a held, shipped or delivered order can be refunded this way.`
    );
  }
  // Night deep check 2026-12-02: a delivered order carrying release
  // legs used to reach the refund insert below, which drove the held
  // sum negative and the M28 backstop refused with raw trigger text.
  // Refuse plainly and send the team to reconcile instead.
  if (await ledgerMoveExists(order.id, "release", "held")) {
    throw new Error("This order was already released — run Reconcile on this order instead of refunding it.");
  }
  // What the buyer is told, in plain words — a held order means
  // the seller never shipped; a shipped/delivered one means the
  // buyer never confirmed delivery.
  const stuckBuyer =
    order.status === "held"
      ? "the seller never shipped it"
      : "the order was never confirmed, so the held money came back to you";
  const stuckSeller =
    order.status === "held"
      ? "the item never shipped"
      : "the buyer never confirmed delivery";
  // Double-refund guard: the refund must move exactly once. A
  // refund row can exist while the order still says 'held' — the
  // money moved, then the status update never landed. Close the
  // order out instead of moving money again.
  async function closeOut(note) {
    // (M-1 recovery, same as resolveReturn DB-16): if a shipping
    // advance was already paid and no seller debt exists yet — the
    // first refund moved the money but crashed before recording the
    // debt — record it now, so the seller does not keep money the
    // buyer was refunded. Best effort: a failed debt write never
    // blocks closing the order out. (The advance is re-read here,
    // not taken from the `advance` below: this also runs on the
    // already-refunded early return, before `advance` exists.)
    try {
      const advanceNow = await advanceAlreadyReleased(order.id);
      if (
        advanceNow > 0 &&
        !(await ledgerMoveExists(order.id, "debt", "available"))
      ) {
        await recordLedgerMove(
          order,
          [
            {
              userId: order.seller_id,
              bucket: "available",
              kind: "debt",
              amount: -advanceNow,
              note: `Shipping advance to pay back — team refund, order ${order.code}. The buyer was refunded item + shipping, so the advance the seller already received has to come back.`,
            },
          ],
          user
        );
      }
    } catch (debtErr) {
      // Night deep check 2026-11-27: a failed debt write used to
      // be logged and swallowed, and the flip below then failed
      // anyway — the M21 trigger refuses a refunded order with an
      // advance and no debt — so the team saw the trigger's cryptic
      // error instead of the real cause. Re-throw (except the
      // 23505 duplicate, which just means the debt is already
      // recorded) so the team sees why and can retry.
      if (debtErr?.code !== "23505") {
        throw debtErr;
      }
    }
    const closed = await updateOrder(orderId, { status: "refunded" });
    // Night deep check 2026-12-10: this flip used to be swallowed
    // with console.error only — a failed flip left the listing stuck
    // 'reserved' after a refund, invisible to the team. Say so in
    // the returned note (the seller can still put it back from their
    // listings, and the stuck-listings scan lists it too).
    let listingFlipFailed = false;
    try {
      await flipListingIfStillReserved(order, "active");
    } catch (err) {
      listingFlipFailed = true;
      console.error("[PulseMarket] refund: could not put listing back to active:", err?.message || err);
    }
    notifyUser(order.buyer_id, {
      kind: "dispute",
      title: "Order refunded",
      body: `Order ${order.code} was refunded — ${stuckBuyer}.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
    notifyUser(order.seller_id, {
      kind: "dispute",
      title: "Order refunded",
      body: `Order ${order.code} was refunded — ${stuckSeller}.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
    return {
      order: closed,
      note: listingFlipFailed
        ? `${note} Warning: the listing could not be put back to active — it is still reserved.`
        : note,
    };
  }
  // Owner decision 2026-11-26: a TEAM refund keeps the fee — the
  // buyer gets item + shipping back, NOT the full total (D-3's
  // full-total refund applies to seller-fault returns only).
  // Milestone 51: a partial release already paid to the seller
  // comes out of the buyer's refund — the same money cannot be
  // paid twice. The half-refund guard below compares against this
  // amount, so it inherits the subtraction.
  const partial = await partialAlreadyReleased(order.id);
  // GIG: carrier back to buyer only if PulseMarket has not paid GIG
  // yet; once paid, that money is spent (difference settled openly).
  let gigCarrierBack = Number(order.shipping_fee || 0) - Number(order.handling_fee || 0);
  if (order.gig_direct_pay) {
    const { data: drop, error: dropErr } = await supabase
      .from("gig_dropoffs").select("paid_at").eq("order_id", order.id).maybeSingle();
    if (dropErr) throw new Error("Could not check whether GIG was paid — try again before refunding.");
    if (drop?.paid_at) gigCarrierBack = 0;
  }
  const refundToBuyer = Math.max(0, Number(order.item_price || 0) + gigCarrierBack - partial);
  if (supabase) {
    // Night deep check 2026-12-06: the read error used to be
    // ignored — a failed read fell through as "no refund yet" and
    // the code went on to write refund legs. Fail closed instead,
    // like resolveReturn does (shipping.js): a guard that cannot
    // read must refuse, never report "no refund".
    const { data: existingRefund, error: existingRefundError } = await supabase
      .from("wallet_ledger")
      .select("id")
      .eq("order_id", order.id)
      .eq("kind", "refund")
      .eq("bucket", "held")
      .limit(1);
    if (existingRefundError) throw existingRefundError;
    if (existingRefund && existingRefund.length > 0) {
      // Morning deep check 2026-11-28: a held leg alone only proves
      // the FIRST leg exists. A half-written pair (held leg only,
      // buyer never paid) used to be closed out as a completed
      // refund here. Verify the buyer's available leg, for the right
      // amount, before closing out — otherwise say plainly that the
      // refund is only half recorded and the team must check it.
      // Night deep check 2026-12-10: the "right amount" was
      // recomputed from today's partial — a partial release that
      // landed after the refund shrank it below what was actually
      // paid, so every retry threw "only half recorded". The refund
      // pair itself is the proof: the held leg is the amount the
      // refund was priced for, so the available leg must equal it
      // exactly. (The pricing itself is enforced at insert time by
      // the database trigger.)
      const refundHeld = await ledgerMoveAmount(order.id, "refund", "held");
      const paid = await ledgerMoveAmount(order.id, "refund", "available");
      if (paid === null || refundHeld === null) { // Night 2026-12-12: legs deliberately unequal — both existing is the proof.
        throw new Error(
          "This refund is only half recorded — the buyer has not been paid back yet. Ask the PulseMarket team to check it."
        );
      }
      return closeOut("This order was already refunded — the refund moved once, so this just closes the order out.");
    }
  }
  const advance = await advanceAlreadyReleased(order.id);
  const remainingHeld = Math.max(0, Number(order.total || 0) - advance - partial);
  try {
    await recordLedgerMove(order, [
      {
        userId: order.seller_id,
        bucket: "held",
        kind: "refund",
        amount: -remainingHeld,
        note: `Refund — team refund, order ${order.code}`,
      },
      {
        userId: order.buyer_id,
        bucket: "available",
        kind: "refund",
        amount: refundToBuyer,
        note: `Refund — team refund, order ${order.code}`,
      },
    ], user);
  } catch (err) {
    if (err?.code === "23505") {
      // Another device refunded a moment ago — but a 23505 only
      // proves ONE leg collided. Verify the buyer's available leg,
      // for the right amount, before closing out (see above).
      // Night deep check 2026-12-10: compare against the held leg,
      // not today's recomputed refund — a partial that landed after
      // the refund would otherwise make every retry throw.
      const refundHeld = await ledgerMoveAmount(order.id, "refund", "held");
      const paid = await ledgerMoveAmount(order.id, "refund", "available");
      if (paid === null || refundHeld === null) { // Night 2026-12-12: legs deliberately unequal — both existing is the proof.
        throw new Error(
          "This refund is only half recorded — the buyer has not been paid back yet. Ask the PulseMarket team to check it."
        );
      }
      return closeOut("This order was already refunded — the refund moved once, so this just closes the order out.");
    }
    throw err;
  }
  // Milestone 20 (M-1): on a shipped/delivered order a shipping
  // advance may already sit with the seller. The buyer was
  // refunded item + shipping, which includes the advance, so the
  // advance is recorded as a seller debt — otherwise the seller
  // keeps money the buyer was refunded.
  // Separate from the refund legs above and best effort: if a debt
  // already exists the unique index refuses a second one, and a
  // failed debt write must never undo a refund that already moved.
  if (advance > 0) {
    try {
      const debtExists = await ledgerMoveExists(order.id, "debt", "available");
      if (!debtExists) {
        await recordLedgerMove(
          order,
          [
            {
              userId: order.seller_id,
              bucket: "available",
              kind: "debt",
              amount: -advance,
              note: `Shipping advance to pay back — team refund, order ${order.code}. The buyer was refunded item + shipping, so the advance the seller already received has to come back.`,
            },
          ],
          user
        );
      }
    } catch (debtErr) {
      // Night deep check 2026-11-27: same as closeOut above — a
      // failed debt write must surface its real cause instead of
      // being logged and leaving the team to hit the M21 trigger
      // refusal on the flip below. The 23505 duplicate means the
      // debt is already recorded, so only that is tolerated.
      if (debtErr?.code !== "23505") {
        throw debtErr;
      }
    }
  }
  return closeOut(
    // Night deep check 2026-11-29: the note used to say "naira"
    // with a raw amount even on a USD/GHS order.
    `Refunded — the buyer gets ${formatMoney(refundToBuyer, order.currency || "NGN")} back (item + shipping; the fees stay with PulseMarket). The listing is active again.` +
      (partial > 0
        ? ` ${formatMoney(partial, order.currency || "NGN")} had already been sent to the seller, so it comes out of this refund.`
        : "") +
      (advance > 0
        ? ` The seller owes the ${formatMoney(advance, order.currency || "NGN")} shipping advance back.`
        : "")
  );
}

// Team-only read: every order still sitting in 'held', for the
// /admin panel's refund step above.
export async function fetchHeldOrders(user) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!isOwner(user)) {
    throw new Error("This page is not available.");
  }
  // Morning deep check 2026-11-28: the old read had no limit, so
  // PostgREST silently stopped at its 1000-row default and the team
  // saw only the newest 1000 held orders. Page through all of them
  // (same pattern as getBalancesChecked's fallback).
  // (M56) L2: frozen held orders are excluded — they already have
  // their own "Frozen orders" section, and the Refund button on
  // this list always fails on them (refundHeldOrder refuses frozen
  // orders), so showing it here is a dead button.
  const all = [];
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("orders")
      .select("*")
      .eq("status", "held")
      .eq("frozen", false)
      .order("created_at", { ascending: false })
      // Morning deep check 2026-12-03: tiebreak — same-instant rows
      // need a deterministic order or range paging can skip or
      // repeat them (same fix as fetchStuckMoneyOrders, 2026-12-02).
      .order("id", { ascending: false })
      .range(from, from + PAGE - 1);
    if (error) throw error;
    all.push(...(data || []).map((o) => withoutPin(o, user?.id)));
    if (!data || data.length < PAGE) break;
  }
  return all;
}

// Milestone 20 (APP-9): team-only read for /admin — every order
// still sitting in 'paid' (buyer says they transferred, the team
// has not confirmed the money arrived yet). Oldest first, so the
// order waiting longest is checked first.
export async function fetchPaidOrders(user) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!isOwner(user)) {
    throw new Error("This page is not available.");
  }
  // Morning deep check 2026-11-28: same silent 1000-row cap as
  // fetchHeldOrders above — page through all of them.
  const all = [];
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("orders")
      .select("*")
      .eq("status", "paid")
      .order("created_at", { ascending: true })
      // Morning deep check 2026-12-03: tiebreak, same direction as
      // created_at (same fix as fetchStuckMoneyOrders, 2026-12-02).
      .order("id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (error) throw error;
    all.push(...(data || []).map((o) => withoutPin(o, user?.id)));
    if (!data || data.length < PAGE) break;
  }
  return all;
}

// Team-only read: held orders that shipped more than `olderThanDays`
// ago and whose buyer still has not confirmed delivery — the
// shipped-with-no-exit case. Nothing auto-releases or auto-refunds
// them: auto_release_overdue_orders() and runAutoReleaseCheck()
// only ever touch 'delivered' orders, and a shipped order has no
// auto-exit by design (auto-confirming would pay the seller for a
// parcel the buyer may never have received; auto-refunding would
// pay the buyer for a parcel the seller did ship). The team sees
// the list, nudges the buyer, and then either the buyer confirms
// or the team resolves it by hand. The buyer can already force an
// exit themselves by opening a return once the order has shipped.
// Wiring for the coordinator: render this in /admin next to
// fetchHeldOrders, and the owner decides the nudge-then-what rule
// (see the report). Each row carries `daysWaiting`.
export const STALE_SHIPPED_DAYS = 7;

export async function fetchStaleShippedOrders(user, olderThanDays = STALE_SHIPPED_DAYS) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!isOwner(user)) {
    throw new Error("This page is not available.");
  }
  // Night deep check 2026-12-03: the old limit(200) hid every
  // stale shipped order past the oldest 200 — the team never saw
  // the newer ones. Page through all of them, oldest first, with
  // the id tiebreak so a page boundary never repeats or skips a row.
  const PAGE = 200;
  const data = [];
  for (let from = 0; ; from += PAGE) {
    const { data: page, error: pageError } = await supabase
      .from("orders")
      .select("*")
      .eq("status", "shipped")
      .eq("payment_method", "held")
      .order("shipping_proof_at", { ascending: true })
      .order("id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (pageError) throw pageError;
    data.push(...(page || []));
    if (!page || page.length < PAGE) break;
  }
  // Night deep check 2026-12-10: the cutoff and daysWaiting used
  // the admin device clock — a slow clock hid stale shipped orders
  // from the team list. Use the server clock (pm_server_now), and
  // fail closed when it cannot be read.
  let serverNowMs = null;
  try {
    const { data: nowData, error: nowError } = await supabase.rpc("pm_server_now");
    if (!nowError && nowData) {
      const ms = new Date(nowData).getTime();
      if (!Number.isNaN(ms)) serverNowMs = ms;
    }
  } catch {
    serverNowMs = null;
  }
  if (serverNowMs === null) {
    throw new Error("Could not read the server time — check your connection and try again.");
  }
  const cutoff = serverNowMs - olderThanDays * 24 * 60 * 60 * 1000;
  const rows = [];
  for (const order of data || []) {
    const shippedAt = new Date(
      order.shipping_proof_at || order.updated_at || order.created_at
    ).getTime();
    if (Number.isNaN(shippedAt) || shippedAt > cutoff) continue;
    rows.push({
      ...withoutPin(order, null),
      daysWaiting: Math.floor((serverNowMs - shippedAt) / (24 * 60 * 60 * 1000)),
    });
  }
  return rows;
}

// ---------------------------------------------------------------------------
// Stuck money — app-side reconcile for the two-step money moves.
// Every money action writes the ledger first and updates the order
// status second, so a crash (or a dropped network) between the two
// leaves the money moved and the status behind. Each action already
// recovers when it is retried — confirmReceipt / releaseOrder /
// refundHeldOrder / resolveReturn all check for the half-written
// move first and finish it instead of moving money twice — but
// nobody went looking for stuck orders. These two helpers do:
// fetchStuckMoneyOrders lists them for the team; reconcileOrder
// finishes the one half-move it finds by re-running the same
// idempotent action. The full close is a server-side release RPC
// that writes both legs and the status in one transaction (see the
// coordinator's report) — this bounds the window to "until the
// team reconciles", it does not remove it.
// ---------------------------------------------------------------------------

// Team-only: orders whose ledger and status disagree — the money
// moved, the status update never landed. Four shapes, all
// recoverable by re-running the matching action:
//   paid + hold row     -> the transfer was confirmed, the order
//                          still says 'paid' (confirmReceipt);
//   held + refund row   -> the refund moved, the order still says
//                          'held' (refundHeldOrder);
//   delivered + refund row -> the refund moved, the order still
//                          says 'delivered' (refundHeldOrder — a
//                          team refund crashed after writing the
//                          refund legs);
//   delivered + release -> the release moved, the order still says
//                          'delivered' (releaseOrder — the app-side
//                          auto-release check already closes these
//                          on any participant's app open).
// Returns [{ order, problem, action }] with `problem` in plain words.
// Plus one shape with no half-written move at all (night deep
// check 2026-12-01): a cancelled order that was PAID (paid_at set)
// owes the buyer a manual return of the transfer by hand — its only
// trace used to be a security-log row, so a missed log meant the
// buyer was never repaid. It lists here flagged as a manual return
// owed; there is no automatic step that clears it.
export async function fetchStuckMoneyOrders(user) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!isOwner(user)) {
    throw new Error("This page is not available.");
  }
  // Morning deep check 2026-11-28: refundHeldOrder also refunds
  // SHIPPED orders, so a refund that crashed after writing its legs
  // left a 'shipped' order the old three-status list never saw —
  // same blind spot as the 'delivered' shape fixed 2026-11-27. A
  // 'held' order carrying release legs is a pre-Milestone-17
  // leftover (release went through while held); it cannot close
  // out here automatically — the team closes it by hand.
  // Also: the old .limit(200) newest-first hid the oldest stuck
  // orders past 200 open held orders. Page through every open held
  // order, oldest first, instead.
  const stuck = [];
  const PAGE = 200;
  for (let from = 0; ; from += PAGE) {
    const { data: orders, error } = await supabase
      .from("orders")
      .select("*")
      .in("status", ["paid", "held", "shipped", "delivered", "cancelled", "released"])
      .eq("payment_method", "held")
      .order("created_at", { ascending: true })
      .order("id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (error) throw error;
    const page = orders || [];
    if (page.length === 0) break;
    const ids = page.map((o) => o.id);
    const { data: legs, error: legsError } = await supabase
      .from("wallet_ledger")
      .select("order_id, kind, bucket")
      .in("order_id", ids)
      .in("kind", ["hold", "release", "refund"]);
    // Night deep check 2026-11-29: a failed legs read used to fall
    // through as "no legs", so the team saw "all clear" when the
    // read had actually failed. Fail loudly instead.
    if (legsError) throw legsError;
    // Night 2026-12-23: resolved refund_return with no refund leg
    // had NO button anywhere (delivered/shipped<7d) — list it here
    // so Admin can execute the refund. Open returns also list so
    // the team sees them (resolve stays on Tracking).
    // Night 2026-12-24: judge by the LATEST resolved outcome only —
    // an old refund_return superseded by a later release_full/other
    // must not queue a refund. An open/under-review dispute also
    // suppresses the queue entry: that dispute decides first.
    const { data: dueDisputes, error: dueError } = await supabase
      .from("disputes").select("order_id, status, resolution_outcome, resolved_at, created_at")
      .in("order_id", ids).in("status", ["resolved", "open", "under_review"]);
    if (dueError) throw dueError;
    const latestOutcome = new Map();
    const openDispute = new Set();
    for (const d of [...(dueDisputes || [])].sort((a, b) =>
      String(b.resolved_at || b.created_at || "").localeCompare(String(a.resolved_at || a.created_at || "")))) {
      if (d.status === "resolved") {
        if (!latestOutcome.has(d.order_id)) latestOutcome.set(d.order_id, d.resolution_outcome);
      } else openDispute.add(d.order_id);
    }
    const kindsByOrder = new Map();
    for (const row of legs || []) {
      if (!kindsByOrder.has(row.order_id)) kindsByOrder.set(row.order_id, new Set());
      kindsByOrder.get(row.order_id).add(`${row.kind}:${row.bucket}`);
    }
    // Morning deep check 2026-12-10: a released order whose
    // listing never flipped to 'sold' (the flip in finishRelease
    // is best-effort) is bricked — unbuyable, and no list ever
    // showed it. Read this page's released listings and flag the
    // ones that are not sold yet.
    const releasedListingIds = page
      .filter((o) => o.status === "released" && o.listing_id)
      .map((o) => o.listing_id);
    let listingStatus = new Map();
    if (releasedListingIds.length > 0) {
      const { data: listings, error: listingsError } = await supabase
        .from("listings")
        .select("id, status")
        .in("id", releasedListingIds);
      if (listingsError) throw listingsError;
      listingStatus = new Map((listings || []).map((l) => [l.id, l.status]));
    }
    // 2026-12-27: never queue mark-sold while another order on the
    // listing is still open — flipping it sold would strand that deal.
    let openListingIds = new Set();
    if (releasedListingIds.length > 0) {
      const { data: openOrders, error: openError } = await supabase
        .from("orders").select("listing_id").in("listing_id", releasedListingIds)
        .in("status", ["reserved", "paid", "held", "shipped", "delivered"]);
      if (openError) throw openError;
      openListingIds = new Set((openOrders || []).map((o) => o.listing_id));
    }
    for (const order of page) {
      const kinds = kindsByOrder.get(order.id) || new Set();
      if (order.status === "released" && listingStatus.get(order.listing_id) !== "sold"
          && !openListingIds.has(order.listing_id)) {
        stuck.push({
          order: withoutPin(order, null),
          problem: `The money was released to the seller, but the listing was never marked sold — it still says '${listingStatus.get(order.listing_id) || "missing"}', so it cannot be bought again.`,
          action: "mark-listing-sold",
        });
      } else if (order.status === "paid" && kinds.has("refund:held")) {
        // SQL review 2026-11-28 (M3): a cancelled `paid` order whose
        // reversal was written but the status flip never landed
        // carries BOTH hold:held and refund:held legs. The refund leg
        // must be checked FIRST — the old order checked hold first
        // and mislabelled it "transfer confirmed", and reconciling
        // then resurrected the cancelled order as 'held'.
        stuck.push({
          order: withoutPin(order, null),
          problem: "The order was cancelled and the hold was already reversed, but the order still says 'paid'.",
          action: "cancel",
        });
      } else if (order.status === "paid" && kinds.has("hold:held")) {
        stuck.push({
          order: withoutPin(order, null),
          problem: "The transfer was confirmed and the money is held, but the order still says 'paid'.",
          action: "confirm-receipt",
        });
      } else if (order.status === "held" && kinds.has("refund:held")) {
        stuck.push({
          order: withoutPin(order, null),
          problem: "The refund was already paid, but the order still says 'held'.",
          action: "refund-held",
        });
      } else if (order.status === "shipped" && kinds.has("refund:held")) {
        stuck.push({
          order: withoutPin(order, null),
          problem: "The refund was already paid, but the order still says 'shipped'.",
          action: "refund-held",
        });
      } else if (order.status === "delivered" && kinds.has("refund:held")) {
        // Night deep check 2026-11-27: a team refund of a delivered
        // order that crashed after writing the refund legs was
        // invisible here — the order is not stuck in 'held', so the
        // old three-shape list never matched it.
        stuck.push({
          order: withoutPin(order, null),
          problem: "The refund was already paid, but the order still says 'delivered'.",
          action: "refund-held",
        });
      } else if (order.status === "delivered" && kinds.has("release:held")) {
        stuck.push({
          order: withoutPin(order, null),
          problem: "The money was already released to the seller, but the order still says 'delivered'.",
          action: "release",
        });
      } else if (order.status === "shipped" && kinds.has("release:held")) {
        // Night deep check 2026-11-28: a shipped order carrying
        // release legs matched no shape at all — the team saw
        // nothing. Release cannot run from 'shipped', so this is a
        // close-out-by-hand like the held case below.
        stuck.push({
          order: withoutPin(order, null),
          problem: "The money was already released while the order was still shipped — the team closes this one out by hand.",
          action: "close-out-by-hand",
        });
      } else if (order.status === "held" && kinds.has("release:held")) {
        stuck.push({
          order: withoutPin(order, null),
          problem: "The money was already released while the order was still held (an old leftover) — the team closes this one out by hand.",
          action: "close-out-by-hand",
        });
      } else if (order.return_status === "opened" && ["shipped","delivered"].includes(order.status)) {
        // Tested BEFORE refund-due: an open return is decided first,
        // so no refund button shows while it is still open.
        stuck.push({
          order: withoutPin(order, null),
          problem: "A return is open on this order and blocks release — resolve or reject it on the tracking page.",
          action: "open-return",
        });
      } else if (latestOutcome.get(order.id) === "refund_return" && ["held","shipped","delivered"].includes(order.status)
                 && order.return_status !== "opened" && !openDispute.has(order.id)
                 && !kinds.has("refund:held") && !kinds.has("release:held")) {
        stuck.push({
          order: withoutPin(order, null),
          problem: "Dispute resolved as refund-and-return, but the refund has not been sent yet — the buyer is still waiting for their money.",
          action: "refund-return-due",
        });
      } else if (["release_part", "other"].includes(latestOutcome.get(order.id))
                 && ["shipped","delivered"].includes(order.status)
                 && order.return_status !== "opened" && !openDispute.has(order.id)
                 && !kinds.has("refund:held") && !kinds.has("release:held")) {
        // Night 2026-12-24: release_part/other bind the full release
        // and stop auto-release, so the remainder sat with no exit
        // listed anywhere. 2026-12-30: partial release needs an OPEN
        // dispute, so after resolve it is refused — never advise it.
        stuck.push({
          order: withoutPin(order, null),
          problem: `Dispute resolved as ${latestOutcome.get(order.id) === "release_part" ? "release in part" : "other"} — the held money will not release on its own. Send the refund here, or ${order.status === "shipped" ? "after delivery is confirmed, the team releases the remainder from the order page" : "the team releases the remainder from the order page (Release to seller)"}.`,
          action: "dispute-team-decides",
        });
      } else if (
        order.status === "cancelled" &&
        kinds.has("hold:held") &&
        !kinds.has("refund:held")
      ) {
        // Night deep check 2026-12-02: a hold leg written after the
        // cancel (confirmReceipt racing cancelOrder) strands real
        // money on a cancelled order. Checked BEFORE the manual
        // return shape below — money is actually stuck in the
        // ledger here, not just owed by hand.
        stuck.push({
          order: withoutPin(order, null),
          problem: "Hold leg stranded — money was held after the cancel, so the held money is stuck on this cancelled order.",
          action: "reverse-stranded-hold",
        });
      } else if (order.status === "cancelled" && order.paid_at && !order.manual_return_done_at) {
        // Night deep check 2026-12-01: a cancelled order that was
        // PAID owes the buyer a manual return of the transfer —
        // paid_at proves money was sent (a reserved-only cancel
        // has no paid_at and owes nothing). No ledger move finishes
        // this; the team returns it by hand.
        stuck.push({
          order: withoutPin(order, null),
          problem: "Manual return owed — this order was paid and then cancelled, so the buyer transferred real money and the team returns it by hand. There is no automatic step.",
          action: "manual-return",
        });
      }
    }
    if (page.length < PAGE) break;
  }
  return stuck;
}

// Night deep check 2026-12-10: a listing can sit 'reserved' with
// no open order — the listing flip in confirmDelivery (cash),
// refundHeldOrder or cancelOrder is best-effort, and a failed flip
// leaves the item unbuyable with no team-visible signal. List
// those, oldest first, with their latest order, so the team can
// repair them: Reconcile on a delivered cash order marks it sold;
// a cancelled/refunded order's listing goes back to active.
// Returns [{ listing, latestOrder }] with the listing row as stored.
// Night 2026-12-24: mark a cancelled-paid manual return done so it
// leaves the stuck list (M90 RPC; plain error until M90 runs).
export async function markManualReturnDone(orderId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("mark_manual_return_done", { p_order_id: orderId });
  if (error) throw new Error("Could not mark it done — if milestone 90 has not run yet, this button switches on after it runs.");
}

export async function fetchStuckReservedListings(user) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!isOwner(user)) {
    throw new Error("Only the PulseMarket team can see stuck listings.");
  }
  const OPEN = ["reserved", "paid", "held", "shipped", "delivered"];
  const stuck = [];
  const PAGE = 200;
  for (let from = 0; ; from += PAGE) {
    const { data: listings, error } = await supabase
      .from("listings")
      .select("id, title, price, currency, seller_id, status, created_at")
      .eq("status", "reserved")
      .order("created_at", { ascending: true })
      .order("id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (error) throw error;
    const page = listings || [];
    if (page.length === 0) break;
    const ids = page.map((l) => l.id);
    // One query for every order on these listings, newest first
    // (a listing with 1000+ orders is not a real shape; the cap is
    // a guard, and the newest rows — the ones that matter — come
    // first).
    const { data: orders, error: ordersError } = await supabase
      .from("orders")
      .select("id, code, status, payment_method, listing_id, created_at")
      .in("listing_id", ids)
      .order("created_at", { ascending: false })
      .limit(1000);
    if (ordersError) throw ordersError;
    // 2026-12-19: accepted swaps reserve with no order — they are
    // not stuck, and Back-to-active would un-reserve a live swap.
    const { data: swaps, error: swapsError } = await supabase
      .from("swap_offers").select("listing_id")
      .in("listing_id", ids).eq("status", "accepted");
    if (swapsError) throw swapsError;
    const swapped = new Set((swaps || []).map((x) => x.listing_id));
    for (const listing of page) {
      if (swapped.has(listing.id)) continue;
      const mine = (orders || []).filter((o) => o.listing_id === listing.id);
      if (mine.some((o) => OPEN.includes(o.status))) continue;
      stuck.push({ listing, latestOrder: mine[0] || null });
    }
    if (page.length < PAGE) break;
  }
  return stuck;
}

// Team-only: finish one stuck order's half-written money move by
// re-running the matching action, which is already idempotent —
// the money is never moved twice. Returns { order, action, note };
// action is 'none' when the order has no half-finished move.
// A stuck order behind an open return or a frozen dispute is
// refused in plain words: the team resolves that first.
// 2026-12-27: a sold-flip must refuse while any other order on the
// listing is open, or that live deal is stranded on a sold listing.
async function hasOpenOrderOnListing(listingId, excludeOrderId = null) {
  // Night 2026-12-27: exclude the order being reconciled — a delivered
  // cash order counted ITSELF as the other open order, so mark-sold
  // always refused itself with a false reason.
  let q = supabase.from("orders").select("id")
    .eq("listing_id", listingId)
    .in("status", ["reserved", "paid", "held", "shipped", "delivered"]);
  if (excludeOrderId) q = q.neq("id", excludeOrderId);
  const { data, error } = await q.limit(1);
  if (error) throw new Error("Could not check other orders on this listing — try again.");
  return (data || []).length > 0;
}

export async function reconcileOrder(orderId, user) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!isOwner(user)) {
    throw new Error("Only the PulseMarket team can reconcile an order.");
  }
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  // Night deep check 2026-12-10: a cash order ends at delivered,
  // and the listing flip to sold in confirmDelivery is best-effort
  // — a failed flip leaves the listing stuck 'reserved' with a
  // closed order, and the seller cannot fix it (delivered counts as
  // an open order). Reconcile is the team's repair path: mark it
  // sold here. No money moves, so this runs before the cash
  // early-return below.
  if (order.payment_method === "cash" && order.status === "delivered") {
    const { data: listing } = await supabase
      .from("listings")
      .select("id, status")
      .eq("id", order.listing_id)
      .maybeSingle();
    if (listing && listing.status === "sold") {
      return {
        order: withoutPin(order, user?.id),
        action: "none",
        note: "The listing is already marked sold — nothing left to fix.",
      };
    }
    if (await hasOpenOrderOnListing(order.listing_id, order.id)) {
      return { order: withoutPin(order, user?.id), action: "none",
        note: "Another order on this listing is still open — the listing was NOT marked sold. Finish that order first." };
    }
    try {
      await updateListing(order.listing_id, { status: "sold" }, { system: true });
    } catch {
      throw new Error("Could not mark the listing sold — check your connection and try again.");
    }
    return {
      order: withoutPin(order, user?.id),
      action: "mark-listing-sold",
      note: "The listing is now marked sold. No money moved.",
    };
  }
  if (order.payment_method !== "held") {
    return {
      order: withoutPin(order, user?.id),
      action: "none",
      note: "Cash orders hold no money — there is nothing to reconcile.",
    };
  }
  // Morning deep check 2026-12-10: a released order whose listing
  // never flipped to 'sold' (best-effort flip in finishRelease).
  // No money moves here — just mark the listing sold so it can no
  // longer be bought. Before the frozen / return checks below:
  // this touches no money, so an open return must not block it.
  if (order.status === "released") {
    const { data: listing } = await supabase
      .from("listings")
      .select("id, status")
      .eq("id", order.listing_id)
      .maybeSingle();
    if (listing && listing.status === "sold") {
      return {
        order: withoutPin(order, user?.id),
        action: "none",
        note: "The listing is already marked sold — nothing left to fix.",
      };
    }
    if (await hasOpenOrderOnListing(order.listing_id, order.id)) {
      return { order: withoutPin(order, user?.id), action: "none",
        note: "Another order on this listing is still open — the listing was NOT marked sold. Finish that order first." };
    }
    try {
      await updateListing(order.listing_id, { status: "sold" }, { system: true });
    } catch {
      throw new Error("Could not mark the listing sold — check your connection and try again.");
    }
    return {
      order: withoutPin(order, user?.id),
      action: "mark-listing-sold",
      note: "The listing is now marked sold. No money moved.",
    };
  }
  // Night deep check 2026-12-03: the header above promises a stuck
  // order behind an open return or a frozen dispute is refused in
  // plain words — the check was never in the code. The money actions
  // below refuse frozen orders themselves, but the
  // reverse-stranded-hold branch writes a ledger leg directly and
  // would surface a raw trigger error instead. Refuse up front.
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  if (order.return_status === "opened") {
    throw new Error("This order has an open return — the team resolves the return first.");
  }
  const { data: legs, error: legsError } = await supabase
    .from("wallet_ledger")
    .select("kind, bucket, amount")
    .eq("order_id", order.id)
    .in("kind", ["hold", "release", "refund", "shipping_advance"]);
  // Night deep check 2026-11-29: a failed legs read used to fall
  // through as "no half-finished move" — fail loudly instead.
  if (legsError) throw legsError;
  const has = (kind, bucket) =>
    (legs || []).some((r) => r.kind === kind && r.bucket === bucket);
  // SQL review 2026-11-28 (M3): a `paid` order carrying a refund
  // leg is a cancel that crashed after writing the reversal — NOT
  // a confirmed transfer. Check the refund leg BEFORE the hold leg:
  // re-running the cancel finishes the status flip (cancelOrder
  // skips re-writing the reversal), while confirmReceipt would
  // wrongly resurrect the cancelled order as 'held'.
  if (order.status === "paid" && has("refund", "held")) {
    const done = await cancelOrder(orderId, user);
    return {
      order: withoutPin(done, user?.id),
      action: "cancel",
      note: "The cancel had already reversed the hold — this just finished the status update. No money moved twice.",
    };
  }
  if (order.status === "paid" && has("hold", "held")) {
    const done = await confirmReceipt(orderId, user);
    return {
      order: withoutPin(done, user?.id),
      action: "confirm-receipt",
      note: "The hold was already written — this just finished the status update. No money moved twice.",
    };
  }
  if (order.status === "held" && has("refund", "held")) {
    const done = await refundHeldOrder(orderId, user);
    return {
      order: withoutPin(done.order || done, user?.id),
      action: "refund-held",
      note: "The refund was already paid — this just closed the order out. No money moved twice.",
    };
  }
  // Night deep check 2026-11-27: same half-move on a delivered
  // order — a team refund crashed after writing the refund legs.
  // Checked before the release shape below: a refunded order must
  // never be misread as released.
  if (order.status === "delivered" && has("refund", "held")) {
    const done = await refundHeldOrder(orderId, user);
    return {
      order: withoutPin(done.order || done, user?.id),
      action: "refund-held",
      note: "The refund was already paid — this just closed the order out. No money moved twice.",
    };
  }
  // Morning deep check 2026-11-28: same half-move on a shipped
  // order — refundHeldOrder refunds shipped orders too.
  if (order.status === "shipped" && has("refund", "held")) {
    const done = await refundHeldOrder(orderId, user);
    return {
      order: withoutPin(done.order || done, user?.id),
      action: "refund-held",
      note: "The refund was already paid — this just closed the order out. No money moved twice.",
    };
  }
  if (order.status === "delivered" && has("release", "held")) {
    const done = await releaseOrder(orderId, user);
    return {
      order: withoutPin(done, user?.id),
      action: "release",
      note: "The release was already paid — this just closed the order out. No money moved twice.",
    };
  }
  // Morning deep check 2026-11-28: a release that went through
  // while the order was still held (pre-Milestone-17 leftover).
  // releaseOrder refuses held orders, so this cannot close out
  // here — the team closes it out by hand instead of stranding it
  // silently.
  if (order.status === "held" && has("release", "held")) {
    return {
      order: withoutPin(order, user?.id),
      action: "none",
      note: "This order's release already went through while it was held — close the order out by hand. Nothing more was charged.",
    };
  }
  // Night deep check 2026-11-28: same half-move on a shipped order
  // — release legs exist but releaseOrder refuses shipped orders, so
  // this cannot close out here; the team closes it out by hand
  // instead of the order reporting "no half-finished money move".
  if (order.status === "shipped" && has("release", "held")) {
    return {
      order: withoutPin(order, user?.id),
      action: "none",
      note: "This order's release already went through while it was shipped — close the order out by hand. Nothing more was charged.",
    };
  }
  // Night deep check 2026-12-02: a cancelled order carrying a hold
  // leg and no refund leg has a stranded hold — confirmReceipt wrote
  // the hold after cancelOrder read the held sum. Reverse it here.
  // Checked BEFORE the manual-return branch below: the ledger money
  // is reversed automatically, and only the hand transfer return
  // (if one was paid) may still be owed.
  if (order.status === "cancelled" && has("hold", "held") && !has("refund", "held")) {
    const heldSum = (legs || [])
      .filter((r) => r.kind === "hold" && r.bucket === "held")
      .reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
    // Night deep check 2026-12-03: the trigger only accepts exactly
    // -(total - advance) — check the numbers first so a mismatch
    // fails with plain words instead of a raw trigger error. (An
    // advance is 0 on a cancelled order — it needs a shipped order —
    // so any mismatch here means the ledger disagrees with the
    // order, and the team must look before reversing.)
    const advanceSum = (legs || [])
      .filter((r) => r.kind === "shipping_advance" && r.bucket === "available")
      .reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
    if (heldSum !== (Number(order.total || 0) - advanceSum)) {
      throw new Error("The held amount does not match this order's total — check the ledger with the PulseMarket team before reversing it.");
    }
    await recordLedgerMove(
      order,
      [
        {
          userId: order.seller_id,
          bucket: "held",
          kind: "refund",
          amount: -heldSum,
          note: `Stranded hold reversed — order ${order.code} cancelled`,
        },
      ],
      user
    );
    return {
      order: withoutPin(order, user?.id),
      action: "reverse-stranded-hold",
      note: order.paid_at
        ? "The stranded hold is reversed — the held money is back out of the ledger. The buyer transferred real money too, so the manual transfer return may still be owed by hand."
        : "The stranded hold is reversed — the held money is back out of the ledger.",
    };
  }
  // Night deep check 2026-12-01: a cancelled order that was paid
  // (paid_at set) owes the buyer a manual return of the transfer —
  // there is no ledger move to finish and no automatic step, so
  // reconcile only names the hand return instead of reporting "no
  // half-finished money move".
  if (order.status === "cancelled" && order.paid_at) {
    return {
      order: withoutPin(order, user?.id),
      action: "none",
      note: "Manual return owed — this order was paid and then cancelled. Return the transfer to the buyer by hand; there is no automatic step.",
    };
  }
  return {
    order: withoutPin(order, user?.id),
    action: "none",
    note: "No half-finished money move found for this order.",
  };
}

// Cancel an order and put the listing back up for sale.
// Who may cancel, and from where:
//   - the BUYER, from 'reserved' or 'paid' (as before — the buyer
//     can change their mind before the money is held);
//   - the SELLER, from 'reserved' only. A reserved order is the
//     bricked-listing case: the buyer reserved the item and then
//     went quiet, and until now only the buyer could cancel, so the
//     listing sat reserved for ever. A seller must NOT cancel from
//     'paid' — the buyer may already have transferred the money,
//     and only the team can unwind a transfer;
//   - the PulseMarket TEAM (owner), from 'reserved' or 'paid' —
//     the team holds any transfer, so the team can cancel and
//     return it by hand. The buyer is told so in the notification.
// Pass the signed-in user object; a plain user id still works for
// the buyer-only legacy call (OrderDetail passes user.id today).
// The database trigger must allow the new moves too — until
// milestone-18 adds the seller / owner branches to
// pm_validate_order_update, the database refuses them (see the
// coordinator's report for the exact SQL). A frozen order (open
// dispute) still cannot be cancelled by anyone. In manual mode a
// 'paid' order has no hold entry yet, so cancelling it just
// cancels — but if a hold entry ever exists for this order it is
// reversed with a matching negative entry.
export async function cancelOrder(orderId, user, opts = {}) {
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  const userId = typeof user === "string" ? user : user?.id;
  const userEmail = typeof user === "object" && user ? user.email : null;
  const isBuyer = Boolean(userId) && order.buyer_id === userId;
  const isSeller = Boolean(userId) && order.seller_id === userId;
  const isTeam = isOwnerEmail(userEmail);
  if (!isBuyer && !isSeller && !isTeam) {
    throw new Error("Only the buyer, the seller or the PulseMarket team can cancel this order.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // Night deep check 2026-12-12: a meetup handoff that has
  // started (code scanned or either side confirmed) must not be
  // cancelled — cash may already have changed hands, and a
  // cancelled order cannot be disputed. Team can still unwind.
  if (!isTeam && (order.handoff_scanned_at || order.buyer_confirmed || order.seller_confirmed)) {
    throw new Error("The face-to-face handoff has already started, so this order cannot be cancelled here. Email pulsemarketsupport@gmail.com with the order code if something is wrong.");
  }
  // The seller can only cancel while nothing has been paid: once
  // the buyer has marked the order paid, only the team can cancel
  // (the team holds the transfer and returns it by hand).
  const allowedStatuses =
    isBuyer || isTeam ? ["reserved", "paid"] : ["reserved"];
  if (!allowedStatuses.includes(order.status)) {
    if (isSeller) {
      throw new Error(
        `This order is ${order.status} — the seller can only cancel while it is still reserved. The buyer has already paid, so only the PulseMarket team can cancel it now.`
      );
    }
    throw new Error(`This order is ${order.status} — it can no longer be cancelled.`);
  }
  // Night deep check 2026-12-02: the held-sum read + reversal used
  // to run once, up front — a hold leg written between that read and
  // the status flip below (confirmReceipt racing this cancel) was
  // never reversed and stranded on the cancelled order. The helper
  // runs at both sites: up front, and again immediately before the
  // flip, so a late hold leg still gets reversed. It is idempotent:
  // the second run re-reads the hold sum, sees the reversal already
  // written, and skips writing it again.
  async function reverseHeldIfAny() {
    if (!supabase) return;
    // Night deep check 2026-12-01: fail closed — a failed held-sum
    // read used to yield held=0, so no reversal was written, yet
    // the order below still flipped to cancelled: the hold leg was
    // stranded for ever, invisible to reconcile (it only scans open
    // statuses). Throw before any status change instead.
    const { data, error: heldError } = await supabase
      .from("wallet_ledger")
      .select("amount")
      .eq("order_id", order.id)
      .eq("kind", "hold")
      .eq("bucket", "held");
    if (heldError) {
      throw new Error("Could not check the money held for this order — try again.");
    }
    const held = (data || []).reduce((sum, r) => sum + (r.amount || 0), 0);
    if (held !== 0) {
      // Morning deep check 2026-12-29: confirmReceipt can flip
      // paid->held between the status re-read above and this
      // reversal. Reversing a HELD order here writes a lone
      // refund/held leg, then held->cancelled is DB-refused and
      // the money strands. Re-check right before writing.
      const { data: nowRow, error: nowErr } = await supabase
        .from("orders").select("status").eq("id", order.id).maybeSingle();
      if (nowErr) throw new Error("Could not check this order — try again.");
      if (nowRow && !["reserved", "paid", "cancelled"].includes(nowRow.status))
        throw new Error(`This order is now ${nowRow.status} — it can no longer be cancelled here.`);
      // If a reversal was already written (the first cancel moved the
      // money back but the status update never landed), do not write
      // it again — the one-per-order refund index would refuse it and
      // the cancel could never complete.
      const { data: existingRefund } = await supabase
        .from("wallet_ledger")
        .select("id")
        .eq("order_id", order.id)
        .eq("kind", "refund")
        .eq("bucket", "held")
        .limit(1);
      if (!existingRefund || existingRefund.length === 0) {
        try {
          await recordLedgerMove(order, [
            {
              userId: order.seller_id,
              bucket: "held",
              kind: "refund",
              amount: -held,
              note: `Hold reversed — order ${order.code} cancelled`,
            },
          ], user);
        } catch (err) {
          if (err?.code !== "23505") throw err;
          // Another device already wrote the reversal — carry on.
        }
      }
    }
  }
  // Morning deep check 2026-12-22: re-read the status right
  // before reversing — confirmReceipt may have flipped the order
  // to held since this cancel started, and reversing a held
  // order's hold strands it. (M86 §8 refuses that leg in the DB;
  // this gives the plain words first.)
  {
    const { data: freshRow, error: freshErr } = await supabase
      .from("orders").select("status").eq("id", orderId).maybeSingle();
    if (freshErr) throw new Error("Could not check this order — try again.");
    if (freshRow && !allowedStatuses.includes(freshRow.status)) {
      throw new Error(`This order is now ${freshRow.status} — it can no longer be cancelled here.`);
    }
  }
  await reverseHeldIfAny();
  // Belt-and-braces (night deep check 2026-12-02): a hold leg that
  // appeared between the first read and the flip still gets
  // reversed before the order becomes 'cancelled'.
  await reverseHeldIfAny();
  const updated = await updateOrder(orderId, { status: "cancelled" });
  // Morning deep check 2026-12-04: a hold leg written between the
  // second check above and the flip still strands on the cancelled
  // order — re-check once more now that the flip has landed. The
  // cancel already succeeded, so a failure here must not report the
  // cancel as failed; the reconcile scan flags cancelled+hold and
  // reverses it.
  try {
    await reverseHeldIfAny();
  } catch {
    // Best effort only — see above.
  }
  // Milestone 20 (APP-9): cancelling a PAID order is a manual
  // return of real money — the buyer transferred and the team
  // returns it by hand — so it is written to the security log for
  // the team to audit. Best-effort: logging never blocks the
  // cancel (logSecurityEvent already swallows its own failures).
  if (order.status === "paid") {
    await logSecurityEvent(
      order.id,
      userId,
      "paid_order_cancelled",
      // Night deep check 2026-11-29: the log used to say ₦ with a
      // raw amount even on a USD/GHS order.
      `Manual return — order ${order.code} was paid (${formatMoney(order.total, order.currency || "NGN")}) and cancelled by ${isTeam ? "the PulseMarket team" : isBuyer ? "the buyer" : "the seller"}. The team returns the transfer to the buyer by hand.`
    );
  }
  // Night deep check 2026-11-28: a RESERVED order cancelled by hand
  // gets the same treatment. A buyer can transfer off-app (order
  // code as reference) without tapping "I have transferred", leaving
  // the order 'reserved'; if the seller then cancels it, the team
  // had no prompt to check whether money arrived. Log it so the
  // team checks before treating it as unpaid. The expiry sweep
  // logs its own reserved_order_expired event, so it passes
  // { logReservedCancel: false } to avoid a double entry.
  if (order.status === "reserved" && opts.logReservedCancel !== false) {
    await logSecurityEvent(
      order.id,
      userId,
      "reserved_order_cancelled",
      `Order ${order.code} was reserved and cancelled by ${isTeam ? "the PulseMarket team" : isBuyer ? "the buyer" : "the seller"}. Check whether the buyer transferred off-app before treating it as unpaid.`
    );
  }
  // Night deep check 2026-12-10: this flip used to be swallowed
  // with console.error only — a failed flip left the listing stuck
  // 'reserved' after a cancel, invisible to the team. Flag it on
  // the returned order so the page says so plainly; the seller can
  // still put it back from their listings, and the stuck-listings
  // scan lists it too.
  let listingFlipFailed = false;
  try {
    await flipListingIfStillReserved(order, "active");
  } catch (err) {
    listingFlipFailed = true;
    console.error("[PulseMarket] cancel: could not put listing back to active:", err?.message || err);
  }
  // Tell the other side, in plain words. A team cancel of a paid
  // order must say the transfer is coming back — the buyer paid
  // real money and the team returns it by hand.
  if (isBuyer) {
    notifyUser(order.seller_id, {
      kind: "order",
      title: "Order cancelled",
      body: `The buyer cancelled order ${order.code} — the item is listed again.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
  } else {
    notifyUser(order.buyer_id, {
      kind: "order",
      title: "Order cancelled",
      body:
        order.status === "paid" && isTeam
          ? `The PulseMarket team cancelled order ${order.code} — if you already transferred the money, the team will return it to you. Email ${OWNER_EMAIL} if it does not arrive.`
          : `The ${isTeam ? "PulseMarket team" : "seller"} cancelled order ${order.code} — the item is listed again.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
  }
  // Morning deep check 2026-12-05: a team cancel told only the
  // buyer — the seller (who is neither buyer nor canceller) never
  // heard their order was cancelled, so the item sat unlisted in
  // their head while it was already back on sale. Tell them too.
  if (isTeam) {
    notifyUser(order.seller_id, {
      kind: "order",
      title: "Order cancelled",
      body: `The PulseMarket team cancelled order ${order.code} — the item is listed again.`,
      link: `/order/${order.id}`,
      orderId: order.id,
    });
  }
  return listingFlipFailed
    ? { ...withoutPin(updated, userId), listingFlipFailed: true }
    : withoutPin(updated, userId);
}
