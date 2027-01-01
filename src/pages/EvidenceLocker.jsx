// Milestone 9 — Evidence Locker (route /evidence, added by the
// coordinator). The student's locker: all their evidence grouped by
// order, with the in-app camera capture for each kind.
//
// Rules (see src/lib/evidence.js):
//   - Dispute evidence: video, 10–20 seconds.
//   - Packing video: 15–30 seconds.
//   - Unboxing video: no longer than 60 seconds.
//   - Handoff / waybill / receipt / return: photos, no duration rule.
// Videos are recorded IN THE APP with MediaRecorder — nothing is
// picked from the gallery. A brown ✓ "Verified" tick shows ONLY when
// verified=true; anything unverified shows the plain reason instead.
// There is no green anywhere in this theme — the verified tick is
// brown, like every other check in the app.
import { useCallback, useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { useAuth } from "../lib/auth";
import { fetchMyOrdersChecked } from "../lib/orders";
import { fetchListingsByIds } from "../lib/listings";
import {
  EVIDENCE_RULES,
  deleteEvidence,
  fetchEvidenceLockStates,
  fetchMyEvidenceChecked,
  recordVideo,
  startEvidenceSession,
  uploadEvidence,
  useSignedEvidenceUrls,
} from "../lib/evidence";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";

const KIND_OPTIONS = [
  { value: "packing", label: "Packing video — 15–30s" },
  { value: "unboxing", label: "Unboxing video — max 60s" },
  { value: "dispute", label: "Dispute evidence — 10–20s" },
  // Morning deep check 2026-12-01 (m31): no "handoff" entry —
  // uploadEvidence in lib/evidence.js always refuses kind
  // "handoff" (handoff photos go through the handover flow), so
  // offering it here let the student pick a kind that could never
  // save.
  { value: "waybill", label: "Photo — Waybill" },
  { value: "receipt", label: "Photo — Receipt" },
  { value: "return", label: "Photo — Return" },
];

function kindLabel(kind) {
  return EVIDENCE_RULES[kind]?.label || kind;
}

// Night deep check 2026-12-01: the same image check Tracking.jsx
// uses — an SVG passes an "image/*" accept but is XML, not a
// photo, and a file with no image type is not a photo either.
const IMAGE_EXTENSIONS = [".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp"];
function isImageFile(f) {
  if (!f) return false;
  const name = (f.name || "").toLowerCase();
  if (name.endsWith(".svg")) return false;
  if (f.type) return f.type.startsWith("image/") && f.type !== "image/svg+xml";
  return IMAGE_EXTENSIONS.some((ext) => name.endsWith(ext));
}

// Night deep check 2026-12-09: uploads had no ceiling — a hung
// connection left "Saving…" stuck with the busy guard held until
// reload. Same 60s ceiling Tracking's proof upload uses.
function withTimeout(promise, ms = 60000) {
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

// One evidence item: thumbnail, kind, duration, brown ✓ when verified,
// plain reason when not.
function EvidenceItem({ item, onDeleted, showOrderLink, locked }) {
  const [deleting, setDeleting] = useState(false);
  // Morning deep check 2026-12-08: a synchronous ref guard — the
  // state-only guard let two clicks landing before the re-render
  // both pass and fire deleteEvidence twice (same pattern as the
  // other handlers in this file).
  const deletingRef = useRef(false);
  const [error, setError] = useState("");
  // Milestone 20 (M-6): private bucket — render ONLY the signed URL.
  // Never the raw stored URL: a planted external URL would load
  // before signing (2026-12-24, same as Admin).
  const signedUrls = useSignedEvidenceUrls([item.url]);
  const src = signedUrls.get(item.url) || "";

  async function handleDelete() {
    // Entry guard: the button only disables after a re-render, so
    // a fast double-click fired deleteEvidence twice (the second
    // click lands after the confirm dialog closes).
    if (deleting || deletingRef.current) return;
    if (!window.confirm("Delete this evidence? This cannot be undone.")) return;
    deletingRef.current = true;
    setError("");
    setDeleting(true);
    try {
      await withTimeout(deleteEvidence(item.id), 15000); // 2026-12-30 hung delete trapped the button
      onDeleted(item.id);
    } catch (err) {
      setError(err?.message || "Could not delete this evidence.");
    } finally {
      deletingRef.current = false;
      setDeleting(false);
    }
  }

  return (
    <li className="flex gap-3 rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-800 dark:bg-neutral-950">
      {!src ? (
        <div className="flex h-20 w-28 shrink-0 items-center justify-center rounded-lg bg-neutral-100 text-xs text-neutral-500 dark:bg-neutral-900">Loading…</div>
      ) : item.media_type === "video" ? (
        <video
          src={src}
          controls
          preload="metadata"
          className="h-20 w-28 shrink-0 rounded-lg bg-black object-cover"
        />
      ) : (
        <img
          src={src}
          alt={kindLabel(item.kind)}
          className="h-20 w-28 shrink-0 rounded-lg bg-neutral-100 object-cover dark:bg-neutral-900"
        />
      )}
      <div className="min-w-0 flex-1">
        <p className="text-sm font-semibold">{kindLabel(item.kind)}</p>
        <p className="text-xs text-neutral-500">
          {item.media_type === "video"
            ? `Video · ${item.duration_seconds ?? "?"}s`
            : "Photo"}
          {" · "}
          {timeAgo(item.created_at)}
        </p>
        {item.verified ? (
          <p className="mt-1 inline-flex items-center gap-1 rounded-full bg-brown-soft px-2 py-0.5 text-xs font-semibold text-brown-dark">
            <span aria-hidden="true">✓</span> Format checked
          </p>
        ) : (
          <p className="mt-1 text-xs text-neutral-500">
            Not verified — {item.verified_reason || "it did not pass the rule for this kind."}
          </p>
        )}
        {error ? <p className="mt-1 text-xs text-red-600">{error}</p> : null}
        {showOrderLink ? (
          <p className="mt-1 text-xs">
            <Link to={`/order/${item.order_id}`} className="font-semibold text-brown-dark underline">
              View order →
            </Link>
          </p>
        ) : null}
      </div>
      {locked ? (
        <span className="self-start text-right text-xs font-semibold text-neutral-500">
          Locked while a dispute or return is open
        </span>
      ) : (
        <button
          type="button"
          onClick={handleDelete}
          disabled={deleting}
          className="self-start text-xs font-semibold text-neutral-500 underline disabled:opacity-50"
        >
          {deleting ? "Deleting…" : "Delete"}
        </button>
      )}
    </li>
  );
}

// Upload box for one order: kind picker, rule text, in-app camera
// capture (MediaRecorder for video, camera input for photos), live
// duration while recording.
function UploadBox({ order, defaultKind, onUploaded, isBuyer }) {
  // Night deep check 2026-12-09: the default kind must be one the
  // picker actually offers — "unboxing" is hidden until the parcel
  // ships, so a buyer on a reserved order starts on "dispute"
  // instead of a kind with no matching option.
  const [kind, setKind] = useState(() => {
    if (defaultKind === "unboxing" && isBuyer && !["shipped", "delivered"].includes(order.status)) return "dispute";
    return defaultKind || "unboxing";
  });
  // Morning deep check 2026-12-05: the picker used to offer every
  // kind to both sides — a buyer was offered packing / waybill /
  // receipt and a seller unboxing / return, all refused only at
  // save time, after the video or photo was already recorded.
  // Offer only the kinds this side can save (same lists as
  // uploadEvidence in lib/evidence.js: buyers unboxing, dispute,
  // return; sellers packing, waybill, receipt). The Dec 4 dispute
  // filter is folded into this — dispute is a buyer kind.
  const kindOptions = KIND_OPTIONS.filter((o) =>
    isBuyer
      ? ["unboxing", "dispute", "return"].includes(o.value)
      : ["packing", "waybill", "receipt"].includes(o.value)
  ).filter(
    // Night deep check 2026-12-09: an unboxing video must show the
    // item actually received, so it is only offered once the parcel
    // has shipped (uploadEvidence refuses it earlier too).
    (o) => (o.value !== "unboxing" || ["shipped", "delivered"].includes(order.status))
      && (o.value !== "return" || (order.status === "delivered" && order.return_status === "opened"))
  );
  const [recording, setRecording] = useState(false);
  const [seconds, setSeconds] = useState(0);
  const [clip, setClip] = useState(null);
  const [clipUrl, setClipUrl] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const previewRef = useRef(null);
  const recorderRef = useRef(null);
  const cancelRecRef = useRef(false); // 2026-12-15: Stop/leave during session wait
  const photoInputRef = useRef(null);
  // Night deep check 2026-12-01: synchronous in-flight guard for
  // uploadClip / uploadPhoto below — `busy` only disables the
  // buttons AFTER a re-render, so two taps in the same tick both
  // saved. A ref flips in the same tick.
  const busyRef = useRef(false);

  const rule = EVIDENCE_RULES[kind];
  const isVideo = rule?.mediaType === "video";

  // Stop any live camera stream if this box unmounts mid-recording.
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

  function resetClip() {
    if (clipUrl) URL.revokeObjectURL(clipUrl);
    setClip(null);
    setClipUrl("");
  }

  async function startRecording() {
    // No guard before: a double-tap opened two camera streams and
    // the second overwrote recorderRef, leaking the first stream.
    // Morning deep check 2026-12-02: `recording` is state, so a
    // same-tick double-tap passed it twice before React re-rendered
    // — same bug Dispute fixed last night. The synchronous busyRef
    // (already used by uploadClip/uploadPhoto in this file) guards it.
    if (recording || busyRef.current) return;
    busyRef.current = true;
    setError("");
    setNotice("");
    resetClip();
    setSeconds(0);
    cancelRecRef.current = false;
    setRecording(true);
    let sessionId = null;
    try { sessionId = await startEvidenceSession(order.id, kind); }
    catch { sessionId = null; }
    // 2026-12-15: Stop or leaving during the session wait used to
    // start the camera anyway (up to 60s, no UI). And a failed
    // session silently stripped the verified tick after a full
    // recording — refuse up front instead.
    if (cancelRecRef.current) { setRecording(false); busyRef.current = false; return; }
    if (!sessionId) {
      setRecording(false); busyRef.current = false;
      setError("Could not start a verified recording session — check your connection and tap Record again. (Recording without it would not get the verified tick.)");
      return;
    }
    const rec = recordVideo({
      maxSeconds: rule.maxSeconds,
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
      setError(err?.message || "Could not start the camera.");
    } finally {
      recorderRef.current = null;
      busyRef.current = false;
    }
  }

  function stopRecording() {
    cancelRecRef.current = true;
    recorderRef.current?.stop?.();
  }

  async function uploadClip() {
    if (!clip) return;
    // No in-flight guard before: a double-tap saved the same clip
    // twice (the disabled button only helps after a re-render).
    if (busy || busyRef.current) return;
    // A clip outside the kind's range can never count — refuse the
    // save plainly instead of storing an unverified video.
    if ((rule.minSeconds > 0 && clip.durationSeconds < rule.minSeconds) || clip.durationSeconds > rule.maxSeconds) {
      setError(
        `That video is ${clip.durationSeconds}s — ${rule.label.toLowerCase()} must be ${rule.minSeconds > 0 ? `${rule.minSeconds}–${rule.maxSeconds}` : `no longer than ${rule.maxSeconds}`} seconds. Record again.`
      );
      return;
    }
    busyRef.current = true;
    setError("");
    setNotice("");
    setBusy(true);
    const work = uploadEvidence(order.id, {
          kind,
          mediaType: "video",
          fileOrBlob: clip.blob,
          durationSeconds: clip.durationSeconds,
          sessionId: clip.sessionId,
        });
    try {
      const row = await withTimeout(work);
      resetClip();
      setNotice(
        row.verified
          ? "Saved — verified ✓"
          : `Saved, but not verified — ${row.verified_reason || "it did not pass the rule."}`
      );
      onUploaded({ silent: true });
    } catch (err) {
      // Night check 2026-12-26: awaiting a hung upload here hung
      // "Saving…" forever. Show the error now; keep the busy lock
      // until the upload settles in the background (no duplicate),
      // then refresh so a late success appears.
      setError(err?.message || "Could not save this video.");
      work.then((row) => {
          // Morning 2026-12-28: late success clears the timeout
          // error and the clip, so it cannot be saved twice.
          setError(""); resetClip();
          setNotice(row.verified ? "Saved — verified ✓" : `Saved, but not verified — ${row.verified_reason || "it did not pass the rule."}`);
          onUploaded({ silent: true });
        }, () => {})
        .finally(() => { busyRef.current = false; setBusy(false); });
      return;
    }
    busyRef.current = false;
    setBusy(false);
  }

  async function uploadPhoto(file) {
    if (!file) return;
    // Entry guard, like uploadClip above: a double-tap saved the
    // same photo twice (the disabled button only helps after a
    // re-render).
    if (busy || busyRef.current) return;
    if (file.size > 10 * 1024 * 1024) {
      setError("That photo is too big — keep evidence photos under 10MB.");
      return;
    }
    // Night deep check 2026-12-01: size alone is not a photo check
    // — accept="image/*" lets an SVG or a renamed non-image
    // through. Refuse those before saving, like Tracking does.
    if (!isImageFile(file)) {
      setError("That file is not a photo — choose an image file.");
      return;
    }
    busyRef.current = true;
    setError("");
    setNotice("");
    setBusy(true);
    const work = uploadEvidence(order.id, {
          kind,
          mediaType: "photo",
          fileOrBlob: file,
        });
    try {
      const row = await withTimeout(work);
      setNotice(row.verified ? "Saved — verified ✓" : "Saved.");
      onUploaded({ silent: true });
    } catch (err) {
      // Night check 2026-12-26: awaiting a hung upload here hung
      // "Saving…" forever. Show the error now; keep the busy lock
      // until the upload settles in the background (no duplicate),
      // then refresh so a late success appears.
      setError(err?.message || "Could not save this photo.");
      work.then((row) => {
          setError("");
          setNotice(row.verified ? "Saved — verified ✓" : "Saved.");
          onUploaded({ silent: true });
        }, () => {})
        .finally(() => { busyRef.current = false; setBusy(false); });
      return;
    }
    busyRef.current = false;
    setBusy(false);
  }

  return (
    <div className="rounded-xl border border-dashed border-neutral-300 bg-neutral-50 p-3 dark:border-neutral-700 dark:bg-neutral-950">
      <label className="text-xs font-semibold text-neutral-500" htmlFor={`kind-${order.id}`}>
        Add evidence
      </label>
      <select
        id={`kind-${order.id}`}
        className={`${inputCls} mt-1`}
        value={kind}
        onChange={(e) => {
          setKind(e.target.value);
          setError("");
          setNotice("");
          resetClip();
        }}
        disabled={recording || busy}
      >
        {kindOptions.map((o) => (
          <option key={o.value} value={o.value}>
            {o.label}
          </option>
        ))}
      </select>
      <p className="mt-1 text-xs text-neutral-500">{rule?.ruleText}</p>

      {isVideo ? (
        <div className="mt-3">
          {recording ? (
            <div>
              <video
                ref={previewRef}
                autoPlay
                muted
                playsInline
                className="aspect-video w-full rounded-lg bg-black object-cover"
              />
              <p className="mt-2 text-center text-lg font-bold tabular-nums">
                {seconds}s / {rule.maxSeconds}s
              </p>
              <p className="text-center text-xs text-neutral-500">
                Recording stops automatically at {rule.maxSeconds}s.
              </p>
              <div className="mt-2 text-center">
                <GhostButton type="button" onClick={stopRecording}>
                  Stop recording
                </GhostButton>
              </div>
            </div>
          ) : clip ? (
            <div>
              <video src={clipUrl} controls className="aspect-video w-full rounded-lg bg-black object-cover" />
              <p className="mt-2 text-center text-sm">
                Recorded {clip.durationSeconds}s —{" "}
                {(rule.minSeconds > 0 && clip.durationSeconds < rule.minSeconds) || clip.durationSeconds > rule.maxSeconds
                  ? "outside the range for this kind, record again."
                  : "ready to save."}
              </p>
              <div className="mt-2 flex justify-center gap-2">
                <PrimaryButton
                  type="button"
                  onClick={uploadClip}
                  disabled={
                    busy ||
                    (rule.minSeconds > 0 && clip.durationSeconds < rule.minSeconds) ||
                    clip.durationSeconds > rule.maxSeconds
                  }
                >
                  {busy ? "Saving…" : "Save this video"}
                </PrimaryButton>
                <GhostButton type="button" onClick={resetClip} disabled={busy}>
                  Record again
                </GhostButton>
              </div>
            </div>
          ) : (
            <PrimaryButton type="button" onClick={startRecording} disabled={busy}>
              Record video in the app
            </PrimaryButton>
          )}
        </div>
      ) : (
        <div className="mt-3">
          <input
            ref={photoInputRef}
            type="file"
            accept="image/*"
            capture="environment"
            className="hidden"
            onChange={(e) => {
              const file = e.target.files?.[0];
              e.target.value = "";
              if (file) uploadPhoto(file);
            }}
          />
          <PrimaryButton
            type="button"
            onClick={() => photoInputRef.current?.click()}
            disabled={busy}
          >
            {busy ? "Saving…" : "Take a photo in the app"}
          </PrimaryButton>
        </div>
      )}

      {error ? <p className="mt-2 text-sm text-red-600">{error}</p> : null}
      {notice ? <p className="mt-2 text-sm font-semibold text-brown-dark">{notice}</p> : null}
    </div>
  );
}

export default function EvidenceLocker() {
  const { user } = useAuth();
  const [orders, setOrders] = useState([]);
  // fetchMyOrders caps at 200 rows a page — without paging, a
  // student with more than 200 orders silently lost the older ones
  // (and their evidence) from this page. Same before/hasMore
  // pattern as the notifications list.
  const [hasMoreOrders, setHasMoreOrders] = useState(false);
  const [loadingMoreOrders, setLoadingMoreOrders] = useState(false);
  // fetchMyEvidence caps at 100 rows a page — same paging as orders,
  // or evidence on older orders never renders.
  const [hasMoreEvidence, setHasMoreEvidence] = useState(false);
  const [evidence, setEvidence] = useState([]);
  // 2027-01-01: orders with an open dispute / opened return —
  // their evidence cannot be deleted (DB guard is the backstop).
  const [lockedOrderIds, setLockedOrderIds] = useState(() => new Set());
  const [lockCheckFailed, setLockCheckFailed] = useState(false);
  // Night deep check 2026-12-07: the paging cursor for evidence.
  // loadMoreOrders used to page from the last VISIBLE row, so after
  // deleting every visible recording while more waited, there was
  // no cursor left and the Load-more button hid — the remaining
  // evidence became unreachable from this page. The ref is set
  // when a page lands and deletion never touches it.
  const lastEvidenceCursorRef = useRef(null);
  const [titles, setTitles] = useState({});
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  // Night deep check 2026-12-04: ~15s ceiling (Tracking's pattern)
  // — a hung fetch used to sit on "Loading your evidence…" for
  // ever. Armed only for non-silent loads (the first load and the
  // retry tap) — never for the silent post-upload refresh, which
  // must not flip a loaded locker to the retry screen. load()
  // clears the timer when it settles; a late fetch still heals
  // the page (load() clears the error once the reads land).
  const loadTimerRef = useRef(null);
  function armLoadTimer() {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      setError("Could not load your evidence — check your connection and try again.");
      setLoading(false);
    }, 15000);
  }

  const load = useCallback(async ({ silent } = {}) => {
    if (!user) {
      setLoading(false);
      return;
    }
    // Night deep check 2026-12-03: a post-upload refresh used to set
    // loading true, unmounting the UploadBox (and its "Saved —
    // verified ✓" notice) before it ever painted. Silent refreshes
    // keep the box mounted so the confirmation shows.
    if (!silent) {
      setLoading(true);
      armLoadTimer();
    }
    setError("");
    try {
      // Night deep check 2026-12-01: the checked reads tell a
      // failed read apart from "nothing here" — the unchecked
      // versions returned [] on ANY error, so the catch below was
      // unreachable and a failed read rendered "No evidence yet" /
      // "No orders yet".
      const [myOrders, myEvidence] = await Promise.all([
        fetchMyOrdersChecked(user.id),
        fetchMyEvidenceChecked(user.id),
      ]);
      if (myOrders.failed || myEvidence.failed) {
        // Night deep check 2026-12-06: a silent post-upload refresh
        // failure used to flip the whole page to the error screen —
        // wiping the "Saved — verified ✓" notice for a refresh the
        // student never asked for. A silent failure keeps the page
        // as it is (the upload already confirmed itself); only a
        // loud load may show the error.
        if (!silent) setError("Could not load your evidence — check your connection and try again.");
        return;
      }
      setOrders(myOrders.rows || []);
      setHasMoreOrders(myOrders.rows?.hasMore === true);
      setEvidence(myEvidence.rows || []);
      setHasMoreEvidence(myEvidence.rows?.hasMore === true);
      if ((myEvidence.rows || []).length > 0) {
        const lastRow = myEvidence.rows[myEvidence.rows.length - 1];
        lastEvidenceCursorRef.current = { created_at: lastRow.created_at, id: lastRow.id };
      }
      // Item titles, in ONE query — the old code fetched one listing
      // per order (N+1), which made the locker crawl with many orders.
      const listingIds = [...new Set((myOrders.rows || []).map((o) => o.listing_id).filter(Boolean))];
      const rows = await fetchListingsByIds(listingIds);
      setTitles(Object.fromEntries(rows.map((l) => [l.id, l.title || "Item"])));
      // A late fetch heals the page: the timer may have set the
      // error while these reads were still in flight.
      setError("");
    } catch (err) {
      // Night deep check 2026-12-06: same as the failed-read branch
      // above — a silent refresh must never paint an error screen
      // over a page that just confirmed an upload.
      if (!silent) setError(err?.message || "Could not load your evidence.");
    } finally {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
      setLoading(false);
    }
  }, [user]);

  useEffect(() => {
    load();
    return () => {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
    };
  }, [load]);

  useEffect(() => {
    const ids = [...new Set(evidence.map((r) => r.order_id).filter(Boolean))];
    if (ids.length === 0) return;
    let alive = true;
    fetchEvidenceLockStates(ids)
      .then(({ lockedIds, failed }) => {
        if (!alive) return;
        setLockedOrderIds(lockedIds);
        setLockCheckFailed(failed);
      })
      .catch(() => { if (alive) setLockCheckFailed(true); });
    return () => { alive = false; };
  }, [evidence]);

  // Next page of orders, from the last row's created_at — with
  // titles for the new rows, so the older orders show their item
  // names instead of "Item". The next page of evidence rides along
  // when there is one, so older recordings render too.
  async function loadMoreOrders() {
    if (!user || loadingMoreOrders || (!hasMoreOrders && !hasMoreEvidence)) return;
    setLoadingMoreOrders(true);
    setError("");
    try {
      if (hasMoreOrders && orders.length > 0) {
        const last = orders[orders.length - 1];
        // Night deep check 2026-12-01: same checked read as load()
        // above — the unchecked version returned [] on error, so a
        // failed page silently stopped paging with no error.
        const { rows, failed } = await fetchMyOrdersChecked(user.id, { before: { created_at: last.created_at, id: last.id } });
        if (failed) throw new Error("Could not load more orders. Try again.");
        // Night deep check 2026-11-29: dedupe by id, like the
        // evidence page below — the `lte` cursor returns the
        // boundary row again, so it used to render twice.
        setOrders((prev) => {
          const seen = new Set(prev.map((o) => o.id));
          return [...prev, ...(rows || []).filter((o) => !seen.has(o.id))];
        });
        setHasMoreOrders(rows?.hasMore === true);
        const listingIds = [...new Set((rows || []).map((o) => o.listing_id).filter(Boolean))];
        if (listingIds.length > 0) {
          const newRows = await fetchListingsByIds(listingIds);
          setTitles((prev) => ({
            ...prev,
            ...Object.fromEntries(newRows.map((l) => [l.id, l.title || "Item"])),
          }));
        }
      }
      // Night deep check 2026-12-07: page from the cursor ref,
      // not the last visible row — after deleting every visible
      // recording while more waited, the list is empty and there
      // is no visible row to page from, but the cursor still
      // points at the oldest row that ever landed.
      if (hasMoreEvidence && lastEvidenceCursorRef.current) {
        const lastEvidence = typeof lastEvidenceCursorRef.current === "object" ? lastEvidenceCursorRef.current : { created_at: lastEvidenceCursorRef.current };
        // Night deep check 2026-12-01: same checked read as load()
        // above — the unchecked version returned [] on error, so a
        // failed page silently stopped paging with no error.
        const { rows, failed } = await fetchMyEvidenceChecked(user.id, { before: lastEvidence });
        if (failed) throw new Error("Could not load more orders. Try again.");
        // Dedupe by id: two rows stamped in the same millisecond can
        // straddle the page boundary and come back twice.
        setEvidence((prev) => {
          const seen = new Set(prev.map((r) => r.id));
          return [...prev, ...(rows || []).filter((r) => !seen.has(r.id))];
        });
        if ((rows || []).length > 0) {
          lastEvidenceCursorRef.current = { created_at: rows[rows.length - 1].created_at, id: rows[rows.length - 1].id };
        }
        setHasMoreEvidence(rows?.hasMore === true);
      }
    } catch (err) {
      setError(err?.message || "Could not load more orders. Try again.");
    } finally {
      setLoadingMoreOrders(false);
    }
  }

  function handleDeleted(id) {
    setEvidence((prev) => prev.filter((row) => row.id !== id));
  }

  if (!user) {
    return (
      <div className="mx-auto max-w-2xl px-4 py-6">
        <h1 className="text-xl font-bold">Evidence Locker</h1>
        <div className="mt-4">
          <EmptyState
            title="Sign in to see your evidence"
            body="Your packing videos, unboxing videos and photos live here, grouped by order."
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

  const byOrder = {};
  for (const row of evidence) {
    if (!byOrder[row.order_id]) byOrder[row.order_id] = [];
    byOrder[row.order_id].push(row);
  }

  // Morning deep check 2026-12-01 (m32): evidence is paged
  // independently (100/page) from orders (200/page), so a recording
  // whose order sits past the loaded orders page never rendered —
  // it sat in byOrder under an order id nobody iterated. Those rows
  // get their own section below instead of vanishing.
  const loadedOrderIds = new Set(orders.map((o) => o.id));
  const orphanEvidence = evidence.filter((row) => !loadedOrderIds.has(row.order_id));

  return (
    <div className="mx-auto max-w-2xl px-4 py-6">
      <div className="flex items-start justify-between gap-3">
        <div>
          <h1 className="text-xl font-bold">Evidence Locker</h1>
          <p className="mt-1 text-sm text-neutral-500">
            Photos and videos recorded in the app, grouped by order. A brown ✓ means the
            recording passed its rule and counts — for example, a shipping order cannot be
            confirmed delivered until your unboxing video is verified.
          </p>
        </div>
        <Link to="/dashboard">
          <GhostButton type="button">My orders</GhostButton>
        </Link>
      </div>

      {loading ? (
        <p className="mt-6 text-sm text-neutral-500">Loading your evidence…</p>
      ) : error ? (
        <div className="mt-6 space-y-3">
          <p className="text-sm text-red-600">{error}</p>
          <GhostButton onClick={load}>Try again</GhostButton>
        </div>
      ) : (
        <div className="mt-6 space-y-6">
          {evidence.length === 0 ? (
            <EmptyState
              title="No evidence yet"
              body="Nothing recorded yet. Open an order below and record your first video or photo in the app — packing videos are 15–30 seconds, unboxing videos no longer than 60 seconds, and dispute evidence 10–20 seconds."
            />
          ) : null}

          {orders.length === 0 ? (
            <EmptyState
              title="No orders yet"
              body="Evidence is recorded per order. Once you buy or sell something, it will show up here."
              action={
                <Link to="/">
                  <PrimaryButton type="button">Browse items</PrimaryButton>
                </Link>
              }
            />
          ) : (
            <>
              {orders.map((order) => {
                const items = byOrder[order.id] || [];
                const isBuyer = order.buyer_id === user.id;
                return (
                  <section
                    key={order.id}
                    className="rounded-2xl border border-neutral-200 bg-white p-4 dark:border-neutral-800 dark:bg-neutral-950"
                  >
                  <div className="flex items-start justify-between gap-3">
                    <div>
                      <h2 className="font-semibold">{titles[order.listing_id] || "Item"}</h2>
                      <p className="text-xs text-neutral-500">
                        {order.code} · {isBuyer ? "You bought this" : "You sold this"} ·{" "}
                        {order.delivery_method === "shipping" ? "Shipping" : "Meet in person"} ·{" "}
                        {order.status}
                      </p>
                    </div>
                    <Link
                      to={`/order/${order.id}`}
                      className="shrink-0 text-xs font-semibold text-brown-dark underline"
                    >
                      View order
                    </Link>
                  </div>

                  {items.length === 0 ? (
                    <p className="mt-3 text-sm text-neutral-500">
                      No evidence for this order yet.
                    </p>
                  ) : (
                    <ul className="mt-3 space-y-2">
                      {items.map((item) => (
                        <EvidenceItem key={item.id} item={item} onDeleted={handleDeleted} locked={Boolean(order.frozen || order.return_status === "opened" || lockedOrderIds.has(order.id))} />
                      ))}
                    </ul>
                  )}

                  {/* Night deep check 2026-12-02: a released order
                      showed the upload box too — every upload then
                      failed with "This order is finished". */}
                  {["cancelled", "refunded", "released"].includes(order.status) ? (
                    <p className="mt-3 text-sm text-neutral-500">
                      This order is {order.status} — no more evidence is needed for it.
                    </p>
                  ) : (
                    <div className="mt-3">
                      <UploadBox
                        order={order}
                        defaultKind={isBuyer ? "unboxing" : "packing"}
                        isBuyer={isBuyer}
                        onUploaded={load}
                      />
                    </div>
                  )}
                </section>
              );
            })}
            {/* Morning deep check 2026-12-01 (m32): recordings whose
                order is past the loaded orders page (see
                orphanEvidence above) — shown here with a link to
                their order instead of never rendering. */}
            {orphanEvidence.length > 0 && (
              <section className="rounded-2xl border border-neutral-200 bg-white p-4 dark:border-neutral-800 dark:bg-neutral-950">
                <h2 className="font-semibold">Evidence for other orders</h2>
                <p className="mt-1 text-xs text-neutral-500">
                  These recordings belong to older orders not shown above — load more
                  orders below to see them grouped with their order.
                </p>
                <ul className="mt-3 space-y-2">
                  {orphanEvidence.map((item) => (
                    <EvidenceItem key={item.id} item={item} onDeleted={handleDeleted} showOrderLink locked={lockedOrderIds.has(item.order_id) || lockCheckFailed} />
                  ))}
                </ul>
              </section>
            )}
            {/* Morning deep check 2026-12-07: the button used to
                show whenever a "more" flag was set, but
                loadMoreOrders skips a page whose list is empty —
                so after deleting every visible recording while
                more evidence waited, the button did nothing when
                tapped. Only offer it for a list that has rows to
                page from. Night deep check 2026-12-07: the
                evidence side no longer needs visible rows —
                loadMoreOrders now pages from a cursor ref that
                deletion never clears, so the button stays while
                more evidence waits even when the list is empty. */}
            {(hasMoreOrders && orders.length > 0) || hasMoreEvidence ? (
              <div className="pt-1 text-center">
                {hasMoreOrders ? (
                  <p className="text-xs text-neutral-500">Showing the first {orders.length} orders.</p>
                ) : (
                  <p className="text-xs text-neutral-500">Showing the first {evidence.length} recordings.</p>
                )}
                <GhostButton onClick={loadMoreOrders} disabled={loadingMoreOrders}>
                  {loadingMoreOrders ? "Loading…" : "Load more"}
                </GhostButton>
              </div>
            ) : null}
          </>
          )}
        </div>
      )}

      <p className="mt-8 text-center text-xs text-neutral-500">
        Questions about evidence? Email pulsemarketsupport@gmail.com
      </p>
    </div>
  );
}
