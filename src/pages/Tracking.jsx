// Milestone 8 — Tracking (route /tracking/:orderId, added by the
// coordinator). Seller view: shipping proof (Waybill Snap) + checkpoints.
// Buyer view: checkpoint timeline, transport + waybill, delivery PIN,
// PIN confirmation, returns. Same-city adds a rider card + progress
// bar. Interstate shows checkpoint stops only.
//
// The transport is free text the seller types — no courier list, no
// dropdown, no tier. Same-city means the ship-to state AND country
// match the listing's state and country, not a transport name.
//
// HONESTY RULE: there is no rider GPS feed in this system. This page
// never draws a live map with a moving rider marker and never claims
// live GPS — it shows the progress bar, the rider card and the PIN,
// with the plain note "Live rider map arrives when a rider app is
// connected."
import { useCallback, useEffect, useRef, useState } from "react";
import { Link, useParams } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { fetchListing } from "../lib/listings";
import { fetchConversationForListing } from "../lib/chat";
import { OWNER_EMAIL, isOwnerEmail } from "../lib/payments";
import { useAuth } from "../lib/auth";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";
import { fetchEvidenceForOrderChecked, useSignedEvidenceUrls } from "../lib/evidence";
import { GigBuyerPanel, GigSellerPanel } from "../components/GigDropoffPanel";
import { WeightBreakdown } from "../components/ParcelWeightField";
import MoneyJourney from "../components/MoneyJourney";
import { fetchLatestDisputeOutcome, partialReleased } from "../lib/orders";
import {
  CHECKPOINT_LABELS,
  CHECKPOINT_STATUSES,
  RETURN_REASONS,
  addCheckpoint,
  confirmDeliveryWithPin,
  fetchTrackingChecked,
  openReturn,
  rejectReturn,
  resolveReturn,
  retryShippingAdvance,
  submitShippingProof,
  updateRiderDetails,
  withdrawReturn,
} from "../lib/shipping";

// The 15–30s packing video is Milestone 9's Evidence Locker work. It
// is shown here so the seller knows it is coming — it does NOT count
// toward proof completeness yet.
const PACKING_VIDEO_NOTE = "Packing video — arrives with the Evidence Locker";

// 2026-12-20: stored photo URLs are seller-writable via direct API;
// only a minted signed URL on our own storage is clickable (Admin
// already gates this way). Raw fallback = phishing href.
const safePhotoHref = (signed, stored) =>
  signed && signed !== stored && /^https:\/\/jkvrkhqmzvpiovalhybf\.supabase\.co\/storage\//.test(signed) ? signed : undefined;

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

function copyText(text, done) {
  if (navigator.clipboard?.writeText) {
    navigator.clipboard.writeText(text).then(() => done(true)).catch(() => done(false));
  } else {
    done(false);
  }
}

// Morning deep check 2026-12-08: a read with a ~15s ceiling —
// money/state actions in run() below used to await with no
// ceiling, so a hung connection left the button on its busy label
// and the busyRef guard held until reload, and the user could not
// tell whether the money had moved. The timer is cleared once the
// action settles either way. Proof uploads carry photos, so that
// action passes a longer ceiling (see the run("proof") call).
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

// Read a camera / file input into a data URL for preview + upload.
function fileToDataUrl(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(new Error("Could not read that photo. Try again."));
    reader.readAsDataURL(file);
  });
}

// Morning deep check 2026-12-01 (m22): the same image check
// Verify.jsx uses — an SVG passes an "image/*" accept but is XML,
// not a photo, and a file with no image type is not a photo either.
const IMAGE_EXTENSIONS = [".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp"];
function isImageFile(f) {
  if (!f) return false;
  const name = (f.name || "").toLowerCase();
  if (name.endsWith(".svg")) return false;
  if (f.type) return f.type.startsWith("image/") && f.type !== "image/svg+xml";
  return IMAGE_EXTENSIONS.some((ext) => name.endsWith(ext));
}

function Check({ done, label, hint }) {
  return (
    <li className="flex items-start gap-2 text-sm">
      <span
        className={`mt-0.5 flex h-5 w-5 shrink-0 items-center justify-center rounded-full text-xs font-bold ${
          done ? "bg-brown text-white" : "border border-neutral-300 text-neutral-400 dark:border-neutral-700"
        }`}
      >
        {done ? "✓" : "·"}
      </span>
      <span>
        <span className={done ? "font-semibold" : "text-neutral-500"}>{label}</span>
        {hint ? <span className="block text-xs text-neutral-500">{hint}</span> : null}
      </span>
    </li>
  );
}

export default function Tracking() {
  const { orderId } = useParams();
  const { user } = useAuth();
  const [order, setOrder] = useState(null);
  const [disputeOutcome, setDisputeOutcome] = useState(null);
  const [partialAmount, setPartialAmount] = useState(0); // 2026-12-31 advance retry gate
  const [listing, setListing] = useState(null);
  const [checkpoints, setCheckpoints] = useState([]);
  // Milestone 20 (M-6): checkpoint, waybill and receipt photos
  // render through short-lived signed URLs (the evidence-media
  // bucket goes private) — stored URLs are the fallback until then.
  const signedPhotoUrls = useSignedEvidenceUrls([
    ...(checkpoints || []).map((c) => c.photo),
    order?.waybill_photo,
    order?.receipt_photo,
  ]);
  const [chatId, setChatId] = useState(null);
  const [loading, setLoading] = useState(true);
  // Night deep check 2026-12-01: whether the tracking read itself
  // failed (as opposed to "no such order") — fetchTracking returns
  // null on ANY error, so a network blip used to render "Order not
  // found". load() returns true when the re-read fails, so run()
  // below can say so after a money action too.
  const [loadFailed, setLoadFailed] = useState(false);
  // Morning deep check 2026-12-04: ~15s ceiling (ChatThread's
  // pattern) — a hung fetch used to sit on "Loading tracking…" for
  // ever. Armed only for the first load and the retry tap, never for
  // silent re-reads after a money action (those must not flip a
  // loaded order to the retry screen). load() clears the timer when
  // it settles; a late fetch still heals the page.
  const loadTimerRef = useRef(null);
  const loadGenRef = useRef(0); // morning 2026-12-28: stale-order guard
  function armLoadTimer() {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      setLoadFailed(true);
      setLoading(false);
    }, 15000);
  }
  const [busy, setBusy] = useState("");
  const [notice, setNotice] = useState("");
  const [error, setError] = useState("");
  const [copied, setCopied] = useState("");

  // Shipping proof form (seller)
  const [waybillNumber, setWaybillNumber] = useState("");
  const [waybillPhoto, setWaybillPhoto] = useState(null);
  const [receiptPhoto, setReceiptPhoto] = useState(null);
  const [driverPhone, setDriverPhone] = useState("");
  // Transport the seller types at proof time — free text, prefilled
  // from the listing's stated transport; the plate / flight number
  // is optional.
  const [transportName, setTransportName] = useState("");
  const [transportRef, setTransportRef] = useState("");

  // Checkpoint form (seller)
  const [cpStatus, setCpStatus] = useState("picked_up");
  const [cpLocation, setCpLocation] = useState("");
  const [cpNote, setCpNote] = useState("");
  const [cpPhoto, setCpPhoto] = useState(null);

  // Rider details form (seller, same-city shipping orders)
  const [riderName, setRiderName] = useState("");
  const [riderPhone, setRiderPhone] = useState("");

  // PIN + return forms (buyer)
  const [pinInput, setPinInput] = useState("");
  const [returnReason, setReturnReason] = useState(RETURN_REASONS[0]);
  const [returnFault, setReturnFault] = useState("seller");
  // Team attestation for a return resolved without a verified
  // return photo (the team saw the item come back themselves).
  const [returnAttested, setReturnAttested] = useState(false);
  // Whether the buyer has a verified unboxing video — the PIN
  // confirm is gated on it in lib, so the button is disabled here
  // with a hint instead of failing on tap. `evidenceFailed` means
  // the check itself failed, which is not "no video".
  const [hasVerifiedUnboxing, setHasVerifiedUnboxing] = useState(false);
  const [evidenceFailed, setEvidenceFailed] = useState(false);
  // Entry guard for run(): `busy` only disables the buttons AFTER a
  // re-render, so two taps in the same tick both fired.
  const busyRef = useRef("");
  // Morning 2026-12-31: React Router reuses this component when only
  // the order id changes, so one order's inputs carried into the
  // next — including the team's return attestation tick, proof
  // photos and a typed PIN. Reset everything per order+user.
  const trackKey = `${orderId}:${user?.id || ""}`;
  const [seenTrackKey, setSeenTrackKey] = useState(trackKey);
  if (trackKey !== seenTrackKey) {
    setSeenTrackKey(trackKey);
    setOrder(null); setListing(null); setCheckpoints([]); setChatId(null);
    setDisputeOutcome(null); setPartialAmount(0); setNotice(""); setError(""); setCopied("");
    setWaybillNumber(""); setWaybillPhoto(null); setReceiptPhoto(null);
    setDriverPhone(""); setTransportName(""); setTransportRef("");
    setCpStatus("picked_up"); setCpLocation(""); setCpNote(""); setCpPhoto(null);
    setRiderName(""); setRiderPhone(""); setPinInput("");
    setReturnReason(RETURN_REASONS[0]); setReturnFault("seller");
    setReturnAttested(false); setHasVerifiedUnboxing(false);
    setEvidenceFailed(false); setLoadFailed(false); setLoading(true);
  }

  const isBuyer = user && order && order.buyer_id === user.id;
  const isSeller = user && order && order.seller_id === user.id;
  const isOwner = isOwnerEmail(user?.email);
  // Same-city is a LOCATION comparison, not a transport name: the
  // ship-to state AND country match the listing's state and country.
  // Night deep check 2026-12-03: regions are free text for ordinary
  // sellers and non-Nigerian buyers, so "Greater Accra" vs "greater
  // accra" is the same place — compare trimmed and lowercased, or
  // the same-city view (rider card, progress bar, rider form)
  // silently disappears.
  const samePlace = (a, b) =>
    Boolean(a) && Boolean(b) && String(a).trim().toLowerCase() === String(b).trim().toLowerCase();
  const isSameCity =
    Boolean(order) &&
    Boolean(listing) &&
    order.delivery_method === "shipping" &&
    samePlace(order.ship_to_state, listing.state) &&
    samePlace(order.ship_to_country || "Nigeria", listing.country || "Nigeria");
  const isInterstate = order && !isSameCity;
  // The PIN confirm is gated on the buyer's verified unboxing video
  // (lib rule in orders.js) — disable the button with a hint when
  // it is missing, instead of letting the tap fail.
  const pinLoadFailed = Boolean(isBuyer && order?.pin_load_failed && order.status === "shipped");
  // No PIN loaded (missing or load failed) = confirm stays disabled:
  // typing a guessed PIN only burns the buyer's tries and can lock it.
  const pinMissing = Boolean(isBuyer && order?.status === "shipped" && !order?.delivery_pin);
  const unboxingMissing =
    order?.delivery_method === "shipping" &&
    order.status === "shipped" &&
    !hasVerifiedUnboxing &&
    !evidenceFailed;

  const load = useCallback(async () => {
    const gen = ++loadGenRef.current;
    try {
      setLoadFailed(false);
      const result = await fetchTrackingChecked(orderId);
      if (gen !== loadGenRef.current) return true;
      if (result.failed) {
        setLoadFailed(true);
        // A failed silent re-read (after a money action) must not
        // blank an order already on screen — the action's own
        // notice already says what happened.
        return true;
      }
      // Morning deep check 2026-12-04: a late fetch heals a timer
      // trip — without this, the retry screen stayed up even after
      // the order landed.
      setLoadFailed(false);
      if (result.order) {
        setOrder(result.order);
        fetchLatestDisputeOutcome(result.order.id).then((v) => { if (gen === loadGenRef.current) setDisputeOutcome(v); }).catch(() => {});
        partialReleased(result.order.id).then((v) => { if (gen === loadGenRef.current) setPartialAmount(v || 0); }).catch(() => {});
        setCheckpoints(result.checkpoints || []);
        // 2026-12-27: sub-reads in parallel, each with its own 15s
        // ceiling — one hung read no longer stalls the rest, and an
        // evidence timeout is evidenceFailed (not "no unboxing").
        const [item, evidence, match] = await Promise.all([
          withTimeout(fetchListing(result.order.listing_id)).catch(() => null),
          withTimeout(fetchEvidenceForOrderChecked(result.order.id))
            .catch(() => ({ rows: [], failed: true })),
          user
            ? withTimeout(fetchConversationForListing(result.order.listing_id, user.id)).catch(() => null)
            : Promise.resolve(null),
        ]);
        if (gen !== loadGenRef.current) return true;
        setListing(item);
        setEvidenceFailed(evidence.failed);
        setHasVerifiedUnboxing(
          (evidence.rows || []).some(
            (r) =>
              r.kind === "unboxing" &&
              r.media_type === "video" &&
              r.verified === true &&
              r.user_id === result.order.buyer_id
          )
        );
        if (match) setChatId(match.id);
      }
      return false;
    } catch (err) {
      if (gen === loadGenRef.current) setError(err?.message || "Could not load tracking. Try again.");
      return true;
    } finally {
      if (gen === loadGenRef.current) {
        if (loadTimerRef.current) {
          clearTimeout(loadTimerRef.current);
          loadTimerRef.current = null;
        }
        setLoading(false);
      }
    }
  }, [orderId, user]);

  // eslint-disable-next-line react-hooks/set-state-in-effect
  useEffect(() => {
    // Night 2026-12-28: never show previous order under new URL.
    setOrder((prev) => (prev && prev.id !== orderId ? null : prev));
    armLoadTimer();
    load();
    return () => {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
    };
  }, [load]);

  // Pre-fill the rider form with whatever is already saved, so the
  // seller corrects the details instead of retyping them. Only runs
  // when a different order loads, never while the seller is typing.
  // The transport name is prefilled the same way, from the order's
  // stored transport (the seller's stated transport from the
  // listing), with the plate / flight number when one is saved.
  useEffect(() => {
    if (order) {
      setRiderName(order.rider_name || "");
      setRiderPhone(order.rider_phone || "");
      setTransportName(order.courier || "");
      setTransportRef(order.transport_ref || "");
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [order?.id]);

  // Morning deep check 2026-12-01 (m23): what each action means
  // for the money, shown when the lib returns no reason or note
  // of its own.
  const ACTION_NOTICES = {
    pin: "Delivery confirmed — the money usually releases to the seller within 48 hours unless a return is opened first.",
    proof: "Shipping proof submitted.",
    advance: "Shipping advance released to your available balance.",
    checkpoint: "Stop added.",
    rider: "Rider details saved.",
    return: "Return opened — the PulseMarket team will review it.",
    "resolve-seller": "Return resolved — full refund to the buyer.",
    "resolve-buyer": "Return resolved — item price refunded to the buyer.",
    "reject-return": "Return rejected — the order carries on as normal.",
  };

  async function run(action, fn, onDone, ms = 15000) {
    // Entry guard: `busy` only disables the buttons AFTER a
    // re-render, so two taps in the same tick (or two different
    // buttons) both used to fire the same money action twice.
    if (busyRef.current) return;
    busyRef.current = action;
    setError("");
    setNotice("");
    setBusy(action);
    let timedOut = false;
    const pending = fn();
    try {
      // Morning deep check 2026-12-08: money actions used to await
      // with no ceiling — a hung connection left the button on its
      // busy label and the guard held until reload, and the user
      // could not tell whether the money had moved. The ceiling
      // frees the page; the catch below re-reads the order first,
      // so a retry cannot apply an action that already landed.
      const result = await withTimeout(pending, ms);
      if (result?.order) setOrder(result.order);
      if (result?.reason) setNotice(result.reason);
      else if (result?.note) setNotice(result.note);
      // Morning deep check 2026-12-01 (m23): a bare "Done." said
      // nothing about what just happened to the money — each
      // action names its own outcome when the lib returns none.
      else if (ACTION_NOTICES[action]) setNotice(ACTION_NOTICES[action]);
      else setNotice("Done.");
      if (onDone) onDone(result);
      // Night deep check 2026-12-01: a failed re-read after a money
      // action used to be silent — the success notice stayed over a
      // stale status. Say so when the refresh fails.
      const refreshFailed = await load();
      if (refreshFailed) {
        setNotice((prev) =>
          prev
            ? `${prev} The page could not refresh — try reloading to see the latest status.`
            : "Saved — but the page could not refresh. Try reloading to see the latest status."
        );
      }
    } catch (err) {
      // Morning deep check 2026-12-08: on a timeout the action
      // may still have landed server-side — re-read the order
      // before the user can retry, and say so, instead of a
      // bare connection error that invites a double apply.
      if (err?.message === "Timed out") {
        // Morning check 2026-12-17: keep the lock until the real
        // action settles — freeing it let resolve-vs-reject race.
        timedOut = true;
        pending.then(async () => { await load(); setNotice("That action finished — the page now shows the latest status."); setError(""); })
          .catch(() => {})
          .finally(() => { if (busyRef.current === action) { busyRef.current = ""; setBusy(""); } });
        const refreshFailed = await load();
        setError(
          refreshFailed
            ? "The connection timed out — check your connection and reload before trying again."
            : "The connection timed out — the page refreshed to the latest status. Check it before trying again."
        );
      } else {
        setError(err?.message || "Something went wrong. Please try again.");
      }
    } finally {
      if (!timedOut) { busyRef.current = ""; setBusy(""); }
    }
  }

  async function onPhotoInput(e, setPhoto) {
    const file = e.target.files?.[0];
    if (!file) return;
    if (file.size > 10 * 1024 * 1024) {
      setError("That photo is too big — keep photos under 10MB.");
      e.target.value = "";
      return;
    }
    // Morning deep check 2026-12-01 (m22): size alone is not a
    // photo check — accept="image/*" lets an SVG or a renamed
    // non-image through. Refuse those before reading the file.
    if (!isImageFile(file)) {
      setError("That file is not a photo — choose an image file.");
      e.target.value = "";
      return;
    }
    try {
      setPhoto(await fileToDataUrl(file));
    } catch (err) {
      setError(err?.message || "Could not read that photo.");
    }
    // Night deep check 2026-12-09: the input was never reset, so
    // re-picking the same file fired no change event and did
    // nothing — clear it after every read, like Handoff and the
    // Evidence Locker do.
    e.target.value = "";
  }

  // Shipping-proof + checkpoint fields had no limits: a 10,000-char
  // waybill number or a nonsense driver phone went straight to the
  // order. Validate here before anything is submitted.
  function proofReady() {
    if (!transportName.trim()) {
      setError("Type the name of the transport carrying this parcel.");
      return false;
    }
    if (transportName.trim().length > 120) {
      setError("Keep the transport name under 120 characters.");
      return false;
    }
    if (transportRef.trim().length > 120) {
      setError("Keep the plate / flight number under 120 characters.");
      return false;
    }
    if (!waybillNumber.trim()) {
      setError("Enter the waybill number.");
      return false;
    }
    if (waybillNumber.trim().length > 64) {
      setError("Keep the waybill number under 64 characters.");
      return false;
    }
    if (!waybillPhoto) {
      setError("Take a photo of the waybill first.");
      return false;
    }
    // Morning deep check 2026-12-02: the rider-phone handler strips
    // spaces before this same regex — a spaced number like
    // "+234 803 123 4567" is 17 characters and used to be refused
    // here as "does not look right". Strip spaces first.
    const phone = driverPhone.trim().replace(/\s+/g, "");
    if (phone && !/^\+?[0-9][0-9 ()-]{6,14}$/.test(phone)) {
      setError("That driver phone number does not look right.");
      return false;
    }
    return true;
  }

  function checkpointReady() {
    if (cpLocation.trim().length > 120) {
      setError("Keep the location under 120 characters.");
      return false;
    }
    if (cpNote.trim().length > 280) {
      setError("Keep the note under 280 characters.");
      return false;
    }
    // Night deep check 2026-11-29: a stop with no location, no note
    // and no photo used to be submittable — a timeline entry that is
    // just a status label and a timestamp. Require at least one.
    if (!cpLocation.trim() && !cpNote.trim() && !cpPhoto) {
      setError("Add a location, a note or a photo for this stop — a blank stop says nothing.");
      return false;
    }
    return true;
  }

  if (loading) {
    return <p className="py-10 text-center text-sm text-neutral-500">Loading tracking…</p>;
  }
  if (!order) {
    // Night deep check 2026-12-01: a failed read is not "Order not
    // found" — it gets a retry; only a genuinely missing order
    // keeps the not-found screen.
    if (loadFailed) {
      return (
        <EmptyState
          title="Could not load tracking"
          body="Check your connection and try again — the order is still there."
          action={
            <div className="flex flex-wrap gap-2">
              <PrimaryButton onClick={() => { setLoading(true); armLoadTimer(); load(); }}>Try again</PrimaryButton>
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
        body="It may have been removed, or the shipping tables have not been switched on yet."
        action={
          <Link to="/dashboard">
            <GhostButton>Back to dashboard</GhostButton>
          </Link>
        }
      />
    );
  }
  if (!isBuyer && !isSeller && !isOwner) {
    return (
      <EmptyState
        title="You are not part of this order"
        body="Tracking is only visible to the buyer, the seller and the PulseMarket team."
        action={
          <Link to="/dashboard">
            <GhostButton>Back to dashboard</GhostButton>
          </Link>
        }
      />
    );
  }

  const proofChecklist = {
    waybillNumber: waybillNumber.trim().length > 0 || Boolean(order.waybill_number),
    waybillPhoto: Boolean(waybillPhoto) || Boolean(order.waybill_photo),
    receiptPhoto: Boolean(receiptPhoto) || Boolean(order.receipt_photo),
  };
  const lastCheckpoint = checkpoints.length > 0 ? checkpoints[checkpoints.length - 1] : null;
  const delivered = ["delivered", "released"].includes(order.status);

  // Same-city progress bar, driven by checkpoints only.
  const progressSteps = ["Placed", "Confirmed", "Picked up", "On its way", "Delivered"];
  let progressIndex = 0;
  if (["paid", "held", "shipped", "delivered", "released"].includes(order.status)) progressIndex = 1;
  if (checkpoints.some((c) => c.status === "picked_up")) progressIndex = 2;
  if (checkpoints.some((c) => ["left_origin", "stopped", "arrived_terminal", "out_for_delivery", "ready_for_pickup"].includes(c.status))) progressIndex = 3;
  if (checkpoints.some((c) => c.status === "delivered") || delivered) progressIndex = 4;
  // Morning deep check 2026-12-11: a shipped order with no
  // checkpoints sat at "Confirmed" — shipped means the parcel is
  // already on its way, so the bar must show at least that.
  if (order.status === "shipped" && progressIndex < 3) progressIndex = 3;

  const showProofForm = isSeller && order.status === "held" && order.delivery_method === "shipping" && !order.frozen;
  // Night deep check 2026-12-07: checkpoints stop at "shipped" —
  // the form used to show on a delivered order too, so a seller
  // could keep adding stops after delivery was confirmed. The
  // delivery itself is the last stop.
  const showCheckpointForm = isSeller && order.status === "shipped" && !order.frozen;
  // The seller enters the rider's name and phone for a same-city
  // shipping order, only while the money is held or the order has
  // shipped. Same-city is the location comparison above — the
  // transport name plays no part in it.
  const showRiderForm = isSeller && isSameCity && ["held", "shipped"].includes(order.status);

  return (
    <div className="space-y-5">
      <Link to={`/order/${order.id}`} className="text-sm font-semibold text-brown">
        ← Back to order {order.code}
      </Link>
      <div>
        <h1 className="text-2xl font-bold">Tracking</h1>
        <p className="mt-1 text-sm text-neutral-500">
          {listing?.title || "Item"} · Order {order.code}
        </p>
        <p className="text-sm">
          Status: <span className="font-bold capitalize">{order.status}</span>
          {order.delivery_method === "shipping"
            ? ` · Shipping to ${order.ship_to_state || "—"} · Sent with ${order.courier || "transport to be agreed"}${order.transport_ref ? ` · Plate / flight: ${order.transport_ref}` : ""}`
            : " · Meet in person"}
        </p>
        {order.delivery_method==="shipping"&&listing?<WeightBreakdown listing={listing} className="mt-1 text-sm text-neutral-500"/>:null}
      </div>

      <MoneyJourney order={order} role={isSeller ? "seller" : "buyer"} disputeOutcome={disputeOutcome} />

      {/* Night deep check 2026-12-09: a frozen order used to show a
          quiet page — every action (proof, checkpoints, rider, PIN,
          return) is gated on !frozen, but nothing said why. Same
          banner OrderDetail and Handoff use. */}
      {order.frozen && (isBuyer || isSeller || isOwner) && (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
          A dispute is open for this order — the money is frozen while the PulseMarket team reviews it.
        </p>
      )}

      {notice && <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">{notice}</p>}
      {error && <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}

      {/* ---- Same-city: progress bar + rider card (no live map) ---- */}
      {/* Night deep check 2026-12-09: on a cancelled/refunded order
          the bar used to show "Placed" as the current step, as if
          the parcel were still on its way. Hide it once the order
          has ended. */}
      {isSameCity && !["cancelled", "refunded"].includes(order.status) && (
        <section className="space-y-4 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Same-city delivery</h2>
          <ol className="space-y-2">
            {progressSteps.map((step, i) => (
              <li key={step} className="flex items-center gap-2 text-sm">
                <span
                  className={`flex h-6 w-6 items-center justify-center rounded-full text-xs font-bold ${
                    i < progressIndex
                      ? "bg-brown text-white"
                      : i === progressIndex
                        ? "border-2 border-brown text-brown"
                        : "border border-neutral-300 text-neutral-400 dark:border-neutral-700"
                  }`}
                >
                  {i + 1}
                </span>
                <span className={i <= progressIndex ? "font-semibold" : "text-neutral-500"}>{step}</span>
              </li>
            ))}
          </ol>
          <div className="rounded-xl border border-brown/40 bg-brown-soft p-3">
            <p className="text-sm font-bold">Rider</p>
            {order.rider_name || order.rider_phone ? (
              <>
                <p className="mt-1 text-sm">{order.rider_name || "Rider assigned"}</p>
                {order.rider_phone && (
                  <p className="text-sm">
                    <a href={`tel:${order.rider_phone}`} className="font-semibold text-brown underline">
                      Call rider — {order.rider_phone}
                    </a>
                  </p>
                )}
                {chatId && (
                  <p className="mt-2 text-sm">
                    <Link to={`/chat/${chatId}`} className="font-semibold text-brown underline">
                      Chat about this order
                    </Link>
                  </p>
                )}
              </>
            ) : (
              <p className="mt-1 text-sm text-neutral-500">
                {isSeller
                  ? showRiderForm
                    ? "No rider details saved yet — add them below."
                    : "Rider details can be added once the money is held."
                  : "No rider assigned yet — the seller has not added the rider's name and phone number. Ask the seller in chat if you need them."}
              </p>
            )}
          </div>
          {/* Seller enters the rider details for a same-city order */}
          {showRiderForm && !order.frozen && (
            <div className="space-y-2 rounded-xl border border-neutral-200 p-3 dark:border-neutral-800">
              <h3 className="text-sm font-bold">Rider details</h3>
              <p className="text-xs text-neutral-500">
                Add the rider's or driver's name and phone number so the buyer can
                call them directly. You can correct them here any time while
                the order is held or shipped.
              </p>
              <label className="block text-sm font-semibold">
                Rider name
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="e.g. Chinedu Okoro"
                  maxLength={120}
                  value={riderName}
                  onChange={(e) => setRiderName(e.target.value)}
                />
              </label>
              <label className="block text-sm font-semibold">
                Rider phone
                <input
                  className={`${inputCls} mt-1`}
                  inputMode="tel"
                  placeholder="Rider's phone number"
                  value={riderPhone}
                  onChange={(e) => setRiderPhone(e.target.value)}
                />
              </label>
              <PrimaryButton
                className="w-full py-3"
                disabled={busy !== "" || !riderName.trim() || !riderPhone.trim()}
                onClick={() => {
                  // Night deep check 2026-12-01: the lib strips
                  // spaces before this same check, so "+234 803 123
                  // 4567" (17 chars with spaces) passed there but
                  // was refused here. Strip first, like the lib.
                  const riderPhoneClean = riderPhone.trim().replace(/\s+/g, "");
                  if (!/^\+?[0-9][0-9 ()-]{6,14}$/.test(riderPhoneClean)) {
                    setError("That rider phone number does not look right.");
                    return;
                  }
                  run("rider", () =>
                    updateRiderDetails(order.id, { riderName: riderName.trim(), riderPhone: riderPhoneClean })
                  );
                }}
              >
                {busy === "rider" ? "Saving…" : order.rider_name ? "Update rider details" : "Save rider details"}
              </PrimaryButton>
            </div>
          )}
          <p className="text-xs text-neutral-500">
            Live rider map arrives when a rider app is connected. For now you follow the
            steps above, the rider card and the delivery PIN below.
          </p>
        </section>
      )}

      {/* ---- Interstate: checkpoint stops timeline, no map ---- */}
      {/* Morning deep check 2026-12-01 (m24): isInterstate is true
          whenever the listing failed to load (isSameCity needs the
          listing), so a failed listing fetch used to mislabel a
          same-city order as interstate. The Journey section renders
          only once the listing has loaded; until then it says the
          journey is unknown. */}
      {listing && isInterstate && order.delivery_method === "shipping" && !["cancelled", "refunded"].includes(order.status) && (
        <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Journey</h2>
          {lastCheckpoint ? (
            // Night deep check 2026-11-29: this used to say "In
            // Transit" even after the order was delivered or
            // released, because it never checked the order status.
            ["delivered", "released"].includes(order.status) ? (
              <p className="mt-2 inline-block rounded-full bg-brown px-3 py-1 text-sm font-semibold text-white">
                Delivered — Last stop: {lastCheckpoint.location || CHECKPOINT_LABELS[lastCheckpoint.status] || lastCheckpoint.status}, {timeAgo(lastCheckpoint.created_at)}
              </p>
            ) : (
              <p className="mt-2 inline-block rounded-full bg-brown px-3 py-1 text-sm font-semibold text-white">
                In Transit — Last stop: {lastCheckpoint.location || CHECKPOINT_LABELS[lastCheckpoint.status] || lastCheckpoint.status}, {timeAgo(lastCheckpoint.created_at)}
              </p>
            )
          ) : order.status === "shipped" ? (
            <p className="mt-2 text-sm text-neutral-500">
              Shipped — waiting for the first stop update from the seller.
            </p>
          ) : (
            <p className="mt-2 text-sm text-neutral-500">
              Not shipped yet — the seller submits shipping proof once the money is held.
            </p>
          )}
          <p className="mt-3 text-xs text-neutral-500">
            Interstate parcels move through transport hubs, so you see checkpoint stops, not a
            live map. Delivery time depends on the transport and the distance — ask the seller
            in chat if you need a date.
          </p>
        </section>
      )}

      {!listing && isInterstate && order.delivery_method === "shipping" && (
        <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Journey</h2>
          <p className="mt-2 text-sm text-neutral-500">
            Could not load the item for this order, so the journey is unknown right now — the
            order may be same-city or interstate.
          </p>
          <div className="mt-3">
            <GhostButton onClick={() => load()}>Try again</GhostButton>
          </div>
        </section>
      )}

      {/* ---- Transport + waybill (buyer + owner) ---- */}
      {(isBuyer || isOwner) && order.delivery_method === "shipping" && (
        <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Transport</h2>
          <dl className="mt-2 space-y-1 text-sm">
            <div className="flex justify-between gap-2">
              <dt className="text-neutral-500">Transport</dt>
              <dd className="font-semibold">{order.courier || "Not stated yet"}</dd>
            </div>
            {order.transport_ref && (
              <div className="flex justify-between gap-2">
                <dt className="text-neutral-500">Plate / flight</dt>
                <dd className="font-semibold">{order.transport_ref}</dd>
              </div>
            )}
            <div className="flex justify-between gap-2">
              <dt className="text-neutral-500">Waybill number</dt>
              <dd className="font-semibold">{order.waybill_number || "Not submitted yet"}</dd>
            </div>
            {order.driver_phone && (
              <div className="flex justify-between gap-2">
                <dt className="text-neutral-500">Driver phone</dt>
                <dd className="font-semibold">
                  <a href={`tel:${order.driver_phone}`} className="text-brown underline">
                    {order.driver_phone}
                  </a>
                </dd>
              </div>
            )}
            {order.rider_phone && !isSameCity && (
              <div className="flex justify-between gap-2">
                <dt className="text-neutral-500">Rider phone</dt>
                <dd className="font-semibold">
                  <a href={`tel:${order.rider_phone}`} className="text-brown underline">
                    {order.rider_phone}
                  </a>
                </dd>
              </div>
            )}
            <div className="flex justify-between gap-2">
              <dt className="text-neutral-500">Shipping fee</dt>
              <dd className="font-semibold">{formatMoney(order.shipping_fee, order.currency)}</dd>
            </div>
          </dl>
          {order.waybill_number && (
            <div className="mt-3">
              <GhostButton
                onClick={() =>
                  copyText(order.waybill_number, (ok) =>
                    setCopied(ok ? "Waybill number copied." : "Copy failed — the number is " + order.waybill_number)
                  )
                }
              >
                Copy waybill number
              </GhostButton>
              {copied && <span className="ml-2 text-sm text-neutral-500">{copied}</span>}
            </div>
          )}
        </section>
      )}

      {/* ---- Delivery PIN — buyer only ---- */}
      {/* Morning deep check 2026-12-04: the PIN used to stay on
          screen after delivery, with "Share this PIN with the driver
          at handover" — but the handover already happened and the
          PIN is spent. Show it only while shipped; once delivered,
          say so instead. */}
      {isBuyer && order.delivery_pin && order.status === "shipped" && (
        <section className="rounded-2xl border border-brown bg-brown-soft p-4 text-center">
          <h2 className="text-lg font-bold">Delivery PIN</h2>
          <p className="mt-2 text-4xl font-bold tracking-[0.3em]">{order.delivery_pin}</p>
          <p className="mt-2 text-sm">Share this PIN with the driver at handover.</p>
          <p className="mt-1 text-xs text-neutral-500">
            The driver says the PIN back to you, or you type it below to confirm delivery.
          </p>
        </section>
      )}
      {pinLoadFailed && (
        <section className="rounded-2xl border border-red-300 bg-red-50 p-4 text-center dark:border-red-900 dark:bg-red-950">
          <h2 className="text-lg font-bold">Delivery PIN</h2>
          <p className="mt-2 text-sm">Could not load your delivery PIN — check your connection. Do not confirm delivery until you can see the PIN.</p>
          <GhostButton className="mt-3" onClick={() => load()}>Try again</GhostButton>
        </section>
      )}
      {isBuyer && order.delivery_pin && order.status === "delivered" && (
        <section className="rounded-2xl border border-brown bg-brown-soft p-4 text-center">
          <h2 className="text-lg font-bold">Delivery PIN</h2>
          <p className="mt-2 text-sm">PIN used — delivery confirmed.</p>
        </section>
      )}

      {/* ---- Confirm delivery with PIN (buyer) ---- */}
      {/* Night deep check 2026-12-07: an open return hides this
          section (OrderDetail's pattern) — confirmDelivery refuses
          it in the lib, so showing the button was a wasted tap and
          a refused error. The Return-open section below is the
          team's job now. */}
      {isBuyer && order.status === "shipped" && !order.frozen && order.return_status !== "opened" && (
        <section className="space-y-2 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Confirm delivery with PIN</h2>
          <p className="text-sm text-neutral-500">
            Only confirm when the item is in your hands and you have checked it. A wrong PIN
            confirms nothing — 2 wrong tries lock the PIN, so type it carefully.
          </p>
          <p className="text-sm text-neutral-500">
            You also need your unboxing video first — delivery only confirms with a verified
            unboxing video recorded in the app.{" "}
            <Link to="/evidence" className="font-semibold text-brown underline">
              Record it in the Evidence Locker
            </Link>
            .
          </p>
          <input
            className={inputCls}
            inputMode="numeric"
            maxLength={6}
            placeholder="Enter the 6-digit delivery PIN"
            value={pinInput}
            disabled={pinLoadFailed || pinMissing}
            onChange={(e) => setPinInput(e.target.value.replace(/[^0-9]/g, "").slice(0, 6))}
          />
          <PrimaryButton
            className="w-full py-3"
            disabled={busy !== "" || pinInput.length !== 6 || unboxingMissing || evidenceFailed || pinLoadFailed || pinMissing}
            onClick={() =>
              run("pin", () => confirmDeliveryWithPin(order.id, pinInput, user.id).finally(() => setPinInput("")), () => setPinInput(""))
            }
          >
            {busy === "pin" ? "Checking…" : "Confirm delivery — I received the item"}
          </PrimaryButton>
          {pinMissing && !pinLoadFailed && (
            <p className="text-sm text-neutral-500">
              Your delivery PIN has not loaded yet — do not guess it. Reload the page, and only confirm once you can see the PIN above.
            </p>
          )}
          {evidenceFailed && (
            <p className="text-sm text-neutral-500">
              Could not check your unboxing video — the check itself failed.{" "}
              <button type="button" className="font-semibold text-brown underline" onClick={() => load()}>
                Check again
              </button>
            </p>
          )}
          {unboxingMissing && (
            <p className="text-sm text-neutral-500">
              Record your unboxing video in the{" "}
              <Link to="/evidence" className="font-semibold text-brown underline">
                Evidence Locker
              </Link>{" "}
              first — the button unlocks once it is verified.
            </p>
          )}
        </section>
      )}

      {/* ---- Checkpoint timeline (everyone on the order) ---- */}
      <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <h2 className="text-lg font-bold">Stops</h2>
        {checkpoints.length === 0 ? (
          <p className="mt-2 text-sm text-neutral-500">No stops recorded yet.</p>
        ) : (
          <ol className="mt-2 space-y-3">
            {[...checkpoints].reverse().map((c) => (
              <li key={c.id} className="border-l-2 border-brown pl-3">
                <p className="text-sm font-semibold">
                  {CHECKPOINT_LABELS[c.status] || c.status}
                  {c.location ? <span className="font-normal text-neutral-500"> · {c.location}</span> : null}
                </p>
                <p className="text-xs text-neutral-500">
                  {timeAgo(c.created_at)} ·{" "}
                  {c.source === "team" ? "Team update"
                    : c.source === "carrier" ? "Delivery update"
                    : "Seller update"}
                </p>
                {c.note && <p className="mt-1 text-sm">{c.note}</p>}
                {c.photo && (safePhotoHref(signedPhotoUrls.get(c.photo), c.photo) ? (
                  <a href={safePhotoHref(signedPhotoUrls.get(c.photo), c.photo)} target="_blank" rel="noreferrer" className="text-sm font-semibold text-brown underline">
                    View photo
                  </a>
                ) : <span className="text-sm text-neutral-500">Photo link could not be made — reload to try again</span>)}
              </li>
            ))}
          </ol>
        )}
      </section>

      {isBuyer && <GigBuyerPanel order={order} />}
      {isSeller && <GigSellerPanel order={order} />}
      {/* ---- Seller: shipping proof (Waybill Snap) ---- */}
      {isSeller && order.delivery_method === "shipping" && (
        <section className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Shipping proof</h2>
          {showProofForm ? (
            <>
              <div className="rounded-xl border border-brown/40 bg-brown-soft p-3 text-sm">
                {order.gig_direct_pay ? <>
                <p className="font-bold">PulseMarket pays GIG — no shipping advance on this order</p>
                <p className="mt-1">
                  Drop the parcel at your assigned GIG park first, then add the waybill
                  proof here. You receive the item price when the buyer confirms —
                  the shipping money stays with PulseMarket to pay GIG.
                </p></> : <>
                <p className="font-bold">The 50% shipping advance is proof-based</p>
                <p className="mt-1">
                  A complete proof — a waybill number and a receipt photo — earns 50%
                  of the shipping fee after the PulseMarket team checks it, whatever the
                  transport is called. A proof with only a driver phone and no receipt
                  still ships the order but earns no advance.
                </p></>}
              </div>

              <p className="text-sm font-semibold">Proof Complete checklist</p>
              <ul className="space-y-1">
                <Check done={proofChecklist.waybillNumber} label="Waybill number typed in" />
                <Check done={proofChecklist.waybillPhoto} label="Waybill photo taken" />
                <Check
                  done={proofChecklist.receiptPhoto}
                  label="Receipt photo taken"
                  hint={order.gig_direct_pay ? "Proof you dropped it at GIG." : "Needed for the 50% shipping advance — no receipt photo, no advance."}
                />
                <Check done={false} label={PACKING_VIDEO_NOTE} hint="Not counted toward proof yet." />
              </ul>
              <p className="text-xs text-neutral-500">
                Waybill Snap is guided capture only: photograph the paper waybill and type the
                number in yourself. There is no OCR and nothing is auto-filled.
              </p>

              <label className="block text-sm font-semibold">
                Transport — the company or transport carrying this parcel
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="e.g. GIG Logistics, GUO Transport, Air Peace, God is Good Motors, DHL"
                  maxLength={120}
                  value={transportName}
                  onChange={(e) => setTransportName(e.target.value)}
                />
              </label>

              <label className="block text-sm font-semibold">
                Plate / flight number (optional)
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="e.g. bus plate number or flight number"
                  maxLength={120}
                  value={transportRef}
                  onChange={(e) => setTransportRef(e.target.value)}
                />
              </label>

              <label className="block text-sm font-semibold">
                Waybill number
                <input
                  className={`${inputCls} mt-1`}
                  placeholder="e.g. GIG123456789"
                  maxLength={64}
                  value={waybillNumber}
                  onChange={(e) => setWaybillNumber(e.target.value)}
                />
              </label>

              <label className="block text-sm font-semibold">
                Waybill photo — hold the paper steady, good light, all four corners visible
                <input
                  type="file"
                  accept="image/*"
                  capture="environment"
                  className={`${inputCls} mt-1`}
                  onChange={(e) => onPhotoInput(e, setWaybillPhoto)}
                />
              </label>
              {waybillPhoto && (
                <img src={waybillPhoto} alt="Waybill preview" className="max-h-48 rounded-xl border border-neutral-200" />
              )}

              <label className="block text-sm font-semibold">
                Receipt photo (needed for the 50% advance)
                <input
                  type="file"
                  accept="image/*"
                  capture="environment"
                  className={`${inputCls} mt-1`}
                  onChange={(e) => onPhotoInput(e, setReceiptPhoto)}
                />
              </label>
              {receiptPhoto && (
                <img src={receiptPhoto} alt="Receipt preview" className="max-h-48 rounded-xl border border-neutral-200" />
              )}

              <label className="block text-sm font-semibold">
                Driver phone (optional — bus-park waybills)
                <input
                  className={`${inputCls} mt-1`}
                  inputMode="tel"
                  placeholder="Driver's phone number"
                  value={driverPhone}
                  onChange={(e) => setDriverPhone(e.target.value)}
                />
              </label>

              <p className="text-sm text-neutral-500">
                Transport: <span className="font-semibold text-neutral-900 dark:text-white">{order.courier || "Not stated yet"}</span>
                {order.gig_direct_pay ? " — PulseMarket pays GIG directly, so there is no shipping advance on this order." : " — a complete proof (waybill number + receipt photo) earns the 50% shipping advance, whatever the transport is."}
              </p>

              <PrimaryButton
                className="w-full py-3"
                disabled={busy !== "" || !transportName.trim() || !waybillNumber.trim() || !waybillPhoto}
                onClick={() => {
                  if (!proofReady()) return;
                  run(
                    "proof",
                    () =>
                      submitShippingProof(order.id, {
                        waybillNumber: waybillNumber.trim(),
                        waybillPhoto,
                        receiptPhoto,
                        driverPhone: driverPhone.trim().replace(/\s+/g, ""),
                        transportName: transportName.trim(),
                        transportRef: transportRef.trim(),
                      }),
                    () => {
                      setWaybillNumber("");
                      setWaybillPhoto(null);
                      setReceiptPhoto(null);
                      setDriverPhone("");
                    },
                    // Morning deep check 2026-12-08: proof uploads
                    // carry photos — a slow connection needs longer
                    // than the 15s default before the page gives up.
                    60000
                  );
                }}
              >
                {busy === "proof" ? "Submitting…" : "Submit shipping proof"}
              </PrimaryButton>
            </>
          ) : order.status === "shipped" || order.status === "delivered" || order.status === "released" ? (
            <div className="text-sm">
              <p>
                Proof submitted {order.shipping_proof_at ? timeAgo(order.shipping_proof_at) : ""}.
                Waybill: <span className="font-semibold">{order.waybill_number || "—"}</span>
              </p>
              <p className="mt-1 text-neutral-500">
                {order.gig_direct_pay
                  ? "PulseMarket pays GIG directly — no shipping advance. You receive the item price when the buyer confirms."
                  : order.shipping_advance_released
                  ? "The 50% shipping advance was released to your available balance."
                  : order.shipping_proof_approved_at
                    ? "Your proof was approved — tap Retry shipping advance below."
                    : order.waybill_number && order.receipt_photo
                    ? "Your proof is waiting for the PulseMarket team to check it — the 50% advance releases after they approve it."
                    : "No shipping advance was released for this proof — shipping is settled when the buyer confirms delivery."}
              </p>
              {["shipped", "delivered"].includes(order.status) &&
                !order.gig_direct_pay &&
                !order.shipping_advance_released &&
                !order.frozen &&
                // Night deep check 2026-12-07: no advance retry
                // while a return is open — retryShippingAdvance
                // refuses it in the lib, so showing the button was
                // a wasted tap and a refused error. A frozen order
                // (dispute open) is the same: the team resolves it
                // first.
                order.return_status !== "opened" &&
                // Morning 2026-12-31: after a partial release or a
                // refund_return/release_part/other outcome the retry
                // must fail (M95/M96/M93) — do not offer it forever.
                !(partialAmount > 0) &&
                !["refund_return", "release_part", "other"].includes(disputeOutcome) &&
                order.shipping_proof_approved_at &&
                order.waybill_number &&
                order.receipt_photo && (
                  <div className="mt-3">
                    <PrimaryButton
                      disabled={busy !== ""}
                      onClick={() => run("advance", () => retryShippingAdvance(order.id))}
                    >
                      {busy === "advance" ? "Releasing…" : "Retry shipping advance — release my 50%"}
                    </PrimaryButton>
                    <p className="mt-1 text-xs text-neutral-500">
                      Your proof is complete, but the advance never moved — tap to release it now.
                    </p>
                  </div>
                )}
              <p className="mt-1 text-neutral-500">
                The delivery PIN is shown to the buyer on this page — they share it with the driver at handover.
              </p>
              {order.waybill_photo && (
                <p className="mt-2">
                  {safePhotoHref(signedPhotoUrls.get(order.waybill_photo), order.waybill_photo) ? (
                  <a href={safePhotoHref(signedPhotoUrls.get(order.waybill_photo), order.waybill_photo)} target="_blank" rel="noreferrer" className="font-semibold text-brown underline">
                    View waybill photo
                  </a>) : <span className="text-neutral-500">Photo link could not be made — reload to try again</span>}
                </p>
              )}
              {order.receipt_photo && (
                <p className="mt-1">
                  {safePhotoHref(signedPhotoUrls.get(order.receipt_photo), order.receipt_photo) ? (
                  <a href={safePhotoHref(signedPhotoUrls.get(order.receipt_photo), order.receipt_photo)} target="_blank" rel="noreferrer" className="font-semibold text-brown underline">
                    View receipt photo
                  </a>) : <span className="text-neutral-500">Photo link could not be made — reload to try again</span>}
                </p>
              )}
            </div>
          ) : (
            <p className="text-sm text-neutral-500">
              Shipping proof opens once the buyer's money is held (order status "held").
              Current status: {order.status}.
            </p>
          )}
        </section>
      )}

      {/* ---- Seller: add checkpoint ---- */}
      {showCheckpointForm && (
        <section className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Add a stop</h2>
          <label className="block text-sm font-semibold">
            Status
            <select className={`${inputCls} mt-1`} value={cpStatus} onChange={(e) => setCpStatus(e.target.value)}>
              {/* Night deep check 2026-12-09: 'delivered' used to be
                  offered here, but the lib always refuses it
                  (delivery is confirmed with the PIN, never by a
                  checkpoint) — a wasted tap and a refused error. */}
              {CHECKPOINT_STATUSES.filter((s) => s.value !== "delivered").map((s) => (
                <option key={s.value} value={s.value}>
                  {s.label}
                </option>
              ))}
            </select>
          </label>
          <label className="block text-sm font-semibold">
            Location
            <input
              className={`${inputCls} mt-1`}
              placeholder="e.g. Onitsha park, GIG terminal Port Harcourt"
              maxLength={120}
              value={cpLocation}
              onChange={(e) => setCpLocation(e.target.value)}
            />
          </label>
          <label className="block text-sm font-semibold">
            Note (optional)
            <input
              className={`${inputCls} mt-1`}
              placeholder="Anything the buyer should know"
              maxLength={280}
              value={cpNote}
              onChange={(e) => setCpNote(e.target.value)}
            />
          </label>
          <label className="block text-sm font-semibold">
            Photo (optional)
            <input
              type="file"
              accept="image/*"
              capture="environment"
              className={`${inputCls} mt-1`}
              onChange={(e) => onPhotoInput(e, setCpPhoto)}
            />
          </label>
          <PrimaryButton
            className="w-full py-3"
            disabled={busy !== ""}
            onClick={() => {
              if (!checkpointReady()) return;
              run(
                "checkpoint",
                () => addCheckpoint(order.id, { status: cpStatus, location: cpLocation.trim(), note: cpNote.trim(), photo: cpPhoto }),
                () => {
                  setCpLocation("");
                  setCpNote("");
                  setCpPhoto(null);
                }
              );
            }}
          >
            {busy === "checkpoint" ? "Adding…" : "Add stop"}
          </PrimaryButton>
        </section>
      )}

      {/* ---- Returns (buyer) ---- */}
      {/* Cash orders have no held money to refund, so the return form
          would always fail in openReturn() — cash returns are sorted
          out with the seller directly. */}
      {/* Night deep check 2026-12-02: a rejected return is terminal
          too — openReturn refuses it, so the form only ever failed.
          Excluded here alongside opened/resolved, on both forms. */}
      {isBuyer && ["shipped", "delivered"].includes(order.status) && !order.frozen && order.return_status !== "opened" && order.return_status !== "resolved" && order.return_status !== "rejected" && order.payment_method === "cash" && (
        <section className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Open a return</h2>
          <p className="text-sm text-neutral-500">
            This was a cash order — there is no held money to refund, so returns are sorted out with the seller directly.
          </p>
        </section>
      )}
      {/* Morning deep check 2026-12-11: meetup buyers saw nothing
          about returns here — openReturn refuses meetup orders, so
          the form never renders for them. Say so plainly and point
          at the report link instead of leaving a dead end. */}
      {isBuyer && order.delivery_method === "meetup" && ["shipped", "delivered"].includes(order.status) && !order.frozen && order.return_status !== "opened" && order.return_status !== "resolved" && order.return_status !== "rejected" && order.payment_method !== "cash" && (
        <section className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Open a return</h2>
          <p className="text-sm text-neutral-500">
            This was a meetup order — returns are sorted out with the seller directly. If something is wrong with the item,{" "}
            <Link to={`/dispute/${order.id}`} className="font-semibold text-brown underline">
              report a problem
            </Link>{" "}
            and the PulseMarket team will look at it.
          </p>
        </section>
      )}
      {isBuyer && order.delivery_method === "shipping" && ["shipped", "delivered"].includes(order.status) && !order.frozen && order.return_status !== "opened" && order.return_status !== "resolved" && order.return_status !== "rejected" && Number(order.return_withdrawals || 0) < 2 && order.payment_method !== "cash" && (
        <section className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Open a return</h2>
          <p className="text-sm text-neutral-500">
            If the item is wrong, damaged, not as described or fake, the seller is at fault:
            you get the full total back — item price + shipping + fees, less any partial release already paid to the seller — and the seller pays the return shipping.
            If you simply changed your mind, you get the item price back only — the partial release only reduces it once it and the shipping advance together are more than the shipping fee — the seller
            keeps the shipping money, and you pay the return shipping. The PulseMarket team
            decides after looking at the evidence — email {OWNER_EMAIL} if you need help.
          </p>
          <label className="block text-sm font-semibold">
            Reason
            <select className={`${inputCls} mt-1`} value={returnReason} onChange={(e) => setReturnReason(e.target.value)}>
              {RETURN_REASONS.map((r) => (
                <option key={r} value={r}>
                  {r}
                </option>
              ))}
            </select>
          </label>
          <div className="space-y-2 text-sm">
            <label className="flex items-center gap-2">
              <input type="radio" name="return-fault" checked={returnFault === "seller"} onChange={() => setReturnFault("seller")} />
              Seller's fault — wrong, damaged, not as described, or fake
            </label>
            <label className="flex items-center gap-2">
              <input type="radio" name="return-fault" checked={returnFault === "buyer"} onChange={() => setReturnFault("buyer")} />
              My fault — I changed my mind
            </label>
          </div>
          <GhostButton
            className="w-full py-3"
            disabled={busy !== ""}
            onClick={() => {
              if (window.confirm("Open a return for this order? The held money stays frozen until the return is resolved.")) {
                run("return", () => openReturn(order.id, { reason: returnReason, fault: returnFault }));
              }
            }}
          >
            {busy === "return" ? "Opening…" : "Open return"}
          </GhostButton>
        </section>
      )}

      {order.return_status === "opened" && (
        <section className="rounded-2xl border border-brown bg-brown-soft p-4">
          <h2 className="text-lg font-bold">Return open</h2>
          <p className="mt-1 text-sm">{order.return_reason || "A return is open for this order."}</p>
          <p className="mt-1 text-sm text-neutral-500">
            The PulseMarket team will resolve it after looking at the evidence.
          </p>
          {isBuyer && !order.frozen && (
            <div className="mt-3">
              <GhostButton disabled={busy !== ""} onClick={() => { if (window.confirm("Withdraw this return? The order carries on as normal and the held money can be released.")) run("return-withdraw", () => withdrawReturn(order.id)); }}>
                {busy === "return-withdraw" ? "Withdrawing…" : "Withdraw this return"}
              </GhostButton>
            </div>
          )}
          {isBuyer && (
            <p className="mt-1 text-sm">
              {order.status === "delivered"
                ? "Before the team can refund you, they need proof the item came back — record a return photo in the "
                : "Once the item arrives, record a return photo in the "}
              <Link to="/evidence" className="font-semibold text-brown underline">
                Evidence Locker
              </Link>
              .
            </p>
          )}
          {isOwner && (
            <div className="mt-3 flex flex-col gap-2">
              {/* Night deep check 2026-12-07: the attestation
                  checkbox used to sit BELOW the resolve buttons
                  it modifies — a team member resolving without
                  scrolling would miss that the refund needs a
                  verified return photo or this tick. It sits above
                  them now. */}
              <label className="flex items-start gap-2 text-sm">
                <input
                  type="checkbox"
                  className="mt-1"
                  checked={returnAttested}
                  onChange={(e) => setReturnAttested(e.target.checked)}
                />
                <span>
                  I have seen the item come back myself (no return photo on file) — resolving without a verified return photo.
                </span>
              </label>
              <PrimaryButton
                disabled={busy !== ""}
                onClick={() => {
                  // Night deep check 2026-12-07: resolving a return
                  // moves money and cannot be undone — it used to
                  // fire on one tap with no confirm (Admin's
                  // handleRefundHeld pattern). Name the order, the
                  // fault and the exact refund before it runs.
                  if (
                    !window.confirm(
                      `Resolve order ${order.code} as seller fault? The buyer gets the full total back (${formatMoney(
                        order.total,
                        order.currency
                      )}), less any partial release already paid to the seller. This cannot be undone.`
                    )
                  ) {
                    return;
                  }
                  run("resolve-seller", () => resolveReturn(order.id, { fault: "seller", attested: returnAttested }));
                }}
              >
                {busy === "resolve-seller" ? "Resolving…" : "Resolve — seller fault (full refund to buyer)"}
              </PrimaryButton>
              <PrimaryButton
                disabled={busy !== ""}
                onClick={() => {
                  if (
                    !window.confirm(
                      `Resolve order ${order.code} as buyer fault? The buyer gets the item price only (${formatMoney(
                        order.item_price,
                        order.currency
                      )}). The partial release only reduces the refund once it and the shipping advance together are more than the shipping fee — otherwise the buyer still gets the full item price. The seller keeps the shipping advance and the rest of the shipping fee, and the buyer pays the return shipping. Fees already shown at checkout stay with PulseMarket. This cannot be undone.`
                    )
                  ) {
                    return;
                  }
                  run("resolve-buyer", () => resolveReturn(order.id, { fault: "buyer", attested: returnAttested }));
                }}
              >
                {busy === "resolve-buyer" ? "Resolving…" : "Resolve — buyer fault (item price only)"}
              </PrimaryButton>
              <GhostButton
                disabled={busy !== ""}
                onClick={() => {
                  if (window.confirm("Reject this return? The claim ends and the held money can release to the seller. This cannot be undone.")) {
                    run("reject-return", () => rejectReturn(order.id));
                  }
                }}
              >
                {busy === "reject-return" ? "Rejecting…" : "Reject return — the claim does not hold up"}
              </GhostButton>
            </div>
          )}
        </section>
      )}

      <p className="text-xs text-neutral-400">
        Tracking for order {order.code}. Support: {OWNER_EMAIL}
      </p>
    </div>
  );
}
