// Milestone 12 — Private team panel (route /admin, added by the
// coordinator). Accessible ONLY when the signed-in user's email is
// exactly pulsemarketsupport@gmail.com. Anyone else — including
// signed-out visitors — sees a plain "This page is not available."
// message and nothing else. There is NO link to this page anywhere
// in the user app.
//
// For the team it shows:
//   (a) open disputes, with a detail view (explanation, evidence
//       links labelled by side, order summary, 48h window) and a
//       Resolve action that records the outcome. Resolving records
//       the outcome only — it does NOT move any money. Money moves
//       only through the existing manual release / refund steps.
//       The detail also holds the return-shipping split, the
//       partial release to the seller, and the seller pause button
//       (Milestone 51).
//   (b) the security log (latest 100 rows, newest first).
//   (c) currently frozen orders (orders where frozen = true).
//
// All reads are owner-only in the database too (RLS, see
// supabase/milestone-12.sql); the helpers in src/lib/disputes.js
// also check the signed-in email before querying.
import { useCallback, useEffect, useRef, useState } from "react";
// Night check 2026-12-16: DB-stored media URLs are seller-writable
// via direct API — only our own storage links are clickable here.
const safeMediaHref = (u) => (/^https:\/\/jkvrkhqmzvpiovalhybf\.supabase\.co\/storage\//.test(String(u || "")) ? u : undefined);
import { useAuth } from "../lib/auth";
import {
  cancelOrder,
  fetchHeldOrders,
  fetchOrder,
  fetchPaidOrders,
  fetchStaleShippedOrders,
  fetchStuckMoneyOrders,
  markManualReturnDone,
  fetchStuckReservedListings,
  partialReleased,
  reconcileOrder,
  refundHeldOrder,
  setConfirmedShippingFee,
} from "../lib/orders";
import { approveShippingProof, checkSellerDebtForPayout, fetchShippingProofQueue, formatDebtByCurrency, recordSellerRepayment } from "../lib/shipping";
import { formatMoney } from "../lib/fees";
import { fetchGigDropoff } from "../lib/gigDropoff";
import { withEmailFooter } from "../lib/email";
import { notifyUser } from "../lib/notifications";
import { fetchLockedHandoffs, fetchLockedPins, unlockDeliveryPin, unlockHandoff } from "../lib/handoff";
import { fetchEvidenceForOrder, useSignedEvidenceUrls } from "../lib/evidence";
import {
  DISPUTE_OUTCOMES,
  DISPUTE_OUTCOME_LABELS,
  disputeWindowEndsAt,
  disputeWindowOpen,
  fetchAllDisputes,
  fetchFrozenOrders,
  fetchReturnShipping,
  fetchSecurityLog,
  isOwnerUser,
  markReturnBooked,
  markReturnSharePaid,
  partialReleaseToSeller,
  recordReturnShipping,
  resolveDispute,
} from "../lib/disputes";
import {
  BOOST_TIERS,
  confirmBoostPurchase,
  fetchBoostRequests,
  fetchPendingVerifications,
  fetchVerificationFlagged,
  reactivateListing,
  reviewVerification,
  setVerificationFlagged,
  verificationIdPhotoUrl,
} from "../lib/listings";
import { OWNER_EMAIL } from "../lib/payments";
import { adminCancelSwap, adminResolveSwapDispute, adminSetSwapTopup, fetchAcceptedSwaps, fetchPendingSwapEstimates, setSwapEstimate } from "../lib/swap";
import {
  activatePlan, cancelPlanRequest, fetchExpiryEmailQueue,
  fetchPlanRequests, markExpiryEmailSent,
} from "../lib/plans";
import { isKnownCurrency } from "../lib/data";
import { recordWithdrawalPayout } from "../lib/wallet";
import { GhostButton, PrimaryButton, inputCls } from "../components/ui";
import UserReportExport from "../components/UserReportExport";
import { AdminPinGate } from "../components/SecurityFinish";
import { GigAdminQueue } from "../components/GigDropoffPanel";
import WalletAdminQueue from "../components/WalletAdminQueue";
import { AdminAiPanel } from "../components/ShadowAiPanel";

// Night deep check 2026-12-06: the five secondary lists below had
// no timeout — a hung read left the section on "No X waiting" for
// ever, which reads as "nothing to do" instead of "could not load".
// Same 15s ceiling as the other pages; the timer is cleared once
// the call settles, and each section's own catch turns the timeout
// into its section error.
function withTimeout(promise, ms = 15000) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(
      () => reject(new Error("Network timed out — check your connection and try again.")),
      ms
    );
  });
  return Promise.race([
    promise.finally(() => {
      if (timer) clearTimeout(timer);
    }),
    timeout,
  ]);
}

function timeAgo(iso) {
  if (!iso) return "";
  const seconds = Math.max(0, Math.floor((Date.now() - new Date(iso).getTime()) / 1000));
  if (seconds < 60) return "just now";
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h ago`;
  const days = Math.floor(hours / 24);
  if (days < 7) return `${days}d ago`;
  return new Date(iso).toLocaleDateString("en-NG");
}

// Morning deep check 2026-12-01 (m6): a boost request's tier
// field is a tier AMOUNT (500 / 1000 — see confirmBoostPurchase),
// but a tier label stored in the same field used to be coerced
// through formatMoney into ₦0. Show the tier's label when the
// amount matches a tier, the amount when it is a plain number,
// and the stored text as-is otherwise — never ₦0 for a label.
function boostRequestLabel(row) {
  const raw = row?.boost_tier ?? row?.tier ?? row?.amount ?? row?.tier_amount ?? null;
  if (raw == null || raw === "") return "Boost";
  const tier = BOOST_TIERS.find((t) => t.amount === Number(raw));
  if (tier) return tier.label;
  const num = Number(raw);
  if (Number.isFinite(num)) return formatMoney(num, "NGN");
  return String(raw);
}

// Milestone 19, Decision 3 — fixed rejection reasons for the
// Pending verifications picker. The reason is required; the note
// is optional (max 280 chars). Values are the exact strings the
// review_verification RPC expects (Team B owns the RPC).
const REJECT_REASONS = [
  { value: "blurry", label: "Blurry photo" },
  { value: "wrong document", label: "Wrong document" },
  { value: "name mismatch", label: "Name doesn't match the ID" },
  { value: "expired", label: "Expired ID" },
  { value: "other", label: "Other" },
  // Milestone 25 — face-verification reasons (ordinary users).
  { value: "blurry selfie", label: "Blurry selfie" },
  { value: "face not clear", label: "Face not clear in the selfie" },
  { value: "face does not match ID", label: "Face does not match the ID" },
];

function AdminPanel() {
  const { user, loading: authLoading } = useAuth();
  const [disputes, setDisputes] = useState([]);
  const [securityLog, setSecurityLog] = useState([]);
  const [frozenOrders, setFrozenOrders] = useState([]);
  const [heldOrders, setHeldOrders] = useState([]);
  const [lockedHandoffs, setLockedHandoffs] = useState([]);
  const [lockedPins, setLockedPins] = useState([]);
  const [pendingVerifications, setPendingVerifications] = useState([]);
  const [pendingError, setPendingError] = useState("");
  const [photoUrls, setPhotoUrls] = useState({});
  const [viewingPhotos, setViewingPhotos] = useState(null);
  // Night deep check 2026-12-06: the "Photos are still opening"
  // message used to live in the shared `error` state, so any other
  // handler's success (its setError("")) cleared it — even when the
  // tap it explained never opened any photos. It has its own state
  // now, keyed to the student it was about: it clears only when
  // THAT student's photos actually open (or the tap is retried).
  const [photoGuard, setPhotoGuard] = useState(null);
  // Milestone 19 — Decision 5 (stuck shipped) + stuck money lists.
  const [staleShipped, setStaleShipped] = useState([]);
  const [staleError, setStaleError] = useState("");
  const [stuckMoney, setStuckMoney] = useState([]);
  const [stuckError, setStuckError] = useState("");
  // Night deep check 2026-12-10: listings stuck 'reserved' with no
  // open order (a failed listing flip after delivery / refund /
  // cancel) — same pattern as stuck money above.
  const [stuckListings, setStuckListings] = useState([]);
  const [stuckListingsError, setStuckListingsError] = useState("");
  // Milestone 19 — Decision 3 reject picker (row being rejected,
  // chosen reason, optional note).
  const [rejectFor, setRejectFor] = useState(null);
  const [rejectReason, setRejectReason] = useState("");
  const [rejectNote, setRejectNote] = useState("");
  // Milestone 19 — withdrawal debt check (seller user id -> amount owed).
  const [debtSellerId, setDebtSellerId] = useState("");
  const [debtResult, setDebtResult] = useState(null);
  const [repayOrderId, setRepayOrderId] = useState("");
  const [repayAmount, setRepayAmount] = useState("");
  // Night deep check 2026-12-02 — record a manual withdrawal payout
  // in the ledger (seller user id, amount, currency). Before this
  // the payout left no ledger row, so the seller's available balance
  // never dropped and the same money could be paid out twice.
  const [payoutSellerId, setPayoutSellerId] = useState("");
  const [payoutAmount, setPayoutAmount] = useState("");
  const [payoutCurrency, setPayoutCurrency] = useState("");
  // Morning deep check 2026-12-04 (M35 §2): the payout note was
  // hard-coded, so the "give a second same-amount payout a note
  // that tells it apart" escape in the milestone-35 header did not
  // exist in the UI — a seller with two same-amount payouts could
  // only wait 10 minutes. The team can now tell payouts apart.
  const [payoutNote, setPayoutNote] = useState(
    "Manual withdrawal payout — paid by hand by the PulseMarket team."
  );
  const [busyAction, setBusyAction] = useState("");
  const [selectedId, setSelectedId] = useState(null);
  const [selectedOrder, setSelectedOrder] = useState(null);
  const [selectedEvidence, setSelectedEvidence] = useState([]);
  // Which openDispute() call is the latest — an older call that
  // lands late must not overwrite the dispute now on screen.
  const disputeRequest = useRef(0);
  // Night deep check 2026-11-29: `busyAction` (state) only disables
  // the buttons AFTER a re-render, so a fast double-tap fired the
  // same team action twice. This ref is the synchronous entry guard
  // — handlers below take it first and release it in `finally`.
  const actionRef = useRef("");
  const [loadingDispute, setLoadingDispute] = useState(false);
  // Orders already nudged once this visit — a nudge sends a real
  // notification, so the button must not send it twice.
  // Night deep check 2026-11-29: the list used to live only in
  // React state, so a page reload re-armed the button. Nudges are
  // now remembered on this device for 24 hours (localStorage) —
  // two team members on different devices can still each nudge
  // once; a server-side throttle would need a table, so this is
  // the device-level backstop.
  const [nudgedIds, setNudgedIds] = useState(() => {
    try {
      const raw = JSON.parse(localStorage.getItem("pm-nudged-v1") || "{}");
      const dayAgo = Date.now() - 24 * 60 * 60 * 1000;
      return Object.entries(raw || {})
        .filter(([, ts]) => Number(ts) > dayAgo)
        .map(([id]) => id);
    } catch {
      return [];
    }
  });
  const [resolutionNote, setResolutionNote] = useState("");
  const [resolving, setResolving] = useState(false);
  // Milestone 51 — dispute detail: the outcome the team picks, the
  // return-shipping split, the partial release to the seller, and
  // the seller's paused state.
  const [resolutionOutcome, setResolutionOutcome] = useState("refund_return");
  const [returnShipping, setReturnShipping] = useState(null);
  const [returnCost, setReturnCost] = useState("");
  const [returnDiscount, setReturnDiscount] = useState("");
  const [bookingRef, setBookingRef] = useState("");
  const [partialAmount, setPartialAmount] = useState("");
  const [partialReason, setPartialReason] = useState("");
  const [shippingFeeAmounts, setShippingFeeAmounts] = useState({}); // per-order, 2026-12-19 night
  const [partialRemaining, setPartialRemaining] = useState(null);
  const [partialSent, setPartialSent] = useState(null); // null = could not check (not ₦0)
  const [sellerFlagged, setSellerFlagged] = useState(null);
  const [flagReason, setFlagReason] = useState("");
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  // Night deep check 2026-12-07: the secondary lists (pending
  // verifications, stale shipped, stuck money, paid orders, boost
  // requests) load AFTER setLoading(false) below, so on first load
  // their sections flashed "No … waiting" while the reads were
  // still in flight. This flag starts true and clears only once
  // every secondary list has settled; each section shows a loading
  // line instead of its empty line until then. Silent re-reads
  // leave it alone — the lists keep their old rows, so nothing
  // flashes.
  const [secondaryLoading, setSecondaryLoading] = useState(true);
  // Night deep check 2026-12-04: ~15s ceiling (Tracking's pattern)
  // — a hung fetch used to sit on "Loading…" for ever, and the
  // panel has no retry button. Armed for the first load; load()
  // clears the timer when the core lists settle, and a late fetch
  // still heals the page (load() clears the error when no list
  // failed). The team reloads the page to retry.
  const loadTimerRef = useRef(null);
  const loadGenRef = useRef(0); // morning 2026-12-28: stale refresh guard
  function armLoadTimer() {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      setError("Could not load the team panel. Check your connection and reload the page.");
      setLoading(false);
    }, 15000);
  }
  const [notice, setNotice] = useState("");
  // 2026-12-31 admin Mix A+B: room tabs hide (never unmount) the
  // existing queues, so forms/state/actions below are untouched.
  const [room, setRoom] = useState("money");
  // known=false until WalletAdminQueue reports: the manual payout
  // form must never show before the queue state is confirmed.
  const [walletCounts, setWalletCounts] = useState({ pending: 0, approved: 0, banks: 0, notOn: false, failed: false, known: false });
  const roomCls = (name, base = "mt-8") => `${base} rounded-3xl border border-neutral-200 bg-white p-4 shadow-sm dark:border-neutral-800 dark:bg-neutral-950 ${room === name ? "" : "hidden"}`;
  // Milestone 20 (APP-9): paid-but-unconfirmed orders, oldest first.
  const [paidOrders, setPaidOrders] = useState([]);
  const [paidError, setPaidError] = useState("");
  // Milestone 20 (M-2): pending boost purchase requests.
  const [boostRequests, setBoostRequests] = useState([]);
  // Swap market estimates (Richard, 2026-12-13): queue of swap
  // items waiting for the team to check real store prices.
  const [swapEstimates, setSwapEstimates] = useState([]);
  const [swapEstimateError, setSwapEstimateError] = useState("");
  const [swapEstimateInputs, setSwapEstimateInputs] = useState({});
  const [acceptedSwaps, setAcceptedSwaps] = useState([]);
  const [acceptedSwapError, setAcceptedSwapError] = useState("");
  const [boostError, setBoostError] = useState("");
  const [planRequests, setPlanRequests] = useState([]);
  const [planError, setPlanError] = useState("");
  const [expiryEmails, setExpiryEmails] = useState([]);
  const [proofQueue, setProofQueue] = useState([]);
  const [proofError, setProofError] = useState("");
  const [expiryEmailError, setExpiryEmailError] = useState("");
  // Milestone 20 (M-6): dispute evidence links open through
  // short-lived signed URLs (the evidence-media bucket goes
  // private) — stored URLs are the fallback until then.
  const signedEvidenceUrls = useSignedEvidenceUrls(
    selectedEvidence.map((e) => e.url)
  );
  // 2026-12-17: waybill/receipt live in the private evidence bucket;
  // stored public URLs 403, so mint signed ones and gate Approve on
  // a signed URL actually existing (no blind approval).
  const signedProofUrls = useSignedEvidenceUrls(
    proofQueue.flatMap((o) => [o.waybill_photo, o.receipt_photo])
  );
  const proofHref = (u) => {
    const s = signedProofUrls.get(u);
    return s && s !== u && safeMediaHref(s) ? s : undefined;
  };

  const isOwner = isOwnerUser(user);

  // Morning deep check 2026-12-05: every team action ended with
  // load(), which set loading true and blanked the whole panel to
  // "Loading…" while it re-read — the team lost their place after
  // every resolve / refund / payout. A silent re-read (silent=true)
  // refreshes the lists behind the panel instead, the same pattern
  // OrderDetail uses. Silent re-reads do not arm the load timer
  // either: the timer's "Could not load the team panel" error
  // belongs to the first load, not a post-action refresh.
  const load = useCallback(async (silent = false) => {
    const gen = ++loadGenRef.current;
    if (!isOwner) {
      if (!silent) setLoading(false);
      return;
    }
    if (!silent) setLoading(true);
    setError("");
    if (!silent) armLoadTimer();
    // Night deep check 2026-11-29: the five core lists used to load
    // in one Promise.all — one failure (e.g. disputes) blanked all
    // five AND left "Could not load the team panel." over sections
    // that loaded fine on their own. Each list now settles on its
    // own, and the banner names only the lists that actually failed.
    const [disputesRes, logRes, frozenRes, heldRes, lockedRes, lockedPinsRes] = await Promise.allSettled([
      withTimeout(fetchAllDisputes()),
      withTimeout(fetchSecurityLog(100)),
      withTimeout(fetchFrozenOrders()),
      withTimeout(fetchHeldOrders(user)),
      withTimeout(fetchLockedHandoffs()),
      withTimeout(fetchLockedPins()),
    ]);
    if (gen !== loadGenRef.current) return;
    const failedLists = [];
    if (disputesRes.status === "fulfilled") setDisputes(disputesRes.value || []);
    else failedLists.push("disputes");
    if (logRes.status === "fulfilled") setSecurityLog(logRes.value || []);
    else failedLists.push("security log");
    if (frozenRes.status === "fulfilled") setFrozenOrders(frozenRes.value || []);
    else failedLists.push("frozen orders");
    if (heldRes.status === "fulfilled") setHeldOrders(heldRes.value || []);
    else failedLists.push("held orders");
    if (lockedRes.status === "fulfilled") setLockedHandoffs(lockedRes.value || []);
    else failedLists.push("locked handoffs");
    if (lockedPinsRes.status === "fulfilled") setLockedPins(lockedPinsRes.value || []);
    else failedLists.push("locked delivery PINs");
    if (failedLists.length > 0) {
      setError(
        `Could not load: ${failedLists.join(", ")}. The other sections below loaded on their own — try again for the failed ones.`
      );
    } else {
      // A late fetch heals the page: the timer may have set the
      // error while these lists were still in flight.
      setError("");
    }
    if (loadTimerRef.current) {
      clearTimeout(loadTimerRef.current);
      loadTimerRef.current = null;
    }
    setLoading(false);
    // Milestone 17: pending verifications load separately, so a
    // problem with them (e.g. the milestone-17.sql rules not run
    // yet) shows a note on that section instead of blanking the
    // whole team panel with an error.
    // Morning deep check 2026-12-06: a failed re-read used to
    // wipe the previously loaded list (setX([]) in every catch
    // below), unlike the core lists above which keep theirs. The
    // lists start empty, so a first-load failure looks the same;
    // a re-read failure now keeps the list and shows the note.
    // Morning 2026-12-28: secondary lists load in parallel (was
    // sequential 15s ceilings = panel locked for minutes after a
    // money action). Each keeps its own error note.
    await Promise.all([
      (async () => {
      try {
        const pending = await withTimeout(fetchPendingVerifications());
        if (gen === loadGenRef.current) setPendingVerifications(pending || []);
        if (gen === loadGenRef.current) setPendingError("");
      } catch (err) {
        if (gen === loadGenRef.current) setPendingError(err?.message || "Could not load pending verifications.");
      }
      // Milestone 19, Decision 5: stuck shipped orders load
      // separately too, for the same reason — a problem here must
      // not blank the rest of the panel.
      })(),
      (async () => {
      try {
        const stale = await withTimeout(fetchStaleShippedOrders(user));
        if (gen === loadGenRef.current) setStaleShipped(stale || []);
        if (gen === loadGenRef.current) setStaleError("");
      } catch (err) {
        if (gen === loadGenRef.current) setStaleError(err?.message || "Could not load stuck shipped orders.");
      }
      // Milestone 19 follow-up: stuck money orders, same pattern.
      })(),
      (async () => {
      try {
        const stuck = await withTimeout(fetchStuckMoneyOrders(user));
        if (gen === loadGenRef.current) setStuckMoney(stuck || []);
        if (gen === loadGenRef.current) setStuckError("");
      } catch (err) {
        if (gen === loadGenRef.current) setStuckError(err?.message || "Could not load stuck money orders.");
      }
      // Night deep check 2026-12-10: stuck listings, same pattern.
      })(),
      (async () => {
      try {
        const stuck = await withTimeout(fetchStuckReservedListings(user));
        if (gen === loadGenRef.current) setStuckListings(stuck || []);
        if (gen === loadGenRef.current) setStuckListingsError("");
      } catch (err) {
        if (gen === loadGenRef.current) setStuckListingsError(err?.message || "Could not load stuck listings.");
      }
      // Milestone 20 (APP-9): paid-but-unconfirmed orders, same
      // pattern — a problem here must not blank the rest of the panel.
      })(),
      (async () => {
      try {
        const paid = await withTimeout(fetchPaidOrders(user));
        if (gen === loadGenRef.current) setPaidOrders(paid || []);
        if (gen === loadGenRef.current) setPaidError("");
      } catch (err) {
        if (gen === loadGenRef.current) setPaidError(err?.message || "Could not load paid orders.");
      }
      // Milestone 20 (M-2): pending boost purchase requests, same
      // pattern. The table arrives with the Milestone 20 SQL; until
      // then this shows a plain note instead of a queue.
      })(),
      (async () => {
      try {
        const boosts = await withTimeout(fetchBoostRequests());
        if (gen === loadGenRef.current) setBoostRequests(boosts || []);
        if (gen === loadGenRef.current) setBoostError("");
      } catch (err) {
        if (gen === loadGenRef.current) setBoostError(err?.message || "Could not load boost requests.");
      }
      // Night deep check 2026-12-07: every secondary list above has
      // settled now (or failed with its own note) — the sections may
      // show their real empty lines.
      })(),
      (async () => {
      try {
        const acc = await withTimeout(fetchAcceptedSwaps()).catch(() => ({ rows: [], notOn: true }));
        if (gen === loadGenRef.current) setAcceptedSwaps(acc.rows || []);
        if (gen === loadGenRef.current) setAcceptedSwapError(acc.notOn ? "Accepted-swap cancel is not switched on yet — milestone-72 has not run." : acc.error || "");
        const swap = await withTimeout(fetchPendingSwapEstimates());
        if (gen === loadGenRef.current) setSwapEstimates(swap.rows || []);
        if (gen === loadGenRef.current) setSwapEstimateError(swap.notOn
          ? "Swap estimates are not switched on yet — milestone-59 has not run."
          : swap.error || "");
      } catch (err) {
        if (gen === loadGenRef.current) setSwapEstimateError(err?.message || "Could not load swap estimates.");
      }
      })(),
      (async () => {
      try {
        const plans = await withTimeout(fetchPlanRequests());
        if (gen === loadGenRef.current) { setPlanRequests(plans || []); setPlanError(""); }
      } catch (err) { if (gen === loadGenRef.current) setPlanError(err?.message || "Could not load plan requests."); }
      })(),
      (async () => {
      try {
        const proofs = await withTimeout(fetchShippingProofQueue());
        if (gen === loadGenRef.current) { setProofQueue(proofs || []); setProofError(""); }
      } catch (err) { if (gen === loadGenRef.current) setProofError(err?.message || "Could not load shipping proofs."); }
      })(),
      (async () => {
      try {
        const emails = await withTimeout(fetchExpiryEmailQueue());
        if (gen === loadGenRef.current) { setExpiryEmails(emails || []); setExpiryEmailError(""); }
      } catch (err) { if (gen === loadGenRef.current) setExpiryEmailError(err?.message || "Could not load expiry emails."); }
      })(),
    ]);
    if (gen !== loadGenRef.current) return;
    setSecondaryLoading(false);
  }, [isOwner, user]);

  useEffect(() => {
    load();
    return () => {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
    };
  }, [load]);

  async function handleApproveProof(order) {
    if (actionRef.current) return;
    if (!window.confirm(`Approve the shipping proof for order ${order.code}? This unlocks the seller's 50% shipping advance and cannot be undone.`)) return;
    actionRef.current = `proof-${order.id}`;
    setBusyAction(actionRef.current);
    try {
      await withTimeout(approveShippingProof(order.id));
      setNotice(`Shipping proof approved for ${order.code} — the seller can now release the 50% advance.`);
      setProofError("");
      await load(true);
    } catch (err) {
      setProofError(err?.message || "Could not approve that shipping proof.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function handleSetSwapEstimate(listing) {
    const input = swapEstimateInputs[listing.id] || {};
    const amount = Number(input.amount);
    if (!Number.isInteger(amount) || amount <= 0 || amount > 50000000) {
      setSwapEstimateError("Put the official estimate (whole numbers, up to 50,000,000).");
      return;
    }
    if (actionRef.current) return;
    if (!window.confirm(`Set the official estimate for "${listing.title}" to ${formatMoney(amount, listing.currency || "NGN")}${input.conditionChecked === true ? ' with the "Condition checked" badge' : ""}?`)) return;
    actionRef.current = `swap-estimate-${listing.id}`;
    setBusyAction(actionRef.current);
    try {
      await withTimeout(setSwapEstimate(listing.id, amount, input.note || "", input.conditionChecked === true));
      setNotice(`Team estimate set for "${listing.title}": ${formatMoney(amount, listing.currency || "NGN")}.`);
      setSwapEstimateError("");
      // 2026-12-15: clear the inputs so a second review never
      // starts with the amount/note/condition tick pre-filled.
      setSwapEstimateInputs((prev) => { const next = { ...prev }; delete next[listing.id]; return next; });
      await load(true);
    } catch (err) {
      setSwapEstimateError(err?.message || "Could not set that estimate.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function handleCancelSwap(swap) {
    if (actionRef.current) return;
    const received = swap.owner_received_at || swap.offerer_received_at;
    if (!window.confirm(`Cancel the accepted swap for "${swap.listing_title}"? Both sides are notified${swap.top_up_status === "held" ? " and the held top-up must be returned by hand" : ""}.${received ? " WARNING: one side already received an item \u2014 cancelling refunds the money and relists, so that side could keep the item AND get money back. Resolve the dispute instead unless you are sure." : ""}`)) return;
    actionRef.current = `swap-cancel-${swap.offer_id}`;
    setBusyAction(actionRef.current);
    try {
      await withTimeout(adminCancelSwap(swap.offer_id));
      setNotice(`Accepted swap for "${swap.listing_title}" cancelled — both sides notified.`);
      setAcceptedSwapError("");
      await load(true);
    } catch (err) {
      setAcceptedSwapError(err?.message || "Could not cancel that swap.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function handleTopup(swap, status) {
    if (actionRef.current) return;
    const words = { held: "mark the top-up money as received and held", released: "release the held top-up to the listing owner", refunded: "mark the top-up as returned to the offerer" }[status];
    if (!window.confirm(`For "${swap.listing_title}": ${words} (${formatMoney(swap.top_up_amount ?? swap.money_amount ?? 0, swap.currency || "NGN")})? Only do this after the money really moved by hand.`)) return;
    actionRef.current = `swap-topup-${swap.offer_id}`;
    setBusyAction(actionRef.current);
    try {
      await withTimeout(adminSetSwapTopup(swap.offer_id, status));
      setNotice(`Top-up for "${swap.listing_title}" marked ${status}.`);
      setAcceptedSwapError("");
      await load(true);
    } catch (err) {
      setAcceptedSwapError(err?.message || "Could not move that top-up.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function handleResolveSwapDispute(swap) {
    if (actionRef.current) return;
    if (!window.confirm("Resolve this swap dispute and let both sides continue the exchange steps?")) return;
    actionRef.current = `swap-resolve-${swap.offer_id}`;
    setBusyAction(actionRef.current);
    try {
      await withTimeout(adminResolveSwapDispute(swap.offer_id));
      setNotice("Swap dispute resolved \u2014 both sides can continue.");
      setAcceptedSwapError("");
      await load(true);
    } catch (err) {
      setAcceptedSwapError(err?.message || "Could not resolve that dispute.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function openDispute(dispute) {
    // (2026-12-12 morning check) Never switch disputes while a
    // team action is running: its completion would write the
    // first dispute's order/notice into the second one's screen,
    // and the next money tap could act on the wrong order.
    if (actionRef.current) {
      setError("Another team action is still running — wait for it to finish before opening another dispute.");
      return;
    }
    // A second Review tap while the first is still loading used to
    // let the slower reply win — the detail could show the WRONG
    // order's evidence under this dispute. The token below drops
    // any reply that is no longer the latest tap.
    const request = ++disputeRequest.current;
    setSelectedId(dispute.id);
    setSelectedOrder(null);
    setSelectedEvidence([]);
    setResolutionNote("");
    setResolutionOutcome("refund_return");
    setReturnShipping(null);
    setReturnCost("");
    setReturnDiscount("");
    setPartialAmount("");
    setPartialReason("");
    setPartialRemaining(null);
    setPartialSent(null);
    setSellerFlagged(null);
    setFlagReason("");
    // (M56) M4: the booking ref and shipping-fee inputs are NOT
    // reset here — opening a second dispute kept the first one's
    // values in the boxes. Cleared on submit only is not enough.
    setBookingRef("");
    setShippingFeeAmounts({});
    setNotice("");
    setError("");
    setLoadingDispute(true);
    try {
      const [order, rows, ship, sent] = await Promise.all([
        withTimeout(fetchOrder(dispute.order_id)),
        withTimeout(fetchEvidenceForOrder(dispute.order_id)),
        withTimeout(fetchReturnShipping(dispute.order_id)),
        // Milestone 51: auxiliary reads — a failed one must not
        // brick the dispute review. The partial sum is display
        // only (the RPC enforces the cap); a failed flag read
        // leaves the state unknown and the buttons still work.
        withTimeout(partialReleased(dispute.order_id)).catch(() => null),
      ]);
      if (request !== disputeRequest.current) return;
      setSelectedOrder(order);
      setSelectedEvidence(rows || []);
      setReturnShipping(ship);
      if (ship) {
        setReturnCost(String(ship.cost));
        setReturnDiscount(String(ship.gig_discount || 0));
      }
      setPartialSent(sent);
      // The seller id is known only once the order loads — the
      // flag read runs after, with the same token check.
      if (order?.seller_id) {
        const flagged = await withTimeout(fetchVerificationFlagged(order.seller_id)).catch(() => "unknown");
        if (request !== disputeRequest.current) return;
        setSellerFlagged(flagged);
      }
    } catch (err) {
      if (request !== disputeRequest.current) return;
      setError(err?.message || "Could not load this dispute.");
    } finally {
      if (request === disputeRequest.current) setLoadingDispute(false);
    }
  }

  // Morning deep check 2026-12-08: team actions used to await with
  // no ceiling — a hung connection left the button on its busy
  // label and the shared actionRef held until reload, and the team
  // could not tell whether the money had moved. The ~15s ceiling
  // (withTimeout, above) frees the action; on a timeout this
  // helper re-reads the page (load(true)) so the screen shows the
  // true state before any retry, and reports it. Returns true
  // when the error was a timeout (the caller then skips its own
  // error). Callers with a different truth to check pass their
  // own message.
  // Morning deep check 2026-12-09: Admin's withTimeout rejects
  // with "Network timed out — …", not "Timed out" like the other
  // pages' helpers — the old check never matched, so a timeout
  // during a team money action showed the raw network error and
  // never re-read the page. Accept both wordings.
  async function timedOut(
    err,
    message = "The connection timed out — the page refreshed to the latest status. Check it before trying again."
  ) {
    if (
      err?.message !== "Timed out" &&
      !String(err?.message || "").startsWith("Network timed out")
    )
      return false;
    try {
      await load(true);
    } catch {
      // Refresh failed — the message below already says to check.
    }
    setError(message);
    return true;
  }

  async function handleResolve(e) {
    e.preventDefault();
    if (!selectedId) return;
    // Entry guard: the button only disables after a re-render, so
    // a double-tap (or Enter while resolving) ran resolve twice.
    // Morning deep check 2026-12-01 (M2): the state-only guard is
    // now backed by the shared synchronous actionRef, like the
    // refund/cancel/boost handlers below.
    if (resolving || actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    if (loadingDispute || !selectedOrder) { // 2026-12-13: no resolve before order loads
      setError("Wait for the order to load first, then resolve.");
      return;
    }
    // Deep check 2026-12-21: resolving unfreezes the order and the
    // outcome binds the money (M84) — one accidental tap must not
    // decide it. Confirm naming the outcome.
    if (!window.confirm(`Resolve this dispute as "${DISPUTE_OUTCOME_LABELS[resolutionOutcome] || resolutionOutcome}"? This unfreezes the order and the outcome decides where the held money can go.`)) return;
    actionRef.current = `resolve-${selectedId}`;
    // Milestone 20 (APP-16): a resolution note is required — the
    // team must say how a dispute was decided. The lib refuses a
    // note under 5 characters too; this stops the click early with
    // the same plain words.
    if (resolutionNote.trim().length < 5) {
      actionRef.current = "";
      setError("Write a short note saying how this was resolved (at least 5 characters).");
      return;
    }
    // Morning deep check 2026-12-10: a partial release needs an
    // OPEN dispute (partial_release_order refuses without one), so
    // resolving 'release_part' before sending the part strands it
    // — the view closes and the RPC would refuse, leaving only a
    // full manual release. The part goes first; resolve after.
    // Re-check the sum fresh here: the loaded value is display
    // only and its read is best-effort, so a failed read must not
    // block a real resolve with a plain wrong reason.
    if (resolutionOutcome === "release_part") {
      const sent = await withTimeout(partialReleased(selectedOrder?.id)).catch(() => null);
      if (sent === null) {
        actionRef.current = "";
        setError("Could not check how much of the money was already sent — check your connection and try again.");
        return;
      }
      if (!(sent > 0)) {
        actionRef.current = "";
        setError("Send the seller's part first (above) — a partial release needs an open dispute, and resolving closes it.");
        return;
      }
    }
    setError("");
    setNotice("");
    setResolving(true);
    try {
      await withTimeout(resolveDispute(selectedId, { resolutionNote, outcome: resolutionOutcome }));
      // Milestone 51: resolving 'refund and return' does NOT block
      // a release by itself — that is the open HIGH decision. Say
      // so here, at the exact moment it matters: the team must
      // send the refund by hand now, before anyone releases.
      setNotice(
        resolutionOutcome === "refund_return"
          ? "Dispute marked resolved — refund and return. Send the refund by hand NOW. A release is blocked in the database, but the buyer is still waiting for their money."
          : "Dispute marked resolved. No money moved — use the manual release or refund steps if money needs to move."
      );
      setSelectedId(null);
      setSelectedOrder(null);
      setSelectedEvidence([]);
      setResolutionNote("");
      setResolutionOutcome("refund_return");
      setReturnShipping(null);
      setPartialRemaining(null);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not resolve this dispute.");
    } finally {
      actionRef.current = "";
      setResolving(false);
    }
  }

  // Milestone 51 — record the return-shipping split for this
  // dispute: the cost of sending the parcel back, split equally
  // between buyer and seller after any GIG discount. The shares go
  // to a PulseMarket account by hand (Moniepoint bridge) — this
  // only records the split, never moves money.
  async function handleSaveReturnSplit(e) {
    e.preventDefault();
    if (!selectedOrder) return;
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    // 2026-12-15: validate before the RPC — empty box saved ₦0,
    // negatives / discount over cost went straight through.
    const cost = Number(returnCost); const discount = Number(returnDiscount) || 0;
    if (!Number.isInteger(cost) || cost < 0 || !Number.isInteger(discount) || discount < 0 || discount > cost) {
      setError("Return cost must be a whole number of 0 or more, and the discount cannot be more than the cost.");
      return;
    }
    if (cost > (selectedOrder.total || 0)) {
      setError(`Return cost is more than the whole order total (${formatMoney(selectedOrder.total, selectedOrder.currency)}) — check the amount before saving.`);
      return;
    }
    if (!window.confirm(`Save the return-shipping split for order ${selectedOrder.code}? Cost ${formatMoney(cost, selectedOrder.currency)}, GIG discount ${formatMoney(discount, selectedOrder.currency)} — buyer and seller each pay half of what is left, by hand to the PulseMarket account.`)) return;
    setError("");
    setNotice("");
    actionRef.current = `return-split-${selectedOrder.id}`;
    setBusyAction(`return-split-${selectedOrder.id}`);
    try {
      const row = await withTimeout(
        recordReturnShipping(selectedOrder.id, {
          cost,
          gigDiscount: discount,
          disputeId: selectedId,
        })
      );
      setReturnShipping(row);
      setNotice(
        `Return shipping saved — ${formatMoney(row.cost, selectedOrder.currency)} cost, ${formatMoney(row.gig_discount, selectedOrder.currency)} GIG discount, buyer pays ${formatMoney(row.buyer_share, selectedOrder.currency)}, seller pays ${formatMoney(row.seller_share, selectedOrder.currency)}. Each side sends their share to the PulseMarket account by hand.`
      );
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not save the return shipping split.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function handleMarkSharePaid(side) {
    if (!selectedOrder) return;
    if (!window.confirm(`Mark the ${side}'s return-shipping share as paid for order ${selectedOrder.code}? Check the money really arrived first.`)) return;
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    setError("");
    setNotice("");
    actionRef.current = `return-paid-${side}-${selectedOrder.id}`;
    setBusyAction(`return-paid-${side}-${selectedOrder.id}`);
    try {
      const row = await withTimeout(markReturnSharePaid(selectedOrder.id, side));
      setReturnShipping(row);
      setNotice(`Marked the ${side}'s return-shipping share as paid.`);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not mark the share as paid.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Night deep check 2026-12-09: the "book the return" step had no
  // app function behind it — both shares must be in first.
  async function handleBookReturn(e) {
    e.preventDefault();
    if (!selectedOrder) return;
    if (!window.confirm(`Book the return for order ${selectedOrder.code}? The split locks after this.`)) return;
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    setError("");
    setNotice("");
    actionRef.current = `return-book-${selectedOrder.id}`;
    setBusyAction(`return-book-${selectedOrder.id}`);
    try {
      const row = await withTimeout(markReturnBooked(selectedOrder.id, bookingRef));
      setReturnShipping(row);
      setBookingRef("");
      setNotice(`Return booked (ref ${row.booking_ref}). The split is now locked.`);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not book the return.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 51 — send part of the held money to the seller while
  // the dispute is open (the buyer is not cooperating). The server
  // caps it at what the seller is still owed and returns the
  // remainder.
  async function handlePartialRelease(e) {
    e.preventDefault();
    if (!selectedOrder) return;
    if (!["shipped", "delivered"].includes(selectedOrder.status)) {
      setError("Part-release opens after the order is shipped or delivered — the server refuses it while the money is only held.");
      return;
    }
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    const amount = Number(partialAmount) || 0;
    // Night deep check 2026-12-09: an empty/0 amount used to reach
    // the confirm ("Send ₦0 … This cannot be undone") and only fail
    // after confirming. Refuse it before the confirm.
    if (amount <= 0 || !Number.isInteger(amount)) { // 2026-12-31: 10.5 reached confirm, server rejects decimals
      setError("Enter a whole amount over 0 to send to the seller.");
      return;
    }
    if (!partialReason.trim()) { setError("Write the reason first — the server requires it."); return; }
    if (
      !window.confirm(
        `Send ${formatMoney(amount, selectedOrder.currency)} of the held money to the seller now? This cannot be undone — the money leaves the hold.`
      )
    ) {
      return;
    }
    setError("");
    setNotice("");
    actionRef.current = `partial-${selectedOrder.id}`;
    setBusyAction(`partial-${selectedOrder.id}`);
    try {
      const remaining = await withTimeout(
        partialReleaseToSeller(selectedOrder.id, amount, partialReason)
      );
      setPartialRemaining(remaining);
      // Morning deep check 2026-12-11: the sent total was added
      // optimistically — if the call timed out after landing
      // server-side, the shown total stayed stale until reload.
      // Re-read the real total instead (the RPC already refuses
      // over-remainder amounts, so no double-send follows either
      // way).
      const sent = await partialReleased(selectedOrder.id).catch(() => null);
      if (sent !== null) setPartialSent(sent);
      setPartialAmount("");
      setPartialReason("");
      setNotice(
        `Sent ${formatMoney(amount, selectedOrder.currency)} to the seller. The seller is still owed ${formatMoney(remaining, selectedOrder.currency)} on this order.`
      );
    } catch (err) {
      // 2026-12-20: timeout may have landed — refresh sent total
      // before any retry so the same amount is not sent twice.
      const sent = await partialReleased(selectedOrder.id).catch(() => null);
      if (sent !== null) setPartialSent(sent);
      if (!(await timedOut(err))) setError(err?.message || "Could not send part of the held money.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Morning deep check 2026-12-11 (M55 M2): set the confirmed
  // shipping fee on an international order (no fee shown at
  // checkout) or a domestic "far" estimate, before the money is
  // held. The RPC re-prices the total; the buyer is notified to
  // top up the difference, and the team confirms the NEW total
  // in confirmReceipt.
  async function handleSetShippingFee(e, orderArg = null) {
    e.preventDefault();
    // 2026-12-19: form lived only inside dispute detail, but disputes
    // need held+ orders — reserved/paid could never be repriced.
    // Paid orders now pass their order in directly.
    const ord = orderArg || selectedOrder;
    if (!ord) return;
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    const fee = Math.floor(Number(shippingFeeAmounts[ord.id]) || 0);
    if (fee <= 0) {
      setError("Enter a shipping fee over 0.");
      return;
    }
    const oldFee = ord.shipping_fee || 0;
    const oldCarrier = oldFee - (ord.handling_fee || 0);
    if (fee === oldCarrier) {
      setError("That is already the shipping fee on this order.");
      return;
    }
    // Entered fee is carrier-only; server adds 5% handling.
    const newShipping = fee + Math.round(fee * 0.05);
    const newTotal = (ord.total || 0) - oldFee + newShipping;
    // (M56) L1: a fee drop used to say the buyer "tops up -₦500",
    // and there was no sanity check at all — a stray zero could set
    // a ₦750,000 shipping fee. Over ₦100,000 is almost certainly a
    // typo (the dearest small-parcel GIG quote is a few thousand).
    // 2026-12-15: same cap as orders.js — flat 100,000 blocked
    // legit NGN carrier quotes; the lib fix was dead via this UI.
    if (fee > ((ord.currency || "NGN") === "NGN" ? 2000000 : 100000)) {
      setError("That shipping fee looks too high — check it and try again.");
      return;
    }
    const diff = newShipping - oldFee;
    const topupLine =
      diff > 0
        ? `the buyer tops up ${formatMoney(diff, ord.currency)} before the money is held`
        : diff < 0
          ? `the total drops by ${formatMoney(-diff, ord.currency)} — the buyer is owed that back`
          : "the total stays the same";
    if (
      !window.confirm(
        `Set shipping for order ${ord.code} to carrier ${formatMoney(fee, ord.currency)} + 5% handling ${formatMoney(Math.round(fee * 0.05), ord.currency)} = ${formatMoney(newShipping, ord.currency)}? The total becomes ${formatMoney(newTotal, ord.currency)} — ${topupLine}.`
      )
    ) {
      return;
    }
    setError("");
    setNotice("");
    actionRef.current = `shipfee-${ord.id}`;
    setBusyAction(`shipfee-${ord.id}`);
    try {
      const returnedTotal = await withTimeout(
        setConfirmedShippingFee(ord.id, fee, user)
      );
      // (2026-12-12 morning check) Timed: a hung notice used to
      // hold every team action until reload, after the fee had
      // already changed. Wording follows the direction of the
      // change — a fee drop is money owed back, not a top-up.
      const toldBuyer = await withTimeout(
        notifyUser(ord.buyer_id, {
          kind: "order",
          title: "Shipping fee confirmed",
          body: `Shipping for order ${ord.code} is ${formatMoney(newShipping, ord.currency)} (includes handling) — the new total is ${formatMoney(returnedTotal ?? newTotal, ord.currency)}.${diff > 0 ? ` Transfer the ${formatMoney(diff, ord.currency)} difference to the PulseMarket account (never directly to the seller), then tell the team so they can confirm it held and book the parcel.` : diff < 0 ? ` PulseMarket owes you ${formatMoney(-diff, ord.currency)} back — the team will return that difference.` : ""}`,
          link: `/order/${ord.id}`,
          orderId: ord.id,
        })
      ).catch(() => false);
      setShippingFeeAmounts((m) => ({ ...m, [ord.id]: "" })); await load(true).catch(() => {});
      const fresh = await withTimeout(fetchOrder(ord.id)).catch(() => null);
      if (fresh) if (!orderArg) setSelectedOrder(fresh);
      // (M56) M3: the notice used to be sent fire-and-forget and
      // the team was always told "The buyer was told to top up" —
      // but a kind-'order' notice is silently dropped when the
      // buyer turned order notices off. Say plainly when it did
      // not land, so the team tells them by chat instead.
      setNotice(
        toldBuyer
          ? `Shipping fee set to ${formatMoney(newShipping, ord.currency)} (carrier ${formatMoney(fee, ord.currency)} + 5% handling) — the total is now ${formatMoney(returnedTotal ?? newTotal, ord.currency)}. The buyer was told.${diff < 0 ? " Return the difference to the buyer." : ""}`
          : `Shipping fee set to ${formatMoney(newShipping, ord.currency)} (carrier ${formatMoney(fee, ord.currency)} + 5% handling) — the total is now ${formatMoney(returnedTotal ?? newTotal, ord.currency)}. The buyer was NOT told — the notice could not be sent (they may have order notices off). Tell them by chat.${diff < 0 ? " Return the difference to the buyer." : ""}`
      );
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not set the shipping fee.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 51 — pause / unpause the seller's account. The seller
  // must cooperate with the dispute — send their evidence, answer
  // within 48 hours, accept the return — or the team withholds
  // their money and pauses the account until settled.
  async function handleFlagSeller(flag) {
    if (!selectedOrder?.seller_id) return;
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    // Morning deep check 2026-12-29: take the guard BEFORE the
    // first await — double-tap ran two flag actions and the first
    // finally cleared the second's lock.
    actionRef.current = `flag-${selectedOrder.seller_id}`;
    setBusyAction(`flag-${selectedOrder.seller_id}`);
    let current;
    try { current = await withTimeout(fetchVerificationFlagged(selectedOrder.seller_id)); }
    catch { actionRef.current = ""; setBusyAction(""); setError("Could not check the seller's account state — try again before pausing or unpausing."); return; }
    setSellerFlagged(current);
    if (current === flag) { actionRef.current = ""; setBusyAction(""); setNotice(flag ? "This seller is already paused." : "This seller is already active."); return; }
    if (!window.confirm(flag
      ? `Pause seller ${selectedOrder.seller_id}? They cannot sell or list until the matter is settled.`
      : `Unpause seller ${selectedOrder.seller_id}? They can sell and list again.`)) { actionRef.current = ""; setBusyAction(""); return; }
    setError("");
    setNotice("");
    try {
      await withTimeout(setVerificationFlagged(selectedOrder.seller_id, flag, flagReason));
      setSellerFlagged(flag);
      setFlagReason("");
      setNotice(flag ? "Seller account paused — they cannot sell or list until this is settled." : "Seller account active again.");
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not change the seller's account.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 20 (APP-9): cancel a paid-but-unconfirmed order by
  // hand. The buyer already transferred, so the team returns the
  // money by hand — cancelOrder() writes the manual return to the
  // security log. Confirm first: this cannot be undone.
  async function handleCancelPaid(order) {
    // Night deep check 2026-12-06: the guard used to sit AFTER the
    // confirm — the team answered "OK" and then nothing happened,
    // silently, because another action was running. Check first,
    // and say so instead of returning silently.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    if (
      !window.confirm(
        `Cancel paid order ${order.code}? The buyer already transferred ${formatMoney(
          order.total,
          order.currency
        )} — the team returns it to them by hand. The cancel is written to the security log.`
      )
    ) {
      return;
    }
    setError("");
    setNotice("");
    actionRef.current = `cancel-paid-${order.id}`;
    setBusyAction(`cancel-paid-${order.id}`);
    try {
      await withTimeout(cancelOrder(order.id, user));
      setNotice(`Paid order ${order.code} cancelled — return the transfer to the buyer by hand.`);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not cancel this order.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 20 (M-2): confirm a boost purchase — the payment
  // arrived by hand, so mark the request paid and apply the boost
  // to the listing. No bank details anywhere: the team confirms
  // the payment outside the app.
  async function handleConfirmBoost(row) {
    // Night deep check 2026-12-06: guard before the confirm (see
    // handleCancelPaid) — answering "OK" to a confirm that then
    // silently does nothing looks like a dead button.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    if (
      !window.confirm(
        `Confirm boost ${boostRequestLabel(row)} for listing ${row.listing_id} (seller ${row.user_id || "unknown"})? The payment has arrived by hand — this marks the request paid and applies the boost.`
      )
    ) {
      return;
    }
    setError("");
    setNotice("");
    actionRef.current = `boost-${row.id}`;
    setBusyAction(`boost-${row.id}`);
    try {
      await withTimeout(confirmBoostPurchase(row));
      setNotice("Boost confirmed — the listing is boosted now.");
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not confirm this boost.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  async function handlePlan(row, action) {
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    const label = row.plan_months === 12 ? "1 year" : `${row.plan_months} months`;
    if (!window.confirm(action === "activate"
      ? `Activate the ${label} plan (${formatMoney(row.amount, "NGN")}) for user ${row.user_id}? Confirm only after the payment has arrived by hand.`
      : `Cancel this ${label} plan request for user ${row.user_id}?`)) return;
    setError(""); setNotice("");
    actionRef.current = `plan-${row.id}`; setBusyAction(`plan-${row.id}`);
    try {
      if (action === "activate") {
        await withTimeout(activatePlan(row.id));
        setNotice(`Plan activated (${label}) — listings extended, boosts included.`);
        notifyUser(row.user_id, {
          kind: "system", title: "Your PulseMarket plan is active",
          body: `Your ${label} plan is on: listings stay live for the whole plan and included boosts are ready in My listings.`,
          link: "/wallet",
        });
      } else {
        await withTimeout(cancelPlanRequest(row.id));
        setNotice("Plan request cancelled.");
      }
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not update that plan.");
    } finally { actionRef.current = ""; setBusyAction(""); }
  }

  async function handleExpiryEmailSent(row) {
    if (actionRef.current) return;
    actionRef.current = `expiry-email-${row.id}`; setBusyAction(`expiry-email-${row.id}`);
    try {
      await withTimeout(markExpiryEmailSent(row.id));
      setNotice("Expiry email marked sent.");
      await load(true);
    } catch (err) {
      setExpiryEmailError(err?.message || "Could not mark that email sent.");
    } finally { actionRef.current = ""; setBusyAction(""); }
  }

  // Held order whose seller never ships (or shipped order whose
  // buyer never confirms): refund the buyer item + shipping (the
  // fees stay with PulseMarket — owner decision 2026-11-26) and
  // put the listing back to active. Needs the milestone-20
  // database rule — until it runs this reports the database error
  // and refunds nothing.
  async function handleRefundHeld(order, alreadyShipped = false) {
    // Night deep check 2026-12-06: guard before the confirm (see
    // handleCancelPaid) — answering "OK" to a confirm that then
    // silently does nothing looks like a dead button.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    // (2026-12-12 morning check) Take the guard BEFORE the await
    // below: it used to be taken after the confirm, so a second
    // tap during the read stacked a parallel refund flow.
    actionRef.current = `refund-${order.id}`;
    setBusyAction(`refund-${order.id}`);
    // Night deep check 2026-12-10: the confirm used item + shipping,
    // but a partial release already paid to the seller comes out of
    // the refund — show what the buyer actually gets back. A failed
    // read blocks the confirm instead of showing a wrong amount.
    let refundTotal;
    try {
      const partial = await withTimeout(partialReleased(order.id));
      let carrierBack = (order.shipping_fee || 0) - (order.handling_fee || 0);
      if (order.gig_direct_pay) { // carrier back only if GIG unpaid (lib/orders.js rule)
        const drop = await fetchGigDropoff(order.id);
        // No dropoff row = GIG never paid (same rule as lib/orders.js);
        // only a paid row keeps the carrier pot with PulseMarket.
        if (drop?.paid_at) carrierBack = 0;
      }
      refundTotal = Math.max(0, (order.item_price || 0) + carrierBack - partial);
    } catch {
      actionRef.current = "";
      setBusyAction("");
      setError("Could not check the money already sent to the seller — try again.");
      return;
    }
    if (
      !window.confirm(
        alreadyShipped
          ? `Refund order ${order.code}? This order already SHIPPED — the parcel may be with the buyer or the transport company. The buyer gets item + shipping back (${formatMoney(
              refundTotal,
              order.currency
            )}) — the fees stay with PulseMarket — and the listing goes back to active. Only refund if the parcel cannot still be delivered.`
          : `Refund order ${order.code}? The buyer gets item + shipping back (${formatMoney(
              refundTotal,
              order.currency
            )}) — the fees stay with PulseMarket — and the listing goes back to active.`
      )
    ) {
      actionRef.current = "";
      setBusyAction("");
      return;
    }
    setError("");
    setNotice("");
    try {
      const { note } = await withTimeout(refundHeldOrder(order.id, user));
      setNotice(note || "Order refunded.");
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not refund this order.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Locked handoff: 5 wrong codes bricked the meetup, so the held
  // money can neither be delivered nor released. Unlocking resets
  // the attempt count; it does not unflag the buyer. Confirm first:
  // one stray tap used to reset the lock with no warning.
  async function handleUnlockHandoff(order) {
    // Night deep check 2026-12-06: guard before the confirm (see
    // handleCancelPaid) — answering "OK" to a confirm that then
    // silently does nothing looks like a dead button.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    if (
      !window.confirm(
        `Unlock the handoff for order ${order.code}? The buyer gets 5 fresh tries at the seller code.`
      )
    ) {
      return;
    }
    actionRef.current = `unlock-${order.id}`;
    setError("");
    setNotice("");
    setBusyAction(`unlock-${order.id}`);
    try {
      await withTimeout(unlockHandoff(order.id));
      setNotice(`Handoff unlocked for order ${order.code} — the buyer can try the seller code again.`);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not unlock this handoff.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Locked delivery PIN: 2 wrong PINs bricked the delivery, so the
  // held money can neither be delivered nor released. Unlocking
  // resets the attempt count. Confirm first, same as the handoff
  // unlock above.
  async function handleUnlockPin(order) {
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    if (
      !window.confirm(
        `Unlock the delivery PIN for order ${order.code}? The buyer gets 2 fresh tries at the PIN.`
      )
    ) {
      return;
    }
    actionRef.current = `unlock-pin-${order.id}`;
    setError("");
    setNotice("");
    setBusyAction(`unlock-pin-${order.id}`);
    try {
      await withTimeout(unlockDeliveryPin(order.id));
      setNotice(`Delivery PIN unlocked for order ${order.code} — the buyer can try the PIN again.`);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not unlock this delivery PIN.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 17: open a student's ID photos. The bucket is private,
  // so the photos are fetched with short-lived signed URLs (one hour)
  // made from the storage paths on the verification row — never a
  // public link. Fresh links are reused for 50 minutes, then re-minted.
  // A student with no photos on file has nothing to open.
  // Night deep check 2026-12-08: the storage paths a verification
  // row points at. The signed-URL cache below is keyed by these
  // paths, not just the user — if the student replaces their ID
  // photos / selfie while pending, the old signed URLs must not
  // be reused and Approve must not stay enabled on photos that
  // are no longer the ones under review.
  function verificationPhotoPaths(row) {
    const isOrdinary = row.account_type === "ordinary";
    return {
      front: isOrdinary ? row.face_photo_url : row.id_front_url,
      back: isOrdinary ? row.gov_id_front_url : row.id_back_url,
    };
  }

  // Whether the cached signed URLs are the ones for the photos
  // this row currently points at (see above). A student who
  // resubmits makes the old entry stale, even while it is fresh.
  function photosAreCurrent(cached, row) {
    if (!cached) return false;
    const paths = verificationPhotoPaths(row);
    return cached.frontPath === paths.front && cached.backPath === paths.back;
  }

  async function handleViewPhotos(row) {
    if (viewingPhotos === row.user_id) {
      setViewingPhotos(null);
      return;
    }
    // Night deep check 2026-12-01: no entry guard at all — a fast
    // double-tap minted two signed-URL pairs. Synchronous actionRef
    // guard, like the other Admin handlers (set only once minting
    // actually starts, below — a fresh cached pair returns early
    // without minting).
    // Morning deep check 2026-12-06: the guard used to return
    // silently, so a tap while another mint was in flight did
    // nothing at all and looked like a dead button. Say so.
    if (actionRef.current) {
      setPhotoGuard({
        userId: row.user_id,
        message: "Photos are still opening — wait a moment, then try again.",
      });
      return;
    }
    setViewingPhotos(row.user_id);
    // Signed URLs live for an hour: reuse a cached one only while
    // it is fresh (50 minutes), otherwise mint a new pair — reusing
    // an expired link used to show a broken image with no way to
    // refresh it except reloading the whole list. The cache is
    // also keyed by the photo paths (night deep check 2026-12-08):
    // a student who replaced their photos while pending must not
    // be approved off the old ones, so a path mismatch mints fresh.
    const cached = photoUrls[row.user_id];
    const paths = verificationPhotoPaths(row);
    if (
      cached &&
      cached.frontPath === paths.front &&
      cached.backPath === paths.back &&
      Date.now() - (cached.mintedAt || 0) < 50 * 60 * 1000
    ) {
      // The photos this tap wanted are already open — the guard
      // message, if it was about this student, has served its
      // purpose now.
      if (photoGuard?.userId === row.user_id) setPhotoGuard(null);
      return;
    }
    // The cached links are stale: drop them BEFORE minting new
    // ones, or the screen keeps showing the expired images (broken
    // pictures) while the fresh links are still being made.
    if (cached) {
      setPhotoUrls((prev) => {
        const next = { ...prev };
        delete next[row.user_id];
        return next;
      });
    }
    actionRef.current = `photos-${row.user_id}`;
    // This tap's mint is now in flight — if the guard message was
    // about this student, the retry it asked for has started.
    if (photoGuard?.userId === row.user_id) setPhotoGuard(null);
    setError("");
    setBusyAction(`photos-${row.user_id}`);
    try {
      // Milestone 25: ordinary users have a selfie (+ optional gov
      // ID); students have ID front/back. Same private bucket, same
      // signed-URL flow — only the paths differ.
      // Morning deep check 2026-12-08: minting used to await with
      // no ceiling — a hung connection left the photos stuck
      // opening until reload.
      const isOrdinary = row.account_type === "ordinary";
      const [front, back] = await withTimeout(
        Promise.all([
          verificationIdPhotoUrl(isOrdinary ? row.face_photo_url : row.id_front_url),
          verificationIdPhotoUrl(isOrdinary ? row.gov_id_front_url : row.id_back_url),
        ])
      );
      // Store the paths alongside the URLs — Approve stays
      // enabled only while these are the photos on file (see
      // photosAreCurrent above).
      setPhotoUrls((prev) => ({ ...prev, [row.user_id]: { front, back, frontPath: paths.front, backPath: paths.back, mintedAt: Date.now() } }));
    } catch (err) {
      if (!(await timedOut(err, "The connection timed out — try opening the photos again."))) {
        setError(err?.message || "Could not open the ID photos. Try again.");
      }
      setViewingPhotos(null);
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 17: team decision on one student — APPROVE only.
  // Approving lets them post and chat at once. Rejecting goes
  // through the reason picker below (Decision 3), never through
  // this path, so a rejection always carries a reason.
  async function handleApproveVerification(row) {
    // Approving is one-way — it lets the student post and chat at
    // once — so it needs the same confirm step as refunds and
    // cancels. A single stray tap used to approve with no check.
    // Milestone 25: the confirm names whoever is being approved —
    // a student by university + student ID, an ordinary user by
    // full name + country.
    const who =
      row.account_type === "ordinary"
        ? `${row.full_name || "this user"} (${row.country || "no country"}${row.currency ? ` · ${row.currency}` : ""})`
        : `${row.student_id} (${row.university})`;
    // Night deep check 2026-12-06: guard before the confirm (see
    // handleCancelPaid) — answering "OK" to a confirm that then
    // silently does nothing looks like a dead button.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    // Morning deep check 2026-12-10: the guard used to be set only
    // AFTER the re-read + confirm below, so a fast double-tap
    // during the slow re-read started two flows, two confirms and
    // two approve RPCs (two "approved" notices). Set it now,
    // before the re-read, and clear it on every early return below
    // as well as in the finally.
    actionRef.current = `approved-${row.user_id}`;
    setError("");
    setNotice("");
    setBusyAction(`approved-${row.user_id}`);
    // Morning deep check 2026-12-09: the pending list loads once
    // on mount, so the row in hand can be stale — a student may
    // replace their ID photos / selfie while pending, and Approve
    // would then run on photos nobody saw (the button guard only
    // checks the cached URLs against the stale row). Re-read the
    // pending list first and refuse when this student is no longer
    // pending or their photos changed since they were opened.
    let fresh = null;
    try {
      const pending = await withTimeout(fetchPendingVerifications());
      fresh = (pending || []).find((p) => p.user_id === row.user_id) || null;
    } catch {
      actionRef.current = "";
      setBusyAction("");
      setError("Could not re-check this verification — try again.");
      return;
    }
    if (!fresh) {
      actionRef.current = "";
      setBusyAction("");
      setError(
        "This verification is no longer pending — the list has been refreshed. Check it before trying again."
      );
      try {
        await load(true);
      } catch {
        // The message above already says to check.
      }
      return;
    }
    const freshPaths = verificationPhotoPaths(fresh);
    const viewedPaths = verificationPhotoPaths(row);
    if (
      freshPaths.front !== viewedPaths.front ||
      freshPaths.back !== viewedPaths.back ||
      !photosAreCurrent(photoUrls[row.user_id], fresh)
    ) {
      actionRef.current = "";
      setBusyAction("");
      setError(
        "This student's photos changed since you opened them — open the new photos before approving."
      );
      try {
        await load(true);
      } catch {
        // The message above already says to check.
      }
      return;
    }
    if (
      !window.confirm(
        `Approve verification for ${who}? They will be able to post and chat at once.`
      )
    ) {
      actionRef.current = "";
      setBusyAction("");
      return;
    }
    try {
      await withTimeout(reviewVerification(row.user_id, "approved", null, null, row));
      setNotice(`Verification approved for ${who}. They can now post and chat.`);
      setViewingPhotos(null);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not update this verification.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 19, Decision 3: reject with a REQUIRED reason from
  // the fixed list plus an optional short note (max 280 chars).
  // reviewVerification() (src/lib/listings.js) passes them to
  // review_verification(p_user_id, p_status, p_reason, p_note) —
  // Team B's RPC in supabase/m19/02-verification.sql, which also
  // refuses a rejection without a reason server-side. This page
  // does not re-implement the RPC. If the Milestone 19 SQL has not
  // been run yet, the call fails with a plain message and NOTHING
  // is rejected — the page never falls back to a reason-less
  // reject, or the reason the student is owed would be lost.
  async function handleConfirmReject() {
    if (!rejectFor || !rejectReason) return;
    // Entry guard: the button only disables after a re-render, so
    // a double-tap rejected the same student twice.
    // Morning deep check 2026-12-01 (M2): the state-only busyAction
    // check is now backed by the shared synchronous actionRef.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    actionRef.current = `rejected-${rejectFor.user_id}`;
    setError("");
    setNotice("");
    setBusyAction(`rejected-${rejectFor.user_id}`);
    // 2026-12-19 night: mirror approve — re-read pending first so
    // a replaced clear photo is not rejected off the stale row.
    try {
      const pending = await withTimeout(fetchPendingVerifications());
      const fresh = (pending || []).find((p) => p.user_id === rejectFor.user_id) || null;
      const photoReason = rejectReason !== "other" && rejectReason !== "name mismatch";
      if (!fresh || (photoReason && (verificationPhotoPaths(fresh).front !== verificationPhotoPaths(rejectFor).front || verificationPhotoPaths(fresh).back !== verificationPhotoPaths(rejectFor).back || !photosAreCurrent(photoUrls[rejectFor.user_id], fresh)))) {
        actionRef.current = ""; setBusyAction("");
        setError(fresh ? "This student's photos changed since you opened them — open the new photos before rejecting." : "This verification is no longer pending — the list has been refreshed.");
        await load(true).catch(() => {}); return;
      }
    } catch { actionRef.current = ""; setBusyAction(""); setError("Could not re-check this verification — try again."); return; }
    try {
      await withTimeout(
        reviewVerification(
          rejectFor.user_id,
          "rejected",
          rejectReason,
          rejectNote.trim() ? rejectNote.trim() : null,
          rejectFor
        )
      );
      const reasonLabel =
        REJECT_REASONS.find((r) => r.value === rejectReason)?.label || rejectReason;
      const rejectWho =
        rejectFor.account_type === "ordinary"
          ? `${rejectFor.full_name || "this user"} (${rejectFor.country || "no country"})`
          : `${rejectFor.student_id} (${rejectFor.university})`;
      setNotice(
        `Verification rejected for ${rejectWho} (${reasonLabel}). They can submit again with new photos.`
      );
      setRejectFor(null);
      setRejectReason("");
      setRejectNote("");
      setViewingPhotos(null);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) {
        const message = String(err?.message || "");
        const rpcMissing =
          err?.code === "PGRST202" ||
          /could not find the function/i.test(message) ||
          /function .*review_verification.* does not exist/i.test(message);
        setError(
          rpcMissing
            ? "Rejection reasons are not switched on yet — the 4-argument review_verification RPC (Team B's Milestone 19 SQL) has not been run. Nothing was rejected. Run that SQL first, then reject again."
            : err?.message || "Could not update this verification."
        );
      }
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 19, Decision 5: nudge the buyer of a stuck shipped
  // order — a plain notification, nothing more. There is NO
  // auto-confirm anywhere on this page: a shipped order the buyer
  // has not confirmed never releases money by itself. After the
  // nudge, either the buyer confirms delivery, or the team resolves
  // it by hand (open dispute above, or the buyer opens a return
  // and the team resolves it on the tracking page).
  async function handleNudgeBuyer(order) {
    // Entry guard: the button only disables after a re-render, so
    // a double-tap sent the same nudge notification twice.
    // Morning deep check 2026-12-01 (M2): the state-only busyAction
    // check is now backed by the shared synchronous actionRef.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    actionRef.current = `nudge-${order.id}`;
    setError("");
    setNotice("");
    setBusyAction(`nudge-${order.id}`);
    try {
      const sent = await withTimeout(
        notifyUser(order.buyer_id, {
          kind: "order",
          title: "Delivery check — did your parcel arrive?",
          body: `Order ${order.code} shipped ${order.daysWaiting ?? "several"} days ago and delivery is still not confirmed. If the item arrived, confirm delivery on the order page; if it did not arrive, open a return or tell the PulseMarket team.`,
          link: `/order/${order.id}`,
          orderId: order.id,
        })
      );
      if (!sent) {
        // Night deep check 2026-12-03: notifyUser() also returns
        // null when the buyer turned order notifications OFF in
        // Settings (only dispute/system are forced on) — "try
        // again" then misleads the team, because retrying can never
        // succeed. Say so plainly. Whether a team nudge should
        // bypass that opt-out is a decision for Richard.
        throw new Error("The nudge could not be sent — the buyer may have turned off order notifications, or the send failed. Try again, or contact them another way.");
      }
      setNudgedIds((prev) => (prev.includes(order.id) ? prev : [...prev, order.id]));
      try {
        const raw = JSON.parse(localStorage.getItem("pm-nudged-v1") || "{}");
        raw[order.id] = Date.now();
        localStorage.setItem("pm-nudged-v1", JSON.stringify(raw));
      } catch {
        // Best effort — the in-memory list above still blocks a
        // second nudge this visit.
      }
      setNotice(`Nudge sent to the buyer of order ${order.code}. No money moved — the order still waits for the buyer to confirm delivery.`);
    } catch (err) {
      if (
        !(await timedOut(
          err,
          "The connection timed out — the nudge may have been sent. Check before sending it again."
        ))
      ) {
        setError(err?.message || "Could not send the nudge.");
      }
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 19 follow-up: finish one stuck order's half-written
  // money move. reconcileOrder() re-runs the matching idempotent
  // action — the money is never moved twice.
  async function handleReconcile(order) {
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    actionRef.current = `reconcile-${order.id}`;
    setError("");
    setNotice("");
    setBusyAction(`reconcile-${order.id}`);
    try {
      const { note } = await withTimeout(reconcileOrder(order.id, user));
      setNotice(note || "Order reconciled.");
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not reconcile this order.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Night deep check 2026-12-10: put a stuck 'reserved' listing
  // back to active — its latest order is cancelled or refunded (or
  // it has no orders at all), so nothing is live on it. Mirrors
  // handleReconcile above.
  async function handleReactivateListing(listing) {
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    actionRef.current = `reactivate-${listing.id}`;
    setError("");
    setNotice("");
    setBusyAction(`reactivate-${listing.id}`);
    try {
      await withTimeout(reactivateListing(listing.id));
      setNotice(`Listing "${listing.title}" is back to active.`);
      await load(true);
    } catch (err) {
      if (!(await timedOut(err))) setError(err?.message || "Could not put the listing back to active.");
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Milestone 19 follow-up: check a seller's outstanding debt
  // BEFORE paying a manual withdrawal by hand. Withdrawals are paid
  // outside the app (Wallet.jsx: the seller emails the team), so
  // this check refuses the payout in plain words while debt is
  // owed — it does not pay anything itself.
  async function handleRecordRepayment(e) {
    e.preventDefault();
    if (actionRef.current) { setError("Another team action is still running — wait a moment, then try again."); return; }
    if (!/^\d+$/.test(repayAmount.trim()) || Number(repayAmount) <= 0) { setError("Enter the repayment as a whole amount, no kobo."); return; }
    if (Number(repayAmount) > 100000000) { setError("That repayment is over ₦100,000,000 — check the amount; nothing was recorded."); return; } // 2026-12-30 absurd-amount cap, confirm never shows Infinity
    if (!window.confirm(`Record repayment of ${Number(repayAmount).toLocaleString("en-NG")} (order currency) for order ${repayOrderId.trim()}? Only record money the seller has actually paid back.`)) return;
    actionRef.current = "record-repayment"; setError(""); setNotice(""); setBusyAction("record-repayment");
    try {
      await withTimeout(recordSellerRepayment(repayOrderId.trim(), repayAmount));
      setNotice("Repayment recorded — the seller's debt and balance are updated.");
      setRepayAmount(""); setDebtResult(null);
    } catch (err) { setError(err?.message || "Could not record the repayment."); }
    finally { actionRef.current = ""; setBusyAction(""); }
  }

  async function handleDebtCheck(e) {
    e.preventDefault();
    const sellerId = debtSellerId.trim();
    if (!sellerId) {
      setError("Enter the seller's user ID first — it is shown on their pending verification row and on their orders.");
      return;
    }
    // Night deep check 2026-12-01: synchronous actionRef guard —
    // setBusyAction only disables after a re-render, so a double
    // Enter fired the check twice.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    actionRef.current = "debt-check";
    setError("");
    setNotice("");
    setBusyAction("debt-check");
    try {
      // Night deep check 2026-11-28 (M2): sellerDebtAmount() returns
      // 0 for a typo'd id or a failed read, and the page below used
      // to render "no debt — payout may go ahead" for that 0. Use
      // the strict check: a seller with no verification record, or
      // a failed read, must never read as "clear to pay".
      // Morning deep check 2026-12-08: the check used to await with
      // no ceiling — a hung connection left the button on its busy
      // label and the guard held until reload.
      const { byCurrency, sellerFound } = await withTimeout(checkSellerDebtForPayout(sellerId));
      if (!sellerFound) {
        setError("No verification record for that seller ID — check the ID and try again. Do not pay until the seller is found.");
        setDebtResult(null);
        return;
      }
      setDebtResult({ sellerId, byCurrency });
    } catch (err) {
      if (
        !(await timedOut(err, "The connection timed out — try the debt check again."))
      ) {
        setError(err?.message || "Could not check that seller's debt.");
      }
      setDebtResult(null);
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  // Night deep check 2026-12-02: record a manual withdrawal payout
  // AFTER paying the seller by hand, so the ledger drops their
  // available balance and the same money cannot be paid twice. This
  // does not pay anything itself — the hand payment happens first,
  // outside the app.
  // Night deep check 2026-12-04: the debt check now runs HERE, for
  // this seller, before anything is recorded. The page used to only
  // TELL the team to check debt above first, and the success notice
  // even said the check "must still pass" AFTER the payout was
  // already recorded — so a seller in debt could be paid by
  // mistake (or by checking a different seller's debt above).
  // Any debt owed, in any currency, refuses the payout; a failed
  // check fails closed.
  async function handleRecordPayout(e) {
    e.preventDefault();
    const sellerId = payoutSellerId.trim();
    // Morning deep check 2026-12-08: Number() accepts "1e3" as 1000
    // — unlike the whole-digits rule in Sell / ListingEditForm /
    // ChatThread offers. Refuse anything but whole digits first,
    // before the confirm below.
    if (!/^\d+$/.test(payoutAmount.trim())) {
      setError("Enter a whole-number payout amount — no decimals, commas, symbols or scientific notation.");
      return;
    }
    const amount = Number(payoutAmount);
    const currency = payoutCurrency.trim().toUpperCase();
    if (!sellerId) {
      setError("Enter the seller's user ID first — it is shown on their pending verification row and on their orders.");
      return;
    }
    if (!Number.isInteger(amount) || amount <= 0) {
      setError("Enter a payout amount above zero, with no kobo or cents.");
      return;
    }
    if (amount > 100000000) { setError("That payout is over 100,000,000 — check the amount; nothing was recorded."); return; } // 2026-12-30
    if (!currency) {
      setError("Enter the payout currency (for example NGN).");
      return;
    }
    // Night deep check 2026-12-06: a typo'd currency used to write
    // a withdrawal leg matching no balance — the seller's real
    // balance never dropped and the same money could be paid twice.
    // recordWithdrawalPayout refuses it too now (wallet.js), but
    // the form should refuse it first, before the confirm.
    if (!isKnownCurrency(currency)) {
      setError(`Unknown currency "${currency}" — pick one PulseMarket knows (for example NGN, USD, GHS).`);
      return;
    }
    // Night deep check 2026-12-06: no confirm step — one stray
    // submit recorded a payout and cut the seller's balance. Confirm
    // first, like the refund and cancel handlers.
    // Night deep check 2026-12-07: the guard runs BEFORE the confirm
    // (handleRefundHeld's pattern) — answering "OK" to a confirm
    // that then silently does nothing looks like a dead button.
    if (actionRef.current) {
      setError("Another team action is still running — wait a moment, then try again.");
      return;
    }
    if (!(walletCounts.known && walletCounts.notOn && !walletCounts.failed)) {
      setError("The wallet queue state is not confirmed — manual payout is paused so nobody is paid twice. Reload and check the wallet queue above.");
      return;
    }
    if (
      !window.confirm(
        `Record ${formatMoney(amount, currency)} payout for seller ${sellerId}? Their available balance drops by that amount.`
      )
    ) {
      return;
    }
    actionRef.current = "record-payout";
    setError("");
    setNotice("");
    setBusyAction("record-payout");
    try {
      // Night deep check 2026-12-04: the debt check for THIS seller
      // runs here, before the payout is recorded (see the comment
      // above handleRecordPayout). Any debt owed refuses the
      // payout; a failed check fails closed.
      let debt;
      try {
        // Morning deep check 2026-12-08: the debt check used to
        // await with no ceiling — a hung connection left the
        // payout stuck until reload.
        debt = await withTimeout(checkSellerDebtForPayout(sellerId));
      } catch {
        throw new Error("Could not check this seller's debt — check your connection and try again. The payout was not recorded.");
      }
      if (!debt.sellerFound) {
        throw new Error("No verification record for that seller ID — check the ID and try again. Do not pay until the seller is found.");
      }
      if (Object.keys(debt.byCurrency || {}).length > 0) {
        throw new Error(`Do NOT pay this withdrawal — this seller owes ${formatDebtByCurrency(debt.byCurrency)} back to PulseMarket. Settle the debt first.`);
      }
      // Morning deep check 2026-12-04 (M35 §2): the note used to be
      // hard-coded here, so a second genuine payout of the same
      // amount to the same seller was refused with no way to tell it
      // apart except waiting 10 minutes. The form now carries a note
      // field (prefilled with the old fixed text); a blank note falls
      // back to it.
      // Morning deep check 2026-12-08: the record used to await
      // with no ceiling — a hung connection left the payout stuck
      // until reload, and the team could not tell whether the
      // balance had already dropped.
      await withTimeout(
        recordWithdrawalPayout(
          sellerId,
          amount,
          currency,
          payoutNote.trim() ||
            "Manual withdrawal payout — paid by hand by the PulseMarket team.",
          user
        )
      );
      // Night deep check 2026-12-06: the seller was never told a
      // payout had been recorded — their Wallet balance dropped
      // with no explanation. Tell them now. Fire-and-forget: the
      // payout is already recorded, and a failed notice must not
      // report the payout as failed. notifyUser never throws.
      // Morning deep check 2026-12-10: this used to send kind
      // 'order' with no order at all — and kind 'order' now
      // requires an order id server-side (milestone-53.sql), so
      // the notice would be refused. A payout has no order; as a
      // team 'system' notice it always lands (system notices from
      // the team bypass the recipient's prefs).
      notifyUser(sellerId, {
        kind: "system",
        title: "Withdrawal payout recorded",
        body: `The PulseMarket team recorded a ${formatMoney(amount, currency)} payout to you — your available balance is now reduced by that amount.`,
        link: "/wallet",
      });
      setNotice(
        `Recorded ${formatMoney(amount, currency)} payout for this seller — their available balance is now reduced. The debt check passed before this payout was recorded.`
      );
      setPayoutAmount("");
      setPayoutCurrency("");
    } catch (err) {
      if (
        !(await timedOut(
          err,
          "The connection timed out — the payout may have been recorded. Check the seller's balance before recording it again."
        ))
      ) {
        setError(err?.message || "Could not record this payout.");
      }
    } finally {
      actionRef.current = "";
      setBusyAction("");
    }
  }

  if (authLoading) {
    return (
      <div className="mx-auto max-w-3xl px-4 py-6">
        <p className="text-sm text-neutral-500">Loading…</p>
      </div>
    );
  }

  // No mention of admin, no links, no hints for anyone else.
  if (!user || !isOwner) {
    return (
      <div className="mx-auto max-w-3xl px-4 py-6">
        <p className="text-sm text-neutral-500">This page is not available.</p>
      </div>
    );
  }

  const openDisputes = disputes.filter((d) => d.status === "open" || d.status === "under_review");
  // 2026-12-30: resolved refund+return disputes stay reviewable so
  // return-shipping split/paid/booked can still be finished.
  const reviewableDisputes = [...openDisputes, ...disputes.filter((d) => d.status === "resolved" && d.resolution_outcome === "refund_return")];
  const resolvedDisputes = disputes.filter((d) => d.status === "resolved");
  const selected = disputes.find((d) => d.id === selectedId) || null;
  const heldByCurrency = heldOrders.reduce((m, o) => { const c = o.currency || "NGN"; m[c] = (m[c] || 0) + (Number(o.total) || 0); return m; }, {});
  const heldLabel = Object.keys(heldByCurrency).length
    ? Object.entries(heldByCurrency).map(([c, v]) => formatMoney(v, c)).join(" · ")
    : formatMoney(0, "NGN");
  const oldestWaiting = (rows, key = "created_at") => {
    const times = (rows || []).map((r) => r?.[key]).filter(Boolean).sort();
    return times.length ? `oldest ${timeAgo(times[0])}` : "none waiting";
  };
  const roomCounts = {
    money: paidOrders.length + heldOrders.length + stuckMoney.length + walletCounts.pending + walletCounts.approved + walletCounts.banks,
    orders: frozenOrders.length + swapEstimates.length + acceptedSwaps.length + boostRequests.length + planRequests.length + proofQueue.length + staleShipped.length + stuckListings.length,
    people: pendingVerifications.length + expiryEmails.length,
    safety: openDisputes.length + lockedHandoffs.length + lockedPins.length,
  };
  const needsCards = [
    { label: "Held money", value: heldLabel, note: `${heldOrders.length} held order${heldOrders.length === 1 ? "" : "s"} · ${oldestWaiting(heldOrders)}`, room: "money", hot: heldOrders.length > 0 },
    { label: "Open disputes", value: String(openDisputes.length), note: oldestWaiting(openDisputes), room: "safety", hot: openDisputes.length > 0 },
    { label: "Withdrawals", value: !walletCounts.known || walletCounts.failed ? "?" : walletCounts.notOn ? "—" : String(walletCounts.pending + walletCounts.approved), note: !walletCounts.known ? "checking wallet queue…" : walletCounts.failed ? "could not load wallet queue — check Money room" : walletCounts.notOn ? "wallet queue not switched on" : `${walletCounts.pending} to approve · ${walletCounts.approved} to pay`, room: "money", hot: walletCounts.failed || walletCounts.pending + walletCounts.approved > 0 },
    { label: "Verifications", value: String(pendingVerifications.length), note: oldestWaiting(pendingVerifications), room: "people", hot: pendingVerifications.length > 0 },
  ];
  const journeySteps = [
    { title: "Buyer paid — confirm in Moniepoint", note: `${paidOrders.length} paid order${paidOrders.length === 1 ? "" : "s"} waiting for team confirmation · ${oldestWaiting(paidOrders)}`, action: "Paid orders below" },
    { title: "Held in PulseMarket", note: `${heldLabel} held across ${heldOrders.length} order${heldOrders.length === 1 ? "" : "s"} — fee and shipping separated, seller pending stays locked`, action: "Held orders below" },
    { title: "Released to seller", note: "Only after buyer confirms, or 48 hours pass with no dispute. Frozen/disputed money does not move.", action: "Stuck money below" },
    { title: "Withdrawal requested", note: !walletCounts.known ? "Checking the wallet queue…" : walletCounts.failed ? "Could not load the wallet queue — check the Money room." : walletCounts.notOn ? "Wallet queue is built but not switched on yet." : `${walletCounts.pending} waiting for approval · ${walletCounts.approved} approved, waiting to be paid by hand · ${walletCounts.banks} payout bank${walletCounts.banks === 1 ? "" : "s"} to check`, action: "Wallet queue below" },
    { title: "Paid out", note: "Pay by hand only after debt check, then mark paid once in the wallet queue so the balance drops once. Buyer fee 6% on held orders; cash face-to-face is free.", action: "Wallet queue below" },
  ];

  return (
    <div className="mx-auto max-w-3xl px-4 py-6">
      <div className="rounded-3xl bg-navy p-5 text-white shadow-sm">
        <p className="text-xs font-bold uppercase tracking-widest text-white/70">PulseMarket Control Room</p>
        <h1 className="mt-1 text-2xl font-black">PulseMarket team</h1>
        <p className="mt-1 text-sm text-white/80">Signed in as {OWNER_EMAIL} · Owner only</p>
        <p className="mt-3 inline-block rounded-full bg-coral px-3 py-1 text-xs font-black text-white">
          {roomCounts.money + roomCounts.orders + roomCounts.people + roomCounts.safety} item(s) need attention
        </p>
      </div>

      {loading ? (
        <p className="mt-6 text-sm text-neutral-500">Loading…</p>
      ) : (
        <>
          {error ? <p className="mt-4 text-sm text-red-600">{error}</p> : null}
          {photoGuard ? <p className="mt-4 text-sm text-red-600">{photoGuard.message}</p> : null}
          {notice ? <p className="mt-4 text-sm font-semibold text-navy dark:text-white">{notice}</p> : null}

          <section aria-label="Needs you now" className="mt-5">
            <h2 className="text-sm font-black uppercase tracking-wide text-navy dark:text-white">Needs you now</h2>
            <div className="mt-3 grid grid-cols-2 gap-3">
              {needsCards.map((card) => (
                <button key={card.label} type="button" onClick={() => setRoom(card.room)}
                  className="min-h-28 rounded-3xl border border-neutral-200 bg-white p-4 text-left shadow-sm transition hover:border-coral focus:outline-none focus:ring-2 focus:ring-navy dark:border-neutral-800 dark:bg-neutral-950">
                  <span className="text-xs font-black uppercase tracking-wide text-neutral-500">{card.label}</span>
                  <span className={`mt-2 block break-words text-2xl font-black ${card.hot ? "text-coral" : "text-navy dark:text-white"}`}>{card.value}</span>
                  <span className="mt-1 block text-xs text-neutral-500">{card.note}</span>
                </button>
              ))}
            </div>
          </section>

          <nav aria-label="Admin rooms" className="sticky top-2 z-10 mt-5 grid grid-cols-4 gap-1 rounded-2xl border border-neutral-200 bg-white p-1 shadow-sm dark:border-neutral-800 dark:bg-neutral-950">
            {[["money", "Money"], ["orders", "Orders"], ["people", "People"], ["safety", "Safety"]].map(([key, label]) => (
              <button key={key} type="button" aria-pressed={room === key} onClick={() => setRoom(key)}
                className={`min-h-11 rounded-xl px-1 text-sm font-black ${room === key ? "bg-navy text-white" : "text-navy hover:bg-navy-soft dark:text-white dark:hover:bg-neutral-900"}`}>
                {label}{roomCounts[key] ? <span className="ml-1 rounded-full bg-coral px-1.5 py-0.5 text-[11px] text-white">{roomCounts[key]}</span> : null}
              </button>
            ))}
          </nav>

          <section aria-label="Money journey" className={roomCls("money", "mt-5")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Money Journey</h2>
            <p className="mt-1 text-xs text-neutral-500">Follow buyer money from Moniepoint confirmation to seller payout. Nothing here moves money by itself — every step below still needs your check.</p>
            <ol className="mt-4 space-y-0">
              {journeySteps.map((step, i) => (
                <li key={step.title} className="relative flex gap-3 pb-5 last:pb-0">
                  {i < journeySteps.length - 1 ? <span aria-hidden="true" className="absolute left-[17px] top-10 h-[calc(100%-2rem)] w-0.5 bg-navy-soft dark:bg-neutral-800" /> : null}
                  <span className={`z-[1] grid h-9 w-9 flex-none place-items-center rounded-full text-sm font-black text-white ${i === 0 && paidOrders.length ? "bg-coral" : "bg-navy"}`}>{i + 1}</span>
                  <div className="min-w-0 pt-1">
                    <p className="font-black text-navy dark:text-white">{step.title}</p>
                    <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">{step.note}</p>
                    <p className="mt-1 text-xs font-bold text-coral">{step.action} ↓</p>
                  </div>
                </li>
              ))}
            </ol>
          </section>

          <div className={room === "people" ? "mt-5" : "hidden"}><UserReportExport /></div>

          {/* Milestone 17 — Pending verifications */}
          <section className={roomCls("people")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Pending verifications ({pendingVerifications.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Students and ordinary users waiting for approval. Check both
              sides of a student ID — or the selfie (and government ID, if
              any) for an ordinary user — before deciding. Approving lets
              them post and chat, rejecting sends them back to submit again
              with new photos. Photo links work for an hour, then expire.
            </p>
            {pendingError ? <p className="mt-2 text-sm text-red-600">{pendingError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading verifications…</p>
            ) : pendingVerifications.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No verifications waiting.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {pendingVerifications.map((v) => (
                  <li
                    key={v.user_id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="inline-block rounded-full bg-navy-soft px-2 py-0.5 text-xs font-bold text-navy dark:text-white">
                      {v.account_type === "ordinary" ? "Ordinary" : "Student"}
                    </span>
                    {v.account_type === "ordinary" ? (
                      <>
                        <p className="mt-1 text-sm font-bold">{v.full_name || "No name"}</p>
                        <p className="text-sm">
                          {v.country || "No country"} · {v.currency || "NGN"}
                        </p>
                      </>
                    ) : (
                      <>
                        <p className="mt-1 text-sm font-bold">{v.university}</p>
                        <p className="text-sm">Student ID: {v.student_id}</p>
                        {v.signup_profile ? (
                          <p className="text-sm text-neutral-500">
                            Sign-up: {v.signup_profile.full_name} · age {v.signup_profile.age} · {v.signup_profile.level} · {v.signup_profile.department} · reg {v.signup_profile.university_id}
                            {String(v.signup_profile.university_id).replace(/[^a-z0-9]/gi, "").toLowerCase() !== String(v.student_id || "").replace(/[^a-z0-9]/gi, "").toLowerCase()
                              ? " — ⚠ reg does not match Student ID above" : ""}
                          </p>
                        ) : null}
                      </>
                    )}
                    <p className="text-xs text-neutral-500">
                      {v.account_type === "ordinary"
                        ? ""
                        : `${v.student_email || "No student email"} · `}
                      {timeAgo(v.created_at)}
                    </p>
                    <p className="mt-1 text-xs text-neutral-500">User: {v.user_id}</p>
                    {v.duplicate_warning ? (
                      <p className="mt-2 rounded-lg bg-red-50 p-2 text-sm font-semibold text-red-700 dark:bg-red-950 dark:text-red-300">
                        ⚠ {v.duplicate_warning}
                      </p>
                    ) : null}
                    {v.account_type === "ordinary" ? (
                      !v.face_photo_url ? (
                        <p className="mt-2 text-sm text-red-600">
                          No selfie on file — reject so they can submit one.
                        </p>
                      ) : null
                    ) : !v.id_front_url && !v.id_back_url ? (
                      <p className="mt-2 text-sm text-red-600">
                        No ID photo on file — this student verified before photos
                        were collected. Approve only if you know this student, or
                        reject so they can submit photos.
                      </p>
                    ) : null}
                    <div className="mt-2 flex flex-wrap gap-2">
                      <GhostButton
                        type="button"
                        disabled={busyAction !== ""}
                        onClick={() => handleViewPhotos(v)}
                      >
                        {busyAction === `photos-${v.user_id}`
                          ? "Opening…"
                          : viewingPhotos === v.user_id
                            ? v.account_type === "ordinary"
                              ? "Hide photos"
                              : "Hide ID photos"
                            : v.account_type === "ordinary"
                              ? "View selfie + ID"
                              : "View ID photos"}
                      </GhostButton>
                      <GhostButton
                        type="button"
                        // Night deep check 2026-12-07: Approve used
                        // to be live before the team ever opened the
                        // ID photos — one stray tap approved a
                        // student nobody had looked at. It stays off
                        // until the photos have been opened (the
                        // signed URLs are minted then); for a legacy
                        // student with no photos on file the open
                        // still counts, and the note above says
                        // approve only if you know them.
                        // Night deep check 2026-12-08: the open only
                        // counts for the photos currently on file —
                        // if the student replaced them since, the
                        // team must open the new ones first.
                        disabled={busyAction !== "" || !photosAreCurrent(photoUrls[v.user_id], v)}
                        title={
                          !photosAreCurrent(photoUrls[v.user_id], v)
                            ? "Open the ID photos first — Approve stays off until you have seen them."
                            : undefined
                        }
                        onClick={() => handleApproveVerification(v)}
                      >
                        {busyAction === `approved-${v.user_id}` ? "Approving…" : "Approve"}
                      </GhostButton>
                      <GhostButton
                        type="button"
                        disabled={busyAction !== ""}
                        onClick={() => {
                          setRejectFor(v);
                          setRejectReason("");
                          setRejectNote("");
                          setError("");
                        }}
                      >
                        Reject
                      </GhostButton>
                    </div>
                    {/* Milestone 19, Decision 3 — rejection reason picker.
                        A reason is required before the Reject call goes
                        through; the note is optional (max 280 chars). */}
                    {rejectFor?.user_id === v.user_id ? (
                      <div className="mt-3 rounded-xl border border-neutral-200 p-3 dark:border-neutral-800">
                        <p className="text-sm font-bold">
                          Why are you rejecting {v.account_type === "ordinary" ? "this user" : "this student"}?
                        </p>
                        <p className="mt-1 text-xs text-neutral-500">
                          They see this reason, so pick the one that
                          matches — they resubmit with new photos.
                        </p>
                        <div className="mt-2 space-y-1">
                          {REJECT_REASONS.map((r) => (
                            <label key={r.value} className="flex items-center gap-2 text-sm">
                              <input
                                type="radio"
                                name={`reject-reason-${v.user_id}`}
                                checked={rejectReason === r.value}
                                onChange={() => setRejectReason(r.value)}
                              />
                              {r.label}
                            </label>
                          ))}
                        </div>
                        <label className="mt-2 block text-sm font-semibold">
                          Note for the student (optional)
                          <textarea
                            className={`${inputCls} mt-1 min-h-16`}
                            value={rejectNote}
                            onChange={(e) => setRejectNote(e.target.value.slice(0, 280))}
                            placeholder="One short line, e.g. which photo was blurry."
                            maxLength={280}
                          />
                        </label>
                        <p className="mt-1 text-xs text-neutral-500">{rejectNote.length}/280</p>
                        <div className="mt-2 flex flex-wrap gap-2">
                          <GhostButton
                            type="button"
                            disabled={busyAction !== "" || !rejectReason
                              || (rejectReason !== "other" && rejectReason !== "name mismatch"
                                  && !photosAreCurrent(photoUrls[v.user_id], v))}
                            onClick={handleConfirmReject}
                          >
                            {busyAction === `rejected-${v.user_id}` ? "Rejecting…" : "Confirm reject"}
                          </GhostButton>
                          <GhostButton
                            type="button"
                            disabled={busyAction !== ""}
                            onClick={() => {
                              setRejectFor(null);
                              setRejectReason("");
                              setRejectNote("");
                            }}
                          >
                            Cancel
                          </GhostButton>
                        </div>
                        {!rejectReason ? (
                          <p className="mt-2 text-xs text-neutral-500">Pick a reason first — a rejection needs one.</p>
                        ) : null}
                      </div>
                    ) : null}
                    {viewingPhotos === v.user_id && photosAreCurrent(photoUrls[v.user_id], v) ? (
                      <div className="mt-3 grid grid-cols-2 gap-2">
                        <div>
                          <p className="text-xs font-semibold text-neutral-500">
                            {v.account_type === "ordinary" ? "Selfie" : "ID front"}
                          </p>
                          {photoUrls[v.user_id].front ? (
                            <img src={photoUrls[v.user_id].front} alt={v.account_type === "ordinary" ? "Selfie" : "Student ID front"} className="mt-1 w-full rounded-lg object-contain" />
                          ) : (
                            <p className="mt-1 text-sm text-neutral-500">No photo on file.</p>
                          )}
                        </div>
                        <div>
                          <p className="text-xs font-semibold text-neutral-500">
                            {v.account_type === "ordinary" ? "Government ID" : "ID back"}
                          </p>
                          {photoUrls[v.user_id].back ? (
                            <img src={photoUrls[v.user_id].back} alt={v.account_type === "ordinary" ? "Government ID" : "Student ID back"} className="mt-1 w-full rounded-lg object-contain" />
                          ) : (
                            <p className="mt-1 text-sm text-neutral-500">
                              {v.account_type === "ordinary" ? "No government ID on file (optional)." : "No back photo on file."}
                            </p>
                          )}
                        </div>
                      </div>
                    ) : null}
                  </li>
                ))}
              </ul>
            )}
          </section>

          <section className={roomCls("safety", "mt-5")}>
            <AdminAiPanel order={selectedOrder} dispute={selected} evidenceCount={selectedEvidence.length} />
          </section>

          {/* (a) Open disputes */}
          <section className={roomCls("safety")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Open disputes ({openDisputes.length})</h2>
            {reviewableDisputes.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No open disputes.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {reviewableDisputes.map((d) => (
                  <li
                    key={d.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <div className="flex items-start justify-between gap-3">
                      <div className="min-w-0">
                        <p className="text-sm font-bold">{d.ticket_id}</p>
                        <p className="text-sm">{d.category}</p>
                        <p className="text-xs text-neutral-500">
                          {d.email} · {timeAgo(d.created_at)} · {d.status}
                        </p>
                      </div>
                      <GhostButton type="button" disabled={busyAction !== ""} onClick={() => openDispute(d)}>
                        {selectedId === d.id ? "Open" : "Review"}
                      </GhostButton>
                    </div>

                    {selected && selected.id === d.id ? (
                      <div className="mt-3 border-t border-neutral-200 pt-3 dark:border-neutral-800">
                        <p className="text-xs font-semibold text-neutral-500">What the buyer said</p>
                        <p className="mt-1 whitespace-pre-wrap text-sm">{d.explanation}</p>

                        <p className="mt-3 text-xs font-semibold text-neutral-500">Order</p>
                        {loadingDispute ? (
                          <p className="mt-1 text-sm text-neutral-500">Loading order…</p>
                        ) : selectedOrder ? (
                          <p className="mt-1 text-sm">
                            {selectedOrder.code} · {selectedOrder.status} ·{" "}
                            {formatMoney(selectedOrder.total, selectedOrder.currency)} · {selectedOrder.payment_method} ·{" "}
                            {selectedOrder.delivery_method}
                            {selectedOrder.frozen ? " · Frozen" : ""}
                          </p>
                        ) : (
                          <p className="mt-1 text-sm text-neutral-500">Order could not be loaded.</p>
                        )}
                        {/* Milestone 51 — the 48-hour receive-and-inspect window, counted from delivery. */}
                        {!loadingDispute && selectedOrder?.status === "delivered" && disputeWindowEndsAt(selectedOrder) ? (
                          <p className="mt-1 text-sm text-neutral-500">
                            {disputeWindowOpen(selectedOrder)
                              ? `48-hour check window open — the buyer must check by ${disputeWindowEndsAt(selectedOrder).toLocaleString("en-NG")}.`
                              : `48-hour check window ended ${disputeWindowEndsAt(selectedOrder).toLocaleString("en-NG")} — weigh the lateness when deciding.`}
                          </p>
                        ) : null}

                        <p className="mt-3 text-xs font-semibold text-neutral-500">Evidence</p>
                        {loadingDispute ? (
                          <p className="mt-1 text-sm text-neutral-500">Loading evidence…</p>
                        ) : selectedEvidence.length === 0 ? (
                          <p className="mt-1 text-sm text-neutral-500">No evidence on this order.</p>
                        ) : (
                          <ul className="mt-1 space-y-1">
                            {selectedEvidence.map((item) => {
                              // Morning deep check 2026-12-01 (m5):
                              // the link used to fall back to the raw
                              // stored URL while the signed URL was
                              // still minting (or had failed) — the
                              // stored URL stops working once the
                              // evidence bucket goes private. No link
                              // renders until a signed URL exists; a
                              // mint that fell back to the stored URL
                              // shows an error instead of a dead link.
                              const signedUrl = signedEvidenceUrls.get(item.url);
                              const mintFailed = signedUrl != null && signedUrl === item.url;
                              // Milestone 51 — evidence comes from BOTH sides: label each row by who recorded it.
                              const side = item.user_id === selectedOrder?.buyer_id ? "Buyer" : item.user_id === selectedOrder?.seller_id ? "Seller" : "Other";
                              const kindLabel = `${side} · ${item.kind}`;
                              return (
                              <li key={item.id} className="text-sm">
                                {signedUrl && !mintFailed ? (
                                  <a
                                    href={signedUrl}
                                    target="_blank"
                                    rel="noreferrer"
                                    className="font-semibold text-navy dark:text-white underline"
                                  >
                                    {kindLabel} — {item.media_type}
                                    {item.media_type === "video" ? ` · ${item.duration_seconds ?? "?"}s` : ""}
                                  </a>
                                ) : mintFailed ? (
                                  <span className="font-semibold text-red-600">
                                    {kindLabel} — {item.media_type} · link could not be made — reopen this dispute to try again
                                  </span>
                                ) : (
                                  <span className="font-semibold text-neutral-500">
                                    {kindLabel} — {item.media_type} · preparing a secure link…
                                  </span>
                                )}{" "}
                                <span className="text-xs text-neutral-500">
                                  {item.verified ? "Verified ✓" : `Not verified — ${item.verified_reason || ""}`}
                                  {" · "}
                                  {timeAgo(item.created_at)}
                                </span>
                              </li>
                              );
                            })}
                          </ul>
                        )}

                        {/* Milestone 51 — return shipping, partial release, seller account */}
                        <div className="mt-4 border-t border-neutral-200 pt-3 dark:border-neutral-800">
                          <p className="text-xs font-semibold text-neutral-500">Return shipping (dispute outcome)</p>
                          <p className="mt-1 text-xs text-neutral-500">
                            Split equally between buyer and seller after any GIG discount. Each side sends their share to the PulseMarket account by hand — this only records the split.
                          </p>
                          {returnShipping ? (
                            <p className="mt-2 text-sm">
                              Cost {formatMoney(returnShipping.cost, selectedOrder?.currency)} · GIG discount {formatMoney(returnShipping.gig_discount, selectedOrder?.currency)} · Buyer {formatMoney(returnShipping.buyer_share, selectedOrder?.currency)}{returnShipping.buyer_paid_at ? " — paid ✓" : " — not paid"} · Seller {formatMoney(returnShipping.seller_share, selectedOrder?.currency)}{returnShipping.seller_paid_at ? " — paid ✓" : " — not paid"}{returnShipping.booked_at ? ` · Booked ${returnShipping.booking_ref ? `(${returnShipping.booking_ref})` : ""} ✓` : ""}
                            </p>
                          ) : (
                            <p className="mt-2 text-sm text-neutral-500">No return shipping recorded yet.</p>
                          )}
                          <form onSubmit={handleSaveReturnSplit} className="mt-2 flex flex-wrap items-end gap-2">
                            <div>
                              <label className="text-xs font-semibold text-neutral-500" htmlFor="return-cost">Return cost</label>
                              <input id="return-cost" type="number" min="0" className={`${inputCls} mt-1 w-32`} value={returnCost} onChange={(e) => setReturnCost(e.target.value)} placeholder="7000" />
                            </div>
                            <div>
                              <label className="text-xs font-semibold text-neutral-500" htmlFor="return-discount">GIG discount</label>
                              <input id="return-discount" type="number" min="0" className={`${inputCls} mt-1 w-32`} value={returnDiscount} onChange={(e) => setReturnDiscount(e.target.value)} placeholder="0" />
                            </div>
                            <PrimaryButton type="submit" disabled={busyAction !== ""}>Save split</PrimaryButton>
                          </form>
                          {returnShipping ? (
                            <div className="mt-2 flex flex-wrap gap-2">
                              <GhostButton type="button" onClick={() => handleMarkSharePaid("buyer")} disabled={busyAction !== "" || !!returnShipping.buyer_paid_at}>
                                {returnShipping.buyer_paid_at ? "Buyer paid ✓" : "Mark buyer paid"}
                              </GhostButton>
                              <GhostButton type="button" onClick={() => handleMarkSharePaid("seller")} disabled={busyAction !== "" || !!returnShipping.seller_paid_at}>
                                {returnShipping.seller_paid_at ? "Seller paid ✓" : "Mark seller paid"}
                              </GhostButton>
                            </div>
                          ) : null}
                          {returnShipping && !returnShipping.booked_at ? (
                            <form onSubmit={handleBookReturn} className="mt-2 flex flex-wrap items-end gap-2">
                              <div className="min-w-40 flex-1">
                                <label className="text-xs font-semibold text-neutral-500" htmlFor="booking-ref">Booking reference</label>
                                <input id="booking-ref" type="text" className={`${inputCls} mt-1`} value={bookingRef} onChange={(e) => setBookingRef(e.target.value.slice(0, 120))} placeholder="GIG booking ref" />
                              </div>
                              <PrimaryButton type="submit" disabled={busyAction !== "" || (Number(returnShipping.buyer_share) > 0 && !returnShipping.buyer_paid_at) || (Number(returnShipping.seller_share) > 0 && !returnShipping.seller_paid_at)}>Book return</PrimaryButton>
                            </form>
                          ) : null}
                        </div>

                        {/* Morning deep check 2026-12-11 (M55 M2):
                            international orders show no shipping fee
                            at checkout and "far" estimates are only
                            rough — the team sets the confirmed fee
                            here before the money is held, and the
                            total grows by the fee so the buyer tops
                            up the difference. */}
                        {selectedOrder?.delivery_method === "shipping" && selectedOrder.payment_method !== "cash" && ["reserved", "paid"].includes(selectedOrder.status) && (
                          <div className="mt-4 border-t border-neutral-200 pt-3 dark:border-neutral-800">
                            <p className="text-xs font-semibold text-neutral-500">Confirm the shipping fee</p>
                            <p className="mt-1 text-xs text-neutral-500">
                              Current fee: {formatMoney(selectedOrder.shipping_fee || 0, selectedOrder.currency)} · Current total: {formatMoney(selectedOrder.total || 0, selectedOrder.currency)}. Enter the exact GIG carrier fee — 5% handling is added on top. Shipping at ₦0 means the route/weight needs this confirmation; money cannot be held until it is set, and it cannot be set below a known GIG rate. Setting it re-prices the total; the buyer is told to top up the difference before the money is held.
                            </p>
                            <form onSubmit={handleSetShippingFee} className="mt-2 flex flex-wrap items-end gap-2">
                              <div>
                                <label className="text-xs font-semibold text-neutral-500" htmlFor="shipping-fee-amount">Confirmed shipping fee</label>
                                <input id="shipping-fee-amount" type="number" min="1" className={`${inputCls} mt-1 w-32`} value={shippingFeeAmounts[selectedOrder.id] || ""} onChange={(e) => setShippingFeeAmounts((m) => ({ ...m, [selectedOrder.id]: e.target.value }))} placeholder="7500" />
                              </div>
                              <PrimaryButton type="submit" disabled={busyAction !== "" || !shippingFeeAmounts[selectedOrder.id]}>Set shipping fee</PrimaryButton>
                            </form>
                          </div>
                        )}

                        {d.status !== "resolved" ? (<>
                        <div className="mt-4 border-t border-neutral-200 pt-3 dark:border-neutral-800">
                          <p className="text-xs font-semibold text-neutral-500">Send part of the held money to the seller</p>
                          <p className="mt-1 text-xs text-neutral-500">
                            For a buyer who does not cooperate within the 48 hours. The team decides the amount case by case. Send the part BEFORE marking the dispute resolved — a partial release needs an open dispute. Already sent: {partialSent === null ? "could not check" : formatMoney(partialSent, selectedOrder?.currency)}
                            {partialRemaining !== null ? ` · Still owed: ${formatMoney(partialRemaining, selectedOrder?.currency)}` : ""}.
                          </p>
                          {!["shipped", "delivered"].includes(selectedOrder?.status) ? (
                            <p className="mt-2 text-xs text-neutral-500">Part-release opens after the order is shipped or delivered — the server refuses it while the money is only held.</p>
                          ) : (
                          <form onSubmit={handlePartialRelease} className="mt-2 flex flex-wrap items-end gap-2">
                            <div>
                              <label className="text-xs font-semibold text-neutral-500" htmlFor="partial-amount">Amount</label>
                              <input id="partial-amount" type="number" min="1" maxLength={12} className={`${inputCls} mt-1 w-32`} value={partialAmount} onChange={(e) => setPartialAmount(e.target.value)} placeholder="2000" />
                            </div>
                            <div className="min-w-40 flex-1">
                              <label className="text-xs font-semibold text-neutral-500" htmlFor="partial-reason">Reason</label>
                              <input id="partial-reason" type="text" className={`${inputCls} mt-1`} value={partialReason} onChange={(e) => setPartialReason(e.target.value.slice(0, 280))} placeholder="Buyer not cooperating" />
                            </div>
                            <PrimaryButton type="submit" disabled={busyAction !== "" || !partialAmount}>Send to seller</PrimaryButton>
                          </form>
                          )}
                        </div>

                        <div className="mt-4 border-t border-neutral-200 pt-3 dark:border-neutral-800">
                          <p className="text-xs font-semibold text-neutral-500">Seller account</p>
                          <p className="mt-1 text-xs text-neutral-500">
                            {sellerFlagged === null
                              ? "Loading the seller's account state…"
                              : sellerFlagged === "unknown"
                                ? "Could not check the seller's account state — reopen this dispute to try again."
                                : sellerFlagged
                                ? "Paused — the seller cannot sell or list until this is settled."
                                : "Active — the seller can sell and list."}
                          </p>
                          <div className="mt-2 flex flex-wrap items-end gap-2">
                            <div className="min-w-40 flex-1">
                              <label className="text-xs font-semibold text-neutral-500" htmlFor="flag-reason">Reason</label>
                              <input id="flag-reason" type="text" className={`${inputCls} mt-1`} value={flagReason} onChange={(e) => setFlagReason(e.target.value.slice(0, 280))} placeholder="Seller not cooperating" />
                            </div>
                            {sellerFlagged ? (
                              <PrimaryButton type="button" onClick={() => handleFlagSeller(false)} disabled={busyAction !== "" || sellerFlagged === null || sellerFlagged === "unknown"}>Unpause account</PrimaryButton>
                            ) : (
                              <PrimaryButton type="button" onClick={() => handleFlagSeller(true)} disabled={busyAction !== "" || sellerFlagged === null || sellerFlagged === "unknown"}>Pause account</PrimaryButton>
                            )}
                          </div>
                        </div>

                        <form onSubmit={handleResolve} className="mt-4">
                          <label className="text-xs font-semibold text-neutral-500" htmlFor="resolution-outcome">
                            Outcome
                          </label>
                          <select
                            id="resolution-outcome"
                            className={`${inputCls} mt-1`}
                            value={resolutionOutcome}
                            onChange={(e) => setResolutionOutcome(e.target.value)}
                            disabled={resolving}
                          >
                            {DISPUTE_OUTCOMES.map((o) => (
                              <option key={o} value={o}>
                                {DISPUTE_OUTCOME_LABELS[o]}
                              </option>
                            ))}
                          </select>
                          <label className="mt-3 block text-xs font-semibold text-neutral-500" htmlFor="resolution-note">
                            Resolution note
                          </label>
                          <textarea
                            id="resolution-note"
                            className={`${inputCls} mt-1 min-h-20`}
                            value={resolutionNote}
                            onChange={(e) => setResolutionNote(e.target.value)}
                            placeholder="Say how this was decided, in one or two lines."
                            maxLength={1000}
                            disabled={resolving}
                          />
                          <p className="mt-1 text-xs text-neutral-500">
                            Outcome: {DISPUTE_OUTCOME_LABELS[resolutionOutcome]}. Resolving does not move any money — money moves
                            only through the manual release or refund steps.
                            {resolutionOutcome === "refund_return" ? " Send the refund by hand right after resolving — the buyer waits until you do." : ""}
                            {resolutionOutcome === "release_part" ? " Send the part first (above) — a partial release needs an open dispute, and resolving closes it." : ""}
                          </p>
                          {resolutionNote.trim().length < 5 ? (
                            <p className="mt-1 text-xs text-neutral-500">
                              A note is required — write a short line (at least 5 characters) saying how this was decided.
                            </p>
                          ) : null}
                          <div className="mt-2">
                            <PrimaryButton type="submit" disabled={resolving || resolutionNote.trim().length < 5}>
                              {resolving ? "Resolving…" : "Mark resolved"}
                            </PrimaryButton>
                          </div>
                        </form>
                        </>) : <p className="mt-4 text-sm text-neutral-500">Resolved — finish the return shipping above (split, paid, booked).</p>}
                      </div>
                    ) : null}
                  </li>
                ))}
              </ul>
            )}

            {resolvedDisputes.length > 0 ? (
              <>
                <h3 className="mt-4 text-sm font-semibold">Resolved ({resolvedDisputes.length})</h3>
                <ul className="mt-2 space-y-1">
                  {resolvedDisputes.map((d) => (
                    <li key={d.id} className="text-sm text-neutral-500">
                      {d.ticket_id} · {d.category} · resolved {timeAgo(d.resolved_at)}
                      {/* Milestone 51: how it ended, when recorded. */}
                      {d.resolution_outcome ? ` · ${DISPUTE_OUTCOME_LABELS[d.resolution_outcome] || d.resolution_outcome}` : ""}
                      {/* Night deep check 2026-12-07: the list used
                          to show only the ticket and the time — the
                          team could not tell HOW a dispute ended
                          without opening it. The resolution note is
                          the outcome record (fetchAllDisputes selects
                          it); show it here. Older rows resolved
                          before notes were required have none. */}
                      {d.resolution_note ? (
                        <span className="block text-neutral-600 dark:text-neutral-400">
                          How it ended: {d.resolution_note}
                        </span>
                      ) : (
                        <span className="block">No resolution note on file.</span>
                      )}
                    </li>
                  ))}
                </ul>
              </>
            ) : null}
          </section>

          {/* (c) Frozen orders */}
          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Frozen orders ({frozenOrders.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Money on these orders is frozen while a dispute is open. The 48-hour
              auto-release skips frozen orders.
            </p>
            {frozenOrders.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No frozen orders.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {frozenOrders.map((o) => (
                  <li
                    key={o.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{o.code}</span> · {o.status} ·{" "}
                    {formatMoney(o.total, o.currency)} · {o.payment_method} · {timeAgo(o.created_at)}
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* (d) Held orders — seller never ships */}
          <section className={roomCls("money")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Held orders ({heldOrders.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Money is held for these orders. If the seller never ships, refund the buyer
              here — the buyer gets item + shipping back (the fees stay with PulseMarket) and the listing goes
              back to active. Refunds need the milestone-20 database rule; until it runs
              this reports the database error and refunds nothing.
            </p>
            {heldOrders.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No held orders.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {heldOrders.map((o) => (
                  <li
                    key={o.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{o.code}</span> · {o.status} ·{" "}
                    {formatMoney(o.total, o.currency)} · {o.delivery_method} · {timeAgo(o.created_at)}
                    <div className="mt-2">
                      <GhostButton
                        disabled={busyAction !== ""}
                        onClick={() => handleRefundHeld(o)}
                      >
                        {busyAction === `refund-${o.id}` ? "Refunding…" : "Refund buyer — seller never shipped"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* Milestone 20 (APP-9) — Paid orders: the buyer says they
              transferred, the team has not confirmed the money
              arrived yet. Oldest first. Cancelling one is a manual
              return of real money: the team returns the transfer by
              hand, and the cancel is written to the security log. */}
          <section className={roomCls("money")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Paid orders ({paidOrders.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Buyers who marked their order paid, waiting for the team to confirm the transfer
              arrived. Oldest first — check the longest wait first. If the money never arrived
              or the order cannot go ahead, cancel it here and return the transfer by hand.
            </p>
            {paidError ? <p className="mt-2 text-sm text-red-600">{paidError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading paid orders…</p>
            ) : paidOrders.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No paid orders waiting.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {paidOrders.map((o) => (
                  <li
                    key={o.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{o.code}</span> · {o.status} ·{" "}
                    {formatMoney(o.total, o.currency)} · {o.delivery_method} · {timeAgo(o.created_at)}
                    {o.delivery_method === "shipping" && o.payment_method !== "cash" ? (
                      <form onSubmit={(e) => handleSetShippingFee(e, o)} className="mt-2 flex flex-wrap items-end gap-2">
                        <div>
                          <label className="text-xs font-semibold text-neutral-500" htmlFor={`ship-fee-${o.id}`}>Confirmed carrier fee (5% handling added)</label>
                          <input id={`ship-fee-${o.id}`} type="number" min="1" className={`${inputCls} mt-1 w-32`} value={shippingFeeAmounts[o.id] || ""} onChange={(e) => setShippingFeeAmounts((m) => ({ ...m, [o.id]: e.target.value }))} placeholder="7500" />
                        </div>
                        <PrimaryButton type="submit" disabled={busyAction !== "" || !shippingFeeAmounts[o.id]}>Set shipping fee</PrimaryButton>
                        <span className="text-xs text-neutral-500">Now: fee {formatMoney(o.shipping_fee || 0, o.currency)} · total {formatMoney(o.total || 0, o.currency)}</span>
                      </form>
                    ) : null}
                    <div className="mt-2">
                      <GhostButton
                        disabled={busyAction !== ""}
                        onClick={() => handleCancelPaid(o)}
                      >
                        {busyAction === `cancel-paid-${o.id}` ? "Cancelling…" : "Cancel — return the transfer by hand"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* Swap market estimates: check the photos/video, search
              real store prices (Back Market, Jumia, Konga, Slot),
              adjust for condition/dents/scratches, set the official
              estimate + a short note users will see. */}
          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Swap estimates waiting ({swapEstimates.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Swap items waiting for the team estimate. Check the photos and video,
              search what the exact item costs new and used, then set the official
              estimate with a short note (sources + condition).
            </p>
            {swapEstimateError ? <p className="mt-2 text-sm text-red-600">{swapEstimateError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading swap estimates…</p>
            ) : swapEstimates.length === 0 && !swapEstimateError ? (
              <p className="mt-2 text-sm text-neutral-500">No swap items waiting for an estimate.</p>
            ) : null}
            {swapEstimates.length > 0 ? (
              <ul className="mt-2 space-y-2">
                {swapEstimates.map((l) => (
                  <li key={l.id} className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950">
                    <p className="font-bold">{l.title}</p>
                    <p className="text-neutral-500">
                      {l.condition} · {l.category} · owner price {formatMoney(l.price, l.currency || "NGN")}
                      {l.swap_estimate ? ` · rough guide ${formatMoney(l.swap_estimate, l.currency || "NGN")}` : ""}
                      {" · "}{timeAgo(l.created_at)}
                    </p>
                    {l.description ? <p className="mt-1 text-neutral-500">{l.description}</p> : null}
                    {l.swap_wants ? <p className="mt-1 text-neutral-500">Wants: {l.swap_wants}</p> : null}
                    {l.photos?.length ? (
                      <div className="mt-2 flex gap-2">
                        {l.photos.map((ph, i) => (
                          <a key={i} href={safeMediaHref(ph)} target="_blank" rel="noreferrer">
                            {safeMediaHref(ph) ? <img src={safeMediaHref(ph)} alt="" className="h-16 w-16 rounded-lg object-cover" /> : <span className="flex h-16 w-16 items-center justify-center rounded-lg bg-neutral-100 text-[10px] text-neutral-500 dark:bg-neutral-900">photo hidden</span>}
                          </a>
                        ))}
                      </div>
                    ) : null}
                    {l.swap_video_url ? (
                      <p className="mt-2">
                        <a href={safeMediaHref(l.swap_video_url)} target="_blank" rel="noreferrer" className="font-semibold text-navy underline dark:text-white">
                          Watch condition video
                        </a>
                      </p>
                    ) : null}
                    <div className="mt-2 space-y-2">
                      <input type="number" placeholder="Official estimate, e.g. 95000"
                        value={swapEstimateInputs[l.id]?.amount || ""}
                        onChange={(e) => setSwapEstimateInputs((prev) => ({ ...prev, [l.id]: { ...prev[l.id], amount: e.target.value } }))}
                        className={inputCls} />
                      <input maxLength={500} placeholder="Note, e.g. Used on Back Market ₦110k, Jumia new ₦180k; dents on back, battery 82%"
                        value={swapEstimateInputs[l.id]?.note || ""}
                        onChange={(e) => setSwapEstimateInputs((prev) => ({ ...prev, [l.id]: { ...prev[l.id], note: e.target.value } }))}
                        className={inputCls} />
                      <label className="flex items-center gap-2 text-sm">
                        <input type="checkbox"
                          checked={swapEstimateInputs[l.id]?.conditionChecked === true}
                          onChange={(e) => setSwapEstimateInputs((prev) => ({ ...prev, [l.id]: { ...prev[l.id], conditionChecked: e.target.checked } }))} />
                        Condition checked — I verified the video/photos (shows the badge)
                      </label>
                      <PrimaryButton disabled={busyAction !== ""} onClick={() => handleSetSwapEstimate(l)}>
                        {busyAction === `swap-estimate-${l.id}` ? "Setting…" : "Set team estimate"}
                      </PrimaryButton>
                    </div>
                  </li>
                ))}
              </ul>
            ) : null}
          </section>

          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Accepted swaps ({acceptedSwaps.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Cancel a stuck accepted swap here — the listing goes back live,
              both sides are notified, and a held top-up is marked for return by hand.
            </p>
            {acceptedSwapError ? <p className="mt-2 text-sm text-red-600">{acceptedSwapError}</p> : null}
            {acceptedSwaps.length > 0 ? (
              <ul className="mt-2 space-y-2">
                {acceptedSwaps.map((s) => (
                  <li key={s.offer_id} className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950">
                    <p className="font-bold">{s.listing_title}</p>
                    {s.exchange_status === "disputed" ? <p className="font-bold text-red-600">DISPUTED \u2014 shipping steps are stopped. Resolve it below, or cancel only if you are sure.</p> : null}
                    {(s.owner_received_at || s.offerer_received_at) ? <p className="text-neutral-500">Received: owner {s.owner_received_at ? "yes" : "no"} \u00b7 offerer {s.offerer_received_at ? "yes" : "no"}</p> : null}
                    <p className="text-neutral-500">
                      Offer: {s.offer_title || "money"}{(s.money_amount ?? s.top_up_amount) ? ` · ${s.offer_type === "money" ? "money" : "top-up"} ${formatMoney(s.money_amount ?? s.top_up_amount, s.currency || "NGN")} (${s.top_up_status || "due"})` : ""} · {timeAgo(s.created_at)}
                    </p>
                    <div className="mt-2 flex flex-wrap gap-2">
                      {(s.money_amount ?? s.top_up_amount) && (s.top_up_status || "due") === "due" ? (
                        <GhostButton disabled={busyAction !== ""} onClick={() => handleTopup(s, "held")}>Money received — mark held</GhostButton>
                      ) : null}
                      {(s.money_amount ?? s.top_up_amount) && s.top_up_status === "held" ? (
                        s.exchange_status !== "disputed" && ((s.owner_received_at && s.offerer_received_at) || (s.offer_type === "money" && s.exchange_status === "completed")) ? (
                        <>
                          <GhostButton disabled={busyAction !== ""} onClick={() => handleTopup(s, "released")}>Release money to owner</GhostButton>
                          <GhostButton disabled={busyAction !== ""} onClick={() => handleTopup(s, "refunded")}>Money returned — mark refunded</GhostButton>
                        </>
                        ) : (
                          <span className="text-xs text-neutral-500">{s.exchange_status === "disputed" ? "Held money stays put while the swap is disputed — resolve the dispute first." : "Held money moves after both sides confirm receipt."}</span>
                        )
                      ) : null}
                      {s.exchange_status === "disputed" ? (
                        <GhostButton disabled={busyAction !== ""} onClick={() => handleResolveSwapDispute(s)}>{busyAction === `swap-resolve-${s.offer_id}` ? "Resolving…" : "Resolve dispute — continue swap"}</GhostButton>
                      ) : null}
                      <GhostButton disabled={busyAction !== ""} onClick={() => handleCancelSwap(s)}>
                        {busyAction === `swap-cancel-${s.offer_id}` ? "Cancelling…" : "Cancel this swap"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            ) : null}
          </section>

          {/* Milestone 20 (M-2) — Boost requests: sellers asked for a
              boost and the team confirms the payment arrived by hand.
              Confirming marks the request paid and applies the boost
              to the listing. No bank details anywhere — payment is
              confirmed outside the app. */}
          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Boost requests ({boostRequests.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Sellers who asked for a boost. Confirm only after the payment has arrived by hand —
              confirming marks the request paid and boosts the listing.
            </p>
            {boostError ? <p className="mt-2 text-sm text-red-600">{boostError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading boost requests…</p>
            ) : boostRequests.length === 0 && !boostError ? (
              <p className="mt-2 text-sm text-neutral-500">No boost requests waiting.</p>
            ) : null}
            {boostRequests.length > 0 ? (
              <ul className="mt-2 space-y-2">
                {boostRequests.map((r) => (
                  <li
                    key={r.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{r.listing_id || "Listing"}</span>
                    {" · "}
                    {boostRequestLabel(r)}
                    {" · "}
                    {timeAgo(r.created_at)}
                    <div className="mt-2">
                      <GhostButton
                        disabled={busyAction !== ""}
                        onClick={() => handleConfirmBoost(r)}
                      >
                        {busyAction === `boost-${r.id}` ? "Confirming…" : "Confirm — payment received"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            ) : null}
          </section>

          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Plan requests ({planRequests.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              2mo ₦1,500 · 4mo ₦2,500 · 6mo ₦3,500 · 8mo ₦4,500 · 1yr ₦6,000.
              Confirm only after the payment has arrived by hand.
            </p>
            {planError ? <p className="mt-2 text-sm text-red-600">{planError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading plan requests…</p>
            ) : planRequests.length === 0 && !planError ? (
              <p className="mt-2 text-sm text-neutral-500">No plan requests waiting.</p>
            ) : null}
            {planRequests.length > 0 ? (
              <ul className="mt-2 space-y-2">
                {planRequests.map((r) => (
                  <li key={r.id} className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950">
                    <span className="font-bold">
                      {r.plan_months === 12 ? "1 year" : `${r.plan_months} months`} · {formatMoney(r.amount, "NGN")}
                    </span>
                    {" · seller "}{r.user_id}{" · "}{timeAgo(r.created_at)}
                    <div className="mt-2 flex flex-wrap gap-2">
                      <GhostButton disabled={busyAction !== ""} onClick={() => handlePlan(r, "activate")}>
                        {busyAction === `plan-${r.id}` ? "Activating…" : "Confirm — payment received"}
                      </GhostButton>
                      <GhostButton disabled={busyAction !== ""} onClick={() => handlePlan(r, "cancel")}>
                        Cancel request
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            ) : null}
          </section>

          <section className={roomCls("people")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Expiry emails to send ({expiryEmails.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Listing expiry warnings (7/3/1 days). The in-app notification
              already went to the owner; send this email by hand — copy the
              WHOLE body below including the unsubscribe footer — then mark it sent.
              If the seller replied “unsubscribe” or turned Boost notifications
              off, do not send; mark it sent to clear it.
            </p>
            {expiryEmailError ? <p className="mt-2 text-sm text-red-600">{expiryEmailError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading expiry emails…</p>
            ) : expiryEmails.length === 0 && !expiryEmailError ? (
              <p className="mt-2 text-sm text-neutral-500">No expiry emails waiting.</p>
            ) : null}
            {expiryEmails.length > 0 ? (
              <ul className="mt-2 space-y-2">
                {expiryEmails.map((r) => (
                  <li key={r.id} className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950">
                    <p className="font-bold">{r.email_subject}</p>
                    <p className="text-neutral-500">To: {r.email_to} · {timeAgo(r.created_at)}</p>
                    <p className="mt-1 whitespace-pre-wrap text-neutral-500">{withEmailFooter(r.email_body)}</p>
                    <div className="mt-2">
                      <GhostButton disabled={busyAction !== ""} onClick={() => handleExpiryEmailSent(r)}>
                        {busyAction === `expiry-email-${r.id}` ? "Marking…" : "Mark email sent"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            ) : null}
          </section>

          {/* Audit run-2 (M69): shipping proof waiting for team check.
              No approval, no 50% advance — an invented waybill earns nothing. */}
          <div className={room === "orders" ? "" : "hidden"}><GigAdminQueue /></div>
          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Shipping proof to check ({proofQueue.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Open the waybill and receipt photos. Approve only if they are real
              and match the waybill number — then the seller releases the 50% advance.
            </p>
            {proofError ? <p className="mt-2 text-sm text-red-600">{proofError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading shipping proofs…</p>
            ) : proofQueue.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No shipping proof waiting.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {proofQueue.map((o) => (
                  <li key={o.id} className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950">
                    <span className="font-bold">{o.code}</span> · Waybill {o.waybill_number} · {o.courier || "transport"} · shipped {timeAgo(o.shipping_proof_at || o.updated_at)}
                    <div className="mt-2 flex flex-wrap gap-2">
                      {o.waybill_photo ? <a href={proofHref(o.waybill_photo)} target="_blank" rel="noreferrer" className="rounded-full border border-neutral-300 px-3 py-1 font-semibold dark:border-neutral-700">Waybill photo</a> : null}
                      {o.receipt_photo ? <a href={proofHref(o.receipt_photo)} target="_blank" rel="noreferrer" className="rounded-full border border-neutral-300 px-3 py-1 font-semibold dark:border-neutral-700">Receipt photo</a> : null}
                      <GhostButton disabled={busyAction !== "" || !proofHref(o.waybill_photo) || !proofHref(o.receipt_photo)} onClick={() => handleApproveProof(o)}>
                        {busyAction === `proof-${o.id}` ? "Approving…" : "Approve proof"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* Milestone 19, Decision 5 — shipped orders stuck with no
              auto-exit. NO auto-confirm: a shipped order never
              releases money by itself, because the buyer may never
              have received the parcel. The team nudges the buyer;
              then either the buyer confirms delivery, or the team
              resolves it by hand — an open dispute in "Open disputes"
              above, or a return the buyer opened, resolved on the
              tracking page. */}
          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Shipped orders waiting for the buyer ({staleShipped.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Held orders that shipped more than 7 days ago and the buyer still
              has not confirmed delivery. Nothing here confirms or releases
              anything on its own — nudge the buyer, then resolve by hand.
            </p>
            {staleError ? <p className="mt-2 text-sm text-red-600">{staleError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading shipped orders…</p>
            ) : staleShipped.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No shipped orders stuck waiting.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {staleShipped.map((o) => (
                  <li
                    key={o.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{o.code}</span> · {formatMoney(o.total, o.currency)} ·{" "}
                    {o.delivery_method} · Sent with {o.courier || "transport to be agreed"}{o.transport_ref ? ` · Plate / flight: ${o.transport_ref}` : ""} · shipped{" "}
                    {o.daysWaiting} day{o.daysWaiting === 1 ? "" : "s"} ago · {timeAgo(o.shipping_proof_at || o.updated_at)}
                    <div className="mt-2 flex flex-wrap gap-2">
                      <GhostButton
                        disabled={busyAction !== "" || nudgedIds.includes(o.id)}
                        onClick={() => handleNudgeBuyer(o)}
                      >
                        {busyAction === `nudge-${o.id}`
                          ? "Nudging…"
                          : nudgedIds.includes(o.id)
                            ? "Nudge sent ✓"
                            : "Nudge buyer"}
                      </GhostButton>
                      <GhostButton
                        disabled={busyAction !== ""}
                        onClick={() => handleRefundHeld(o, true)}
                      >
                        {busyAction === `refund-${o.id}` ? "Refunding…" : "Refund buyer — buyer never confirmed"}
                      </GhostButton>
                      <a
                        href={`/order/${o.id}`}
                        target="_blank"
                        rel="noreferrer"
                        className="rounded-full border border-neutral-300 px-3 py-1 text-sm font-semibold dark:border-neutral-700"
                      >
                        Open order
                      </a>
                    </div>
                    <p className="mt-2 text-xs text-neutral-500">
                      Hand-resolve only: if the buyer opens a dispute, resolve it in
                      Open disputes above; if the buyer opens a return, resolve it
                      on the tracking page. Never release money for a shipped order
                      the buyer has not confirmed. If the buyer has ghosted for good,
                      refund the buyer here — item + shipping comes back (the fees
                      stay with PulseMarket) and the listing goes live again.
                    </p>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* Milestone 19 follow-up — stuck money: the money moved, the
              status update never landed. Reconciling re-runs the matching
              idempotent action and finishes the status update; the money
              is never moved twice. */}
          <section className={roomCls("money")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Stuck money ({stuckMoney.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Orders where the ledger and the status disagree — a hold, refund
              or release was written but the order still says paid, held or
              delivered — plus released orders whose listing was never marked
              sold. Reconciling finishes the half-written move. A paid
              order that was cancelled also lists here as a manual return
              owed — return the transfer to the buyer by hand.
            </p>
            {stuckError ? <p className="mt-2 text-sm text-red-600">{stuckError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading stuck money orders…</p>
            ) : stuckMoney.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No stuck money orders.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {stuckMoney.map(({ order, problem, action }) => (
                  <li
                    key={order.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{order.code}</span> · {order.status} ·{" "}
                    {formatMoney(order.total, order.currency)} · {timeAgo(order.created_at)}
                    <p className="mt-1">{problem}</p>
                    <p className="text-xs text-neutral-500">Fix: {action}</p>
                    {/* Night deep check 2026-12-01: a manual return
                        has no automatic step — no Reconcile button.
                        Return the transfer by hand; the entry stays
                        listed, since nothing in the app marks the
                        return done. */}
                    {action === "refund-return-due" || action === "dispute-team-decides" ? (
                      <div className="mt-2"><GhostButton disabled={busyAction !== ""}
                        onClick={() => handleRefundHeld(order, order.status !== "held")}>
                        {busyAction === `refund-${order.id}` ? "Refunding…" : "Send the refund now"}</GhostButton></div>
                    ) : action === "open-return" ? (
                      <p className="mt-2 text-xs text-neutral-500">
                        Open <a className="underline" href={`/tracking/${order.id}`}>tracking for this order</a> to resolve or reject the return.
                      </p>
                    ) : action === "manual-return" ? (
                      <div className="mt-2">
                        <p className="text-xs text-neutral-500">Return the transfer to the buyer by hand first, then mark it done so it leaves this list.</p>
                        <GhostButton disabled={busyAction !== ""}
                          onClick={async () => {
                            if (!window.confirm(`Mark the manual return for ${order.code} done? Only tap this after the buyer has their money back.`)) return;
                            if (actionRef.current) { setStuckError("Another team action is still running — wait a moment, then try again."); return; }
                            actionRef.current = `manual-${order.id}`;
                            setBusyAction(`manual-${order.id}`);
                            try { await withTimeout(markManualReturnDone(order.id)); await load(true); }
                            catch (e) { setStuckError(e.message); }
                            finally { actionRef.current = ""; setBusyAction(""); }
                          }}>
                          {busyAction === `manual-${order.id}` ? "Marking…" : "Transfer returned — mark done"}
                        </GhostButton>
                      </div>
                    ) : (
                      <div className="mt-2">
                        <GhostButton
                          disabled={busyAction !== ""}
                          onClick={() => handleReconcile(order)}
                        >
                          {busyAction === `reconcile-${order.id}` ? "Reconciling…" : "Reconcile — finish the move"}
                        </GhostButton>
                      </div>
                    )}
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* Night deep check 2026-12-10: listings stuck 'reserved'
              with no open order — a listing flip after delivery /
              refund / cancel failed and left the item unbuyable.
              A delivered cash order is fixed with Reconcile (it
              marks the listing sold); a cancelled or refunded one
              goes back to active. */}
          <section className={roomCls("orders")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Stuck listings ({stuckListings.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Listings still marked reserved even though no order is open
              on them — the item cannot be bought again until the team
              fixes it.
            </p>
            {stuckListingsError ? <p className="mt-2 text-sm text-red-600">{stuckListingsError}</p> : null}
            {secondaryLoading ? (
              <p className="mt-2 text-sm text-neutral-500">Loading stuck listings…</p>
            ) : stuckListings.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No stuck listings.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {stuckListings.map(({ listing, latestOrder }) => (
                  <li
                    key={listing.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{listing.title}</span> ·{" "}
                    {formatMoney(listing.price, listing.currency)}
                    <p className="mt-1">
                      Latest order:{" "}
                      {latestOrder
                        ? `${latestOrder.code} · ${latestOrder.status}${latestOrder.payment_method === "cash" ? " · cash" : ""}`
                        : "none — no orders on this listing."}
                    </p>
                    <div className="mt-2">
                      {latestOrder &&
                      ["delivered", "released"].includes(latestOrder.status) ? (
                        <GhostButton
                          disabled={busyAction !== ""}
                          onClick={() => handleReconcile(latestOrder)}
                        >
                          {busyAction === `reconcile-${latestOrder.id}`
                            ? "Reconciling…"
                            : "Reconcile order — mark listing sold"}
                        </GhostButton>
                      ) : (
                        <GhostButton
                          disabled={busyAction !== ""}
                          onClick={() => handleReactivateListing(listing)}
                        >
                          {busyAction === `reactivate-${listing.id}`
                            ? "Putting back…"
                            : "Back to active"}
                        </GhostButton>
                      )}
                    </div>
                  </li>
                ))}
              </ul>
            )}
          </section>

          <div className={room === "money" ? "" : "hidden"}><WalletAdminQueue onCounts={(c) => setWalletCounts({ ...c, known: true })} /></div>
          {/* Milestone 19 follow-up — debt check before a manual
              withdrawal payout. Withdrawals are paid by hand by the team
              (the seller emails the team), so this check is the gate:
              while the seller owes money, the payout is refused in plain
              words. This section pays nothing itself. */}
          <section className={roomCls("money")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Withdrawal check — seller debt</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Before paying any withdrawal by hand, check what the seller owes
              from earlier orders (unpaid shipping advances from seller-fault
              returns, minus repayments). If debt is owed, do NOT pay.
            </p>
            <form onSubmit={handleDebtCheck} className="mt-2 space-y-2">
              <label className="block text-sm font-semibold">
                Seller user ID
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="Seller's user ID (from their verification row or an order)"
                  maxLength={64}
                  value={debtSellerId}
                  onChange={(e) => { setDebtSellerId(e.target.value); setDebtResult(null); }}
                />
              </label>
              <div>
                <PrimaryButton type="submit" disabled={busyAction !== ""}>
                  {busyAction === "debt-check" ? "Checking…" : "Check debt before payout"}
                </PrimaryButton>
              </div>
            </form>
            <form onSubmit={handleRecordRepayment} className="mt-3 space-y-2 border-t border-neutral-200 pt-3 dark:border-neutral-800">
              <p className="text-xs font-semibold text-neutral-500">Record a cash repayment the seller paid back</p>
              <label className="block text-sm font-semibold">Order ID
                <input className={`${inputCls} mt-1`} placeholder="Order the debt came from" maxLength={64} value={repayOrderId} onChange={(e) => setRepayOrderId(e.target.value)} />
              </label>
              <label className="block text-sm font-semibold">Amount repaid
                <input className={`${inputCls} mt-1`} type="number" min="1" maxLength={12} placeholder="Amount, no kobo" value={repayAmount} onChange={(e) => setRepayAmount(e.target.value)} />
              </label>
              <PrimaryButton type="submit" disabled={busyAction !== "" || !repayOrderId.trim() || !repayAmount}>
                {busyAction === "record-repayment" ? "Recording…" : "Record repayment"}
              </PrimaryButton>
            </form>
            {debtResult ? (
              Object.keys(debtResult.byCurrency || {}).length > 0 ? (
                <p className="mt-2 rounded-xl bg-red-50 px-3 py-2 text-sm font-semibold text-red-700">
                  Do NOT pay this withdrawal — this seller owes {formatDebtByCurrency(debtResult.byCurrency)} back to
                  PulseMarket. Settle the debt first, then pay.
                </p>
              ) : (
                <p className="mt-2 rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">
                  No debt owed — a manual payout may go ahead. Pay by hand as usual, then record the payout in the form below so the seller&apos;s balance drops.
                </p>
              )
            ) : null}
          </section>

          {/* Night deep check 2026-12-02 — record a manual withdrawal
              payout in the ledger. The seller is paid by hand first
              (outside the app); this form records it so their
              available balance drops and the same money cannot be
              paid out twice. Check the seller's debt above first —
              do not record a payout while debt is owed. */}
          {/* Night 2026-12-31 HIGH: two live payout paths could pay
              the same withdrawal twice (manual form + wallet queue
              mark-paid, unlinked). Once the queue is on, the manual
              form retires — mark paid in the queue is the one path. */}
          {walletCounts.known && walletCounts.notOn && !walletCounts.failed ? (
          <section className={roomCls("money")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Record payout</h2>
            <p className="mt-1 text-xs text-neutral-500">
              After paying a seller by hand, record the payout here so their available balance drops. Check the
              seller&apos;s debt above first — do not record a payout while debt is owed.
            </p>
            <form onSubmit={handleRecordPayout} className="mt-2 space-y-2">
              <label className="block text-sm font-semibold">
                Seller user ID
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="Seller's user ID (from their verification row or an order)"
                  maxLength={64}
                  value={payoutSellerId}
                  onChange={(e) => setPayoutSellerId(e.target.value)}
                />
              </label>
              <label className="block text-sm font-semibold">
                Amount paid
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="Amount paid by hand, no kobo or cents"
                  maxLength={12}
                  value={payoutAmount}
                  onChange={(e) => setPayoutAmount(e.target.value)}
                />
              </label>
              <label className="block text-sm font-semibold">
                Currency
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="NGN"
                  maxLength={3}
                  value={payoutCurrency}
                  onChange={(e) => setPayoutCurrency(e.target.value)}
                />
              </label>
              <label className="block text-sm font-semibold">
                Note
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="Manual withdrawal payout — paid by hand by the PulseMarket team."
                  value={payoutNote}
                  maxLength={500}
                  onChange={(e) => setPayoutNote(e.target.value)}
                />
                <span className="mt-1 block text-xs font-normal text-neutral-500">
                  Change the note when recording a second payout of the same amount to the same seller — an
                  identical payout within 10 minutes is refused as a possible duplicate.
                </span>
              </label>
              <div>
                <PrimaryButton type="submit" disabled={busyAction !== ""}>
                  {busyAction === "record-payout" ? "Recording…" : "Record payout"}
                </PrimaryButton>
              </div>
            </form>
          </section>
          ) : (
          <section className={roomCls("money")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Record payout — {walletCounts.known && !walletCounts.failed ? "retired" : "paused"}</h2>
            <p className="mt-1 text-xs text-neutral-500">
              {walletCounts.known && !walletCounts.failed
                ? "The wallet queue above is the one payout path now: approve the seller's request, pay by hand, then mark paid there. The old manual form is hidden so the same withdrawal can never be recorded twice."
                : "Checking the wallet queue — the manual payout form stays hidden until the queue state is confirmed, so nobody is paid twice. If this does not clear, reload the page."}
            </p>
          </section>
          )}

          {/* (e) Locked handoffs */}
          <section className={roomCls("safety")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Locked handoffs ({lockedHandoffs.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Five wrong seller codes locked these meetups — the held money can neither be
              delivered nor released until the handoff is unlocked. Unlocking resets the
              attempt count; it does not unflag the buyer.
            </p>
            {lockedHandoffs.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No locked handoffs.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {lockedHandoffs.map((o) => (
                  <li
                    key={o.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{o.code}</span> · {o.status} ·{" "}
                    {formatMoney(o.total, o.currency)} · {o.code_attempts || 5} wrong codes · {timeAgo(o.created_at)}
                    <div className="mt-2">
                      <GhostButton
                        disabled={busyAction !== ""}
                        onClick={() => handleUnlockHandoff(o)}
                      >
                        {busyAction === `unlock-${o.id}` ? "Unlocking…" : "Unlock handoff"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* (f) Locked delivery PINs */}
          <section className={roomCls("safety")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Locked delivery PINs ({lockedPins.length})</h2>
            <p className="mt-1 text-xs text-neutral-500">
              Two wrong PINs locked these deliveries — the held money can neither be
              delivered nor released until the PIN is unlocked. Unlocking resets the
              attempt count so the buyer gets 2 fresh tries.
            </p>
            {lockedPins.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No locked delivery PINs.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {lockedPins.map((o) => (
                  <li
                    key={o.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <span className="font-bold">{o.code}</span> · {o.status} ·{" "}
                    {formatMoney(o.total, o.currency)} · {o.pin_attempts || 2} wrong PINs · {timeAgo(o.created_at)}
                    <div className="mt-2">
                      <GhostButton
                        disabled={busyAction !== ""}
                        onClick={() => handleUnlockPin(o)}
                      >
                        {busyAction === `unlock-pin-${o.id}` ? "Unlocking…" : "Unlock delivery PIN"}
                      </GhostButton>
                    </div>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* (b) Security log */}
          <section className={roomCls("safety")}>
            <h2 className="text-lg font-black text-navy dark:text-white">Security log (latest {securityLog.length})</h2>
            {securityLog.length === 0 ? (
              <p className="mt-2 text-sm text-neutral-500">No security events yet.</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {securityLog.map((row) => (
                  <li
                    key={row.id}
                    className="rounded-xl border border-neutral-200 bg-white p-3 text-sm dark:border-neutral-800 dark:bg-neutral-950"
                  >
                    <p className="font-semibold">{row.action}</p>
                    {row.detail ? <p className="text-neutral-600 dark:text-neutral-400">{row.detail}</p> : null}
                    <p className="mt-1 text-xs text-neutral-500">{timeAgo(row.created_at)}</p>
                  </li>
                ))}
              </ul>
            )}
          </section>
        </>
      )}
    </div>
  );
}

export default function Admin() {
  return <AdminPinGate><AdminPanel /></AdminPinGate>;
}
