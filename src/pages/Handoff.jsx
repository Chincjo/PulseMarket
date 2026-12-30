// Milestone 7 — Face-to-face handoff (route /handoff/:orderId, added
// by the coordinator). The seller shows their one-time code BIG plus a
// QR code made on their own phone (the `qrcode` package — no external
// QR service, no data leaves the device). The buyer types the code they
// see on the seller's phone — the "Scan with camera" button opens the
// in-app camera so they can photograph the seller's QR code and read
// the code from it; there is no live QR decoder, so nothing here
// pretends to scan. Both sides take a handover photo with the in-app
// camera and confirm. Only when both have confirmed can the money be
// released (see the gates in src/lib/orders.js).
import { useCallback, useEffect, useRef, useState } from "react";
import { Link, useParams } from "react-router-dom";
import QRCode from "qrcode";
import { fetchListing } from "../lib/listings";
import { fetchOrderChecked } from "../lib/orders";
import {
  confirmHandoff,
  ensureSellerCode,
  getHandoffStatus,
  scanSellerCode,
  uploadHandoffPhoto,
} from "../lib/handoff";
import { OWNER_EMAIL } from "../lib/payments";
import { useAuth } from "../lib/auth";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";

// Night deep check 2026-12-06: the handoff-status reads had no
// timeout — a hung read left the seller on "Creating your code…"
// for ever (the 15s load timer only covers the order read, and the
// loadFailed screen only renders when there is no order at all).
// Same 15s ceiling as the other pages; the timer is cleared once
// the call settles, and the existing statusFailed / codeFailed
// paths turn the timeout into a retry button.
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

// Night deep check 2026-12-09: same shared check Tracking and the
// Evidence Locker use — accept="image/*" lets an SVG or a renamed
// non-image through, so refuse those before reading the file.
const IMAGE_EXTENSIONS = [".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp"];
function isImageFile(f) {
  if (!f) return false;
  const name = (f.name || "").toLowerCase();
  if (name.endsWith(".svg")) return false;
  if (f.type) return f.type.startsWith("image/") && f.type !== "image/svg+xml";
  return IMAGE_EXTENSIONS.some((ext) => name.endsWith(ext));
}

function Check({ done, label }) {
  return (
    <li className="flex items-center gap-2 text-sm">
      <span
        className={`flex h-6 w-6 shrink-0 items-center justify-center rounded-full text-xs font-bold ${
          done ? "bg-brown text-white" : "border border-neutral-300 text-neutral-400 dark:border-neutral-700"
        }`}
      >
        {done ? "✓" : "·"}
      </span>
      <span className={done ? "font-semibold" : "text-neutral-500"}>{label}</span>
    </li>
  );
}

function fileToDataUrl(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(new Error("Could not read that photo. Try again."));
    reader.readAsDataURL(file);
  });
}

export default function Handoff() {
  const { orderId } = useParams();
  const { user } = useAuth();
  const [order, setOrder] = useState(null);
  const [listing, setListing] = useState(null);
  const [status, setStatus] = useState(null);
  const [qrUrl, setQrUrl] = useState("");
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState("");
  // Night deep check 2026-12-01: whether the order read itself
  // failed (as opposed to "no such order") — fetchOrder returns
  // null on ANY error, so a network blip used to render "Order not
  // found" and the error below was never shown.
  const [loadFailed, setLoadFailed] = useState(false);
  // Night deep check 2026-12-04: ~15s ceiling (Tracking's pattern)
  // — a hung fetch used to sit on "Loading handoff…" for ever.
  // Armed only for the first load and the retry taps. load()
  // clears the timer when it settles; a late fetch still heals
  // the page (load() resets loadFailed once the order lands).
  const loadTimerRef = useRef(null);
  function armLoadTimer() {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      setLoadFailed(true);
      setLoading(false);
    }, 15000);
  }
  // Night deep check 2026-12-01: whether creating the seller code
  // failed — the seller section used to say "Creating your code…"
  // for ever, with no retry.
  const [codeFailed, setCodeFailed] = useState(false);
  // Morning deep check 2026-12-02: whether READING the handoff
  // status failed — the same stuck "Creating your code…" happened
  // when getHandoffStatus threw in load(): the catch set a banner
  // but status stayed null and codeFailed stayed false.
  const [statusFailed, setStatusFailed] = useState(false);
  const [notice, setNotice] = useState("");
  const [error, setError] = useState("");
  const [codeInput, setCodeInput] = useState("");
  const [scanPhoto, setScanPhoto] = useState("");
  const [myPhotoPreview, setMyPhotoPreview] = useState("");
  const photoInputRef = useRef(null);
  const scanInputRef = useRef(null);
  // Entry guard for run() — see below.
  const busyRef = useRef("");

  const isBuyer = user && order && order.buyer_id === user.id;
  const isSeller = user && order && order.seller_id === user.id;
  const role = isBuyer ? "buyer" : isSeller ? "seller" : null;

  // Night deep check 2026-12-01: creating the seller code can fail
  // (network blip) — the seller section used to say "Creating your
  // code…" for ever. Returns the fresh handoff status, or null on
  // failure (codeFailed then offers the retry button below).
  const createSellerCode = useCallback(async (orderRow) => {
    try {
      // Morning deep check 2026-12-08: code creation used to await
      // with no ceiling while the status read beside it had one —
      // a hang left the seller on "Creating your code…" until the
      // page's 15s load timer tripped. Same ceiling here; on
      // timeout codeFailed offers the retry button below.
      const current = await withTimeout(ensureSellerCode(orderRow.id));
      setOrder(current);
      const st = await withTimeout(getHandoffStatus(current.id));
      setStatus(st);
      if (st?.code) {
        try {
          setQrUrl(await QRCode.toDataURL(st.code, { width: 240, margin: 1 }));
        } catch {
          setQrUrl("");
        }
      }
      setCodeFailed(false);
      return st;
    } catch (err) {
      setCodeFailed(true);
      setError(err?.message || "Could not create the seller code.");
      return null;
    }
  }, []);

  const load = useCallback(async () => {
    try {
      setLoadFailed(false);
      setStatusFailed(false);
      const { row, failed } = await fetchOrderChecked(orderId);
      if (failed) {
        setLoadFailed(true);
        setOrder(null);
        return;
      }
      // A late fetch heals the page: the timer may have set
      // loadFailed while this read was still in flight.
      setLoadFailed(false);
      setOrder(row);
      if (row) {
        const item = await withTimeout(fetchListing(row.listing_id)).catch(() => null);
        setListing(item);
        // Seller opening the handoff creates the one-time code —
        // unless the order is frozen (open dispute): no handoff
        // activity may start while the team is reviewing.
        // Night deep check 2026-11-28: the code lives in
        // handoff_codes, not on the order row (M14) — orders
        // .seller_code is always null, so checking it re-ran
        // ensureSellerCode on every seller page load. Read the
        // status first and only create a code when none exists yet.
        // Morning deep check 2026-12-02: the status read is its own
        // failure (statusFailed + retry below), not a whole-page
        // error — the order itself loaded fine.
        let st = null;
        try {
          st = await withTimeout(getHandoffStatus(row.id));
        } catch {
          setStatusFailed(true);
        }
        // Night deep check 2026-12-07: the code used to be created
        // for ANY non-closed meetup order — including a held-payment
        // order still `reserved`, before the buyer paid. A code lets
        // the handoff complete with no money held, and the banner
        // then promised a release that had nothing to release. For
        // held payments the money must be in first — status 'held'
        // only (morning deep check 2026-12-11: 'paid' is just the
        // buyer claiming they transferred, and moneyInForHandoff
        // in lib/handoff.js already counts 'held' only — the page
        // disagreed and attempted code creation on 'paid' orders);
        // cash is paid face to face at the handoff, so any
        // non-closed status is fine (ensureSellerCode still refuses
        // closed ones).
        const moneyIn =
          row.payment_method === "cash" || ["held"].includes(row.status);
        if (user && row.seller_id === user.id && row.delivery_method === "meetup" && !st?.code && !row.handoff_locked && !row.frozen && moneyIn) {
          const fresh = await createSellerCode(row);
          if (fresh) st = fresh;
        }
        if (st) setStatusFailed(false);
        setStatus(st);
        if (st?.code) {
          try {
            setQrUrl(await QRCode.toDataURL(st.code, { width: 240, margin: 1 }));
          } catch {
            setQrUrl("");
          }
        }
      }
    } catch (err) {
      setError(err?.message || "Could not load this handoff. Try again.");
    } finally {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
      setLoading(false);
    }
  }, [orderId, user, createSellerCode]);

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
    // buttons) both used to fire the same action twice.
    if (busyRef.current) return;
    // 2026-12-20: generation token — finally must only clear OUR lock.
    const token = `${action}:${Date.now()}:${Math.random()}`;
    busyRef.current = token;
    setError("");
    setNotice("");
    setBusy(action);
    try {
      // Morning deep check 2026-12-08: handoff actions used to
      // await with no ceiling — a hung connection left the button
      // on its busy label and the guard held until reload, and
      // the user could not tell whether the confirm or scan had
      // landed. The ~15s ceiling frees the page; the catch below
      // re-reads the handoff status first, so a retry cannot
      // apply an action that already landed.
      // 2026-12-19: retain the promise — freeing busy on timeout
      // while a wrong-code scan still landed burned 2 of 5 tries.
      const actionPromise = fn();
      actionPromise.catch(() => {});
      let updated;
      try {
        updated = await withTimeout(actionPromise);
      } catch (err) {
        if (String(err?.message || "").startsWith("Network timed out") || err?.message === "Timed out") {
          const marker = `${action}:pending:${Date.now()}:${Math.random()}`;
          busyRef.current = marker;
          actionPromise.finally(() => { if (busyRef.current === marker) { busyRef.current = ""; setBusy(""); } });
          throw err;
        }
        throw err;
      }
      if (updated) setOrder(updated);
      // Morning deep check 2026-12-01 (m36): the status refresh is
      // best-effort — a failed refresh used to report as if the
      // action itself had failed, overwriting a success. The action
      // above already ran; a stale status is fixed by the next load.
      try {
        const st = await withTimeout(getHandoffStatus(orderId));
        setStatus(st);
        if (st?.code) {
          try {
            setQrUrl(await QRCode.toDataURL(st.code, { width: 240, margin: 1 }));
          } catch {
            setQrUrl("");
          }
        }
      } catch {
        // Refresh failed — the action itself succeeded.
      }
      // Morning deep check 2026-12-04: every action used to report
      // the same "Done." — after confirming, nobody could tell from
      // the notice what had actually happened. Say it per action,
      // using the updated order row to tell a first confirmation
      // from a completed handoff.
      if (action === "confirm" && updated) {
        setNotice(
          updated.buyer_confirmed && updated.seller_confirmed
            ? "Both sides confirmed — the handoff is complete."
            : "You confirmed — waiting for the other side to confirm."
        );
      } else if (action === "scan") {
        setNotice("Code checked — take your handoff photo, then confirm.");
      } else {
        setNotice("Done.");
      }
    } catch (err) {
      // Morning deep check 2026-12-08: on a timeout the action
      // may still have landed server-side — re-read the handoff
      // status before the user can retry, and say so, instead of
      // a bare connection error that invites a double apply.
      // Morning deep check 2026-12-11: this branch was dead — it
      // checked for "Timed out" but withTimeout rejects with
      // "Network timed out — …" (Admin fixed the same mismatch
      // on 2026-12-09; Handoff was missed). Accept both wordings.
      if (err?.message === "Timed out" || String(err?.message || "").startsWith("Network timed out")) {
        try {
          const st = await withTimeout(getHandoffStatus(orderId));
          setStatus(st);
          setError("The connection timed out — the page refreshed to the latest status. Check it before trying again.");
        } catch {
          setError("The connection timed out — check your connection and reload before trying again.");
        }
      } else {
        setError(err?.message || "Something went wrong. Please try again.");
      }
    } finally {
      if (busyRef.current === token) {
        busyRef.current = "";
        setBusy("");
      }
    }
  }

  async function onPhotoFile(file) {
    if (!file || !role) return;
    // Night deep check 2026-11-28: this used to rely on setBusy
    // (state) only, so two picks in the same tick both uploaded —
    // two files, one orphaned, last writer wins on the order row.
    // Use the synchronous busyRef guard, like run() below.
    if (busyRef.current) return;
    const token = `photo:${Date.now()}:${Math.random()}`;
    busyRef.current = token;
    // A multi-megabyte photo becomes a giant data URL and a giant
    // upload — refuse it plainly instead of hanging the save.
    if (file.size > 10 * 1024 * 1024) {
      setError("That photo is too big — keep handover photos under 10MB.");
      if (busyRef.current === token) busyRef.current = "";
      return;
    }
    // Night deep check 2026-12-09: a renamed non-image (SVG/PDF)
    // passed accept="image/*" and uploaded as a "handover photo"
    // with a broken preview. Refuse it before reading the file.
    if (!isImageFile(file)) {
      setError("That file is not a photo — choose an image file.");
      if (busyRef.current === token) busyRef.current = "";
      return;
    }
    setError("");
    setNotice("");
    setBusy("photo");
    try {
      const dataUrl = await withTimeout(fileToDataUrl(file), 60000);
      await withTimeout(uploadHandoffPhoto(orderId, role, dataUrl), 60000);
      // Morning deep check 2026-12-01 (m35): the preview used to be
      // set before the upload, so it stayed on screen after a
      // failed save — set it only once the upload succeeds.
      setMyPhotoPreview(dataUrl);
      // Morning deep check 2026-12-01 (m36): the status refresh is
      // best-effort — a failed refresh must not report the saved
      // photo as a failure.
      try {
        const st = await withTimeout(getHandoffStatus(orderId));
        setStatus(st);
      } catch {
        // Refresh failed — the photo itself saved.
      }
      setNotice("Photo saved.");
    } catch (err) {
      setError(err?.message || "Could not save the photo. Try again.");
    } finally {
      if (busyRef.current === token) { busyRef.current = ""; setBusy(""); }
    }
  }

  async function onScanFile(file) {
    if (!file) return;
    if (file.size > 10 * 1024 * 1024) {
      setError("That photo is too big — take a smaller one (under 10MB).");
      return;
    }
    // Night deep check 2026-12-09: same non-image refusal as the
    // handover photo above, and a 60s ceiling so a hung read does
    // not stick the page.
    if (!isImageFile(file)) {
      setError("That file is not a photo — choose an image file.");
      return;
    }
    try {
      setScanPhoto(await withTimeout(fileToDataUrl(file), 60000));
      setNotice("Photo taken — read the code on the seller's phone and type it below.");
    } catch {
      setError("Could not read that photo. Type the code instead.");
    }
  }

  if (loading) {
    return <p className="py-10 text-center text-sm text-neutral-500">Loading handoff…</p>;
  }
  if (!order) {
    // Night deep check 2026-12-01: a failed read is not "Order not
    // found" — it gets a retry; only a genuinely missing order
    // keeps the not-found screen.
    if (loadFailed) {
      return (
        <EmptyState
          title="Could not load this handoff"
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
        body="It may have been removed, or the handoff tables have not been switched on yet."
        action={
          <Link to="/dashboard">
            <GhostButton>Back to dashboard</GhostButton>
          </Link>
        }
      />
    );
  }
  if (!role) {
    return (
      <EmptyState
        title="Not your handoff"
        body="Only the buyer and the seller of this order can open its handoff."
        action={
          <Link to={`/order/${order.id}`}>
            <GhostButton>Back to order</GhostButton>
          </Link>
        }
      />
    );
  }
  // "released" belongs here too: the money has already moved, so
  // there is no handoff left to do — without it a released order
  // rendered the whole handoff UI and the seller-code creation
  // attempt failed with "This order is closed" on top of it.
  if (["cancelled", "refunded", "released"].includes(order.status)) {
    return (
      <div className="space-y-8">
        <Link to={`/order/${order.id}`} className="text-sm font-semibold text-brown">
          ← Back to order
        </Link>
        <EmptyState
          title="This order is closed"
          body={`This order is ${order.status}, so there is no handoff left to do.`}
        />
      </div>
    );
  }
  if (order.delivery_method !== "meetup") {
    return (
      <div className="space-y-8">
        <Link to={`/order/${order.id}`} className="text-sm font-semibold text-brown">
          ← Back to order
        </Link>
        <EmptyState
          title="No handoff for this order"
          body="This order is being shipped, so there is no face-to-face handoff. The seller code is only for meet-in-person orders."
        />
      </div>
    );
  }

  const locked = status?.locked;
  const frozen = Boolean(order?.frozen);
  const complete = status?.releaseUnblocked;
  const myPhotoUrl = role === "buyer" ? status?.buyerPhotoUrl : status?.sellerPhotoUrl;
  const myPhotoDone = role === "buyer" ? status?.buyerPhoto : status?.sellerPhoto;
  const myConfirmed = role === "buyer" ? status?.buyerConfirmed : status?.sellerConfirmed;
  const otherConfirmed = role === "buyer" ? status?.sellerConfirmed : status?.buyerConfirmed;
  const canConfirm = status?.scanned && myPhotoDone && !myConfirmed;

  return (
    <div className="space-y-8">
      <Link to={`/order/${order.id}`} className="text-sm font-semibold text-brown">
        ← Back to order
      </Link>
      <div>
        <h1 className="text-2xl font-bold">Meet-in-person handoff</h1>
        <p className="mt-1 text-sm text-neutral-500">
          {listing?.title || "Item"} · {order.meetup_spot || "meetup spot to be agreed"}
        </p>
        <p className="text-sm text-neutral-500">
          Order {order.code} · You are the {role}.
        </p>
      </div>
      {/* 2026-12-30: wrong-code feedback was below the fold. */}
      {notice && <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">{notice}</p>}
      {error && <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}

      {frozen && (
        <section className="rounded-2xl border border-red-300 bg-red-50 p-4 dark:border-red-900 dark:bg-red-950">
          <h2 className="text-lg font-bold text-red-700 dark:text-red-300">A dispute is open for this order</h2>
          <p className="mt-1 text-sm">
            The money is frozen while the PulseMarket team reviews it — the
            handoff is paused until then. Do not scan the code or confirm
            anything here; the team will tell you what happens next.
          </p>
        </section>
      )}

      {locked && (
        <section className="rounded-2xl border border-red-300 bg-red-50 p-4 dark:border-red-900 dark:bg-red-950">
          <h2 className="text-lg font-bold text-red-700 dark:text-red-300">This handoff is locked</h2>
          <p className="mt-1 text-sm">
            Too many wrong codes were entered. For your safety the handoff
            cannot continue here — contact the PulseMarket team at{" "}
            <span className="font-semibold underline">{OWNER_EMAIL}</span> and
            quote order {order.code}.
          </p>
        </section>
      )}

      {complete && !locked && (
        <section className="rounded-2xl border border-brown bg-brown-soft p-4">
          {/* Morning deep check 2026-12-01 (m34): the banner used to
              promise a money release unconditionally — but a cash
              order has no held money. Vary it by payment method.
              Night deep check 2026-12-07: vary it by held status
              too — a handoff that completed before the buyer paid
              (only reachable by a direct call now that the code
              waits for payment) has no held money to release, and
              a released order already paid the seller. */}
          <h2 className="text-lg font-bold">
            {order.payment_method === "cash" || !["held", "delivered"].includes(order.status)
              ? "Handoff complete"
              : "Handoff complete — money can now be released"}
          </h2>
          <p className="mt-1 text-sm">
            The code was scanned, both photos were taken and both sides
            confirmed.{" "}
            {order.payment_method === "cash"
              ? "You paid cash face to face, so there is no held money to release."
              : order.status === "released"
                ? "The money was already released to the seller."
                : !["held", "delivered"].includes(order.status)
                  ? "The money is not held yet, so nothing can be released from this order — the buyer still needs to pay through the app."
                  : "The buyer can now confirm delivery and release the held money to the seller."}
          </p>
          <div className="mt-3">
            <Link to={`/order/${order.id}`}>
              <PrimaryButton>Go to the order</PrimaryButton>
            </Link>
          </div>
        </section>
      )}

      {/* Seller: show the code + QR */}
      {/* Night deep check 2026-11-28 (M18): once the buyer has
          scanned the code it is spent — showing it again only leaves
          a live-looking credential on the seller's screen. Hide it
          once scanned; the handoff continues from the photo +
          confirm steps below. */}
      {/* Morning deep check 2026-12-08: hide it while frozen too —
          the banner above says "do not scan the code", but the code
          still stood here in full. Scan/confirm are disabled
          while frozen, so this is the UI contradicting its own
          warning, not a money risk. */}
      {isSeller && !frozen && !status?.scanned && (
        <section className="rounded-2xl border border-neutral-200 p-4 text-center dark:border-neutral-800">
          <h2 className="text-lg font-bold">Your seller code</h2>
          <p className="mt-1 text-sm text-neutral-500">
            Show this to the buyer at the meetup. They scan it or type it in.
            The code works once, for this deal only.
          </p>
          {status?.code ? (
            <>
              <p className="mt-3 inline-block rounded-xl bg-neutral-100 px-4 py-2 text-3xl font-bold tracking-widest dark:bg-neutral-900">
                {status.code}
              </p>
              {qrUrl && (
                <div className="mt-3 flex justify-center">
                  <img src={qrUrl} alt="QR code for the seller code" className="h-60 w-60 rounded-xl border border-neutral-200 bg-white p-2 dark:border-neutral-800" />
                </div>
              )}
              <p className="mt-2 text-xs text-neutral-500">
                The QR code is made on your phone — it is never sent anywhere.
              </p>
            </>
          ) : (
            <p className="mt-3 text-sm text-neutral-500">
              {locked
                ? "No code — this handoff is locked."
                : codeFailed
                  ? (
                    <>
                      Could not create your code — check your connection.{" "}
                      <button type="button" className="font-semibold text-brown underline" onClick={() => createSellerCode(order)}>
                        Try again
                      </button>
                    </>
                  )
                  : statusFailed
                    ? (
                      <>
                        Could not check your code — check your connection.{" "}
                        <button type="button" className="font-semibold text-brown underline" onClick={() => { setLoading(true); armLoadTimer(); load(); }}>
                          Try again
                        </button>
                      </>
                    )
                    : order.payment_method !== "cash" && order.status === "reserved"
                      ? "The code appears here once the buyer has paid — the handoff cannot start before the money is held."
                      : order.payment_method !== "cash" && order.status === "paid"
                        ? "The buyer has paid — the code appears here once the team confirms the transfer and the money is held."
                        : "Creating your code…"}
            </p>
          )}
        </section>
      )}

      {/* Seller: code already scanned — say so, instead of leaving
          a blank where the code used to be. */}
      {isSeller && status?.scanned && (
        <section className="rounded-2xl border border-neutral-200 p-4 text-center dark:border-neutral-800">
          <p className="text-sm font-semibold">
            Code scanned ✓ — the handoff is under way.
          </p>
          <p className="mt-1 text-sm text-neutral-500">
            Take your handover photo below, then confirm.
          </p>
        </section>
      )}

      {/* Buyer: scan / type the code */}
      {isBuyer && (
        <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="text-lg font-bold">Scan the seller code</h2>
          {/* Morning deep check 2026-12-05: the seller side already
              showed this retry line, but the buyer side had none —
              a failed status read left the buyer staring at the
              code box with no way to know the check had failed
              (they only found out when the first Check-code tap
              failed server-side). */}
          {statusFailed && !status?.scanned && (
            <p className="mt-2 text-sm text-neutral-500">
              Could not check the handoff status — check your connection.{" "}
              <button type="button" className="font-semibold text-brown underline" onClick={() => { setLoading(true); armLoadTimer(); load(); }}>
                Try again
              </button>
            </p>
          )}
          {status?.scanned ? (
            <p className="mt-1 text-sm font-semibold">
              Code scanned ✓ — the handoff is under way.
            </p>
          ) : (
            <>
              <p className="mt-1 text-sm text-neutral-500">
                Ask the seller to show their code (or the QR code on their
                phone) and type it here. {status?.attemptsLeft != null && status.attempts > 0
                  ? `${status.attemptsLeft} ${status.attemptsLeft === 1 ? "try" : "tries"} left before the handoff locks.`
                  : "5 wrong codes locks the handoff."}
              </p>
              <label className="mt-3 block text-sm font-semibold" htmlFor="seller-code">
                Seller code
              </label>
              <input
                id="seller-code"
                className={`${inputCls} mt-1 uppercase tracking-widest`}
                value={codeInput}
                onChange={(e) => setCodeInput(e.target.value.toUpperCase().replace(/[^A-Z0-9-]/g, ""))}
                placeholder="PM-XXXXXX"
                autoCapitalize="characters"
                autoComplete="off"
                disabled={locked || frozen || busy !== ""}
              />
              {/* Morning deep check 2026-11-28: a seller code is
                  always PM- + 6 letters/digits (no I, O, 0 or 1).
                  A typo or a partial code used to reach the server
                  and burn one of the 5 attempts — the button stays
                  off until the code looks right, and the lib refuses
                  a malformed code too. */}
              <div className="mt-3 flex gap-2">
                <PrimaryButton
                  disabled={locked || frozen || busy !== "" || !/^PM-[A-HJ-NP-Z2-9]{6}$/.test(codeInput.trim())}
                  onClick={() => run("scan", () => scanSellerCode(orderId, codeInput))}
                >
                  {busy === "scan" ? "Checking…" : "Check code"}
                </PrimaryButton>
                <GhostButton
                  disabled={locked || frozen || busy !== ""}
                  onClick={() => scanInputRef.current?.click()}
                >
                  Photograph the QR code
                </GhostButton>
              </div>
              {codeInput.trim() && !/^PM-[A-HJ-NP-Z2-9]{6}$/.test(codeInput.trim()) && (
                <p className="mt-2 text-xs text-neutral-500">
                  A seller code looks like PM-ABC123 — 6 letters or numbers after PM-, with no I, O, 0 or 1.
                </p>
              )}
              <p className="mt-2 text-xs text-neutral-500">
                The photo is not decoded — read the code on the seller's phone and type it in the box above.
              </p>
              <input
                ref={scanInputRef}
                type="file"
                accept="image/*"
                capture="environment"
                className="hidden"
                onChange={(e) => {
                  const file = e.target.files?.[0];
                  if (file) onScanFile(file);
                  e.target.value = "";
                }}
              />
              {scanPhoto && (
                <div className="mt-3">
                  <img src={scanPhoto} alt="Photo of the seller's QR code" className="max-h-48 rounded-xl border border-neutral-200 dark:border-neutral-800" />
                  <p className="mt-1 text-xs text-neutral-500">
                    Read the code from the seller's phone and type it above — the
                    photo itself is not decoded.
                  </p>
                </div>
              )}
            </>
          )}
        </section>
      )}

      {/* Photo step — both sides */}
      <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <h2 className="text-lg font-bold">Handover photo</h2>
        <p className="mt-1 text-sm text-neutral-500">
          Take a photo of the handover with your camera — the item changing
          hands.
        </p>
        {(myPhotoPreview || myPhotoUrl) && (
          <img
            src={myPhotoPreview || myPhotoUrl}
            alt="Your handover photo"
            className="mt-3 max-h-56 rounded-xl border border-neutral-200 dark:border-neutral-800"
          />
        )}
        <div className="mt-3">
          <GhostButton
            disabled={busy !== "" || locked || frozen || myConfirmed}
            onClick={() => photoInputRef.current?.click()}
          >
            {busy === "photo"
              ? "Saving photo…"
              : myConfirmed
                ? "Photo locked — you already confirmed"
                : myPhotoDone
                  ? "Retake photo"
                  : "Take photo with camera"}
          </GhostButton>
        </div>
        <input
          ref={photoInputRef}
          type="file"
          accept="image/*"
          capture="environment"
          className="hidden"
          onChange={(e) => {
            const file = e.target.files?.[0];
            if (file) onPhotoFile(file);
            e.target.value = "";
          }}
        />
        <p className="mt-2 text-xs text-neutral-500">
          {myPhotoDone ? "Your photo is saved." : "Your photo is needed before you can confirm."}
        </p>
      </section>

      {/* Dual confirm */}
      <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <h2 className="text-lg font-bold">Confirm the handoff</h2>
        <ul className="mt-3 space-y-2">
          <Check done={status?.scanned} label="Buyer scanned the seller code" />
          <Check done={status?.buyerPhoto} label="Buyer took a handover photo" />
          <Check done={status?.sellerPhoto} label="Seller took a handover photo" />
          <Check done={status?.buyerConfirmed} label="Buyer confirmed" />
          <Check done={status?.sellerConfirmed} label="Seller confirmed" />
        </ul>
        {myConfirmed ? (
          <p className="mt-3 text-sm font-semibold">
            You confirmed. {otherConfirmed ? "Both sides confirmed." : "Waiting for the other side."}
          </p>
        ) : (
          <>
            <p className="mt-3 text-sm text-neutral-500">
              {!status?.scanned
                ? "The code must be scanned before anyone can confirm."
                : !myPhotoDone
                  ? "Take your handover photo before confirming."
                  : "Only confirm if you met in person and the handover really happened."}
            </p>
            <div className="mt-3">
              <PrimaryButton
                className="w-full py-3"
                disabled={busy !== "" || locked || frozen || !canConfirm}
                onClick={() => run("confirm", () => confirmHandoff(orderId, role))}
              >
                {busy === "confirm" ? "Saving…" : "I confirm — the handover happened"}
              </PrimaryButton>
            </div>
          </>
        )}
        {!complete && !myConfirmed && status?.scanned && (
          <p className="mt-2 text-xs text-neutral-500">Waiting for the other side — the handoff completes when both sides confirm.</p>
        )}
      </section>

      <p className="text-xs text-neutral-400">
        Handoff for order {order.code}. Something wrong? Support: {OWNER_EMAIL}
      </p>
    </div>
  );
}
