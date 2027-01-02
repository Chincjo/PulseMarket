// Milestone 6 — Order detail (route /order/:id, added by the
// coordinator). Shows the order code (the bank-transfer reference),
// the full fee breakdown, manual-escrow payment instructions, the
// status timeline, and the actions each role may take at each status.
import { useCallback, useEffect, useRef, useState } from "react";
import { Link, useParams } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { autoReleaseDue } from "../lib/autoRelease";
import { handoffComplete } from "../lib/handoff";
import { displaySellerLabel, fetchListing } from "../lib/listings";
import { fetchEvidenceForOrderChecked } from "../lib/evidence";
import {
  cancelOrder,
  confirmDelivery,
  confirmReceipt,
  fetchLatestDisputeOutcomeChecked,
  fetchOrderChecked,
  markPaid,
  partialReleased,
  releaseOrder,
  shippingAdvanceReleased,
} from "../lib/orders";
import {
  OWNER_EMAIL,
  PULSEMARKET_BANK,
  bankDetailsFor,
  isOwnerEmail,
} from "../lib/payments";
import { useAuth } from "../lib/auth";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";
import RatingForm from "../components/RatingForm";
import DealRoom from "../components/DealRoom";
import MoneyJourney from "../components/MoneyJourney";
import { WeightBreakdown } from "../components/ParcelWeightField";


function copyText(text, done) {
  if (navigator.clipboard?.writeText) {
    navigator.clipboard.writeText(text).then(() => done(true)).catch(() => done(false)); // 2026-12-29: resolved undefined read as failure
  } else {
    done(false);
  }
}

// Morning deep check 2026-12-08: a read with a ~15s ceiling —
// money actions in run() below used to await with no ceiling, so
// a hung connection left the button on its busy label and the
// busyRef guard held until reload, and the user could not tell
// whether the money had moved. The timer is cleared once the
// action settles either way.
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

export default function OrderDetail() {
  const { id } = useParams();
  const { user } = useAuth();
  const [order, setOrder] = useState(null);
  const [listing, setListing] = useState(null);
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState("");
  const [notice, setNotice] = useState("");
  const [error, setError] = useState("");
  const [copied, setCopied] = useState("");
  // Whether the buyer has a verified unboxing video for this order
  // (see the Confirm delivery button below).
  const [hasVerifiedUnboxing, setHasVerifiedUnboxing] = useState(false);
  // Whether the evidence read itself failed — a failed read is not
  // "no video": the old code treated it as one and left the buyer
  // stuck with a disabled button, no error and no retry.
  const [evidenceFailed, setEvidenceFailed] = useState(false);
  // Morning deep check 2026-12-01 (M5): a failed order fetch is
  // not "Order not found" — a network blip used to show that.
  const [loadFailed, setLoadFailed] = useState(false);
  // Night deep check 2026-12-09: the delivery PIN the buyer types
  // to confirm a shipped order (confirmDelivery requires it now —
  // the button used to confirm with no PIN at all).
  const [pinInput, setPinInput] = useState("");
  // Latest resolved dispute outcome (null = none / could not check).
  // release_part / other / refund_return stop auto-release in the DB,
  // so the 48h countdown and Release button must not show for them.
  const [disputeOutcome, setDisputeOutcome] = useState(null);
  // A failed outcome read is not "no dispute": Release stays hidden
  // until the outcome is known (manual-finish money is team-only).
  const [disputeOutcomeFailed, setDisputeOutcomeFailed] = useState(false);
  // Night deep check 2026-12-09: the amount that actually arrived
  // in the bank transfer + its reference, which the team enters
  // before confirming receipt (confirmReceipt refuses a shortfall).
  const [receivedAmount, setReceivedAmount] = useState("");
  const [transferRef, setTransferRef] = useState("");
  // Morning deep check 2026-12-04: ~15s ceiling (ChatThread's
  // pattern) — a hung fetch used to sit on "Loading order…" for
  // ever. Armed only for the first load and the retry tap, never for
  // silent re-reads after a money action (those must not flip a
  // loaded order to the retry screen). load() clears the timer when
  // it settles; a late fetch still heals the page (load() resets
  // loadFailed once the order lands).
  const loadTimerRef = useRef(null);
  function armLoadTimer() {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      setLoadFailed(true);
      setLoading(false);
    }, 15000);
  }
  // Entry guard for run(): `busy` is only a disabled prop AFTER a
  // re-render, so two taps in the same tick both fired.
  const busyRef = useRef("");
  const releaseGuardRef = useRef(false); // sync guard for release pre-check await
  // 2026-12-27: generation token keyed by order id + user — a slow
  // load for the previous order/account must never paint over the
  // current one (PIN/notice/error reset on id change below).
  const loadGenRef = useRef(0);
  const loadKeyRef = useRef("");
  const loadKey = `${id}:${user?.id || ""}`;
  const [seenLoadKey, setSeenLoadKey] = useState(loadKey);
  if (loadKey !== seenLoadKey) { // reset per-order inputs on id/user change
    setSeenLoadKey(loadKey);
    setPinInput(""); setNotice(""); setError(""); setCopied("");
    setReceivedAmount(""); setTransferRef(""); setDisputeOutcome(null); setDisputeOutcomeFailed(false);
    // Morning 2026-12-31: the previous order stayed on screen, fully
    // actionable, under the new URL until the new one loaded.
    setOrder(null); setListing(null); setHasVerifiedUnboxing(false);
    setEvidenceFailed(false); setLoadFailed(false); setLoading(true);
  }

  const isBuyer = user && order && order.buyer_id === user.id;
  const isSeller = user && order && order.seller_id === user.id;
  const isOwner = isOwnerEmail(user?.email);
  // A shipping order cannot be confirmed delivered without the
  // buyer's verified unboxing video (lib rule in orders.js) —
  // meet-in-person orders are gated by the handoff instead.
  const unboxingMissing =
    order?.delivery_method === "shipping" &&
    ["held", "shipped"].includes(order.status) &&
    !hasVerifiedUnboxing &&
    !evidenceFailed;

  const load = useCallback(async (silent = false) => {
    const gen = ++loadGenRef.current;
    const key = `${id}:${user?.id || ""}`;
    loadKeyRef.current = key;
    const stale = () => gen !== loadGenRef.current || loadKeyRef.current !== key;
    // load() never sets loading true itself: loading starts true
    // for a first load, a retry sets it from the tap, and a
    // re-read after a money action (silent) must not flash the
    // full-page "Loading order…" spinner over an order already on
    // screen.
    try {
      // Morning deep check 2026-12-01 (M5): the checked fetch
      // tells a failed read apart from a missing order — the old
      // code caught the failure, only logged it, and the page
      // below rendered "Order not found".
      const { row, failed } = await fetchOrderChecked(id);
      if (stale()) return true;
      if (failed) {
        setLoadFailed(true);
        // A failed silent re-read (after a money action) must not
        // blank an order already on screen — the action's own
        // notice already says what happened. Only a fresh load or
        // a retry clears the order for the retry screen below.
        if (!silent) setOrder(null);
        return true;
      }
      setLoadFailed(false);
      setOrder(row);
      if (row) {
        const { outcome, failed: outcomeFailed } = await fetchLatestDisputeOutcomeChecked(row.id);
        if (stale()) return true;
        setDisputeOutcome(outcome);
        setDisputeOutcomeFailed(outcomeFailed);
        const item = await fetchListing(row.listing_id);
        if (stale()) return true;
        setListing(item);
        // The lib's confirmDelivery refuses a shipping order without
        // the BUYER's verified unboxing video (kind 'unboxing',
        // media_type 'video', verified=true) — a seller's own clip
        // does not count. Check it here so the button is disabled
        // with a hint instead of failing on tap.
        const { rows, failed } = await fetchEvidenceForOrderChecked(row.id);
        if (stale()) return true;
        setEvidenceFailed(failed);
        setHasVerifiedUnboxing(
          (rows || []).some(
            (r) =>
              r.kind === "unboxing" &&
              r.media_type === "video" &&
              r.verified === true &&
              r.user_id === row.buyer_id
          )
        );
      }
      // Night deep check 2026-12-01: load() reports whether the
      // order re-read failed, so run() below can say so after a
      // money action instead of leaving a stale status silent.
      return false;
    } catch (err) {
      // Night deep check 2026-11-28: load() used to be try/finally
      // with no catch, so a failed listing read was an unhandled
      // promise rejection. The page already degrades gracefully
      // (listing shows "Item"), so just log it here.
      console.error("[PulseMarket] order detail load:", err?.message || err);
      return false;
    } finally {
      if (!stale()) {
        if (loadTimerRef.current) {
          clearTimeout(loadTimerRef.current);
          loadTimerRef.current = null;
        }
        setLoading(false);
      }
    }
  }, [id, user?.id]);

  useEffect(() => {
    armLoadTimer();
    load();
    return () => {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
    };
  }, [load]);

  async function run(action, fn) {
    // Entry guard: `busy` only disables the buttons AFTER a
    // re-render, so two taps in the same tick (or two different
    // buttons) both used to fire the same money action twice.
    if (busyRef.current) return false;
    busyRef.current = action;
    setError("");
    setNotice("");
    setBusy(action);
    let work; let timedOut = false;
    try {
      // Morning deep check 2026-12-08: money actions used to await
      // with no ceiling — a hung connection left the button on its
      // busy label and the guard held until reload, and the user
      // could not tell whether the money had moved. The ~15s
      // ceiling frees the page; the catch below re-reads the
      // order first, so a retry cannot apply an action that
      // already landed.
      work = fn();
      const updated = await withTimeout(work);
      setOrder(updated);
      // Morning deep check 2026-12-01 (m9): every money action
      // used to end with the same generic "Done." and the screen
      // was never re-read, so it showed the old status until the
      // next visit. Each action now gets its own notice (amount +
      // new status + next step), and the page re-reads right away.
      const next = updated || order;
      // Night deep check 2026-12-10: the released notice used the
      // full total, but a shipping advance and any partial release
      // were already paid — the amount that actually released is
      // less. Morning deep check 2026-12-11: the fix used the
      // wrong base — the total also holds the service + secure
      // fees, which stay with PulseMarket and never reach the
      // seller. The amount that lands is item + shipping, less
      // advance and partial (the same formula as the release legs
      // in lib/orders.js). A failed partial read must not print a
      // wrong number, so the notice says the amount could not be
      // checked instead of falling back to the full total.
      let amount = next ? formatMoney(next.total, next.currency) : "";
      let amountUnknown = false;
      if (action === "released" && next) {
        try {
          const partial = await withTimeout(partialReleased(next.id)); // hung read must not hold busy lock; catch marks amount unknown
          const advance = next.gig_direct_pay ? 0 : await withTimeout(shippingAdvanceReleased(next.id)); // 2026-12-31 ledger, not flag
          amount = formatMoney(
            Math.max(
              0,
              (next.item_price || 0) + (next.gig_direct_pay ? 0 : (next.shipping_fee || 0) - (next.handling_fee || 0)) - advance - partial
            ),
            next.currency
          );
        } catch {
          amountUnknown = true;
        }
      }
      const actionNotice = {
        paid: "Marked as paid — the team will confirm the transfer arrived, then the money is held until delivery is confirmed.",
        delivered:
          next?.payment_method === "cash"
            ? "Meetup confirmed — the deal is done. You can rate the seller below."
            : "Delivery confirmed — the money usually releases to the seller within 48 hours unless a return is opened first.",
        held: "Transfer confirmed — the money is now held until the buyer confirms delivery.",
        released: amountUnknown
          ? "Released to the seller — the deal is done. (The exact amount could not be checked — ask the team if it looks wrong.)"
          : `Released ${amount} to the seller — the deal is done.`,
        cancelled: "Order cancelled.",
      }[action];
      // Night deep check 2026-12-10: confirmDelivery / cancelOrder
      // flag a failed listing flip on the returned order — say so
      // plainly instead of showing a clean success.
      const noticeText = next?.listingFlipFailed
        ? `${actionNotice || "Done."} Warning: the listing could not be updated — it is still reserved. Ask the PulseMarket team to fix it.`
        : actionNotice || "Done.";
      setNotice(noticeText);
      // Night deep check 2026-12-01: a failed re-read after a money
      // action used to leave the success notice over a stale status
      // with no signal. Say so when the refresh fails.
      // Timeout-bounded: a hung refresh must not hold the busy
      // lock forever; success notice stays, note appended below.
      let refreshFailed;
      try { refreshFailed = await withTimeout(load(true)); }
      catch { refreshFailed = true; }
      if (refreshFailed) {
        setNotice((prev) =>
          prev
            ? `${prev} The page could not refresh — try reloading to see the latest status.`
            : "Saved — but the page could not refresh. Try reloading to see the latest status."
        );
      }
      return true;
    } catch (err) {
      // Morning deep check 2026-12-08: on a timeout the action
      // may still have landed server-side — re-read the order
      // before the user can retry, and say so, instead of a
      // bare connection error that invites a double apply.
      if (err?.message === "Timed out") {
        // Night check 2026-12-26: awaiting a hung action here
        // showed "Saving…" forever. Say so now, hold the busy
        // lock until it settles in the background, then refresh.
        timedOut = true;
        setError("The connection timed out — the action may still land. Wait a moment, then reload before trying again.");
        work.catch(() => {}).finally(async () => {
          busyRef.current = ""; setBusy(""); await load(true).catch(() => {});
        });
        return false;
      }
      setError(err?.message || "Something went wrong. Please try again.");
      return false; // 2026-12-26: PIN box clears only on success
    } finally {
      if (!timedOut) { busyRef.current = ""; setBusy(""); }
    }
  }

  if (loading) {
    return <p className="py-10 text-center text-sm text-neutral-500">Loading order…</p>;
  }
  if (!order) {
    // Morning deep check 2026-12-01 (M5): a failed fetch gets a
    // retry — it is not "Order not found".
    if (loadFailed) {
      return (
        <EmptyState
          title="Could not load this order"
          body="Check your connection and try again — the order is still there."
          action={
            <div className="flex flex-wrap gap-2">
              {/* Retry sets the spinner itself (from this tap, not
                  from inside load) and re-reads silently. */}
              <PrimaryButton onClick={() => { setLoading(true); armLoadTimer(); load(true); }}>Try again</PrimaryButton>
              <Link to="/dashboard">
                <GhostButton>Back to dashboard</GhostButton>
              </Link>
            </div>
          }
        />
      );
    }
    return (
      <EmptyState
        title="Order not found"
        body="It may have been removed, or the payments tables have not been switched on yet."
        action={
          <Link to="/dashboard">
            <GhostButton>Back to dashboard</GhostButton>
          </Link>
        }
      />
    );
  }
  // The database already refuses this row to non-participants
  // (RLS: buyer, seller or the team), but the page used to render
  // the order code, fee breakdown and bank details to anyone who
  // reached it, with only a small "not part of this order" line at
  // the bottom. Stop before any of it renders — same as Handoff
  // and Tracking.
  if (!isBuyer && !isSeller && !isOwner) {
    return (
      <EmptyState
        title="This order is not yours"
        body="Order details are only visible to the buyer, the seller and the PulseMarket team."
        action={
          <Link to="/dashboard">
            <GhostButton>Back to dashboard</GhostButton>
          </Link>
        }
      />
    );
  }

  // Night deep check 2026-12-02: 'disputed' is a dead order status
  // (milestone-32.sql drops it from the CHECK; nothing can put an
  // order there), so it does not belong in the ended-states list.
  const ended = ["cancelled", "refunded"].includes(order.status);
  // Countdown to the 48h auto-release, for a delivered held order —
  // the page used to show the Release button with no word that the
  // money moves on its own 48 hours after delivery.
  const releaseCountdown =
    order.payment_method === "held" && order.status === "delivered"
      ? autoReleaseDue(order)
      : null;
  const copyEmail = () => copyText(OWNER_EMAIL, (ok) => setCopied(ok ? "Email copied." : "Copy failed — the email is " + OWNER_EMAIL));

  return (
    <div className="space-y-8">
      <Link to="/dashboard" className="text-sm font-semibold text-brown">
        ← Back to dashboard
      </Link>
      <div>
        <h1 className="text-2xl font-bold">Deal Room</h1>
        <p className="mt-1 text-sm text-neutral-500">
          Use this code as your bank-transfer reference.
        </p>
        <p className="mt-2 inline-block rounded-xl bg-neutral-100 px-4 py-2 text-xl font-bold tracking-wider dark:bg-neutral-900">
          {order.code}
        </p>
      </div>

      <DealRoom order={order} listing={listing} isBuyer={isBuyer} isSeller={isSeller} />

      <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <p className="font-semibold">{listing?.title || "Item"}</p>
        <p className="text-sm text-neutral-500">
          Seller: {displaySellerLabel(listing?.seller_label)} · {listing?.state || ""}
        </p>
        {order.delivery_method==="shipping"&&listing?<WeightBreakdown listing={listing} className="mt-1 text-sm text-neutral-500"/>:null}
        <p className="text-sm text-neutral-500">
          {isBuyer ? "You are the buyer." : isSeller ? "You are the seller." : isOwner ? "You are the PulseMarket team." : ""}
        </p>
        <p className="mt-2 text-sm">
          Status: <span className="font-bold capitalize">{order.status}</span>
          {order.payment_method === "cash" ? " · Cash (face to face)" : " · Pay through the app (held)"}
        </p>
        <p className="text-sm text-neutral-500">
          {order.delivery_method === "meetup"
            ? `Meet in person — ${order.meetup_spot || "meetup spot to be agreed"}`
            : `Shipping to ${order.ship_to_state || "—"} · Sent with ${order.courier || "transport to be agreed"}${order.transport_ref ? ` · Plate / flight: ${order.transport_ref}` : ""}`}
        </p>
      </div>

      <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <h2 className="text-lg font-bold">Money</h2>
        <dl className="mt-2 space-y-1 text-sm">
          <div className="flex justify-between">
            <dt>Item price (seller keeps this in full)</dt>
            <dd className="font-semibold">{formatMoney(order.item_price, order.currency)}</dd>
          </div>
          {/* Morning deep check 2026-12-01 (m10): the fee rows used
              to render for cash orders too, even though cash
              face-to-face deals have no fee. Cash orders show one
              "No fee — cash" row instead. */}
          {order.payment_method === "cash" ? (
            <div className="flex justify-between">
              <dt>No fee — cash</dt>
              <dd className="font-semibold">{formatMoney(0, order.currency)}</dd>
            </div>
          ) : (
            <>
              <div className="flex justify-between">
                <dt>Service fee</dt>
                <dd className="font-semibold">{formatMoney(order.service_fee, order.currency)}</dd>
              </div>
              {Number(order.secure_fee) > 0 ? (
              <div className="flex justify-between">
                <dt>Secure payment fee</dt>
                <dd className="font-semibold">{formatMoney(order.secure_fee, order.currency)}</dd>
              </div>) : null}
            </>
          )}
          <div className="flex justify-between">
            <dt>Shipping</dt>
            <dd className="font-semibold">{formatMoney(order.shipping_fee, order.currency)}</dd>
          </div>
          <div className="flex justify-between border-t border-neutral-200 pt-2 text-base font-bold dark:border-neutral-800">
            <dt>Total</dt>
            <dd>{formatMoney(order.total, order.currency)}</dd>
          </div>
        </dl>
      </section>

      {order.payment_method === "held" && order.status === "reserved" && (isBuyer || isSeller || isOwner) && (
        <section className="rounded-2xl border border-brown bg-brown-soft p-4">
          <h2 className="text-lg font-bold">{isBuyer ? "How to pay" : "Buyer payment"}</h2>
          {isBuyer && order.delivery_method === "shipping" && !(order.shipping_fee > 0) ? (
          <p className="mt-1 text-sm">
            The team is still pricing your shipping, so the total below does
            not include shipping yet. Please wait for the team to set the
            shipping fee before you transfer — then this page will show the
            exact total to send.
          </p>
          ) : isBuyer ? (
          <p className="mt-1 text-sm">
            Transfer exactly <strong>{formatMoney(order.total, order.currency)}</strong> to the PulseMarket
            account, using <strong>{order.code}</strong> as the reference. Then tap
            “I have transferred” below. The PulseMarket team confirms the transfer
            arrived, and your money is HELD until you confirm delivery.
          </p>
          ) : (
          <p className="mt-1 text-sm">
            Waiting for the buyer to transfer <strong>{formatMoney(order.total, order.currency)}</strong> to
            PulseMarket with reference <strong>{order.code}</strong>.{" "}
            {isOwner
              ? "Confirm receipt below once it lands in the account."
              : "Do not ship or hand over the item until the money is held — you will see it here."}
          </p>
          )}
          {/* Night deep check 2026-11-28: bankDetailsFor(order.currency)
              — the NGN bank account must never be shown to a non-NGN
              order; those buyers get payment details by email. */}
          {isBuyer && (bankDetailsFor(order.currency).ready ? (
            <dl className="mt-3 space-y-1 text-sm">
              <div className="flex justify-between">
                <dt>Bank</dt>
                <dd className="font-semibold">{PULSEMARKET_BANK.bank}</dd>
              </div>
              <div className="flex justify-between">
                <dt>Account number</dt>
                <dd className="font-semibold">{PULSEMARKET_BANK.accountNumber}</dd>
              </div>
              <div className="flex justify-between">
                <dt>Account name</dt>
                <dd className="font-semibold">{PULSEMARKET_BANK.accountName}</dd>
              </div>
            </dl>
          ) : (
            <p className="mt-3 text-sm font-semibold">
              Transfer details will be shared by the PulseMarket team — email{" "}
              <span className="underline">{OWNER_EMAIL}</span> with your order code{" "}
              {order.code}.
            </p>
          ))}
          {isBuyer && (
          <div className="mt-3">
            <GhostButton onClick={copyEmail}>Copy support email</GhostButton>
            {copied && <span className="ml-2 text-sm text-neutral-500">{copied}</span>}
          </div>
          )}
        </section>
      )}

      {order.payment_method === "held" && order.status === "paid" && (isBuyer || isSeller || isOwner) && (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
          {isBuyer
            ? "You said you transferred. The PulseMarket team is checking the bank account — once they confirm it arrived, your money is held and the seller can ship or meet you."
            : isOwner
              ? `The buyer says they transferred ${formatMoney(order.total, order.currency)} with reference ${order.code} — check the bank account and confirm receipt below.`
              : "The buyer says they transferred. The PulseMarket team is checking the bank account — once they confirm it arrived, the money is held and you can ship or meet the buyer."}
        </p>
      )}

      <MoneyJourney order={order} role={isSeller ? "seller" : "buyer"} disputeOutcome={disputeOutcome} />

      {notice && <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">{notice}</p>}
      {error && <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}

      {/* Milestone 12: a frozen order means a dispute is open — the
          money stays frozen while the PulseMarket team reviews it. */}
      {order.frozen && (isBuyer || isSeller || isOwner) && (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">
          A dispute is open for this order — the money is frozen while the PulseMarket team reviews it.
        </p>
      )}

      {/* A return that is open pauses any release until the team
          resolves it — the money must stay put for the refund. */}
      {order.return_status === "opened" && (isBuyer || isSeller || isOwner) && (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">
          A return is open for this order — release is paused until the PulseMarket team resolves it.
        </p>
      )}

      {/* Deal steps — handoff (meetup) and shipping/tracking live on their own pages */}
      {!ended && (isBuyer || isSeller) && (
        <section className="space-y-2">
          {order.delivery_method === "meetup" &&
            ["reserved", "paid", "held", "shipped"].includes(order.status) && (
              <Link to={`/handoff/${order.id}`} className="block">
                <GhostButton className="w-full py-3">
                  Handoff — scan the seller code + photo proof
                </GhostButton>
              </Link>
            )}
          {order.delivery_method === "shipping" &&
            ["held", "shipped", "delivered"].includes(order.status) && (
              <Link to={`/tracking/${order.id}`} className="block">
                <GhostButton className="w-full py-3">
                  Shipping &amp; tracking — waybill, checkpoints, delivery PIN
                </GhostButton>
              </Link>
            )}
          <Link to="/evidence" className="block">
            <GhostButton className="w-full py-3">
              Evidence locker — in-app photos &amp; videos for this order
            </GhostButton>
          </Link>
          {/* Only the buyer can report, and only while money is in
              play (paid / held / shipped / delivered) on a HELD
              order. A seller tapping this used to land on a page
              that just refused them, and a released order's report
              would fail on submit — both dead ends. A cash order
              holds no money, so it is excluded too (night deep
              check 2026-12-04): the report form would only fail on
              submit. Morning deep check 2026-12-11: same dead end
              while a return is open — fileDispute refuses it — so
              the link hides until the return is resolved. */}
          {isBuyer && order.payment_method !== "cash" && order.status === "paid" && (
            <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
              A problem with this order? Email pulsemarketsupport@gmail.com with order code {order.code} — the team confirms your transfer first, then can freeze the money.
            </p>
          )}
          {isBuyer && order.payment_method !== "cash" && ["held", "shipped", "delivered"].includes(order.status) && order.return_status !== "opened" && (
            <Link to={`/dispute/${order.id}`} className="block">
              <GhostButton className="w-full py-3">
                Report a problem with this order
              </GhostButton>
            </Link>
          )}
        </section>
      )}

      {/* Milestone 11: the buyer rates the seller once the deal is done
          and the money is released. Cash orders end at 'delivered'
          (Milestone 20, APP-7), so a cash buyer rates from there. */}
      {(order.status === "released" ||
        (order.status === "delivered" && order.payment_method === "cash")) &&
        isBuyer && (
        <section>
          <h2 className="text-lg font-bold">Rate the seller</h2>
          <div className="mt-2">
            <RatingForm order={order} />
          </div>
        </section>
      )}

      <section className="space-y-2">
        {/* Once money is held the order can no longer be cancelled
            from here — say so and point at the way out, instead of
            leaving the buyer hunting for a Cancel button that is gone. */}
        {isBuyer && order.payment_method === "held" && ["held", "shipped", "delivered"].includes(order.status) && (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
            This order can no longer be cancelled from here — the money is held. If something is wrong, report a problem above or email the PulseMarket team.
          </p>
        )}
        {isBuyer && order.delivery_method === "shipping" && ["held", "shipped"].includes(order.status) && (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
            For shipped orders, record your unboxing video (max 60 seconds) in the{" "}
            <Link to="/evidence" className="font-semibold text-brown underline">Evidence Locker</Link>{" "}
            first — delivery cannot be confirmed without a verified unboxing video.
          </p>
        )}
        {(isBuyer || isSeller) && order.delivery_method === "meetup" && ["reserved", "paid", "held", "shipped"].includes(order.status) && (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
            Meet in person first — scan the seller code and take handover photos on the Handoff page, then confirm delivery here.
          </p>
        )}
        {isBuyer && order.payment_method === "held" && order.status === "reserved" &&
          !(order.delivery_method === "shipping" && !(order.shipping_fee > 0)) && ( // 2026-12-31 wait for team shipping price
          <PrimaryButton
            className="w-full py-3"
            busy={busy === "paid"} busyLabel="Please wait — saving…"
            disabled={busy !== ""}
            onClick={() => run("paid", () => markPaid(order.id, user.id))}
          >
            I have transferred
          </PrimaryButton>
        )}
        {isBuyer && ["held", "shipped"].includes(order.status) && (
          <>
            {/* Night deep check 2026-11-29: the button used to stay
                live when the tap could never succeed — a shipping
                order still in 'held' (delivery needs 'shipped'
                first), or a meetup whose handoff is not complete.
                Disable it and say why, instead of a wasted tap and
                a refused error. */}
            {/* Night deep check 2026-12-09: a shipping order is
                confirmed with the 6-digit delivery PIN — the driver
                says it back at handover (or it is on the Tracking
                page). Meetup orders have no PIN; the handoff is
                their proof. */}
            {order.delivery_method === "shipping" && order.status === "shipped" && (
              <div>
                <label className="text-xs font-semibold text-neutral-500" htmlFor="delivery-pin">Delivery PIN</label>
                <input
                  id="delivery-pin"
                  className={`${inputCls} mt-1`}
                  inputMode="numeric"
                  maxLength={6}
                  placeholder="Enter the 6-digit delivery PIN"
                  value={pinInput}
                  onChange={(e) => setPinInput(e.target.value.replace(/[^0-9]/g, "").slice(0, 6))}
                />
              </div>
            )}
            <PrimaryButton
              className="w-full py-3"
              disabled={
                busy !== "" ||
                unboxingMissing ||
                // Night deep check 2026-12-01: when the evidence
                // check itself failed, the tap blamed the buyer's
                // video — disable while the check is failed (the
                // "check again" banner below already shows). Only
                // shipping orders need the video; meetup orders are
                // gated by the handoff instead.
                (evidenceFailed && order.delivery_method === "shipping") ||
                order.frozen ||
                // Morning deep check 2026-12-02: an open return
                // stops delivery confirmation in the lib (a return
                // can open on a shipped order) — disable it here
                // instead of a wasted tap and a refused error.
                order.return_status === "opened" ||
                (order.delivery_method === "shipping" && order.status === "held") ||
                (order.delivery_method === "shipping" && order.status === "shipped" && pinInput.length !== 6) ||
                (order.delivery_method === "meetup" && !handoffComplete(order))
              }
              onClick={() => run("delivered", () => confirmDelivery(order.id, user.id, pinInput)).then((ok) => { if (ok !== false) setPinInput(""); })}
            >
              {busy === "delivered" ? "Saving…" : "Confirm delivery — I received the item"}
            </PrimaryButton>
            {order.return_status === "opened" && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                A return is open for this order — the PulseMarket team resolves it first.
              </p>
            )}
            {order.delivery_method === "shipping" && order.status === "held" && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                This order has not shipped yet — delivery can only be confirmed once the seller ships it.
              </p>
            )}
            {order.delivery_method === "meetup" && !handoffComplete(order) && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                Finish the handoff first — scan the seller code and take handover photos on the{" "}
                <Link to={`/handoff/${order.id}`} className="font-semibold text-brown underline">Handoff page</Link>, then confirm delivery here.
              </p>
            )}
            {evidenceFailed && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                Could not check your unboxing video — the check itself failed.{" "}
                <button type="button" className="font-semibold text-brown underline" onClick={() => load()}>
                  Check again
                </button>
              </p>
            )}
            {unboxingMissing && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                Record your unboxing video in the{" "}
                <Link to="/evidence" className="font-semibold text-brown underline">Evidence Locker</Link>{" "}
                first — delivery cannot be confirmed without a verified unboxing video.
              </p>
            )}
          </>
        )}
        {isBuyer && order.payment_method === "cash" && order.status === "reserved" && (
          <>
            {/* Morning deep check 2026-11-30 (M13): the button used
                to stay live when the tap could never succeed — a
                meetup whose handoff is not complete. Disable it and
                say why, like the held-order button above, instead of
                a wasted tap, a refused error and a delivery_blocked
                security-log entry for doing what the UI invited. */}
            <PrimaryButton
              className="w-full py-3"
              busy={busy === "delivered"} busyLabel="Please wait — saving…"
              disabled={
                busy !== "" ||
                order.frozen ||
                (order.delivery_method === "meetup" && !handoffComplete(order))
              }
              onClick={() => run("delivered", () => confirmDelivery(order.id, user.id))}
            >
              Confirm meetup — I received the item
            </PrimaryButton>
            {order.delivery_method === "meetup" && !handoffComplete(order) && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                Finish the handoff first — scan the seller code and take handover photos on the{" "}
                <Link to={`/handoff/${order.id}`} className="font-semibold text-brown underline">Handoff page</Link>, then confirm the meetup here.
              </p>
            )}
          </>
        )}
        {isOwner && order.status === "paid" && (
          <>
            {/* Night deep check 2026-12-09: the team confirms with
                the amount that actually arrived — a short transfer
                must not be booked as the full total held. */}
            <div className="flex flex-wrap items-end gap-2">
              <div>
                <label className="text-xs font-semibold text-neutral-500" htmlFor="received-amount">Amount received ({order.currency || "NGN"})</label>
                <input
                  id="received-amount"
                  className={`${inputCls} mt-1 w-40`}
                  inputMode="decimal"
                  placeholder={String(order.total)}
                  value={receivedAmount}
                  // Morning deep check 2026-12-10: the old strip
                  // dropped the decimal point, so typing 5425.50
                  // became 542550 — and an overpayment was accepted
                  // then, so it confirmed a wildly wrong amount.
                  // Keep digits and one decimal point (kobo, max 2
                  // places); the lib judges it exactly, kobo included.
                  onChange={(e) =>
                    setReceivedAmount(
                      e.target.value
                        .replace(/[^0-9.]/g, "")
                        .replace(/(\..*)\./g, "$1")
                        .replace(/(\.\d{2})\d+/, "$1")
                        .slice(0, 12)
                    )
                  }
                />
              </div>
              <div className="min-w-40 flex-1">
                <label className="text-xs font-semibold text-neutral-500" htmlFor="transfer-ref">Transfer reference (required)</label>
                <input
                  id="transfer-ref"
                  className={`${inputCls} mt-1`}
                  value={transferRef}
                  onChange={(e) => setTransferRef(e.target.value.slice(0, 120))}
                  placeholder="Bank transfer reference"
                />
              </div>
            </div>
            <p className="text-xs text-neutral-500">
              Confirm only the amount that actually landed — the order needs {formatMoney(order.total, order.currency)} held.
            </p>
            <PrimaryButton
              className="w-full py-3"
              busy={busy === "held"} busyLabel="Please wait — saving…"
              disabled={busy !== "" || order.frozen || !receivedAmount}
              onClick={() => { if (!transferRef.trim()) { setError("Type the bank transfer reference first — it stops one transfer backing two orders."); return; } run("held", () => confirmReceipt(order.id, user, { receivedAmount, transferRef })).then((ok) => { if (ok) { setReceivedAmount(""); setTransferRef(""); } }); }}
            >
              Confirm receipt — money now held
            </PrimaryButton>
          </>
        )}
        {/* Milestone 17: release opens only after delivery is
            confirmed — a held order shows this note instead of the
            button, so nobody is left wondering where it went. The
            next step is the "Confirm delivery" button above. */}
        {(isOwner || isBuyer) && order.status === "held" && order.payment_method === "held" && !order.frozen && order.return_status !== "opened" && (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
            The money stays held until delivery is confirmed — once you confirm delivery, the release to the seller opens here.
          </p>
        )}
        {(isOwner || isBuyer) && order.status === "delivered" && order.payment_method === "held" && !order.frozen && order.return_status !== "opened" && (
          disputeOutcomeFailed || disputeOutcome === "refund_return" || (["release_part", "other"].includes(disputeOutcome) && !isOwner) ? (
            <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
              {disputeOutcomeFailed
                ? "Could not check the dispute outcome, so release is paused — reload the page. The money has not moved."
                : "The PulseMarket team is finishing this money by hand after the dispute — it will not release automatically. The team will refund or release it as decided."}
            </p>
          ) : (
          <>
            {releaseCountdown && releaseCountdown.hoursLeft !== null && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                {releaseCountdown.hoursLeft > 0
                  ? `If nobody releases it first, the money goes to the seller automatically in about ${releaseCountdown.hoursLeft} ${releaseCountdown.hoursLeft === 1 ? "hour" : "hours"} (48 hours after delivery).`
                  : "The 48-hour safety window is up — the money will be released to the seller automatically the next time the app checks."}
              </p>
            )}
            {/* Morning deep check 2026-11-30 (M13): same as the
                confirm button above — a meetup release with an
                incomplete handoff can never succeed (the lib refuses
                it and logs a release_blocked event), so disable it
                and say why. A delivered meetup order normally always
                has a complete handoff; this is the backstop. */}
            <PrimaryButton
              className="w-full py-3"
              disabled={
                busy !== "" ||
                (order.delivery_method === "meetup" && !handoffComplete(order))
              }
              onClick={async () => {
                // Sync ref guard BEFORE the partialReleased await:
                // busy state only updates after run() starts, so a
                // double-tap during the pre-check ran two confirms.
                if (busy !== "" || releaseGuardRef.current) return;
                releaseGuardRef.current = true;
                setBusy("released"); // 2026-12-30: other money buttons go dead NOW, before the await
                // Morning deep check 2026-12-11: release is
                // irreversible and moves the whole held balance —
                // every other irreversible money action asks first.
                // Name the order and the amount the seller will
                // receive (item + shipping, less any advance and
                // partial already paid — the release-leg formula).
                let amountText = "the held money";
                try {
                  const partial = await withTimeout(partialReleased(order.id));
                  const advance = order.gig_direct_pay ? 0 : await withTimeout(shippingAdvanceReleased(order.id)); // 2026-12-31 ledger, not flag
                  amountText = formatMoney(
                    Math.max(
                      0,
                      (order.item_price || 0) +
                        (order.gig_direct_pay ? 0 : (order.shipping_fee || 0) - (order.handling_fee || 0)) -
                        advance -
                        partial
                    ),
                    order.currency
                  );
                } catch {
                  // Keep the plain wording — the release itself
                  // still re-checks everything server-side.
                }
                if (
                  !window.confirm(
                    `Release ${amountText} for order ${order.code} to the seller? This cannot be undone.`
                  )
                ) {
                  releaseGuardRef.current = false; setBusy(""); // cancelled — free the guard
                  return;
                }
                if (busyRef.current) { // run() would silently refuse
                  releaseGuardRef.current = false; setBusy("");
                  setError("Another action is still saving — wait a moment, then release again.");
                  return;
                }
                const ok = await run("released", () => releaseOrder(order.id, user))
                  .finally(() => { releaseGuardRef.current = false; });
                if (ok === false) setError((prev) => prev || "The release did not start — nothing was sent. Try again.");
              }}
            >
              {busy === "released" ? "Saving…" : "Release to seller"}
            </PrimaryButton>
            {order.delivery_method === "meetup" && !handoffComplete(order) && (
              <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
                Finish the handoff first — scan the seller code and take handover photos on the{" "}
                <Link to={`/handoff/${order.id}`} className="font-semibold text-brown underline">Handoff page</Link>, then release the money here.
              </p>
            )}
          </>
          )
        )}
        {/* Cancel — Milestone 18 §8: the database already allows
            seller-cancel from 'reserved' and team-cancel from
            'reserved'/'paid', so the button is the missing piece.
            Pass the whole user object: cancelOrder() needs the
            email to recognise the team. The seller can only cancel
            while nothing has been paid — once the buyer has marked
            the order paid, only the team can cancel it. */}
        {((isBuyer || isOwner) && ["reserved", "paid"].includes(order.status)) ||
        (isSeller && order.status === "reserved") ? (
          <GhostButton
            className="w-full py-3"
            disabled={busy !== "" || order.frozen}
            onClick={() => {
              if (window.confirm(`Cancel order ${order.code}? This cannot be undone.${order.status === "paid" ? " The buyer says they already transferred — only cancel if the team has checked no money arrived." : ""}`)) {
                run("cancelled", () => cancelOrder(order.id, user));
              }
            }}
          >
            {busy === "cancelled" ? "Cancelling…" : "Cancel order"}
          </GhostButton>
        ) : null}
      </section>

      <p className="text-xs text-neutral-400">
        Ordered {new Date(order.created_at).toLocaleString("en-NG")}. Support: {OWNER_EMAIL}
      </p>
    </div>
  );
}
