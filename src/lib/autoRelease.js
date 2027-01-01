// Milestone 10 — App-side 48h auto-release.
//
// HOW THIS RUNS (coordinator wiring): call runAutoReleaseCheck() on
// app open, AFTER sign-in — e.g. once in App.jsx when the user becomes
// available. Held money then releases even without pg_cron, because
// the check runs on the buyer's / seller's own device whenever they
// open the app. The SQL function auto_release_overdue_orders()
// (supabase/milestone-10.sql) is the server-side path for the same
// release, for when pg_cron is enabled — the two must never both be
// relied on blindly: each guards against double-release (this file by
// re-reading the order through releaseOrder, which (Milestone 17)
// refuses any order that is not 'delivered'; the SQL function by checking
// for an existing 'release' ledger entry). If pg_cron is live, this
// check is a harmless backup — it finds nothing due, because the
// server already released it.
//
// SYSTEM CALLER — read this: releaseOrder(orderId, user) in
// src/lib/orders.js only allows the BUYER of the order or the
// PulseMarket team (user.email === 'pulsemarketsupport@gmail.com').
// The timed release is the team acting, not the buyer, so this file
// calls releaseOrder() with a minimal system caller carrying the
// owner email: { email: OWNER_EMAIL }. No id is passed (there is no
// real signed-in user behind a timed release), and no password, key
// or session is involved — the database writes still happen under the
// signed-in user's own session and RLS, which allow any order
// participant to update the order and write its ledger rows. The
// handoff gate inside releaseOrder() still applies: a meet-in-person
// order whose handoff is incomplete is NOT released by this check —
// it is skipped and retried on the next app open.
//
// SKIPPED, NEVER RELEASED by this check:
//   - cash orders (settled face to face — no held money);
//   - orders with an open return (return_status 'opened') — the
//     PulseMarket team resolves the return first;
//   - orders whose delivered_at is less than 48 hours ago;
//   - orders that are not 'delivered' at all.
import { supabase } from "./supabase";
import { cancelOrder, fetchMyOrders, releaseOrder } from "./orders";
import { logSecurityEvent } from "./handoff";
import { OWNER_EMAIL } from "./payments";

export const AUTO_RELEASE_HOURS = 48;

// The system caller for releaseOrder(): the PulseMarket team, not a
// real user. releaseOrder() accepts it because its email matches the
// owner email (see the header note).
const SYSTEM_CALLER = { email: OWNER_EMAIL };

// Night deep check 2026-11-28: the 48h check used to compare the
// server-written delivered_at against Date.now() — the phone's own
// clock. A seller who set their clock >48h ahead and opened the
// app could release themselves early, before the buyer had 48h to
// inspect or raise an issue. The money-moving paths below now use
// server time (pm_server_now(), supabase/milestone-26.sql) only.
// Morning deep check 2026-11-30: when the server clock cannot be
// read, both sweeps STOP instead of falling back to the device
// clock. The countdown display (autoReleaseDue with no second
// argument) still uses the device clock — display only, no money.
async function fetchServerNowMs() {
  try {
    const { data, error } = await supabase.rpc("pm_server_now");
    if (error || !data) return null;
    const ms = new Date(data).getTime();
    return Number.isNaN(ms) ? null : ms;
  } catch {
    return null;
  }
}

// Pure helper: is this order due for auto-release, and how long is
// left? Used by the Notifications page countdown and by
// runAutoReleaseCheck(). Never touches the network.
//   { due: boolean, hoursLeft: number | null }
// hoursLeft is the whole hours remaining until the 48h mark (null
// when delivered_at is missing). Cash orders are never due — there
// is no held money to release.
// Pass nowMs to check against server time (the money path does);
// with no second argument the device clock is used (display only).
export function autoReleaseDue(order, nowMs = Date.now()) {
  if (!order || order.status !== "delivered") {
    return { due: false, hoursLeft: null };
  }
  if (order.payment_method === "cash") {
    return { due: false, hoursLeft: null };
  }
  if (!order.delivered_at) {
    return { due: false, hoursLeft: null };
  }
  // Night deep check 2026-12-12: a rejected return must restart
  // the buyer's 48h window (return_rejected_at, milestone-57) —
  // otherwise money auto-released before they could dispute.
  const baseAt = Math.max(
    new Date(order.delivered_at).getTime(),
    order.return_rejected_at ? new Date(order.return_rejected_at).getTime() || 0 : 0
  );
  const deliveredAt = baseAt;
  if (Number.isNaN(deliveredAt)) {
    return { due: false, hoursLeft: null };
  }
  const elapsedMs = nowMs - deliveredAt;
  const totalMs = AUTO_RELEASE_HOURS * 60 * 60 * 1000;
  const remainingMs = totalMs - elapsedMs;
  return {
    due: remainingMs <= 0,
    hoursLeft: Math.max(0, Math.ceil(remainingMs / (60 * 60 * 1000))),
  };
}

// Release every due order the signed-in user is part of. `user` is the
// signed-in user object ({ id, ... }) — pass it when the caller has
// it, otherwise it is read from the session. Returns
//   { released: [orderCode, ...], skipped: [{ code, reason }, ...] }
// and never throws: a per-order failure (handoff incomplete, already
// released by the server, tables not switched on yet) is recorded in
// `skipped` and the rest still run.
export async function runAutoReleaseCheck(user) {
  const result = { released: [], skipped: [] };
  if (!supabase) return result;
  let currentUser = user || null;
  if (!currentUser) {
    const { data, error } = await supabase.auth.getUser();
    if (error || !data?.user) return result;
    currentUser = data.user;
  }
  if (!currentUser?.id) return result;

  // Loop every page of the user's orders (fetchMyOrders pages at
  // 200 rows with a { before } cursor + hasMore) instead of only
  // seeing the newest 200 — a delivered order past page 1 used to
  // never auto-release. Capped at 50 pages so a broken cursor can
  // never loop for ever.
  let orders = [];
  try {
    let before = null;
    const seenIds = new Set();
    for (let page = 0; page < 50; page++) {
      const rows = await fetchMyOrders(
        currentUser.id,
        before ? { before } : {}
      );
      // Night deep check 2026-11-29: fetchMyOrders uses `lte` on
      // the cursor, so the last row of the previous page comes back
      // again — dedupe by id, or a delivered order would be released
      // twice (second attempt fails, but it is logged as a skip and
      // wastes a money call). A page of only duplicates means the
      // cursor cannot advance: stop instead of paging 50 times.
      const fresh = (rows || []).filter((r) => {
        if (seenIds.has(r.id)) return false;
        seenIds.add(r.id);
        return true;
      });
      orders = orders.concat(fresh);
      if (rows?.hasMore !== true || rows.length === 0 || fresh.length === 0) break;
      const lastRow = rows[rows.length - 1];
      before = lastRow ? { created_at: lastRow.created_at, id: lastRow.id } : null; // night 2026-12-28 composite cursor
      if (!before?.created_at) break;
    }
  } catch (err) {
    console.error("[PulseMarket] auto-release check:", err?.message || err);
    return result;
  }

  // Server time for the due check (see fetchServerNowMs above):
  // the 48h window must not be measured on the phone's clock.
  // Morning deep check 2026-11-30: when the server clock cannot
  // be read, STOP — the old code fell back to the phone's clock,
  // and a seller who set their clock ahead could release
  // themselves early. The next hourly run retries; the money is
  // safer waiting.
  const serverNowMs = await fetchServerNowMs();
  if (serverNowMs === null) {
    console.error("[PulseMarket] auto-release check: server time unavailable — skipping this run.");
    return result;
  }

  for (const order of orders || []) {
    if (order.status !== "delivered") continue;
    if (order.payment_method === "cash") {
      result.skipped.push({
        code: order.code,
        reason: "Cash order — no held money to release.",
      });
      continue;
    }
    if (order.return_status === "opened") {
      result.skipped.push({
        code: order.code,
        reason: "A return is open — the PulseMarket team resolves it first.",
      });
      continue;
    }
    // Milestone 12: a frozen order (open dispute) never auto-releases.
    // `frozen` is undefined until supabase/milestone-12.sql is run,
    // which is safely falsy.
    if (order.frozen) {
      result.skipped.push({
        code: order.code,
        reason: "This order is frozen — a dispute is open.",
      });
      continue;
    }
    if (!autoReleaseDue(order, serverNowMs).due) continue;
    // Night deep check 2026-12-22: a resolved refund_return /
    // release_part / other dispute blocks release in the DB (M86) —
    // do not retry hourly in silence; flag it for the team instead.
    if (supabase) {
      // 2026-12-31: null resolved_at sorts first on DESC — filter
      // null outcomes, sort by coalesce(resolved_at, created_at).
      // 2027-01-01: server-side newest first, one row — the old
      // unordered limit-20 could miss the real latest outcome.
      const { data: disputeRows, error: disputeErr } = await supabase.from("disputes")
        .select("resolution_outcome, resolved_at, created_at").eq("order_id", order.id).eq("status", "resolved")
        .not("resolution_outcome", "is", null)
        .order("resolved_at", { ascending: false, nullsFirst: false })
        .order("created_at", { ascending: false })
        .limit(1);
      const lastDispute = (disputeRows || [])[0] || null;
      if (disputeErr) {
        // Night deep check 2026-12-25: fail closed — an unreadable
        // dispute outcome must never look like "no dispute".
        result.skipped.push({ code: order.code, reason: "Could not check the dispute outcome — auto-release skipped this time." });
        continue;
      }
      if (["refund_return", "release_part", "other"].includes(lastDispute?.resolution_outcome)) {
        result.skipped.push({ code: order.code, reason: `Dispute resolved as ${lastDispute.resolution_outcome} — team must finish the money by hand, auto-release will not.` });
        continue;
      }
    }
    try {
      await releaseOrder(order.id, SYSTEM_CALLER);
      result.released.push(order.code);
      // No notification here: releaseOrder's finishRelease already
      // tells both parties. Notifying again used to send every
      // auto-release twice (4 "Money released" rows per order).
    } catch (err) {
      result.skipped.push({
        code: order.code,
        reason: err?.message || "Release failed.",
      });
    }
  }
  return result;
}

// Milestone 20 (D-4): reservation expiry, app-side — cancel every
// 'reserved' order older than 48h and free the listing, so a buyer
// who ghosts after reserving can no longer brick the listing until
// someone cancels by hand. There is no pg_cron, so this sweep runs
// on sign-in and hourly next to runAutoReleaseCheck (see App.jsx).
//
// This is safe to run as the signed-in user: cancelOrder() lets the
// buyer or the seller cancel from 'reserved' (the seller only while
// still reserved) and puts the listing back to 'active', and a
// reserved order holds no money, so no ledger move is needed.
// A frozen order is skipped, never cancelled. Returns
//   { cancelled: [orderCode, ...], skipped: [{ code, reason }, ...] }
// and never throws: a per-order failure is recorded and the rest
// still run. Both parties are told: cancelOrder() notifies the
// OTHER side, and the sweep notifies the signed-in user too.
export const RESERVATION_EXPIRY_HOURS = 48;

export async function runReservationExpirySweep(user) {
  const result = { cancelled: [], skipped: [] };
  if (!supabase) return result;
  let currentUser = user || null;
  if (!currentUser) {
    const { data, error } = await supabase.auth.getUser();
    if (error || !data?.user) return result;
    currentUser = data.user;
  }
  if (!currentUser?.id) return result;

  // Same paging as runAutoReleaseCheck above: every page of the
  // user's orders, capped at 50 pages so a broken cursor can never
  // loop for ever.
  let orders = [];
  try {
    let before = null;
    const seenIds = new Set();
    for (let page = 0; page < 50; page++) {
      const rows = await fetchMyOrders(
        currentUser.id,
        before ? { before } : {}
      );
      // Same dedupe as runAutoReleaseCheck above: the `lte` cursor
      // returns the boundary row again, and a cancelled order must
      // not be cancelled twice.
      const fresh = (rows || []).filter((r) => {
        if (seenIds.has(r.id)) return false;
        seenIds.add(r.id);
        return true;
      });
      orders = orders.concat(fresh);
      if (rows?.hasMore !== true || rows.length === 0 || fresh.length === 0) break;
      const lastRow = rows[rows.length - 1];
      before = lastRow ? { created_at: lastRow.created_at, id: lastRow.id } : null; // night 2026-12-28 composite cursor
      if (!before?.created_at) break;
    }
  } catch (err) {
    console.error("[PulseMarket] reservation expiry sweep:", err?.message || err);
    return result;
  }

  // Server time for the cutoff (see fetchServerNowMs above): the
  // expiry window must not be measured on the phone's clock.
  // Morning deep check 2026-11-30: same fail-closed rule as the
  // release check above — a fast clock used to cancel the other
  // party's reserved order early, and the sweep has no server-side
  // backstop.
  const serverNowMs = await fetchServerNowMs();
  if (serverNowMs === null) {
    console.error("[PulseMarket] reservation sweep: server time unavailable — skipping this run.");
    return result;
  }
  // Morning deep check 2026-12-02: cash orders get a LONGER window
  // (7 days, not 48 hours) — cash has no transfer to wait for, so a
  // meetup planned 3 days out is a plan, not a ghosted payment, and
  // cancelling it called the buyer unpaid. The per-order window
  // below keeps the sweep's job (freeing listings from ghosted
  // reservations) without killing legit cash meetups.
  const CASH_EXPIRY_HOURS = 7 * 24;
  for (const order of orders || []) {
    if (order.status !== "reserved") continue;
    if (!order.created_at) continue;
    const isCash = order.payment_method === "cash";
    const windowMs = (isCash ? CASH_EXPIRY_HOURS : RESERVATION_EXPIRY_HOURS) * 60 * 60 * 1000;
    if (new Date(order.created_at).getTime() > serverNowMs - windowMs) continue;
    // Night check 2026-12-26: a reserved shipping order still at
    // shipping_fee=0 is waiting for the TEAM to price the carrier
    // fee — the buyer cannot pay the exact total yet, so the 48h
    // clock must not cancel them for our delay.
    if (order.delivery_method === "shipping" && !isCash
        && !(Number(order.shipping_fee) > 0)) continue;
    if (order.frozen) {
      result.skipped.push({
        code: order.code,
        reason: "This order is frozen — a dispute is open.",
      });
      continue;
    }
    try {
      await cancelOrder(order.id, currentUser, { logReservedCancel: false });
      // Milestone 22: a buyer can transfer the money off-app and
      // never tap "I have transferred", so a sweep-cancelled
      // 'reserved' order may already be paid for. Unlike cancelOrder
      // on a 'paid' order (which logs paid_order_cancelled), nothing
      // used to be logged here — the team had no prompt to check
      // whether a transfer arrived before treating it as unpaid.
      // Best effort: a logging failure must not undo the cancel.
      await logSecurityEvent(
        order.id,
        currentUser.id,
        "reserved_order_expired",
        isCash
          ? `Reserved order ${order.code} expired after 7 days without the meetup happening and was cancelled.`
          : `Reserved order ${order.code} expired after 48 hours without payment and was cancelled. Check whether the buyer transferred off-app before treating it as unpaid.`
      );
      // Night deep check 2026-12-06: no runner notice here —
      // cancelOrder above already tells BOTH parties (buyer and
      // seller) the order was cancelled, so notifying the runner
      // (whoever's tab ran the sweep) told them a second time.
      result.cancelled.push(order.code);
    } catch (err) {
      result.skipped.push({
        code: order.code,
        reason: err?.message || "Cancel failed.",
      });
    }
  }
  return result;
}
