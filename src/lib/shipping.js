// Milestone 8 — Shipping: free-text transport, Waybill Snap proof,
// 50% shipping advance, checkpoints, delivery PIN, returns. Every
// read function returns null / [] and logs the error when the tables
// do not exist yet (owner has not run supabase/milestone-8.sql), so
// the app says so honestly instead of crashing. Write functions
// throw a clear Error when the caller is not allowed or the order is
// in the wrong state.
//
// THE TRANSPORT MODEL (no courier list anywhere): there is no list
// of couriers, no dropdown and no tier that restricts which transport
// a parcel may travel with. The seller types the transport name as
// free text — a courier (GIG Logistics, GUO Transport, DHL), a bus
// company (God is Good Motors), an airline (Air Peace flight) or any
// cargo company. orders.courier (text column, name unchanged) stores
// that free-text name, and orders.transport_ref stores the plate /
// flight number when the seller knows it. The transport is shown as
// "Transport" / "Sent with {name}", never as a choice from a list.
//
// Money model (manual escrow, same ledger as Milestone 6):
//   - The buyer pays the full total up front; the owner confirms the
//     transfer and the total sits in the seller's "held" bucket.
//   - Shipping proof: when the proof is COMPLETE (a waybill number
//     AND a receipt photo are present), half the shipping fee moves
//     held -> available as a 'shipping_advance' — whatever the
//     transport is called. A bus-park style proof (driver phone
//     only, no receipt) ships the order but earns NO advance. A
//     missing receipt photo earns no advance either.
//   - Returns are resolved by the PulseMarket team only (see
//     resolveReturn). Balances are SUM(amount) over wallet_ledger —
//     never stored.
import { supabase } from "./supabase";
import { confirmDelivery } from "./orders";
import { isOwnerEmail } from "./payments";
import { formatMoney } from "./fees";
import { notifyUser } from "./notifications";
import { hasContactDetails } from "./contactGuard";

// Evidence photos (waybill, receipt, checkpoint) live in the
// evidence-media bucket created by Milestone 7, under <user-id>/,
// the same path pattern as listing photos.
export const EVIDENCE_BUCKET = "evidence-media";

export const CHECKPOINT_STATUSES = [
  { value: "picked_up", label: "Picked up" },
  { value: "left_origin", label: "Left origin" },
  { value: "stopped", label: "Stopped on the way" },
  { value: "arrived_terminal", label: "Arrived at terminal" },
  { value: "out_for_delivery", label: "Out for delivery" },
  { value: "ready_for_pickup", label: "Ready for pickup" },
  { value: "delivered", label: "Delivered" },
];

export const CHECKPOINT_LABELS = Object.fromEntries(
  CHECKPOINT_STATUSES.map((s) => [s.value, s.label])
);

export const RETURN_REASONS = [
  "Wrong item sent",
  "Item damaged",
  "Item not as described",
  "Item looks fake",
  "I changed my mind",
  "Item arrived too late",
  "Other",
];

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

async function currentUser() {
  if (!supabase) return null;
  const { data } = await supabase.auth.getUser();
  return data?.user || null;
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

// Same paired-move shape as Milestone 6's ledger writes. Milestone
// 22 (APP-17 mirror): created_by is the student actually making the
// move — the seller claiming their advance, or the team resolving a
// return — not always the buyer. orders.js recordLedgerMove() was
// fixed the same way in Milestone 20; this copy still hardcoded the
// buyer, so team-resolved refunds and seller advances were
// attributed to the buyer in the audit trail. Falls back to the
// buyer only when no one is signed in (a timed/system call).
async function recordLedgerMove(order, moves) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const actor = (await currentUser())?.id || order.buyer_id;
  // Night deep check 2026-11-29: ledger rows written here used to
  // carry no currency, so a USD/GHS order's advance or refund
  // relied entirely on the milestone-27 database backstop to stamp
  // the right currency — and landed as NGN if that SQL had not run.
  // Write the order's currency like orders.js does.
  const rows = moves.map((m) => ({
    order_id: order.id,
    user_id: m.userId,
    bucket: m.bucket,
    kind: m.kind,
    amount: m.amount,
    currency: order.currency || "NGN",
    note: m.note || null,
    created_by: actor,
  }));
  const { error } = await supabase.from("wallet_ledger").insert(rows);
  if (error) throw error;
}

// How much shipping advance has already been released to the seller
// for this order (sum of the 'available' shipping_advance entries).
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
    // advance was ever paid. Throw a plain error instead;
    // retryShippingAdvance and resolveReturn surface it, and
    // submitShippingProof below reports the advance as pending
    // (the order is already shipped there, so the proof must not
    // fail over a read error).
    dbError(error, "read shipping advance");
    throw new Error("Could not check the shipping advance already paid — check your connection and try again.");
  }
  return (data || []).reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
}

// Milestone 51: part of the held money already sent to the seller
// while a dispute was open (kind 'partial_release' in the seller's
// available bucket). A return refund subtracts it so the seller is
// never paid the same money twice. Same fail-closed read as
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

// Morning deep check 2026-11-28: the summed amount of one ledger
// leg (kind + bucket) for an order, or null when no such leg exists
// — same helper as orders.js ledgerMoveAmount. The paired-leg
// recoveries use it to prove the SECOND leg exists, for the right
// amount, before declaring a move complete.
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
    // null — the same as "no such leg" — so the recovery branch in
    // resolveReturn reported a completed refund as half-recorded
    // and blocked the retry. Fail closed instead: a read failure is
    // a connection problem, not a missing leg.
    throw new Error("Could not check the ledger — check your connection and try again.");
  }
  if (!data || data.length === 0) return null;
  return data.reduce((sum, r) => sum + (Number(r.amount) || 0), 0);
}

// ---------------------------------------------------------------------------
// Delivery PIN
// ---------------------------------------------------------------------------

// 6 digits, leading zeros kept (it is stored and compared as text).
export function generateDeliveryPin() {
  const bytes = new Uint32Array(6);
  if (typeof crypto !== "undefined" && crypto.getRandomValues) {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 6; i++) bytes[i] = Math.floor(Math.random() * 0xffffffff);
  }
  let pin = "";
  for (let i = 0; i < 6; i++) {
    pin += String(bytes[i] % 10);
  }
  return pin;
}

// ---------------------------------------------------------------------------
// Photo uploads (evidence-media bucket, Milestone 7)
// ---------------------------------------------------------------------------

// Accepts a File / Blob (from a camera capture input) or a data-URL
// string (from a FileReader preview). Returns the public URL.
// Night deep check 2026-11-29: a string used to be fetched as ANY
// URL, so a seller could pass a web link to a photo of a waybill
// and get it uploaded as "proof" — the 50% shipping advance then
// moved with no parcel ever sent. This is the same hole closed in
// handoff.js (dataUrlToBlob) on 2026-11-28 and never applied here.
// Only data:image:… strings are accepted — which refuses web links
// but does NOT prove in-app capture: any downloaded photo
// re-encoded as a data: URL passes too (night deep check
// 2026-12-02). The backstop is the team's spot-check of unboxing
// videos, with server-side attestation as the future fix.
async function toBlob(fileOrDataUrl) {
  // Night check 2027-01-01: size cap BEFORE decode/compare so a
  // huge file cannot crash a weak phone before any refusal.
  if (typeof fileOrDataUrl === "string" && fileOrDataUrl.length > 14 * 1024 * 1024) {
    throw new Error("That photo is too big — keep photos under 10MB.");
  }
  if (fileOrDataUrl && typeof fileOrDataUrl !== "string" && fileOrDataUrl.size > 10 * 1024 * 1024) {
    throw new Error("That photo is too big — keep photos under 10MB.");
  }
  if (typeof fileOrDataUrl === "string") {
    if (!fileOrDataUrl.startsWith("data:image/")) {
      throw new Error("Take a photo with the in-app camera first — a photo from the web cannot be used as shipping proof.");
    }
    const res = await fetch(fileOrDataUrl);
    return res.blob();
  }
  return fileOrDataUrl;
}

export async function uploadEvidencePhoto(userId, orderId, fileOrDataUrl, label) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!fileOrDataUrl) return null;
  const blob = await toBlob(fileOrDataUrl);
  // A checkpoint / shipping photo with no checks used to accept any
  // file at any size — the waybill photos go through assertRealPhoto
  // and a 10MB cap, so these do too.
  if (blob.size > 10 * 1024 * 1024) {
    throw new Error("That photo is too big — keep photos under 10MB.");
  }
  await assertRealPhoto(blob, label || "checkpoint");
  const path = `${userId}/shipping/${orderId}-${label}-${Date.now()}.jpg`;
  const { error } = await supabase.storage
    .from(EVIDENCE_BUCKET)
    .upload(path, blob, { contentType: "image/jpeg", upsert: false });
  if (error) throw error;
  const { data } = supabase.storage.from(EVIDENCE_BUCKET).getPublicUrl(path);
  return data.publicUrl;
}

// Morning deep check 2026-11-28: best-effort removal of an uploaded
// photo by its public URL, so a failed order/checkpoint update does
// not leave an orphaned file behind. The storage path is the part of
// the URL after the bucket name. Never throws — cleanup must never
// mask the real error.
async function removeEvidencePhoto(publicUrl) {
  if (!supabase || !publicUrl) return;
  const marker = `/${EVIDENCE_BUCKET}/`;
  const at = String(publicUrl).indexOf(marker);
  if (at < 0) return;
  const path = String(publicUrl).slice(at + marker.length).split("?")[0];
  if (!path) return;
  try {
    await supabase.storage.from(EVIDENCE_BUCKET).remove([decodeURIComponent(path)]);
  } catch {
    // Orphaned file stays — storage hygiene only, never fatal.
  }
}

// The delivery PIN belongs to the buyer only (they share it with the
// driver at handover). Since M68 the server generates it at ship
// time and the orders row carries only the sentinel '000000'; the
// real PIN comes from the buyer-only get_delivery_pin RPC. Seller
// reads strip the field entirely. Before M68 runs (push -> SQL
// window) the RPC does not exist and the legacy seller-generated
// value on the row is used, so shipping never breaks mid-deploy.
function withoutDeliveryPin(order) {
  if (!order || !("delivery_pin" in order)) return order;
  const { delivery_pin: _delivery_pin, ...rest } = order;
  return rest;
}

function isMissingRpc(err) {
  if (!err) return false;
  if (err.code === "PGRST202" || err.code === "42883") return true;
  return /could not find the function|function .* does not exist/i.test(
    String(err.message || "")
  );
}

// True once M68 is live. The seller probe is refused (buyer-only),
// which still proves the RPC exists; only a missing-function error
// means the old database.
async function serverPinLive(orderId) {
  const { error } = await supabase.rpc("get_delivery_pin", {
    p_order_id: orderId,
  });
  // 2026-12-15: a network error is NOT proof the server PIN is
  // live — shipping proof on that guess stored the sentinel.
  if (error && !isMissingRpc(error) && !/buyer|only|refused|permission/i.test(error.message || "")) {
    throw new Error("Could not check the delivery PIN — check your connection and try again.");
  }
  return !isMissingRpc(error);
}

// Buyer tracking read: swap the sentinel for the real PIN via the
// buyer-only RPC. Missing RPC = pre-M68 row value; any other failure
// hides the PIN rather than showing the sentinel.
async function withBuyerDeliveryPin(order, viewer) {
  if (!viewer || order.buyer_id !== viewer.id) return withoutDeliveryPin(order);
  if (order.status !== "shipped" || order.delivery_method !== "shipping") {
    return order;
  }
  const { data, error } = await supabase.rpc("get_delivery_pin", {
    p_order_id: order.id,
  });
  if (!error && data) return { ...order, delivery_pin: data };
  if (isMissingRpc(error)) return order;
  if (error) {
    // 2027-01-01: a real load failure is not "no PIN" — the page
    // must say so and hold PIN confirm until the PIN is known.
    return { ...order, delivery_pin: null, pin_load_failed: true };
  }
  return { ...order, delivery_pin: null };
}

// ---------------------------------------------------------------------------
// Waybill Snap photo checks — cheap app-side friction against a fake
// shipping advance (no OCR anywhere in this flow, so these checks
// cannot prove the parcel exists; they only make the easy fakes fail).
//   1. The file must actually be a photo: JPEG / PNG / GIF / WebP /
//      HEIC magic bytes. A renamed video, PDF or text file uploaded
//      as "image/jpeg" used to sail through.
//   2. The waybill photo and the receipt photo must not be the same
//      file uploaded twice.
//   3. A waybill number may only ever be used for one order (checked
//      again below, before the proof is saved).
// ---------------------------------------------------------------------------
export async function assertRealPhoto(blob, label) {
  if (!blob || blob.size < 512) {
    throw new Error(
      `That ${label} photo does not look like a photo — take it again with the camera.`
    );
  }
  const head = new Uint8Array(await blob.slice(0, 12).arrayBuffer());
  const isJpeg = head[0] === 0xff && head[1] === 0xd8 && head[2] === 0xff;
  const isPng =
    head[0] === 0x89 && head[1] === 0x50 && head[2] === 0x4e && head[3] === 0x47;
  const isGif =
    head[0] === 0x47 && head[1] === 0x49 && head[2] === 0x46 && head[3] === 0x38;
  const isWebp =
    head[0] === 0x52 &&
    head[1] === 0x49 &&
    head[2] === 0x46 &&
    head[3] === 0x46 &&
    head[8] === 0x57 &&
    head[9] === 0x45 &&
    head[10] === 0x42 &&
    head[11] === 0x50;
  // HEIC / HEIF (iPhone photos): ftyp marker + HEIC brand (bytes
  // 8-11). Marker alone accepted MP4 video as a "photo".
  const brand = String.fromCharCode(head[8] || 0, head[9] || 0, head[10] || 0, head[11] || 0);
  const isHeic =
    head[4] === 0x66 && head[5] === 0x74 && head[6] === 0x79 && head[7] === 0x70
    && ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1", "mif2", "msf1"].includes(brand);
  if (!isJpeg && !isPng && !isGif && !isWebp && !isHeic) {
    throw new Error(
      `That ${label} file does not look like a photo — take it again with the camera instead of uploading another kind of file.`
    );
  }
}

async function sameBytes(a, b) {
  if (!a || !b || a.size !== b.size) return false;
  const [x, y] = await Promise.all([a.arrayBuffer(), b.arrayBuffer()]);
  const xa = new Uint8Array(x);
  const ya = new Uint8Array(y);
  for (let i = 0; i < xa.length; i++) {
    if (xa[i] !== ya[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Shipping proof — seller only, order must be 'held'.
// ---------------------------------------------------------------------------
//
// Waybill Snap is guided capture only: the seller photographs the
// waybill and types the number in themselves. There is NO OCR and no
// auto-fill anywhere in this flow.
export async function submitShippingProof(
  orderId,
  { waybillNumber, waybillPhoto, receiptPhoto, driverPhone, transportName, transportRef }
) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.seller_id !== user.id) {
    throw new Error("Only the seller can submit shipping proof for this order.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  if (order.status !== "held") {
    // Retry path: the proof was already saved and the order already
    // shipped, but the advance never moved (an earlier attempt died
    // after shipping). Release it from the stored proof instead of
    // refusing outright.
    if (
      ["shipped", "delivered"].includes(order.status) &&
      order.waybill_number &&
      order.receipt_photo &&
      !order.shipping_advance_released
    ) {
      return retryShippingAdvance(orderId);
    }
    throw new Error(
      `This order is ${order.status} — shipping proof can only be submitted once the money is held.`
    );
  }
  if (order.delivery_method !== "shipping") {
    throw new Error("This order is a meet-in-person order — there is nothing to ship.");
  }
  // Night deep check 2026-12-22: GIG direct-pay orders must drop at
  // the assigned park after PulseMarket pays GIG — proof on any typed
  // waybill let the seller ship elsewhere while GIG was also paid.
  if (order.gig_direct_pay) {
    const { data: drop, error: dropErr } = await supabase
      .from("gig_dropoffs").select("status,paid_at,dropped_at").eq("order_id", order.id).maybeSingle();
    if (dropErr) throw new Error("Could not check the GIG drop-off — try again.");
    if (!drop?.dropped_at) {
      throw new Error("This is a GIG order PulseMarket pays for. Drop the parcel at your assigned GIG park and mark it dropped first, then add the waybill proof.");
    }
  }
  // The transport is free text the seller types — a courier, a bus
  // company, an airline or any cargo company. It is required here
  // (the order carries the seller's stated transport from the
  // listing, but the seller confirms or corrects it at proof time),
  // and it is saved back onto the order with the proof.
  const cleanTransportName = String(transportName || "").trim();
  if (!cleanTransportName) {
    throw new Error("Type the name of the transport carrying this parcel.");
  }
  if (cleanTransportName.length > 120) {
    throw new Error("Keep the transport name under 120 characters.");
  }
  const cleanTransportRef = String(transportRef || "").trim();
  if (cleanTransportRef.length > 120) {
    throw new Error("Keep the plate / flight number under 120 characters.");
  }
  // Night deep check 2026-12-29: the transport name / plate is shown
  // to the buyer as an official line — no phone or handle hidden in it.
  if (hasContactDetails(cleanTransportName) || hasContactDetails(cleanTransportRef)) {
    throw new Error("Do not put contact details in the transport name or plate / flight number — chat inside PulseMarket instead.");
  }
  // (2026-12-12 morning check) Normalise before the reuse check
  // and the save: "abc123" / "ABC 123" / "ABC-123" used to count
  // as different waybills and ship a second order for a second
  // advance. One canonical form everywhere.
  const waybill = String(waybillNumber || "").trim().toUpperCase().replace(/[\s-]+/g, "");
  if (!waybill) {
    throw new Error("Type in the waybill number from the paper waybill.");
  }
  if (waybill.length < 4) {
    throw new Error("That waybill number looks too short — type the full number from the paper waybill.");
  }
  if (waybill.length > 64) {
    throw new Error("Keep the waybill number under 64 characters.");
  }
  // One waybill number, one order: a number already used for another
  // order of this seller is either a typo or the same parcel being
  // "shipped" twice to take two advances. The check matches on the
  // waybill number + the same seller only — the transport name is
  // free text, so it is not part of the match. Best effort in the
  // app — the orders read policy only shows the caller their own
  // orders, so a cross-seller reuse is invisible here; the hard
  // backstop is the unique index on waybill_number alone
  // (orders_waybill_number_unique_idx, milestone-18.sql). The same
  // number with a different transport is a coincidence (transport
  // companies number parcels independently), so it does not count.
  if (supabase) {
    const { data: reuse, error: reuseError } = await supabase
      .from("orders")
      .select("id, code, seller_id")
      .eq("waybill_number", waybill)
      .neq("id", order.id)
      .limit(5);
    const hit = (reuse || []).find((r) => r.seller_id === user.id);
    if (!reuseError && hit) {
      throw new Error(
        `That waybill number was already used for order ${hit.code} — check the number on the paper waybill.`
      );
    }
    if (reuseError) {
      console.error("[PulseMarket] shipping proof: could not check waybill reuse:", reuseError.message || reuseError);
    }
  }
  const cleanDriverPhone = driverPhone ? String(driverPhone).trim() : "";
  if (cleanDriverPhone && !/^\+?[0-9][0-9 ()-]{6,14}$/.test(cleanDriverPhone)) {
    throw new Error("That driver phone number does not look right.");
  }
  if (!waybillPhoto) {
    throw new Error("Take a photo of the waybill — hold the paper steady, good light, all four corners visible.");
  }
  // The photos must really be photos, and the receipt must not be
  // the waybill photo uploaded a second time. Convert once here so
  // the checks and the uploads all see the same bytes.
  const waybillBlob = await toBlob(waybillPhoto);
  await assertRealPhoto(waybillBlob, "waybill");
  const receiptBlob = receiptPhoto ? await toBlob(receiptPhoto) : null;
  if (receiptBlob) {
    await assertRealPhoto(receiptBlob, "receipt");
    if (await sameBytes(waybillBlob, receiptBlob)) {
      throw new Error("The receipt photo looks identical to the waybill photo — take a photo of the receipt itself, not the waybill again.");
    }
  }

  const waybillUrl = await uploadEvidencePhoto(user.id, order.id, waybillBlob, "waybill");
  let receiptUrl = null;
  try {
    receiptUrl = receiptBlob
      ? await uploadEvidencePhoto(user.id, order.id, receiptBlob, "receipt")
      : null;
  } catch (err) {
    // The waybill photo is already up but the proof is not saved —
    // remove it so it does not sit orphaned in the bucket.
    await removeEvidencePhoto(waybillUrl);
    throw err;
  }

  // The advance is earned only with a complete proof: a waybill
  // number AND a receipt photo — whatever the transport is called.
  // A bus-park style proof (driver phone only, no receipt) and a
  // missing receipt photo earn no advance — the order still ships.
  const proofComplete = Boolean(waybill) && Boolean(receiptUrl);
  const advanceAmount = order.gig_direct_pay ? 0 : Math.floor(((Number(order.shipping_fee) || 0) - (Number(order.handling_fee) || 0)) / 2); // M88 GIG: carrier pot stays PulseMarket

  // STEP 1 — save the proof and ship the order FIRST. The database
  // (supabase/milestone-15.sql) only pays a shipping advance once
  // the waybill number + receipt photo are already on the order, so
  // an advance can no longer be taken with no proof behind it. The
  // old order (advance first, proof second) could not satisfy that
  // rule at all.
  // Night deep check 2026-11-28: the update is guarded on status
  // still being 'held'. Two devices submitting at once used to both
  // read 'held' and both write — last writer won on waybill, photo
  // and PIN, so the PIN the buyer already saw got overwritten and
  // both devices reached STEP 2. Now only the first writer lands;
  // the loser gets 0 rows back and falls into the catch below,
  // which returns the already-shipped outcome instead.
  // M68: the server generates the PIN on held -> shipped and the
  // seller only sends the sentinel — the seller never knows the real
  // PIN. Legacy generate+record runs only until M68 SQL lands.
  const pinOnServer = await serverPinLive(orderId);
  const deliveryPin = pinOnServer ? "000000" : generateDeliveryPin();
  let shipped;
  try {
    const { data: shippedRow, error: shipError } = await supabase
      .from("orders")
      .update({
        courier: cleanTransportName,
        transport_ref: cleanTransportRef || null,
        waybill_number: waybill,
        waybill_photo: waybillUrl,
        receipt_photo: receiptUrl,
        driver_phone: cleanDriverPhone || null,
        shipping_proof_at: new Date().toISOString(),
        delivery_pin: deliveryPin,
        status: "shipped",
        updated_at: new Date().toISOString(),
      })
      .eq("id", orderId)
      .eq("status", "held")
      .select()
      .single();
    if (shipError) throw shipError;
    shipped = shippedRow;
    // Legacy only (pre-M68): record the PIN so the server can count
    // guesses and lock at 2. On M68 the server already created the
    // PIN row in the ship trigger and record_delivery_pin refuses.
    if (!pinOnServer) {
      try {
        const { error: pinError } = await supabase.rpc("record_delivery_pin", {
          p_order_id: orderId,
          p_pin: deliveryPin,
        });
        if (pinError) console.error("[PulseMarket] shipping: could not record delivery PIN:", pinError.message || pinError);
      } catch (pinErr) {
        console.error("[PulseMarket] shipping: could not record delivery PIN:", pinErr?.message || pinErr);
      }
    }
  } catch (err) {
    // Lost a race: another device already shipped this order with
    // its own proof. The order is shipped — say so instead of
    // failing, and let the tracking page retry the advance if one
    // is still due.
    const fresh = await readOrder(orderId);
    if (fresh && ["shipped", "delivered"].includes(fresh.status) && fresh.waybill_number) {
      // The other device's proof is the one saved — ours would sit
      // orphaned in the bucket. Remove it before returning.
      await removeEvidencePhoto(waybillUrl);
      await removeEvidencePhoto(receiptUrl);
      return {
        order: withoutDeliveryPin(fresh),
        advanceReleased: Boolean(fresh.shipping_advance_released),
        reason: "Shipping proof was already submitted for this order — the order is shipped.",
      };
    }
    // Morning deep check 2026-11-28: the waybill number may already
    // be used by another seller (the app-side reuse check cannot see
    // other sellers' orders, and the unique index is the backstop).
    // Say so plainly instead of surfacing the raw database error.
    if (err?.code === "23505") {
      await removeEvidencePhoto(waybillUrl);
      await removeEvidencePhoto(receiptUrl);
      throw new Error(
        "That waybill number is already used for another order — check the number on the paper waybill and try again."
      );
    }
    // Any other failure: the proof is not saved, so the photos just
    // uploaded would sit orphaned in the bucket. Remove them.
    await removeEvidencePhoto(waybillUrl);
    await removeEvidencePhoto(receiptUrl);
    throw err;
  }

  // STEP 2 — pay the advance, only for a complete proof. An advance
  // row can already exist while the order has no waybill saved (the
  // old flow moved the money, then the order update never landed):
  // in that case just carry on without moving money again. Any other
  // failure here must NOT throw the whole submission away — the
  // order is already shipped, so report the advance as pending and
  // let the seller retry it from the tracking page.
  let advanceReleased = false;
  let advancePending = false;
  let reason;
  if (proofComplete && advanceAmount > 0 && !shipped.shipping_proof_approved_at) {
    advancePending = true;
    reason =
      "Proof recorded and the order is now shipped — the PulseMarket team will check your waybill and receipt, then your 50% shipping advance releases. Tap “Retry shipping advance” after they approve it.";
  } else if (proofComplete && advanceAmount > 0) {
    // Night deep check 2026-12-01: the advance read can now throw
    // (it fails closed instead of returning 0). The order is
    // already shipped here, so a failed read must NOT throw the
    // proof away — report the advance as pending and let the
    // seller retry it from the tracking page.
    let alreadyAdvanced = shipped.shipping_advance_released;
    if (!alreadyAdvanced) {
      try {
        alreadyAdvanced = (await advanceAlreadyReleased(order.id)) > 0;
      } catch {
        advancePending = true;
        reason =
          "Proof recorded and the order is now shipped — but the 50% shipping advance could not be checked yet. Use “Retry shipping advance” on the tracking page to release it.";
      }
    }
    if (!advancePending && alreadyAdvanced) {
      advanceReleased = true;
      reason = `Proof recorded — the 50% shipping advance (${formatMoney(advanceAmount, order.currency || "NGN")}) was already in your available balance. The rest is released when the buyer confirms delivery.`;
    } else if (!advancePending) {
      try {
        await recordLedgerMove(shipped, [
          {
            userId: shipped.seller_id,
            bucket: "held",
            kind: "shipping_advance",
            amount: -advanceAmount,
            note: `Shipping advance (50%) for order ${shipped.code}`,
          },
          {
            userId: shipped.seller_id,
            bucket: "available",
            kind: "shipping_advance",
            amount: advanceAmount,
            note: `Shipping advance (50%) for order ${shipped.code}`,
          },
        ]);
        advanceReleased = true;
        reason = `Proof complete — shipping advance (${formatMoney(advanceAmount, order.currency || "NGN")}) has been released to your available balance. The rest is released when the buyer confirms delivery.`;
      } catch (err) {
        if (err?.code === "23505") {
          // Another device paid the advance a moment ago — but a
          // 23505 only proves ONE leg collided. A half-written pair
          // (held leg only, no available leg) must not be reported
          // as released: verify the available leg first, mirroring
          // retryShippingAdvance below. If it is missing, the
          // advance is pending and the seller retries it from the
          // tracking page (which then reports the half-move plainly).
          // Night deep check 2026-12-01: the re-check can now throw
          // — a failed re-check is pending too, not a failed proof.
          let rechecked = false;
          try {
            rechecked = (await advanceAlreadyReleased(order.id)) > 0;
          } catch {
            advancePending = true;
            reason =
              "Proof recorded and the order is now shipped — but the 50% shipping advance could not be checked yet. Use “Retry shipping advance” on the tracking page to release it.";
          }
          if (!advancePending && rechecked) {
            advanceReleased = true;
            reason = `Proof complete — shipping advance (${formatMoney(advanceAmount, order.currency || "NGN")}) has been released to your available balance. The rest is released when the buyer confirms delivery.`;
          } else if (!advancePending) {
            advancePending = true;
            reason =
              "Proof recorded and the order is now shipped — but the 50% shipping advance is only half recorded. Use “Retry shipping advance” on the tracking page to release it.";
          }
        } else {
          advancePending = true;
          reason =
            "Proof recorded and the order is now shipped — but the 50% shipping advance could not be released yet. Use “Retry shipping advance” on the tracking page to release it.";
        }
      }
    }
  } else if (!receiptUrl) {
    reason = cleanDriverPhone
      ? "Proof recorded and the order is now shipped — but this proof has only a driver phone and no receipt photo, so no shipping advance was released. The full shipping fee is released when the buyer confirms delivery."
      : "Proof recorded and the order is now shipped — but there is no receipt photo, so no shipping advance was released. The full shipping fee is released when the buyer confirms delivery.";
  } else {
    reason = order.gig_direct_pay
      ? "Proof recorded and the order is now shipped. PulseMarket paid GIG directly, so no shipping advance goes to the seller — item money releases after buyer confirms."
      : "Proof recorded and the order is now shipped. The shipping fee is released when the buyer confirms delivery.";
  }

  // STEP 3 — record that the advance moved. Best effort: on the old
  // database this flag-only update is refused (it needs the
  // held -> shipped move), so the flag stays false until the
  // database update lands — the tracking page then offers the retry.
  if (advanceReleased) {
    try {
      await updateOrder(orderId, { shipping_advance_released: true });
    } catch (err) {
      dbError(err, "mark shipping advance released");
    }
  }
  const fresh = (await readOrder(orderId)) || shipped;
  // Morning deep check 2026-12-05: the buyer was never told the
  // parcel shipped — and the delivery PIN they need at handover
  // only lives on the tracking page, so a buyer who never opened
  // it could not confirm delivery with the PIN at all. Tell them
  // now. The PIN itself stays off the notice (it lives on the
  // tracking page). notifyUser never throws.
  notifyUser(order.buyer_id, {
    kind: "checkpoint",
    title: "Your parcel shipped",
    body: `Order ${shipped.code} is on its way — your delivery PIN is on the tracking page. You will need it when the parcel arrives.`,
    link: `/tracking/${order.id}`,
    orderId: order.id,
  });
  // Seller-facing return: the buyer-only delivery PIN is stripped
  // (see withoutDeliveryPin above).
  return { order: withoutDeliveryPin(fresh), advanceReleased, advancePending, reason };
}

// Release a shipping advance that is still owed after the proof was
// already saved — used when an earlier submit shipped the order but
// the advance insert failed (or the old database refused it), and by
// the "Retry shipping advance" button on the tracking page. The
// proof on the order is re-checked: no waybill + receipt, no advance.
export async function retryShippingAdvance(orderId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.seller_id !== user.id) {
    throw new Error("Only the seller can release the shipping advance for this order.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // Night deep check 2026-12-06: an open return also stops the
  // advance — paying the seller half the shipping while the team
  // is deciding a return would hand them money the return may
  // claw back. resolveReturn re-reads the advance at resolve time,
  // so the money still balanced, but the advance must wait for the
  // return to close.
  if (order.return_status === "opened") {
    throw new Error("A return is open for this order — the PulseMarket team resolves it first.");
  }
  if (!["shipped", "delivered"].includes(order.status)) {
    throw new Error(
      `This order is ${order.status} — the shipping advance is released once the order has shipped.`
    );
  }
  if (order.shipping_advance_released) {
    return {
      order: withoutDeliveryPin(order),
      advanceReleased: true,
      reason: "The 50% shipping advance was already released to your available balance.",
    };
  }
  if (!order.waybill_number || !order.receipt_photo) {
    throw new Error("No shipping advance is due for this proof — it needs a waybill number and a receipt photo.");
  }
  // Audit run-2 (M69): proof alone pays nothing — the team checks
  // the waybill/receipt first, so an invented waybill earns no advance.
  if (order.gig_direct_pay) throw new Error("PulseMarket paid GIG directly on this order — no shipping advance goes to the seller.");
  if (!order.shipping_proof_approved_at) {
    throw new Error("Your proof is waiting for the PulseMarket team to check it — the 50% advance releases after they approve it.");
  }
  // Night deep check 2026-12-29 (mirrors M95/M96): once the team has
  // paid part of this order out, that partial already counts the
  // carrier money — a separate advance on top would overpay.
  if ((await ledgerMoveAmount(order.id, "partial_release", "available")) !== null) {
    throw new Error("The team already paid part of this order out — no separate shipping advance can be claimed.");
  }
  const advanceAmount = Math.floor(((Number(order.shipping_fee) || 0) - (Number(order.handling_fee) || 0)) / 2);
  if (advanceAmount <= 0) {
    throw new Error("No shipping advance is due for this order.");
  }
  if ((await advanceAlreadyReleased(order.id)) <= 0) {
    try {
      await recordLedgerMove(order, [
        {
          userId: order.seller_id,
          bucket: "held",
          kind: "shipping_advance",
          amount: -advanceAmount,
          note: `Shipping advance (50%) for order ${order.code}`,
        },
        {
          userId: order.seller_id,
          bucket: "available",
          kind: "shipping_advance",
          amount: advanceAmount,
          note: `Shipping advance (50%) for order ${order.code}`,
        },
      ]);
    } catch (err) {
      if (err?.code !== "23505") throw err;
      // Another device paid it a moment ago — carry on to the flag.
      // Night deep check 2026-11-27: a 23505 on the held leg only
      // proves the HELD leg exists. A half-written pair (held leg
      // only, no available leg) used to be marked released here,
      // and the later release then failed the ledger trigger's
      // held-sum backstop. Verify the available leg too — if it is
      // missing, the team has to complete the pair by hand.
      if ((await advanceAlreadyReleased(order.id)) <= 0) {
        throw new Error("The shipping advance is only half recorded — ask the PulseMarket team to check it.");
      }
    }
  }
  try {
    await updateOrder(orderId, { shipping_advance_released: true });
  } catch {
    // The flag-only update needs supabase/milestone-15.sql. The
    // money has still moved — say so plainly instead of failing.
    return {
      order: withoutDeliveryPin((await readOrder(orderId)) || order),
      advanceReleased: true,
      reason: `The 50% shipping advance (${formatMoney(advanceAmount, order.currency || "NGN")}) is in your available balance. The tracking page will show it once the database update is run.`,
    };
  }
  return {
    order: withoutDeliveryPin((await readOrder(orderId)) || order),
    advanceReleased: true,
    reason: `Proof complete — shipping advance (${formatMoney(advanceAmount, order.currency || "NGN")}) has been released to your available balance. The rest is released when the buyer confirms delivery.`,
  };
}

// ---------------------------------------------------------------------------
// Checkpoints — seller only.
// ---------------------------------------------------------------------------

export async function addCheckpoint(orderId, { status, location, note, photo }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.seller_id !== user.id) {
    throw new Error("Only the seller can add a checkpoint for this order.");
  }
  // A frozen order (open dispute) takes no new checkpoints — the
  // seller could otherwise spam the buyer with parcel updates (each
  // one fires a notification) while the team is reviewing the order.
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // Morning deep check 2026-12-10: checkpoints used to be allowed
  // on a delivered order — a seller could add 'ready_for_pickup'
  // after the buyer already confirmed delivery, firing a "Parcel
  // update" notice to a buyer who already has the item. The
  // trigger guard for this is milestone-53.sql, unrun; until then
  // this app check is the only guard.
  if (order.status === "delivered") {
    throw new Error("This order is already delivered — no more parcel updates.");
  }
  if (order.status !== "shipped") {
    throw new Error(
      `This order is ${order.status} — checkpoints start once the parcel has shipped.`
    );
  }
  if (!CHECKPOINT_LABELS[status]) {
    throw new Error("Choose a checkpoint status.");
  }
  // Night deep check 2026-12-08: a seller could add a 'delivered'
  // checkpoint on a merely shipped order, and the Tracking page
  // shows the parcel delivered ("Last stop: Delivered") while it
  // is still on the road. Delivery is confirmed only via the
  // delivery PIN + unboxing video — never by a checkpoint — so
  // refuse the status outright here. (The rank + repeated-
  // 'delivered' refusal in the database trigger is restored in
  // milestone-49.sql, unrun; until then this app check is the
  // only guard.)
  if (status === "delivered") {
    throw new Error("Delivery is confirmed with the delivery PIN, not a checkpoint — add the stop before it instead.");
  }
  if (location && String(location).trim().length > 120) {
    throw new Error("Keep the location under 120 characters.");
  }
  if (note && String(note).trim().length > 280) {
    throw new Error("Keep the note under 280 characters.");
  }
  // Morning 2026-12-28: checkpoint text reaches the buyer as an
  // official parcel update — no contact lures in it.
  if (hasContactDetails(`${location || ""} ${note || ""}`)) {
    throw new Error("Do not put phone numbers or links in a parcel update — chat inside PulseMarket instead.");
  }
  // Night deep check 2026-11-27: the database used to refuse
  // backwards checkpoints and a repeated 'delivered', but that
  // rank check was dropped in a later carried-forward rewrite
  // (night deep check 2026-12-08) — it is restored in
  // milestone-49.sql, unrun. Until then the app is the guard:
  // refuse an exact repeat of the latest update, and the same
  // status again within a minute. 'delivered' checkpoints are
  // refused outright above.
  // Morning deep check 2026-12-02: a failed latest-read used to fail
  // open here (the error was destructured away), letting an exact
  // duplicate through with a duplicate buyer notification. A failed
  // duplicate check blocks the tap instead of guessing.
  // Night deep check 2026-12-09: the latest-only duplicate check
  // let checkpoints go backwards (picked_up again after
  // left_origin, or out_for_delivery back to arrived_terminal) —
  // the rank check that stops this was dropped from the database
  // trigger and is only restored in milestone-49.sql, unrun. Until
  // then the app is the guard: a new stop must not rank behind any
  // stop already on the page (picked_up 1 → delivered 7, in
  // CHECKPOINT_STATUSES order), so backwards moves are refused
  // outright. A same-status stop with a new location or note is a
  // real second stop (two terminals, two stops) — the exact-repeat
  // + 60s guards below still stop spam. 'delivered' checkpoints
  // are refused above.
  const { data: allCheckpoints, error: checkpointsError } = await supabase
    .from("shipping_checkpoints")
    .select("status")
    .eq("order_id", order.id);
  if (checkpointsError) {
    throw new Error("Could not check the parcel's updates — check your connection and try again.");
  }
  const rankOf = (s) => CHECKPOINT_STATUSES.findIndex((c) => c.value === s) + 1;
  const maxRank = (allCheckpoints || []).reduce((m, c) => Math.max(m, rankOf(c.status)), 0);
  if (rankOf(status) < maxRank) {
    throw new Error("That stop is behind the parcel's latest update — checkpoints must move forward, not backwards.");
  }
  const { data: latest, error: latestError } = await supabase
    .from("shipping_checkpoints")
    .select("status, location, note, created_at")
    .eq("order_id", order.id)
    .order("created_at", { ascending: false })
    // Night deep check 2026-12-04: same id-tiebreak fix as the
    // cursor pagers — two checkpoints stamped in the same instant
    // made "latest" ambiguous, so an exact duplicate could slip
    // through with a duplicate buyer notification.
    .order("id", { ascending: false })
    .limit(1);
  if (latestError) {
    throw new Error("Could not check the latest update — check your connection and try again.");
  }
  const last = (latest || [])[0];
  if (last) {
    const cleanLocation = location ? String(location).trim() : null;
    const cleanNote = note ? String(note).trim() : null;
    if (
      last.status === status &&
      (last.location || null) === cleanLocation &&
      (last.note || null) === cleanNote
    ) {
      throw new Error("That update is already on the tracking page.");
    }
    if (
      last.status === status &&
      Date.now() - new Date(last.created_at).getTime() < 60 * 1000
    ) {
      throw new Error("Wait a moment before adding the same update again.");
    }
  }
  let photoUrl = null;
  if (photo) {
    photoUrl = await uploadEvidencePhoto(user.id, order.id, photo, "checkpoint");
  }
  let inserted;
  try {
    const { data, error } = await supabase
      .from("shipping_checkpoints")
      .insert({
        order_id: order.id,
        status,
        location: location ? String(location).trim() : null,
        note: note ? String(note).trim() : null,
        photo: photoUrl,
      })
      .select()
      .single();
    if (error) throw error;
    inserted = data;
  } catch (err) {
    // The photo is already up but the checkpoint is not saved —
    // remove it so it does not sit orphaned in the bucket.
    await removeEvidencePhoto(photoUrl);
    throw err;
  }
  const data = inserted;
  // Milestone 10: tell the buyer the parcel moved. Build the notice
  // from the trimmed location, so spaces-only text adds no dangling
  // " — " and padded text reads clean.
  const noticeLocation = location ? String(location).trim() : "";
  notifyUser(order.buyer_id, {
    kind: "checkpoint",
    title: "Parcel update",
    body: `${CHECKPOINT_LABELS[status]}${noticeLocation ? " — " + noticeLocation : ""}`,
    link: `/tracking/${order.id}`,
    orderId: order.id,
  });
  return data;
}

// Night deep check 2026-12-02: checked version of
// fetchCheckpoints — the caller can tell a FAILED read apart from
// "no stops recorded" (the plain version returns [] on error, so
// fetchTrackingChecked showed "No stops recorded yet" with
// failed:false on a network blip). Same shape as the other
// *Checked fetchers.
export async function fetchCheckpointsChecked(orderId) {
  if (!supabase || !orderId) return { rows: [], failed: true };
  const { data, error } = await supabase
    .from("shipping_checkpoints")
    .select("*")
    .eq("order_id", orderId)
    .order("created_at", { ascending: true })
    // Night deep check 2026-12-04: id tiebreak, as in
    // addCheckpoint's latest-read — two checkpoints stamped in the
    // same instant must render in a stable order.
    .order("id", { ascending: true });
  if (error) {
    dbError(error, "fetch checkpoints");
    return { rows: [], failed: true };
  }
  return { rows: data || [], failed: false };
}

export async function fetchCheckpoints(orderId) {
  const { rows } = await fetchCheckpointsChecked(orderId);
  return rows;
}

// Order + checkpoints together, for the tracking page. The buyer
// sees the delivery PIN; anyone else gets the order without it.
export async function fetchTracking(orderId) {
  const order = await readOrder(orderId);
  if (!order) return null;
  const checkpoints = await fetchCheckpoints(orderId);
  const viewer = await currentUser();
  const safeOrder = await withBuyerDeliveryPin(order, viewer);
  return { order: safeOrder, checkpoints };
}

// Night deep check 2026-12-01: checked version of fetchTracking
// — the caller can tell a FAILED read apart from a missing order
// (the plain version returns null for both, so Tracking showed
// "Order not found" on a network blip). Same shape as
// fetchOrderChecked.
export async function fetchTrackingChecked(orderId) {
  if (!supabase || !orderId) return { order: null, checkpoints: [], failed: true };
  const { data, error } = await supabase
    .from("orders")
    .select("*")
    .eq("id", orderId)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch order");
    return { order: null, checkpoints: [], failed: true };
  }
  if (!data) return { order: null, checkpoints: [], failed: false };
  const { rows: checkpoints, failed: checkpointsFailed } = await fetchCheckpointsChecked(orderId);
  if (checkpointsFailed) {
    return { order: null, checkpoints: [], failed: true };
  }
  const viewer = await currentUser();
  const safeOrder = await withBuyerDeliveryPin(data, viewer);
  return { order: safeOrder, checkpoints, failed: false };
}

// ---------------------------------------------------------------------------
// Rider details — seller-entered, same-city shipping orders only.
// The seller types the rider's (or driver's) name and phone for a
// same-city shipping order while it is held or shipped, so the buyer
// can call the rider instead of asking in chat. Same-city means the
// ship-to state AND country match the listing's state and country —
// the transport name plays no part in it. This writes through the
// normal order-update path; it moves no money and changes no status.
// NOTE: the database rider rule (supabase/m19/03-admin-rider-caps.sql)
// still names a courier — the SQL side needs aligning to this same
// location rule.
// ---------------------------------------------------------------------------

export async function updateRiderDetails(orderId, { riderName, riderPhone }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.seller_id !== user.id) {
    throw new Error("Only the seller can add rider details for this order.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  if (order.delivery_method !== "shipping") {
    throw new Error("Rider details are only for shipping orders.");
  }
  // Same-city = ship-to state AND country match the listing's state
  // and country (the listing row is the seller's location — the
  // order only carries where it ships to). A failed listing read
  // refuses: same-city cannot be proved without it.
  const { data: listingRow, error: listingError } = await supabase
    .from("listings")
    .select("state, country")
    .eq("id", order.listing_id)
    .maybeSingle();
  // Night deep check 2026-12-03: a failed read used to report "not
  // same-city" — the check never ran. Fail closed with plain words.
  // Regions are free text for ordinary sellers and non-Nigerian
  // buyers, so "Greater Accra" vs "greater accra" is the same place
  // — compare trimmed and lowercased.
  if (listingError) {
    throw new Error("Could not check the item — try again.");
  }
  const samePlace = (a, b) =>
    Boolean(a) && Boolean(b) && String(a).trim().toLowerCase() === String(b).trim().toLowerCase();
  const sameCity =
    Boolean(listingRow) &&
    samePlace(order.ship_to_state, listingRow.state) &&
    samePlace(order.ship_to_country || "Nigeria", listingRow.country || "Nigeria");
  if (!sameCity) {
    throw new Error("Rider details are only for same-city shipping orders — this parcel is going to another state or country.");
  }
  if (!["held", "shipped"].includes(order.status)) {
    throw new Error(
      `This order is ${order.status} — rider details can only be added while the money is held or the order has shipped.`
    );
  }
  const name = String(riderName || "").trim();
  // Spaced numbers ("+234 803 123 4567") are how people actually
  // type phone numbers — strip the spaces before checking, so a
  // good number is not refused. The stored number has no spaces,
  // so it also passes the database's own phone check.
  const phone = String(riderPhone || "").trim().replace(/\s+/g, "");
  if (!name) {
    throw new Error("Enter the rider's name.");
  }
  if (name.length > 120) {
    throw new Error("Keep the rider's name under 120 characters.");
  }
  if (!phone) {
    throw new Error("Enter the rider's phone number.");
  }
  if (!/^\+?[0-9][0-9 ()-]{6,14}$/.test(phone)) {
    throw new Error("That rider phone number does not look right.");
  }
  const updated = await updateOrder(orderId, { rider_name: name, rider_phone: phone });
  notifyUser(order.buyer_id, {
    kind: "order",
    title: "Rider assigned",
    body: `The rider for order ${order.code} is ${name} — ${phone}.`,
    link: `/tracking/${order.id}`,
    orderId: order.id,
  });
  return { order: withoutDeliveryPin(updated) };
}

// ---------------------------------------------------------------------------
// Delivery PIN — buyer only. A wrong PIN throws and marks nothing.
// ---------------------------------------------------------------------------

export async function confirmDeliveryWithPin(orderId, pin, userId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = userId ? { id: userId } : await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.buyer_id !== user.id) {
    throw new Error("Only the buyer can confirm delivery with the PIN.");
  }
  // (M56) lib L9: the PIN is cleared server-side the moment delivery
  // confirms, so on an already-delivered order the check below threw
  // "the seller has not submitted shipping proof" — wrong, and it
  // sent the buyer chasing the seller. Say it is delivered first.
  if (order.status === "delivered") {
    throw new Error("This order is already delivered.");
  }
  if (!order.delivery_pin) {
    throw new Error("This order has no delivery PIN yet — the seller has not submitted shipping proof.");
  }
  // PIN lock 2026-12-11: the PIN is checked server-side inside
  // confirmDelivery (checkDeliveryPin in orders.js) — never compared
  // in the browser. One check per confirmation, so a wrong guess
  // counts exactly once.
  return confirmDelivery(orderId, user.id, pin);
}

// ---------------------------------------------------------------------------
// Returns — buyer opens, PulseMarket team resolves.
// ---------------------------------------------------------------------------

export async function openReturn(orderId, { reason, fault }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.buyer_id !== user.id) {
    throw new Error("Only the buyer can open a return for this order.");
  }
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // (DB-2) Cash orders are paid face to face — there is no held
  // money to refund, so a return through the ledger can never
  // resolve. Sort it out with the seller directly.
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are paid face to face — there is no held money to refund. Sort it out with the seller directly.");
  }
  // Morning deep check 2026-11-28: returns are a shipping flow —
  // the item has to travel back. A meetup order was handed over in
  // person, so there is nothing to ship back; sort it out with the
  // seller directly (or report a problem if it is wrong).
  if (order.delivery_method === "meetup") {
    throw new Error("Meet-in-person orders are handed over face to face — there is nothing to ship back. Sort it out with the seller directly, or report a problem if the item is wrong.");
  }
  if (!["shipped", "delivered"].includes(order.status)) {
    throw new Error(
      `This order is ${order.status} — a return can only be opened after the item has shipped.`
    );
  }
  if (order.return_status === "opened") {
    throw new Error("A return is already open for this order.");
  }
  // Night deep check 2026-11-29: a rejected return is terminal —
  // the database already refuses re-opening it (milestone-25/26
  // order-update trigger), but the app used to let the buyer tap
  // through and get a raw database error. Refuse it here in plain
  // words; a dispute is the recourse, as the design intends.
  if (order.return_status === "rejected") {
    throw new Error("This return was already reviewed and rejected — report a problem from the order page if something is still wrong.");
  }
  // Morning 2026-12-28: open -> withdraw -> open could repeat for
  // ever, holding the seller's money each time. One re-open after a
  // withdrawal is allowed; after a second withdrawal the team must
  // look at it (DB twin in draft milestone-93).
  if (Number(order.return_withdrawals || 0) >= 2) {
    throw new Error("This return was opened and withdrawn twice — email pulsemarketsupport@gmail.com with the order code and the team will look into it.");
  }
  // Night deep check 2026-12-04: a refund or release that already
  // moved — a crashed refund/close-out left the legs behind while
  // the order still says 'delivered' — can never be resolved by a
  // return. resolveReturn prices the refund from the fault, and a
  // team refund pays item + shipping, which matches neither the
  // seller-fault total nor the buyer-fault item price, so the
  // return would sit open for ever with no exit (refund, release
  // and reconcile all refuse while a return is open). Refuse the
  // return up front: the money already moved, so the team sorts
  // out anything still wrong by email. Fail closed on a read
  // error — guessing "no legs" would open the deadlock again.
  {
    const { data: moved, error: movedError } = await supabase
      .from("wallet_ledger")
      .select("id")
      .eq("order_id", order.id)
      .in("kind", ["refund", "release"])
      .limit(1);
    if (movedError) {
      throw new Error("Could not check whether this order was already refunded — check your connection and try again.");
    }
    if (moved && moved.length > 0) {
      throw new Error("This order was already refunded or released — the money has already moved. Email pulsemarketsupport@gmail.com with the order code and the team will look into it.");
    }
  }
  if (!["seller", "buyer"].includes(fault)) {
    throw new Error("Say whose fault the return is: the seller's or yours.");
  }
  if (!reason || !RETURN_REASONS.includes(reason)) {
    throw new Error("Choose a reason for the return from the list.");
  }
  const updated = await updateOrder(orderId, {
    return_status: "opened",
    return_reason: `${fault === "seller" ? "Seller fault" : "Buyer fault"}: ${reason}`,
  });
  // Milestone 10: tell both parties a return is open.
  notifyUser(order.buyer_id, {
    kind: "dispute",
    title: "Return opened",
    body: `A return was opened for order ${order.code}: ${reason}.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  notifyUser(order.seller_id, {
    kind: "dispute",
    title: "Return opened",
    body: `A return was opened for order ${order.code}: ${reason}.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  return updated;
}

// Owner only. The `fault` decides who pays:
//   - Seller fault (wrong / damaged / not as described / fake): the
//     buyer gets the FULL total back — item price + shipping +
//     fees (Milestone 20 D-3: the buyer loses nothing when the
//     seller is at fault). The seller owes the shipping advance
//     back — it is recorded as a 'debt' ledger entry against the
//     seller until they settle it, and the seller pays the return
//     shipping.
//   - Buyer fault (changed mind): the buyer gets the item price back
//     only. The seller keeps the shipping advance, and the rest of the
//     shipping fee is released to the seller. The buyer pays the return
//     shipping.
export async function resolveReturn(orderId, { fault, attested = false }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  if (!isOwnerEmail(user.email)) {
    throw new Error("Only the PulseMarket team can resolve a return.");
  }
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  // (DB-2) Cash orders never hold money, so there is no refund to
  // resolve through the ledger.
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are paid face to face — there is no held money to refund.");
  }
  if (order.return_status !== "opened") {
    throw new Error("There is no open return for this order.");
  }
  if (!["seller", "buyer"].includes(fault)) {
    throw new Error("Resolve the return as seller fault or buyer fault.");
  }
  // The status check comes BEFORE the label correction below: a
  // resolve that cannot run must not leave the stored fault label
  // changed behind it.
  if (!["shipped", "delivered"].includes(order.status)) {
    throw new Error(
      `This order is ${order.status} — it can no longer be refunded this way.`
    );
  }
  // Morning deep check 2026-11-28: a return used to resolve (and
  // refund) with no proof the item ever came back — the buyer could
  // keep the item AND get the money. A refund needs either a
  // verified return photo from the buyer (kind 'return', recorded
  // in the app) or the team's own attestation that they saw the
  // item come back. This gate runs before the label correction and
  // before any money moves, so a refused resolve leaves nothing
  // changed behind it.
  if (!attested) {
    let proofQuery = supabase
      .from("evidence")
      .select("id")
      .eq("order_id", order.id)
      .eq("user_id", order.buyer_id)
      .eq("kind", "return")
      .eq("verified", true);
    const proofAfter = order.return_opened_at || order.delivered_at;
    if (proofAfter) proofQuery = proofQuery.gte("created_at", proofAfter);
    const { data: returnProof, error: proofError } = await proofQuery.limit(1);
    if (proofError) throw proofError;
    if (!returnProof || returnProof.length === 0) {
      throw new Error(
        "No verified return photo for this order yet — ask the buyer to record one in the Evidence Locker (return photo), or tick that you have seen the item come back yourself."
      );
    }
  }
  // The refund legs are priced from the fault stored on the return
  // when it was opened ("Seller fault: ..." / "Buyer fault: ..."),
  // and the database refuses legs priced for the other fault.
  // Milestone 20 (§12-B, widened) lets the team correct a wrong
  // stored label while the return is still open — but the
  // correction MUST be its own update BEFORE the refund legs are
  // written, because the ledger prices the legs from the stored
  // reason at insert time, and the resolving update comes after
  // the legs. The detail text after the prefix is kept.
  // Night deep check 2026-11-27: the correction used to run BEFORE
  // the double-resolve guard below, so a retry with the wrong fault
  // permanently rewrote the stored label even though the money was
  // already priced for the original fault. It now runs after the
  // guard (see below, before the money moves).
  const storedFault = String(order.return_reason || "").startsWith("Seller fault")
    ? "seller"
    : String(order.return_reason || "").startsWith("Buyer fault")
      ? "buyer"
      : null;
  let labelCorrected = false;
  const correctFaultLabel = async () => {
    if (storedFault !== fault) {
      const detail = String(order.return_reason || "")
        .split(":")
        .slice(1)
        .join(":")
        .trim();
      const corrected =
        (fault === "seller" ? "Seller fault" : "Buyer fault") +
        (detail ? `: ${detail}` : "");
      await updateOrder(orderId, { return_reason: corrected });
      labelCorrected = true;
    }
  };

  const total = Number(order.total) || 0;
  const itemPrice = Number(order.item_price) || 0;
  const shippingFee = (Number(order.shipping_fee) || 0) - (Number(order.handling_fee) || 0); // carrier base; handling stays with PulseMarket (M62)
  const advance = await advanceAlreadyReleased(order.id);
  // Milestone 51: a partial release already paid to the seller
  // comes out of every refund amount below — the same money cannot
  // be paid twice. Seller fault pays the full total less the
  // partial; buyer fault pays the item price less the part of the
  // partial that already ate into it (partial + advance − shipping).
  const partial = await partialAlreadyReleased(order.id);
  const sellerFaultRefund = Math.max(0, total - partial);
  // GIG: carrier pot is PulseMarket's, partial eats item only.
  const buyerFaultRefund = order.gig_direct_pay
    ? Math.max(0, itemPrice - partial)
    : Math.max(0, itemPrice - Math.max(0, partial + advance - shippingFee));
  // Double-resolve guard: the refund must move exactly once. The
  // database refuses a second refund pair too (unique indexes in
  // supabase/milestone-14.sql); this check gives the plain error.
  // BUT a refund row can exist while the order still says the return
  // is open — the money moved, then the status update never landed.
  // Throwing then would leave the order stuck for ever, so just close
  // it out instead of moving money again.
  if (supabase) {
    const { data: existingRefund, error: existingRefundError } = await supabase
      .from("wallet_ledger")
      .select("id, note")
      .eq("order_id", order.id)
      .eq("kind", "refund")
      .eq("bucket", "held")
      .limit(1);
    // Night deep check 2026-12-03: a failed read used to fall
    // through as "no refund yet" — a transient failure then
    // surfaced as "already resolved" from the insert conflict
    // below. Fail closed instead, like advanceAlreadyReleased does.
    if (existingRefundError) throw existingRefundError;
    if (existingRefund && existingRefund.length > 0) {
      if (order.status === "refunded" && order.return_status === "resolved") {
        throw new Error("This return was already resolved — the refund moved once.");
      }
      // (DB-16) If the first resolve wrote the refund but crashed
      // before recording the seller-fault debt, re-record it now —
      // otherwise the advance the seller kept is never owed back.
      // The fault that counts is the one the refund legs were
      // actually priced for — read it from the refund leg's note,
      // not from this call's `fault` argument: a retry with the
      // other fault would otherwise record a debt for a buyer-fault
      // refund (the seller legitimately kept the advance) or skip
      // the debt for a seller-fault one (the seller keeps money the
      // buyer was refunded in full).
      // ORDER MATTERS (milestone-21 §1): the debt must be recorded
      // BEFORE the order flips to refunded — the database refuses
      // a refunded order with an advance and no debt row. If the
      // debt write fails here, the flip below fails loudly with
      // the exact error instead of silently creating money.
      const refundNote = String(existingRefund[0]?.note || "");
      // (M56) L22: when the note carries neither label, the fault is
      // UNKNOWN — guessing from this call's argument could record a
      // debt for a buyer-fault refund (the seller kept the advance
      // legitimately) or skip one for a seller-fault refund (the
      // seller keeps money the buyer was refunded in full). Refund
      // legs written by this code always carry the label, so a
      // missing one means an old or hand-written refund — the team
      // checks it instead of the app guessing.
      let refundWasSellerFault;
      if (/seller fault/i.test(refundNote)) refundWasSellerFault = true;
      else if (/buyer fault/i.test(refundNote)) refundWasSellerFault = false;
      else {
        throw new Error(
          "This refund does not say whose fault the return was — ask the PulseMarket team to check it before resolving the return."
        );
      }
      // Morning deep check 2026-11-28: a held refund leg alone only
      // proves the FIRST leg exists. A half-written pair (held leg
      // only, buyer never paid) used to be closed out as a resolved
      // return here. Verify the buyer's available leg, for the right
      // amount for the fault the refund was actually priced for —
      // seller fault pays the full total, buyer fault pays the item
      // price only — before closing out. Otherwise say plainly that
      // the refund is only half recorded and the team must check it.
      // Night deep check 2026-12-10: the "right amount" was
      // recomputed from today's partial — a partial release that
      // landed after the refund (buyer fault refunds the item price
      // only, so held money is left for a later partial) shrank it
      // below what was actually paid, and every retry threw "only
      // half recorded". The refund pair itself is the proof: the
      // held leg is the amount the refund was priced for, so the
      // available leg must equal it exactly. (The pricing itself is
      // enforced at insert time by the database trigger.)
      const refundHeld = await ledgerMoveAmount(order.id, "refund", "held");
      const refundPaid = await ledgerMoveAmount(order.id, "refund", "available");
      if (refundPaid === null || refundHeld === null) { // Night 2026-12-12: legs are deliberately unequal (advance/partial/fault) — both existing is the proof; equality stuck orders forever.
        throw new Error(
          "This refund is only half recorded — the buyer has not been paid back yet. Ask the PulseMarket team to check it."
        );
      }
      if (refundWasSellerFault && advance > 0) {
        const { data: existingDebt } = await supabase
          .from("wallet_ledger")
          .select("id")
          .eq("order_id", order.id)
          .eq("kind", "debt")
          .limit(1);
        if (!existingDebt || existingDebt.length === 0) {
          try {
            await recordSellerDebt(
              order.id,
              advance,
              `Shipping advance to pay back — seller-fault return, order ${order.code}. Recorded on recovery: the refund moved before the debt did.`
            );
          } catch (debtErr) {
            // Night deep check 2026-11-27: same as refundHeldOrder —
            // a failed debt write must surface its real cause
            // instead of being logged while the flip below fails
            // anyway on the M21 trigger (refunded order with an
            // advance and no debt). The 23505 duplicate means the
            // debt is already recorded.
            if (debtErr?.code !== "23505") throw debtErr;
          }
        }
      }
      const closed = await updateOrder(orderId, {
        status: "refunded",
        return_status: "resolved",
      });
      notifyUser(order.buyer_id, {
        kind: "dispute",
        title: "Return resolved",
        body: `The return for order ${order.code} was resolved.`,
        link: `/order/${order.id}`,
        orderId: order.id,
      });
      notifyUser(order.seller_id, {
        kind: "dispute",
        title: "Return resolved",
        body: `The return for order ${order.code} was resolved.`,
        link: `/order/${order.id}`,
        orderId: order.id,
      });
      // Milestone 20 (APP-14): same reactivation as the main path
      // below — the item comes back to the seller even when this
      // call only closes out an already-moved refund. A failed
      // reactivation is part of the note now, not just a console
      // line — the team has to put the listing back by hand.
      let listingBack = true;
      try {
        listingBack = await reactivateListingAfterRefund(order.listing_id);
      } catch (err) {
        listingBack = false;
        console.error(
          "[PulseMarket] resolve return: could not put listing back to active:",
          err?.message || err
        );
      }
      return {
        order: closed,
        note:
          "This return was already resolved — the refund moved once, so this just closes the order out." +
          (listingBack ? "" : " The listing could not be put back on sale — put it back by hand."),
      };
    }
  }
  // The label correction runs here, AFTER the double-resolve guard
  // above and BEFORE the refund legs below: a retry of an
  // already-moved refund never rewrites the stored fault label,
  // and a fresh resolve still corrects it before the legs are
  // priced from it.
  await correctFaultLabel();
  // Money still sitting in the seller's held bucket for this order:
  // the full total, minus any advance already released and any
  // partial release already paid to the seller.
  const remainingHeld = Math.max(0, total - advance - partial);
  let note;

  if (fault === "seller") {
    const moves = [
      {
        userId: order.seller_id,
        bucket: "held",
        kind: "refund",
        amount: -remainingHeld,
        note: `Refund — seller fault return, order ${order.code}`,
      },
      {
        userId: order.buyer_id,
        bucket: "available",
        kind: "refund",
        // Milestone 20 (D-3 / M-1): the buyer gets the FULL total
        // back, fees included — NOT item + shipping. The shipping
        // advance the seller already received is clawed back
        // separately as a seller debt below, so the books balance.
        // Milestone 51: less any partial release already paid to
        // the seller (sellerFaultRefund above).
        amount: sellerFaultRefund,
        note: `Refund — seller fault return, order ${order.code}`,
      },
    ];
    try {
      await recordLedgerMove(order, moves);
    } catch (err) {
      if (err?.code === "23505") {
        // Night deep check 2026-12-06: a 23505 only proves ONE leg
        // collided — the other call may still be writing the second
        // leg. Verify the buyer's available leg for the right amount
        // before calling it resolved; otherwise the refund is only
        // half recorded and the team must try again. A failed check
        // throws its own (connection) error instead of guessing.
        const paid = await ledgerMoveAmount(order.id, "refund", "available");
        if (paid === null || paid !== sellerFaultRefund) {
          throw new Error(
            "This refund is only half recorded — the other resolve is still writing it. Try again in a moment."
          );
        }
        throw new Error("This return was already resolved — the refund moved once.");
      }
      throw err;
    }
    if (advance > 0) {
      await recordSellerDebt(
        order.id,
        advance,
        `Shipping advance to pay back — seller-fault return, order ${order.code}. The buyer was refunded in full, so the advance the seller already received has to come back.`
      );
    }
    note =
      // Night deep check 2026-11-29: the note used to say "naira"
      // with raw amounts even on a USD/GHS order.
      `Seller fault: the buyer gets ${formatMoney(sellerFaultRefund, order.currency || "NGN")} back (the full total — item price + shipping + fees${partial > 0 ? ", less what was already sent to the seller" : ""}). ` +
      (labelCorrected
        ? `The return was opened under the other fault label, so the label was corrected to seller fault first. `
        : "") +
      (advance > 0
        ? `The seller owes the ${formatMoney(advance, order.currency || "NGN")} shipping advance back — it is recorded as a debt on the seller's wallet until they settle it, and the seller pays the return shipping.`
        : `No shipping advance was ever released, so the seller owes nothing back. The seller pays the return shipping.`);
  } else {
    const moves = [
      {
        userId: order.seller_id,
        bucket: "held",
        kind: "refund",
        amount: -remainingHeld,
        note: `Refund — buyer fault return, order ${order.code}`,
      },
      {
        userId: order.buyer_id,
        bucket: "available",
        kind: "refund",
        // Milestone 51: less any partial release already paid to
        // the seller (buyerFaultRefund above).
        amount: buyerFaultRefund,
        note: `Refund — buyer fault return, order ${order.code}`,
      },
    ];
    const remainingShipping = order.gig_direct_pay ? 0 : Math.max(0, shippingFee - advance - partial); // GIG carrier never goes to seller
    if (remainingShipping > 0) {
      moves.push({
        userId: order.seller_id,
        bucket: "available",
        kind: "release",
        amount: remainingShipping,
        note: `Remaining shipping fee — buyer fault return, order ${order.code}`,
      });
    }
    try {
      await recordLedgerMove(order, moves);
    } catch (err) {
      if (err?.code === "23505") {
        // Night deep check 2026-12-06: same as the seller-fault
        // branch above — verify the buyer's available leg before
        // calling it resolved; a half-written pair says so plainly
        // instead. Night deep check 2026-12-09: the leg written
        // above is buyerFaultRefund (item price less the part of a
        // partial release that already ate into it), NOT the full
        // item price — comparing against itemPrice wrongly called
        // a fully recorded refund "only half recorded" whenever a
        // partial release had pushed past the shipping fee.
        const paid = await ledgerMoveAmount(order.id, "refund", "available");
        if (paid === null || paid !== buyerFaultRefund) {
          throw new Error(
            "This refund is only half recorded — the other resolve is still writing it. Try again in a moment."
          );
        }
        throw new Error("This return was already resolved — the refund moved once.");
      }
      throw err;
    }
    note =
      // Night deep check 2026-11-29: the note used to say "naira"
      // with raw amounts even on a USD/GHS order.
      `Buyer fault: the buyer gets ${formatMoney(buyerFaultRefund, order.currency || "NGN")} back (the item price only${partial > 0 ? ", less what was already sent to the seller" : ""}). ` +
      (labelCorrected
        ? `The return was opened under the other fault label, so the label was corrected to buyer fault first. `
        : "") +
      `The seller keeps the shipping advance${advance > 0 ? ` (${formatMoney(advance, order.currency || "NGN")})` : ""} and the rest of the shipping fee, and the buyer pays the return shipping.`;
  }

  // Record how the return was proven, so the team can audit it
  // later: a verified return photo, or the team's own attestation.
  if (attested) {
    note += " The team confirmed the item came back in person (no return photo on file).";
  }

  const updated = await updateOrder(orderId, {
    status: "refunded",
    return_status: "resolved",
  });
  // Milestone 20 (APP-14): the item comes back to the seller, so
  // the listing goes back to 'active' — a refunded listing used to
  // stay reserved/sold and could never be listed again. Best
  // effort: the refund already moved, so a failed reactivation is
  // logged, never thrown — but it is part of the note now, not
  // just a console line, so the team puts it back by hand.
  // Amounts above match the Milestone 20 SQL (D-3/M-1): seller
  // fault pays the buyer the full total, the advance is clawed
  // back as a seller debt.
  let listingBack = true;
  try {
    listingBack = await reactivateListingAfterRefund(order.listing_id);
  } catch (err) {
    listingBack = false;
    console.error(
      "[PulseMarket] resolve return: could not put listing back to active:",
      err?.message || err
    );
  }
  if (!listingBack) {
    note += " The listing could not be put back on sale — put it back by hand.";
  }
  // Milestone 10: tell both parties the return is resolved.
  notifyUser(order.buyer_id, {
    kind: "dispute",
    title: "Return resolved",
    body: `The return for order ${order.code} was resolved (${fault} fault).`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  notifyUser(order.seller_id, {
    kind: "dispute",
    title: "Return resolved",
    body: `The return for order ${order.code} was resolved (${fault} fault).`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  return { order: updated, note };
}

// Morning deep check 2026-11-28 (SQL review M2): an opened return
// had NO "reject" exit — a bogus return (buyer changed their mind
// after opening it, or the claim does not hold up) could only be
// resolved with a refund, or left open forever with the money
// frozen. Rejecting is terminal: the order carries on as if the
// return never happened (release and the 48h auto-release are
// unblocked again), and the buyer's recourse if something is still
// wrong is a dispute. No money moves here.
// NOTE: the database transition opened -> rejected is added by
// supabase/milestone-24.sql — until that file has been run, the
// trigger refuses this update and the team sees its plain error.
// Buyer withdraws their own open return (milestone-83): before
// this, a mistaken return froze the held money until the team
// acted. Server refuses once any refund leg exists.
export async function withdrawReturn(orderId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  const { order, failed } = await readOrderChecked(orderId);
  if (failed) throw new Error("Could not check this order — try again.");
  if (!order || order.buyer_id !== user.id) throw new Error("Only the buyer can withdraw their return.");
  if (order.return_status !== "opened" || order.frozen) throw new Error("This return cannot be withdrawn now — ask the PulseMarket team.");
  try {
    return await updateOrder(orderId, { return_status: "withdrawn" });
  } catch (err) {
    if (/Unknown return status/.test(err?.message || "")) {
      throw new Error("Withdrawing a return is not switched on yet — ask the PulseMarket team to close it for now.");
    }
    throw err;
  }
}

export async function rejectReturn(orderId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user) throw new Error("Sign in first.");
  if (!isOwnerEmail(user.email)) {
    throw new Error("Only the PulseMarket team can reject a return.");
  }
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  if (order.frozen) {
    throw new Error("This order is frozen — a dispute is open. The PulseMarket team resolves it first.");
  }
  if (order.return_status !== "opened") {
    throw new Error("There is no open return for this order.");
  }
  // Night check 2026-12-18: if refund/release legs already moved
  // (resolve crashed after writing them), rejecting strands the
  // order with no exit — finish the resolve close-out instead.
  const { data: movedLegs, error: legsError } = await supabase
    .from("wallet_ledger").select("id").eq("order_id", order.id)
    .in("kind", ["refund", "release"]).limit(1);
  if (legsError) throw new Error("Could not check this order's money — check your connection and try again.");
  if (movedLegs?.length) throw new Error("Money already moved on this return — finish Resolve return instead of rejecting it.");
  // Night deep check 2026-12-21: CAS on still-opened — a resolve
  // landing between the leg check and this write stranded a paid
  // refund (rejected is terminal). SQL mirror in draft M86.
  const { data: updated, error: rejectError } = await supabase
    .from("orders")
    .update({ return_status: "rejected", updated_at: new Date().toISOString() })
    .eq("id", orderId).eq("return_status", "opened")
    .select().maybeSingle();
  if (rejectError) throw rejectError;
  if (!updated) throw new Error("This return just changed — refresh and check its state before rejecting.");
  notifyUser(order.buyer_id, {
    kind: "dispute",
    title: "Return rejected",
    body: `The return for order ${order.code} was rejected — the order carries on as normal. If something is still wrong with the item, report a problem from the order page.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  notifyUser(order.seller_id, {
    kind: "dispute",
    title: "Return rejected",
    body: `The return for order ${order.code} was rejected — the order carries on as normal.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  return {
    order: updated,
    note: "Return rejected — the order carries on as normal. The buyer can still report a problem if something is wrong.",
  };
}

// Listing reactivation after a refund (APP-14). A status-only
// update through the listings table: no ownership check applies to
// a status move, and the listing-status trigger allows
// reserved -> active, so the team (the only caller of
// resolveReturn) can put the item back on sale.
// Morning deep check 2026-12-10: the blind update used to flip ANY
// status to 'active' with no read first, and a failed flip was
// only a console.error the team never saw. Read first: only
// 'reserved' / 'sold' go back on sale, an already-'active' listing
// is done (not an error), and anything else is a failure the
// caller reports. Returns true when the listing is live (or
// already was), false when it could not be put back.
async function reactivateListingAfterRefund(listingId) {
  if (!supabase || !listingId) return false;
  const { data: listing, error: readError } = await supabase
    .from("listings")
    .select("id, status")
    .eq("id", listingId)
    .maybeSingle();
  if (readError) throw readError;
  if (!listing) return false;
  if (listing.status === "active") return true;
  if (!["reserved", "sold"].includes(listing.status)) return false;
  const { error } = await supabase
    .from("listings")
    .update({ status: "active" })
    .eq("id", listingId);
  if (error) throw error;
  return true;
}

// Record that a seller owes money back (a negative 'available' entry).
// Used by resolveReturn for a seller-fault return, and by the team when
// a seller owes return shipping + advance and does not settle. The
// coordinator wires the "cannot list / cannot withdraw until cleared"
// gates — this helper only records the debt.
export async function recordSellerDebt(orderId, amount, note) {
  if (!supabase) throw new Error("Supabase is not configured.");
  // Only the PulseMarket team records a seller debt. Without this
  // check any order participant could call this helper directly and
  // write an arbitrary debt against the seller — the database only
  // checks that the debt belongs to the seller and is negative.
  const user = await currentUser();
  if (!user || !isOwnerEmail(user.email)) {
    throw new Error("Only the PulseMarket team can record a seller debt.");
  }
  const { order, failed: orderReadFailed } = await readOrderChecked(orderId);
  if (orderReadFailed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  const owed = Math.max(0, Math.round(Number(amount) || 0));
  if (owed <= 0) return null;
  // Milestone 20 (APP-17): one debt per order — return the existing
  // debt row when one is already recorded for this order, instead of
  // inserting a second one. The unique index in the Milestone 20 SQL
  // is the backstop; this is the app-side check, and the 23505 catch
  // below covers a debt recorded between the check and the insert
  // (double-tap / retry from another device).
  const { data: existingDebt } = await supabase
    .from("wallet_ledger")
    .select("*")
    .eq("order_id", order.id)
    .eq("kind", "debt")
    .limit(1)
    .maybeSingle();
  if (existingDebt) return existingDebt;
  const { data, error } = await supabase
    .from("wallet_ledger")
    .insert({
      order_id: order.id,
      user_id: order.seller_id,
      bucket: "available",
      kind: "debt",
      amount: -owed,
      // Night deep check 2026-11-29: same currency fix as
      // recordLedgerMove above — a debt with no currency reads as
      // NGN in the per-currency wallet sums.
      currency: order.currency || "NGN",
      note: note || `Seller debt for order ${order.code}`,
      // Milestone 22: the team records the debt, so the team is the
      // actor — the old code blamed the buyer (see recordLedgerMove).
      created_by: user.id,
    })
    .select()
    .single();
  if (error) {
    if (error.code === "23505") {
      const { data: raced } = await supabase
        .from("wallet_ledger")
        .select("*")
        .eq("order_id", order.id)
        .eq("kind", "debt")
        .limit(1)
        .maybeSingle();
      if (raced) return raced;
    }
    throw error;
  }
  return data;
}

// Team records a cash repayment. Amount is capped app-side at what
// is still owed (gate math); draft M81 caps it server-side and lets
// it credit 'available' only up to the negative hole, so a seller
// who already paid cash is not charged again from future earnings.
export async function recordSellerRepayment(orderId, amount) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user || !isOwnerEmail(user.email)) throw new Error("Only the PulseMarket team can record a repayment.");
  const { order, failed } = await readOrderChecked(orderId);
  if (failed) throw new Error("Could not check this order — check your connection and try again.");
  if (!order) throw new Error("Order not found.");
  const owedByCur = await sellerDebtByCurrency(order.seller_id);
  const owed = owedByCur[order.currency || "NGN"] || 0;
  const amt = Math.floor(Number(amount) || 0);
  if (!Number.isInteger(Number(amount)) || amt <= 0 || amt > owed) throw new Error(`Enter a whole amount between 1 and ${owed} — that is what is still owed in total. Record each order's repayment on its own order.`);
  const { data: recent, error: recentError } = await supabase.from("wallet_ledger")
    .select("id, created_at").eq("order_id", order.id).eq("kind", "repayment").eq("amount", amt)
    .gte("created_at", new Date(Date.now() - 10 * 60 * 1000).toISOString()).limit(1);
  if (recentError) throw new Error("Could not check recent repayments — try again.");
  if ((recent || []).length) throw new Error("An identical repayment was just recorded for this order — check the balance before recording it again.");
  const { data, error } = await supabase.from("wallet_ledger").insert({
    order_id: order.id, user_id: order.seller_id, bucket: "available",
    kind: "repayment", amount: amt, currency: order.currency || "NGN",
    note: `Seller repayment for order ${order.code}`, created_by: user.id,
  }).select().single();
  if (error) throw new Error(error.message || "Could not record the repayment.");
  return data;
}

// True when the seller still owes money (unsettled 'debt' entries,
// minus any 'repayment' entries). The coordinator gates listing and
// withdrawals on this.
export async function hasSellerDebt(sellerId) {
  const byCurrency = await sellerDebtByCurrency(sellerId);
  return Object.keys(byCurrency).length > 0;
}

// Night deep check 2026-11-29: debt is PER CURRENCY. The old code
// summed every debt/repayment row into one ₦ number, so a $50 debt
// and a ₦5,000 debt read as "₦5,050 owed". Returns { NGN: 5000,
// USD: 50 } (only currencies with a positive balance). Throws on a
// failed read — a gate that cannot read the debt must refuse, never
// report "no debt".
export async function sellerDebtByCurrency(sellerId) {
  if (!supabase || !sellerId) throw new Error("Enter the seller's user ID first.");
  // Morning deep check 2026-11-28: the old read had no limit, so
  // PostgREST silently stopped at its 1000-row default and a
  // seller's debt was undercounted past 1000 rows. Page through
  // every debt/repayment row (same pattern as getBalancesChecked).
  const byCurrency = {};
  const availableByCurrency = {};
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("wallet_ledger")
      .select("kind, amount, currency, bucket")
      .eq("user_id", sellerId)
      // Night deep check 2026-12-03: paging with no order at all
      // — past 1000 debt/repayment rows, rows could be missed or
      // double-counted and the debt gate read wrong. Same tiebreak
      // as getBalancesChecked.
      .order("created_at")
      .order("id")
      .range(from, from + PAGE - 1);
    if (error) throw error;
    for (const row of data || []) {
      const cur = row.currency || "NGN";
      if (row.kind === "debt") byCurrency[cur] = (byCurrency[cur] || 0) + Math.abs(Number(row.amount) || 0);
      if (row.kind === "repayment") byCurrency[cur] = (byCurrency[cur] || 0) - (Number(row.amount) || 0);
      if (row.bucket === "available") availableByCurrency[cur] = (availableByCurrency[cur] || 0) + (Number(row.amount) || 0);
    }
    if (!data || data.length < PAGE) break;
  }
  // Morning check 2026-12-19: the debt row already subtracts from
  // available, and the advance credited it first. Advance never
  // withdrawn (available 0) or later earnings covering it means
  // nothing is still owed — the old gate blocked that seller
  // forever and cash repayment charged them twice. Owed is the
  // smaller of outstanding debt and the negative available hole.
  for (const cur of Object.keys(byCurrency)) {
    byCurrency[cur] = Math.min(byCurrency[cur], Math.max(0, -(availableByCurrency[cur] || 0)));
    if (!(byCurrency[cur] > 0)) delete byCurrency[cur];
  }
  return byCurrency;
}

// One plain-English debt line per currency, e.g. "₦5,000 + $50".
export function formatDebtByCurrency(byCurrency) {
  const entries = Object.entries(byCurrency || {}).sort(([a], [b]) =>
    a === "NGN" ? -1 : b === "NGN" ? 1 : a.localeCompare(b)
  );
  return entries.map(([cur, amt]) => formatMoney(amt, cur)).join(" + ");
}

// Night deep check 2026-11-28 (M2): sellerDebtAmount() returns 0 on a
// read error AND for a seller id that has no ledger rows at all, so the
// Admin "no debt" message also appeared for a typo'd id or a failed
// read — right before a manual cash payout. This strict version throws
// on a read error and reports whether the seller has any verification
// record, so the Admin page can tell "no debt" apart from "not found".
// The Sell gate keeps using sellerDebtAmount (a network blip must not
// block an honest seller from listing); the payout check must fail
// closed instead.
export async function checkSellerDebtForPayout(sellerId) {
  if (!supabase || !sellerId) throw new Error("Enter the seller's user ID first.");
  const { data: vrow, error: verror } = await supabase
    .from("verifications")
    .select("user_id")
    .eq("user_id", sellerId)
    .maybeSingle();
  if (verror) throw verror;
  // Night deep check 2026-11-29: per currency — the old single
  // number added dollars to naira, so the team could pay out
  // against a wrong "₦" total.
  const byCurrency = await sellerDebtByCurrency(sellerId);
  return { byCurrency, sellerFound: Boolean(vrow) };
}

// Debt gate — WIRED since Milestone 19 (the old "ready to wire,
// not yet wired" comment was stale). Call sites:
//   1. Sell.jsx, before createListingRow(): a seller who still owes
//      money from an earlier order must not list a new item until
//      the team settles the debt.
//      `await assertSellerClearOfDebt(user.id);`
//   2. The manual withdrawal step (Wallet.jsx): withdrawals are paid
//      by hand by the team, so there is no in-app withdraw function
//      to gate — the team checks checkSellerDebtForPayout() (Admin.jsx
//      debt check) before paying any withdrawal, and holds the payout
//      while debt is outstanding.
//   The wallet math already nets debt: a debt row is a negative
//   'available' entry, so getBalancesChecked() already subtracts what is
//   owed — a seller cannot withdraw more than the net available
//   balance. What the gate adds is stopping NEW earnings while a
//   debt is unpaid, not fixing a double-spend.
export async function sellerDebtGate(sellerId) {
  const byCurrency = await sellerDebtByCurrency(sellerId);
  return { hasDebt: Object.keys(byCurrency).length > 0, byCurrency };
}

export async function assertSellerClearOfDebt(sellerId) {
  const { hasDebt, byCurrency } = await sellerDebtGate(sellerId);
  if (hasDebt) {
    throw new Error(
      `You owe ${formatDebtByCurrency(byCurrency)} back to PulseMarket from an earlier order — settle it with the PulseMarket team first, then list again.`
    );
  }
  return true;
}

// Audit run-2 (M69) — team shipping-proof queue: shipped orders with
// complete proof, no approval yet, advance not released.
export async function fetchShippingProofQueue() {
  if (!supabase) throw new Error("Supabase is not configured.");
  const user = await currentUser();
  if (!user || !isOwnerEmail(user.email)) throw new Error("This page is not available.");
  const { data, error } = await supabase
    .from("orders").select("*")
    .in("status", ["shipped", "delivered"])
    .not("waybill_number", "is", null)
    .not("receipt_photo", "is", null)
    .is("shipping_proof_approved_at", null)
    .eq("shipping_advance_released", false)
    .eq("gig_direct_pay", false) // night check 2026-12-26: GIG orders never earn the 50% advance
    .eq("frozen", false)
    .order("shipping_proof_at", { ascending: true })
    .limit(200);
  if (error) throw error;
  return data || [];
}

export async function approveShippingProof(orderId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("approve_shipping_proof", { p_order_id: orderId });
  if (error) throw error;
  return true;
}
