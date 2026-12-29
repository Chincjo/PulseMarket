// Milestone 42 (B2) — the new-user grace picker: three boxes.
// Richard's design, 2026-12-06: a new user picks one box —
// 2 days free, 3 days free, or 1 week free but only after placing
// AND PAYING FOR an order over ₦15,000 (shown converted into the
// user's own currency) within 7 days of the pick — the week
// starts when that order is paid for. The pick is one per user,
// ever, and the choice is final.
//
// The picker HAS a close button (Richard, 2026-12-06): closing
// it shrinks it to a small ball in the corner (GraceBall below)
// with a LIVE 24-hour countdown — the OFFER clock, 24h from when
// the picker first appeared. After 24h the ball is removed and
// the offer is gone. The picker never blocks the app: closing it
// lets the user keep browsing, and the ball sits above the bottom
// nav. A failed save shows a plain error and lets the user tap
// again; the picker never pops when the grace table is missing
// (Home only mounts it after a successful "no row" read).
// The secure fee (the payment cost) still applies during the
// free days — only the service fee is waived.
import { useEffect, useRef, useState } from "react";
import {
  GRACE_BOXES,
  graceCurrencyFor,
  graceOfferRemainingMs,
  graceThresholdFor,
  saveGraceChoice,
} from "../lib/grace";
import { formatMoney } from "../lib/fees";

export default function GracePicker({ user, verification, onDone, onClose }) {
  const [savingId, setSavingId] = useState(null);
  const [error, setError] = useState("");
  const [picked, setPicked] = useState(null);
  // Night deep check 2026-12-07: `savingId` is state, so two
  // same-tick taps both passed the `savingId || picked` guard and
  // both called saveGraceChoice — the second insert hit the
  // user_id primary key and reported failure though the first
  // insert had succeeded, and every retry failed the same way on
  // an irreversible one-pick-ever choice. The ref is set
  // synchronously, so the second tap is refused at once.
  const savingRef = useRef(false);

  const currency = graceCurrencyFor(verification);
  const threshold = graceThresholdFor(currency);
  const thresholdLabel = formatMoney(threshold, currency);

  async function pick(box) {
    if (savingRef.current || savingId || picked) return;
    // 2026-12-15: one pick ever — an accidental tap was final.
    if (!window.confirm(`Pick "${box.title}"? You get one pick only — this cannot be changed.`)) return;
    savingRef.current = true;
    setError("");
    setSavingId(box.id);
    let saved;
    const savePromise = saveGraceChoice(user?.id, box.id);
    try {
      saved = await Promise.race([savePromise, new Promise((_, rej) => setTimeout(() => rej(new Error("Timed out")), 15000))]);
    } catch (err) {
      if (err?.message === "Timed out") {
        // One pick ever: keep the guard until the save settles so a
        // second box cannot race a pick that may already have landed.
        setError("This is taking longer than usual — your pick may still save. Wait a moment before tapping again.");
        savePromise.then((late) => {
          if (late?.row) { setError(""); setPicked(GRACE_BOXES.find((b) => b.id === late.row.box) || box); }
          else setError("Your pick did not save — check your connection and try again.");
        }).catch(() => setError("Your pick did not save — check your connection and try again."))
          .finally(() => { setSavingId(null); savingRef.current = false; });
        return;
      }
      saved = { error: "Could not save your pick — check your connection and try again." };
    }
    setSavingId(null); savingRef.current = false;
    if (saved.error || !saved.row) {
      setError(saved.error || "Could not save your pick — check your connection and try again.");
      return;
    }
    // The saved row is the truth: if a second device picked at the
    // same moment, the row holds the winning box, not this tap.
    setPicked(GRACE_BOXES.find((b) => b.id === saved.row.box) || box);
  }

  return (
    <div className="fixed inset-0 z-50 flex items-end justify-center bg-black/60 p-4 sm:items-center">
      <div className="relative w-full max-w-md rounded-2xl border border-neutral-200 bg-white p-5 dark:border-neutral-800 dark:bg-[#0F172A]">
        {picked ? (
          <>
            <button
              type="button"
              onClick={onDone}
              aria-label="Close"
              className="absolute right-3 top-3 flex h-8 w-8 items-center justify-center rounded-full text-lg leading-none text-neutral-500 hover:bg-neutral-100 dark:hover:bg-neutral-800"
            >
              ×
            </button>
            <h2 className="text-lg font-bold">You picked {picked.title}.</h2>
            <p className="mt-2 text-sm text-neutral-500">
              {picked.id === "week"
                ? `You have 7 days to place an order of ${thresholdLabel} or more and get its money confirmed held — your 7 free days start then. That order pays the normal fee.`
                : `Your ${picked.days} free days start now — no service fee until they end — held orders cost the item price plus shipping only.`}
            </p>
            <button
              onClick={onDone}
              className="mt-4 w-full rounded-full bg-brown px-5 py-2.5 text-sm font-semibold text-white"
            >
              Got it
            </button>
          </>
        ) : (
          <>
            <button
              type="button"
              onClick={onClose} // night 2026-12-28: timeout must not trap modal
              aria-label="Close — your offer keeps counting down"
              className="absolute right-3 top-3 flex h-8 w-8 items-center justify-center rounded-full text-lg leading-none text-neutral-500 hover:bg-neutral-100 dark:hover:bg-neutral-800"
            >
              ×
            </button>
            <h2 className="text-lg font-bold">Pick your free days</h2>
            <p className="mt-2 text-sm text-neutral-500">
              New here? Pick one box — no service fee while your free days last.
            </p>
            <div className="mt-4 space-y-3">
              {GRACE_BOXES.map((box) => (
                <button
                  key={box.id}
                  onClick={() => pick(box)}
                  disabled={savingId !== null}
                  className="w-full rounded-2xl border border-neutral-200 p-4 text-left hover:border-brown disabled:opacity-60 dark:border-neutral-800"
                >
                  <p className="text-base font-bold">{box.title}</p>
                  <p className="mt-1 text-sm text-neutral-500">
                    {box.id === "week"
                      ? `Place an order of ${thresholdLabel} or more and get its money confirmed held within 7 days of picking this box — your 7 fee-free days start then. That order pays the normal fee.`
                      : box.blurb}
                  </p>
                  {savingId === box.id && (
                    <p className="mt-1 text-sm text-neutral-500">Saving…</p>
                  )}
                </button>
              ))}
            </div>
            {error && (
              <p className="mt-3 text-sm font-semibold text-red-600 dark:text-red-400">{error}</p>
            )}
          </>
        )}
      </div>
    </div>
  );
}

// The minimised picker: a small ball in the corner with a LIVE
// 24-hour countdown (the offer clock — 24h from when the picker
// first appeared). Tapping it re-opens the picker. It sits above
// the bottom nav (bottom-24). It is hidden on /sell (App.jsx) —
// it used to cover the Sell Publish button. When the countdown
// reaches zero it removes itself; the offer is over. The countdown
// is a display only: the server trigger is the authority on whether
// a pick is still allowed.
export function GraceBall({ offerRow, onOpen }) {
  const [nowMs, setNowMs] = useState(() => Date.now());
  const remaining = graceOfferRemainingMs(offerRow, nowMs);
  useEffect(() => {
    const t = setInterval(() => setNowMs(Date.now()), 1000);
    return () => clearInterval(t);
  }, []);
  if (remaining === null || remaining <= 0) return null;
  const s = Math.floor(remaining / 1000);
  const hh = String(Math.floor(s / 3600)).padStart(2, "0");
  const mm = String(Math.floor((s % 3600) / 60)).padStart(2, "0");
  const ss = String(s % 60).padStart(2, "0");
  return (
    <button
      type="button"
      onClick={onOpen}
      aria-label="Your free-days offer — tap to pick a box"
      title="Your free-days offer — tap to pick a box"
      className="fixed bottom-24 right-4 z-40 flex h-[58px] w-[58px] flex-col items-center justify-center rounded-full bg-brown text-white shadow-lg"
    >
      <span className="text-[11px] font-bold leading-none">
        {hh}:{mm}:{ss}
      </span>
      <span className="mt-1 text-[9px] leading-none opacity-80">free days</span>
    </button>
  );
}
