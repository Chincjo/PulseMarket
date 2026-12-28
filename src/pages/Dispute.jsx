// Milestone 12 — Report a problem with an order (route
// /dispute/:orderId, added by the coordinator). Only the buyer of
// the order may file.
//
// The report needs a category, at least 20 characters of
// explanation, a contact email, and at least one piece of in-app
// evidence for the order — dispute evidence is a video recorded in
// the app, 10–20 seconds (see src/lib/evidence.js EVIDENCE_RULES).
// Nothing is picked from the gallery. A report with no evidence is
// refused, never filed.
//
// On success the page shows ONLY: "Report sent — under review", the
// ticket ID (PM-TKT-####), and a plain line that the PulseMarket
// team will review it.
import { useCallback, useEffect, useRef, useState } from "react";
import { Link, useParams } from "react-router-dom";
import { useAuth } from "../lib/auth";
import { fetchOrderChecked } from "../lib/orders";
import {
  EVIDENCE_RULES,
  fetchEvidenceForOrderChecked,
  recordVideo,
  startEvidenceSession,
  uploadEvidence,
  useSignedEvidenceUrls,
} from "../lib/evidence";
import { DISPUTE_AGREEMENT, DISPUTE_CATEGORIES, disputeWindowEndsAt, disputeWindowOpen, fetchDisputeVideoReady, fetchMyOpenDisputeForOrder, fileDispute } from "../lib/disputes";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";

const DISPUTE_RULE = EVIDENCE_RULES.dispute;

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

// Morning deep check 2026-12-08: a send with a ~15s ceiling —
// filing the report and uploading the clip used to await with no
// ceiling, so a hung connection left the button on its busy label
// and the guard held until reload, and the user could not tell
// whether the report had been filed. The timer is cleared once
// the send settles either way. The clip upload carries a video,
// so it passes a longer ceiling (see uploadClip).
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

export default function Dispute() {
  const { orderId } = useParams();
  const { user, loading: authLoading } = useAuth();
  const [order, setOrder] = useState(null);
  const [evidence, setEvidence] = useState([]);
  // Milestone 20 (M-6): evidence media renders through short-lived
  // signed URLs (the bucket goes private) — the stored URL is the
  // fallback until then.
  const signedEvidenceUrls = useSignedEvidenceUrls(evidence.map((e) => e.url));
  const [existingTicket, setExistingTicket] = useState(null);
  // Night deep check 2026-11-29: whether a dispute video the
  // send can actually use exists — the buyer's own verified video,
  // recorded after the last resolved report (see
  // fetchDisputeVideoReady in lib/disputes.js). Counting any video
  // on the order used to say "ready" and then the send was refused.
  const [videoReady, setVideoReady] = useState(false);
  // Morning deep check 2026-12-01 (m42): whether the evidence read
  // itself failed — fetchDisputeVideoReady builds on a read that
  // returns [] on any error, so a failed read used to look exactly
  // like "no verified video". A failure is not "no video".
  const [evidenceFailed, setEvidenceFailed] = useState(false);
  const [category, setCategory] = useState(DISPUTE_CATEGORIES[0]);
  const [explanation, setExplanation] = useState("");
  const [email, setEmail] = useState("");
  // Milestone 51 — the dispute agreement: the buyer must read it
  // and tap "I agree" before the report form opens at all.
  // "I don't agree" opens nothing (agreed === false).
  const [agreed, setAgreed] = useState(null);
  const [loading, setLoading] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState("");
  // Morning deep check 2026-12-02: whether the ORDER read itself
  // failed — the unchecked fetchOrder returned null on any error, so
  // a network blip rendered "Order not found." with no retry (the
  // same bug class fixed on the other pages last night).
  const [loadFailed, setLoadFailed] = useState(false);
  // Night deep check 2026-12-04: ~15s ceiling (Tracking's pattern)
  // — a hung fetch used to sit on "Loading…" for ever. Armed only
  // for the first load and the retry tap. load() clears the timer
  // when it settles; a late fetch still heals the page (load()
  // resets loadFailed once the order lands).
  const loadTimerRef = useRef(null);
  function armLoadTimer() {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      setLoadFailed(true);
      setLoading(false);
    }, 15000);
  }
  const [sentTicket, setSentTicket] = useState(null);

  // In-app dispute video capture (10–20s, MediaRecorder — same flow
  // as the Evidence Locker, fixed to kind 'dispute').
  const [recording, setRecording] = useState(false);
  const [seconds, setSeconds] = useState(0);
  const [clip, setClip] = useState(null);
  const [clipUrl, setClipUrl] = useState("");
  const [clipBusy, setClipBusy] = useState(false);
  const [clipError, setClipError] = useState("");
  const [clipNotice, setClipNotice] = useState("");
  const previewRef = useRef(null);
  const recorderRef = useRef(null);
  const cancelRecRef = useRef(false); // 2026-12-15
  // Night deep check 2026-12-01: synchronous in-flight guard for
  // startRecording / uploadClip / handleSubmit below — the `recording`,
  // `clipBusy` and `submitting` states only disable the buttons
  // AFTER a re-render, so two taps in the same tick both passed.
  // A ref flips in the same tick.
  const busyRef = useRef("");

  useEffect(() => {
    return () => {
      cancelRecRef.current = true;
      recorderRef.current?.stop?.();
      if (clipUrl) URL.revokeObjectURL(clipUrl);
    };
    // Runs on clipUrl change too: the old clip's blob URL is freed
    // when a new clip replaces it (and on unmount). With [] deps
    // the cleanup closed over the initial "" and never freed a clip.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [clipUrl]);

  // Morning deep check 2026-12-05: the re-read after saving a
  // dispute video used to blank the whole report form to
  // "Loading…" — including the explanation already typed — because
  // load() always set loading true. A silent re-read (silent=true)
  // refreshes the evidence list behind the form instead, the same
  // pattern OrderDetail uses. A failed silent re-read keeps the
  // form as it is (the "Saved" notice already stands) instead of
  // nulling the order into the retry screen.
  const load = useCallback(async (silent = false) => {
    if (!user || !orderId) {
      if (!silent) setLoading(false);
      return;
    }
    if (!silent) setLoading(true);
    setError("");
    setLoadFailed(false);
    // Morning deep check 2026-12-06: evidenceFailed used to be
    // cleared here, BEFORE the order read — so a silent re-read
    // that failed on the order left it false even though the
    // evidence check never ran, and the blocker flipped from
    // "the check failed" to "record a video" while the notice
    // still said the video saved. It is set from the real check
    // result below on success; a failed re-read keeps the
    // previous (honest) value.
    try {
      // The order read goes first and checked: a failed read is a
      // retry screen, not "Order not found". The other reads only
      // run once the order is known to exist.
      const orderRes = await fetchOrderChecked(orderId);
      if (orderRes.failed) {
        if (silent) return;
        setLoadFailed(true);
        setOrder(null);
        return;
      }
      const foundOrder = orderRes.row;
      const [checked, open, video] = await Promise.all([
        fetchEvidenceForOrderChecked(orderId),
        fetchMyOpenDisputeForOrder(orderId, user.id),
        fetchDisputeVideoReady(orderId, user.id),
      ]);
      setOrder(foundOrder);
      setEvidence(checked.rows || []);
      setEvidenceFailed(checked.failed || video?.failed === true);
      setVideoReady(video?.ready === true);
      setExistingTicket(open?.ticket_id ?? null); // 2026-12-13: resolved/other account clears
      // A late fetch heals the page: the timer may have set
      // loadFailed while these reads were still in flight.
      setLoadFailed(false);
    } catch (err) {
      // A silent re-read that throws leaves the form alone — the
      // upload notice already told the student the video saved.
      if (!silent) setError(err?.message || "Could not load this order.");
    } finally {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
      setLoading(false);
    }
  }, [user, orderId]);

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

  useEffect(() => {
    if (user?.email) setEmail(user.email);
  }, [user]);

  function resetClip() {
    if (clipUrl) URL.revokeObjectURL(clipUrl);
    setClip(null);
    setClipUrl("");
  }

  async function startRecording() {
    // No guard before: a double-tap opened two camera streams and
    // the second overwrote recorderRef, leaking the first stream.
    if (recording || busyRef.current) return;
    busyRef.current = "recording";
    setClipError("");
    setClipNotice("");
    resetClip();
    setSeconds(0);
    cancelRecRef.current = false;
    setRecording(true);
    let sessionId = null;
    try { sessionId = await startEvidenceSession(orderId, "dispute"); }
    catch { sessionId = null; }
    if (cancelRecRef.current) { setRecording(false); busyRef.current = ""; return; }
    if (!sessionId) {
      setRecording(false); busyRef.current = "";
      setClipError("Could not start a verified recording session — check your connection and tap Record again. (Recording without it would not get the verified tick.)");
      return;
    }
    const rec = recordVideo({
      maxSeconds: DISPUTE_RULE.maxSeconds,
      onData: (stream) => {
        if (previewRef.current) previewRef.current.srcObject = stream;
      },
      onTick: (s) => setSeconds(s),
    });
    recorderRef.current = rec;
    try {
      const result = await rec;
      result.sessionId = sessionId;
      setRecording(false);
      setClip(result);
      setClipUrl(URL.createObjectURL(result.blob));
      setSeconds(result.durationSeconds);
    } catch (err) {
      setRecording(false);
      setClipError(err?.message || "Could not start the camera.");
    } finally {
      busyRef.current = "";
      recorderRef.current = null;
    }
  }

  async function uploadClip() {
    if (!clip) return;
    // No in-flight guard before: a double-tap saved the same clip
    // twice (the disabled button only helps after a re-render).
    if (clipBusy || busyRef.current) return;
    // A clip outside 10–20s can never count as evidence — refuse the
    // save plainly instead of storing an unverified video.
    if (clip.durationSeconds < DISPUTE_RULE.minSeconds || clip.durationSeconds > DISPUTE_RULE.maxSeconds) {
      setClipError(`That video is ${clip.durationSeconds}s — dispute evidence must be ${DISPUTE_RULE.minSeconds}–${DISPUTE_RULE.maxSeconds} seconds. Record again.`);
      return;
    }
    busyRef.current = "clip";
    setClipError("");
    setClipNotice("");
    setClipBusy(true);
    const work = uploadEvidence(orderId, {
          kind: "dispute",
          mediaType: "video",
          fileOrBlob: clip.blob,
          durationSeconds: clip.durationSeconds,
          sessionId: clip.sessionId,
        });
    try {
      // Morning deep check 2026-12-08: the clip upload used to
      // await with no ceiling — a hung connection left the button
      // on "Saving…" and the guard held until reload. The video
      // needs longer than the 15s default on a slow connection.
      // On a timeout the clip may have saved, so refresh the
      // evidence list and say so instead of inviting a duplicate
      // upload.
      const row = await withTimeout(work, 60000);
      resetClip();
      setClipNotice(
        row.verified
          ? "Saved — verified ✓"
          : `Saved, but not verified — ${row.verified_reason || "it did not pass the rule."}`
      );
      // Silent re-read: the evidence list refreshes behind the
      // form instead of blanking it to "Loading…".
      await load(true);
    } catch (err) {
      if (err?.message === "Timed out") {
        // Morning 2026-12-28: keep the lock until the upload really
        // settles; a late success clears the clip/error so the same
        // one-time session is never saved twice.
        setClipError("The connection timed out — your video may still be saving. Wait here; do not record again yet.");
        work.then(async (row) => {
          setClipError(""); resetClip();
          setClipNotice(row.verified ? "Saved — verified ✓" : `Saved, but not verified — ${row.verified_reason || "it did not pass the rule."}`);
          await load(true);
        }, () => {}).finally(() => { busyRef.current = ""; setClipBusy(false); });
        return;
      }
      setClipError(err?.message || "Could not save this video.");
    }
    busyRef.current = "";
    setClipBusy(false);
  }

  async function handleSubmit(e) {
    e.preventDefault();
    // No guard before: a double-tap filed the report twice, and
    // pressing Enter in a field submits the form even while the
    // Send button is disabled — bypassing the canSend gate (20-char
    // explanation, valid email, verified dispute video) and leaving
    // the refusal to the server. Enforce both checks here.
    if (submitting || busyRef.current) return;
    if (!canSend) {
      setError(`To send this report, ${sendBlockers.join("; ")}.`);
      return;
    }
    busyRef.current = "submit";
    setError("");
    setSubmitting(true);
    try {
      // Morning deep check 2026-12-08: filing used to await with
      // no ceiling — a hung connection left the button on its busy
      // label and the guard held until reload, and the user could
      // not tell whether the report had been filed. On a timeout
      // the report may have been filed, so say so and do not
      // invite a duplicate filing — the team can confirm the
      // ticket by email.
      // Night deep check 2026-12-21: on timeout the filing keeps
      // running — keep the guard until it really settles, or a
      // re-tap races the first filing.
      const filing = fileDispute(orderId, {
        category,
        explanation,
        email,
        agreed: true,
      });
      filing.then(
        ({ ticketId }) => { busyRef.current = ""; setSubmitting(false); setSentTicket(ticketId); },
        () => { busyRef.current = ""; setSubmitting(false); }
      );
      const { ticketId } = await withTimeout(filing);
      setSentTicket(ticketId);
    } catch (err) {
      setError(
        err?.message === "Timed out"
          ? "The connection timed out — your report may have been sent. Check with the PulseMarket team before sending it again."
          : err?.message || "Could not send this report. Try again."
      );
      // Guard released by filing.then above when it settles.
    }
  }

  // Success view — only these three lines, nothing else.
  if (sentTicket || existingTicket) {
    const ticket = sentTicket || existingTicket;
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report sent — under review</h1>
        <p className="mt-4 text-sm">
          Your ticket ID is <span className="font-bold">{ticket}</span>
        </p>
        <p className="mt-2 text-sm text-neutral-500">
          The PulseMarket team will review it.
        </p>
        <div className="mt-4 flex flex-wrap gap-2">
          <Link to={`/order/${orderId}`} className="font-semibold text-brown underline">
            Back to order
          </Link>
          <Link to="/dashboard" className="font-semibold text-brown underline">
            My orders
          </Link>
        </div>
      </div>
    );
  }

  if (authLoading || loading) {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <p className="text-sm text-neutral-500">Loading…</p>
      </div>
    );
  }

  if (!user) {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report a problem</h1>
        <div className="mt-4">
          <EmptyState
            title="Sign in to report a problem"
            body="Only the buyer of an order can report a problem with it."
            action={
              <Link to="/signin">
                <PrimaryButton type="button">Sign in</PrimaryButton>
              </Link>
            }
          />
        </div>
      </div>
    );
  }

  if (!order) {
    if (loadFailed) {
      return (
        <div className="mx-auto max-w-2xl px-4 py-6">
          <h1 className="text-xl font-bold">Report a problem</h1>
          <EmptyState
            title="Could not load this order"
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
        </div>
      );
    }
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report a problem</h1>
        <p className="mt-4 text-sm text-red-600">{error || "Order not found."}</p>
      </div>
    );
  }

  if (order.buyer_id !== user.id) {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report a problem</h1>
        <p className="mt-4 text-sm text-neutral-500">
          Only the buyer of this order can report a problem with it.
        </p>
      </div>
    );
  }

  // A report freezes money, so there has to be money in play: a
  // 'reserved' order has not started (cancel it instead) and a
  // closed order's money has already moved. Say so here instead of
  // showing a form that can only fail on submit.
  // Night deep check 2026-12-04: a cash order holds no money
  // either — it is settled face to face, so a report here could
  // never resolve through the ledger (fileDispute refuses cash
  // too). Same treatment: say so instead of showing the form.
  if (order.payment_method === "cash") {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report a problem</h1>
        <p className="mt-4 text-sm text-neutral-500">
          Cash orders are settled face to face — there is no held money to freeze. Email pulsemarketsupport@gmail.com with the order code and the team will look into it.
        </p>
        <div className="mt-4">
          <Link to={`/order/${order.id}`}>
            <GhostButton>Back to order</GhostButton>
          </Link>
        </div>
      </div>
    );
  }
  // (M56) M2: 'paid' is NOT disputable — on a paid order the buyer
  // only claims a transfer, no money is held yet, and filing would
  // freeze the order so the transfer could never be confirmed. A
  // paid order that goes wrong goes to the team by email.
  if (order.return_status === "opened") {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report a problem</h1>
        <p className="mt-4 text-sm text-neutral-500">
          A return is already open on this order — the PulseMarket team resolves the return first. File a dispute after that if something is still wrong.
        </p>
        <div className="mt-4"><Link to={`/order/${order.id}`}><GhostButton>Back to order</GhostButton></Link></div>
      </div>
    );
  }
  const DISPUTABLE_STATUSES = ["held", "shipped", "delivered"];
  if (!DISPUTABLE_STATUSES.includes(order.status)) {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Report a problem</h1>
        <p className="mt-4 text-sm text-neutral-500">
          {order.status === "reserved"
            ? "This order has not started yet — cancel it from the order page if you no longer want it."
            : order.status === "paid"
              ? "This order is waiting for the team to confirm your transfer arrived — if something is wrong, email pulsemarketsupport@gmail.com with the order code and the team will look into it."
              : "This order is already closed — email pulsemarketsupport@gmail.com with the order code and the team will look into it."}
        </p>
        <div className="mt-4">
          <Link to={`/order/${order.id}`}>
            <GhostButton>Back to order</GhostButton>
          </Link>
        </div>
      </div>
    );
  }

  // What the form needs before it can send — shown plainly next to
  // the button, so the student is not left tapping "Send report"
  // only to be refused. The server-side checks in fileDispute stay
  // as the backstop: a packing or unboxing video does NOT count
  // here, only a verified dispute video does — and it must be the
  // buyer's own, recorded after the last resolved report (see
  // videoReady above, loaded in load()).
  const hasVerifiedDisputeVideo = videoReady;
  const explanationOk = explanation.trim().length >= 20;
  const emailValid = /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim());
  const canSend = explanationOk && emailValid && hasVerifiedDisputeVideo;
  const sendBlockers = [
    !explanationOk ? "explain what happened (at least 20 characters)" : null,
    !emailValid ? "enter a valid email for the reply" : null,
    // Morning deep check 2026-12-01 (m42): when the evidence check
    // itself failed, the blocker is the failed check — not "record
    // a video", which the buyer may already have.
    !hasVerifiedDisputeVideo
      ? evidenceFailed
        ? "check your evidence again below — the check failed, so we cannot tell if your video is ready"
        : "record a verified dispute video below (10–20 seconds)"
      : null,
  ].filter(Boolean);

  // Milestone 51 — the agreement page comes first: the buyer reads
  // the written dispute agreement and taps "I agree" before the
  // report form opens. "I don't agree" opens no report at all.
  if (agreed !== true) {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Before you report a problem</h1>
        <p className="mt-1 text-sm text-neutral-500">
          Order {order.code} · Read this agreement first — it is how disputes are settled on PulseMarket.
        </p>
        <div className="mt-4 space-y-3 rounded-xl border border-neutral-200 bg-white p-4 dark:border-neutral-800 dark:bg-neutral-950">
          {DISPUTE_AGREEMENT.map((line, i) => (
            <p key={i} className="text-sm">
              {line}
            </p>
          ))}
        </div>
        {agreed === false ? (
          <p className="mt-4 text-sm text-neutral-500">
            No report was opened. If you change your mind, tap "I agree" below — or go back to the order.
          </p>
        ) : null}
        <div className="mt-4 flex flex-wrap gap-2">
          <PrimaryButton type="button" onClick={() => setAgreed(true)}>
            I agree
          </PrimaryButton>
          <GhostButton type="button" onClick={() => setAgreed(false)}>
            I don't agree
          </GhostButton>
          <Link to={`/order/${order.id}`}>
            <GhostButton>Back to order</GhostButton>
          </Link>
        </div>
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-2xl px-4 py-6">
      <h1 className="text-xl font-bold">Report a problem</h1>
      <p className="mt-1 text-sm text-neutral-500">
        Order {order.code} · {order.status}
        {order.frozen ? " · Money is frozen while a report is open" : ""}
      </p>
      {/* Milestone 51 — the 48-hour receive-and-inspect window,
          counted from delivery. A late report is still filed; the
          team weighs the lateness when they decide. */}
      {order.status === "delivered" && disputeWindowEndsAt(order) ? (
        <p className="mt-1 text-sm text-neutral-500">
          {disputeWindowOpen(order)
            ? `Check the goods within 48 hours of delivery — by ${disputeWindowEndsAt(order).toLocaleString("en-NG")}.`
            : `The 48-hour check window ended ${disputeWindowEndsAt(order).toLocaleString("en-NG")} — the team will still look at your report.`}
        </p>
      ) : null}

      <form onSubmit={handleSubmit} className="mt-6 space-y-5">
        <div>
          <label className="text-xs font-semibold text-neutral-500" htmlFor="dispute-category">
            What went wrong?
          </label>
          <select
            id="dispute-category"
            className={`${inputCls} mt-1`}
            value={category}
            onChange={(e) => setCategory(e.target.value)}
            disabled={submitting}
          >
            {DISPUTE_CATEGORIES.map((c) => (
              <option key={c} value={c}>
                {c}
              </option>
            ))}
          </select>
        </div>

        <div>
          <label className="text-xs font-semibold text-neutral-500" htmlFor="dispute-explanation">
            Explain what happened
          </label>
          <textarea
            id="dispute-explanation"
            className={`${inputCls} mt-1 min-h-28`}
            value={explanation}
            onChange={(e) => setExplanation(e.target.value.slice(0, 2000))}
            placeholder="Say what you received, what was wrong, and what you expected — at least 20 characters."
            maxLength={2000}
            disabled={submitting}
          />
          <p className="mt-1 text-xs text-neutral-500">
            {explanation.trim().length} / 20 characters minimum
            {explanation.trim().length > 0 ? ` · ${explanation.trim().length}/2000 max` : ""}
          </p>
        </div>

        <div>
          <label className="text-xs font-semibold text-neutral-500" htmlFor="dispute-email">
            Email for the reply
          </label>
          <input
            id="dispute-email"
            type="email"
            className={`${inputCls} mt-1`}
            value={email}
            // Night deep check 2026-11-28: replies carry order and
            // money details, so they go to the buyer's account email
            // only — this field is not editable (fileDispute refuses
            // any other address too).
            readOnly
            disabled={submitting}
          />
          <p className="mt-1 text-xs text-neutral-500">
            Replies go to your account email.
          </p>
        </div>

        <div>
          <p className="text-xs font-semibold text-neutral-500">Evidence</p>
          <p className="mt-1 text-xs text-neutral-500">
            A report needs at least one piece of evidence recorded in the app.{" "}
            {DISPUTE_RULE.ruleText}
          </p>
          {/* Milestone 51 — evidence comes from BOTH sides: the
              seller also sends videos and pictures of what they
              sent, and the team looks at both sides before deciding. */}
          <p className="mt-1 text-xs text-neutral-500">
            The seller also sends videos and pictures of what they sent — the team looks at both sides before deciding.
          </p>
          {hasVerifiedDisputeVideo ? (
            <p className="mt-2 text-sm font-semibold text-brown-dark">
              ✓ Verified dispute video ready — your report can be sent.
            </p>
          ) : evidenceFailed ? (
            <p className="mt-2 text-sm text-neutral-500">
              Could not check your evidence — the check itself failed, so we cannot tell if
              your video is ready. Check your connection and{" "}
              <button type="button" className="font-semibold text-brown underline" onClick={() => load()}>
                try again
              </button>
              .
            </p>
          ) : (
            <p className="mt-2 text-sm text-neutral-500">
              No verified dispute video yet — record one below (10–20 seconds). Other videos or photos on this order do not count for a report.
            </p>
          )}

          {evidence.length === 0 ? (
            evidenceFailed ? (
              <p className="mt-2 text-sm text-neutral-500">
                Could not load your evidence — check your connection and{" "}
                <button type="button" className="font-semibold text-brown underline" onClick={() => load()}>
                  try again
                </button>
                .
              </p>
            ) : (
              <p className="mt-2 text-sm text-neutral-500">
                No evidence for this order yet — record a video below first.
              </p>
            )
          ) : (
            <ul className="mt-2 space-y-2">
              {evidence.map((item) => (
                <li
                  key={item.id}
                  className="flex gap-3 rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-800 dark:bg-neutral-950"
                >
                  {!signedEvidenceUrls.get(item.url) ? (
                    <div className="flex h-20 w-28 shrink-0 items-center justify-center rounded-lg bg-neutral-100 text-xs text-neutral-500 dark:bg-neutral-900">Loading…</div>
                  ) : item.media_type === "video" ? (
                    <video
                      src={signedEvidenceUrls.get(item.url)}
                      controls
                      preload="metadata"
                      className="h-20 w-28 shrink-0 rounded-lg bg-black object-cover"
                    />
                  ) : (
                    <img
                      src={signedEvidenceUrls.get(item.url)}
                      alt={item.kind}
                      className="h-20 w-28 shrink-0 rounded-lg bg-neutral-100 object-cover dark:bg-neutral-900"
                    />
                  )}
                  <div className="min-w-0 flex-1">
                    <p className="text-sm font-semibold">{item.kind}</p>
                    <p className="text-xs text-neutral-500">
                      {item.media_type === "video"
                        ? `Video · ${item.duration_seconds ?? "?"}s`
                        : "Photo"}
                      {" · "}
                      {timeAgo(item.created_at)}
                    </p>
                    {item.verified ? (
                      <p className="mt-1 inline-flex items-center gap-1 rounded-full bg-brown-soft px-2 py-0.5 text-xs font-semibold text-brown-dark">
                        <span aria-hidden="true">✓</span> Verified
                      </p>
                    ) : (
                      <p className="mt-1 text-xs text-neutral-500">
                        Not verified — {item.verified_reason || "it did not pass the rule for this kind."}
                      </p>
                    )}
                  </div>
                </li>
              ))}
            </ul>
          )}

          <div className="mt-3 rounded-xl border border-dashed border-neutral-300 bg-neutral-50 p-3 dark:border-neutral-700 dark:bg-neutral-950">
            <p className="text-xs font-semibold text-neutral-500">
              Record dispute evidence — video, 10–20 seconds, in the app
            </p>
            {recording ? (
              <div className="mt-3">
                <video
                  ref={previewRef}
                  autoPlay
                  muted
                  playsInline
                  className="aspect-video w-full rounded-lg bg-black object-cover"
                />
                <p className="mt-2 text-center text-lg font-bold tabular-nums">
                  {seconds}s / {DISPUTE_RULE.maxSeconds}s
                </p>
                <p className="text-center text-xs text-neutral-500">
                  Recording stops automatically at {DISPUTE_RULE.maxSeconds}s. Show the problem clearly.
                </p>
                <div className="mt-2 text-center">
                  <GhostButton type="button" onClick={() => { cancelRecRef.current = true; recorderRef.current?.stop?.(); }}>
                    Stop recording
                  </GhostButton>
                </div>
              </div>
            ) : clip ? (
              <div className="mt-3">
                <video src={clipUrl} controls className="aspect-video w-full rounded-lg bg-black object-cover" />
                <p className="mt-2 text-center text-sm">
                  Recorded {clip.durationSeconds}s —{" "}
                  {clip.durationSeconds < DISPUTE_RULE.minSeconds || clip.durationSeconds > DISPUTE_RULE.maxSeconds
                    ? "outside 10–20s, record again."
                    : "ready to save."}
                </p>
                <div className="mt-2 flex justify-center gap-2">
                  <PrimaryButton
                    type="button"
                    onClick={uploadClip}
                    disabled={
                      clipBusy ||
                      clip.durationSeconds < DISPUTE_RULE.minSeconds ||
                      clip.durationSeconds > DISPUTE_RULE.maxSeconds
                    }
                  >
                    {clipBusy ? "Saving…" : "Save this video"}
                  </PrimaryButton>
                  <GhostButton type="button" onClick={resetClip} disabled={clipBusy}>
                    Record again
                  </GhostButton>
                </div>
              </div>
            ) : (
              <div className="mt-3">
                <PrimaryButton type="button" onClick={startRecording} disabled={clipBusy}>
                  Record video in the app
                </PrimaryButton>
              </div>
            )}
            {clipError ? <p className="mt-2 text-sm text-red-600">{clipError}</p> : null}
            {clipNotice ? <p className="mt-2 text-sm font-semibold text-brown-dark">{clipNotice}</p> : null}
          </div>
        </div>

        {error ? <p className="text-sm text-red-600">{error}</p> : null}

        <PrimaryButton type="submit" disabled={submitting || !canSend}>
          {submitting ? "Sending…" : "Send report"}
        </PrimaryButton>
        {!canSend && !submitting ? (
          <p className="text-sm text-neutral-500">
            To send this report, {sendBlockers.join("; ")}.
          </p>
        ) : null}
      </form>

      <p className="mt-8 text-center text-xs text-neutral-500">
        Questions? Email pulsemarketsupport@gmail.com
      </p>
    </div>
  );
}
