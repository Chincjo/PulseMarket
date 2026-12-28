// Milestone 42 (B2) — new-user grace period: no SERVICE fee for a
// new user's first days. Richard's decision, 2026-12-06: a new user
// picks one of three boxes — 2 days free, 3 days free, or 1 week
// free but only after placing AND PAYING FOR an order over ₦15,000
// (the threshold is shown converted into the user's own currency).
// After the grace period the foreign service fee is floored at the
// flat fee, like naira (see fees.js). The secure fee (the payment
// cost) still applies during grace — only the service fee is waived.
//
// TWO 24-HOUR CLOCKS (Richard, 2026-12-06):
// (a) OFFER CLOCK — 24h from when the picker FIRST APPEARS to a
//     new user. First appearance is recorded in grace_offers
//     (offered_at, server clock). Closing the picker shrinks it
//     to a small ball in the corner with a LIVE countdown to the
//     end of the 24h; after that the ball is removed and the
//     offer is gone — a pick after 24h is refused by the §3
//     trigger. The ball is a display; the server trigger is the
//     authority (a stale tab that still shows the picker gets a
//     plain "offer ended" error on save, not a free pass).
// (b) WEEK-BOX USE CLOCK — 24h from the PICK (chosen_at). The
//     user has 24h to place AND pay for the qualifying order; a
//     payment after that finds no live pick and the pick is dead
//     (the row stays, choice spent, no free days). The 2/3-day
//     boxes are unaffected — their window starts at the pick.
// The week window starts when the qualifying order is PAID FOR
// (status becomes 'paid' — markPaid in the app, the buyer
// confirming the transfer; held payments only, cash orders never
// reach 'paid'). The qualifying order itself pays the normal fee
// (its fee check ran at insert, with the window still unstarted);
// the next order gets the waiver.
//
// Design (documented choices):
// - One choice per user, ever, stored in the `grace_periods`
//   table (the server row is the source of truth; the server
//   trigger enforces the waiver). The choice is final — no
//   changing boxes, no second grace period.
// - The window starts when the user PICKS, not at signup: a
//   2/3-day box starts at chosen_at (set by the server trigger,
//   so no client-clock dependence). The week box starts when the
//   first qualifying order is PAID FOR (server trigger on the
//   step into 'paid'); that qualifying order itself pays the
//   normal fee, and the next order gets the waiver.
// - A qualifying order is the buyer's first order whose ITEM
//   PRICE (not the total paid) is worth >= ₦15,000 at the rate
//   table, paid for through the app. Cancelling it afterwards
//   does not revoke the week.
// - The fee code (fees.js) reads the window synchronously from a
//   module cache kept here. The cache is only ever a copy of the
//   server row, refreshed on sign-in, navigation and focus
//   (App.jsx). If the cache is stale the server trigger is still
//   the authority: it refuses an order whose fee does not match
//   the real grace state, so a stale cache can only ever refuse
//   an order (fail closed), never charge the wrong fee.
// - The picker writes (user_id, box) only; the server trigger
//   fills chosen_at / starts_at / ends_at, and the app re-reads
//   the row (the insert's .select() returns the post-trigger
//   values). If the table does not exist yet (M42 SQL not run)
//   every read/write here fails soft — null / false — and the
//   app behaves exactly as before grace existed.
// - The offer clock lives in `grace_offers` (one row per user,
//   offered_at set by the server on first appearance). The app
//   records first appearance with an idempotent upsert; the §3
//   trigger refuses a pick whose offer is older than 24h. A
//   determined caller could insert a fresh offer row first —
//   the 24h offer clock is a guardrail for the normal flow,
//   not a vault (the gain is a few days of waived service fee).
import { supabase } from "./supabase";
import { countryByName, ngnRateFor } from "./data";

// The three boxes. `days` is the window length once it starts;
// `minOrderNgn` is the qualifying-order threshold for the week
// box, in naira (the server checks the same ₦15,000). These ids
// must match the `box` check constraint on grace_periods.
export const GRACE_BOXES = [
  {
    id: "2days",
    days: 2,
    title: "2 days free",
    blurb: "No service fee for 2 days, starting now.",
  },
  {
    id: "3days",
    days: 3,
    title: "3 days free",
    blurb: "No service fee for 3 days, starting now.",
  },
  {
    id: "week",
    days: 7,
    title: "1 week free",
    blurb: "Place an order over the amount below and get its money confirmed held within 7 days — your 7 fee-free days start when the team confirms that order's money is held. That order pays the normal fee.",
    minOrderNgn: 15000,
  },
];

// The qualifying-order threshold, in naira. The server trigger
// (M42 §4) checks the same ₦15,000 on the order's item price.
export const GRACE_MIN_ORDER_NGN = 15000;

// The ₦15,000 threshold converted into a currency, rounded UP so
// the amount shown always qualifies (e.g. $11 at the ₦1,450 rate:
// $10 would be ₦14,500 and would NOT qualify). The server checks
// the naira value directly, so the display can never promise a
// qualifying amount that the server refuses.
export function graceThresholdFor(currency) {
  const R = ngnRateFor(currency);
  return Math.max(1, Math.ceil(GRACE_MIN_ORDER_NGN / R));
}

// The user's currency for the picker: students are Nigerian
// (verification.country is null for them); ordinary users carry
// a country name, mapped through the country table. Fallback NGN.
export function graceCurrencyFor(verification) {
  const row = verification?.country ? countryByName(verification.country) : null;
  return row?.currency || "NGN";
}

// --- Module cache: the server row, copied for synchronous reads.
// The fee code cannot await a fetch in the middle of a checkout
// total, so it reads this cache. App.jsx refreshes it on sign-in,
// navigation and focus; the picker sets it when a box is picked.
let cachedRow = null;
let cachedForUserId = null; // 2026-12-13: cache belongs to one user only

export function setGraceCache(row, userId) {
  cachedRow = row || null;
  cachedForUserId = userId || row?.user_id || null;
}

export function getGraceCache() {
  return cachedRow;
}

export function clearGraceCache() {
  cachedRow = null;
  cachedForUserId = null;
  refreshGen++; // 2026-12-15: a slow refresh must not reinstall after sign-out
}

// Offer clock is 24 hours; week-box activation is 7 days (M80).
// kept as two names so the code says which clock it means.
export const GRACE_OFFER_MS = 24 * 60 * 60 * 1000;
export const GRACE_WEEK_USE_MS = 7 * 24 * 60 * 60 * 1000; // M80 server window

// --- Offer cache: the grace_offers row (when the picker first
// appeared). The ball countdown reads this; the picker reads it
// to know whether the offer is still live. Same fail-soft rule
// as the grace cache: a failed refresh leaves the last good copy.
let cachedOfferRow = null;
let offerGen = 0;
let cachedOfferForUserId = null;

export function setGraceOfferCache(row, userId) {
  cachedOfferRow = row || null;
  cachedOfferForUserId = userId || row?.user_id || null;
}

export function getGraceOfferCache(userId) {
  // Morning deep check 2026-12-14: never hand one signer's offer
  // clock to the next signer on a shared phone.
  if (userId && cachedOfferForUserId && userId !== cachedOfferForUserId) return null;
  return cachedOfferRow;
}

export function clearGraceOfferCache() {
  cachedOfferRow = null;
  cachedOfferForUserId = null;
  offerGen++; // 2026-12-15: same guard for the offer cache
}

// The offer clock: 24h from first appearance (offered_at, server
// clock). Null when the offer was never recorded — callers must
// treat that as "not yet known", never as "expired".
export function graceOfferExpiresAtMs(offerRow) {
  if (!offerRow?.offered_at) return null;
  const t = new Date(offerRow.offered_at).getTime();
  return Number.isFinite(t) ? t + GRACE_OFFER_MS : null;
}

// True only when an offer row exists and its 24h have not passed.
// A missing row is NOT live — Home treats "no row yet" as first
// appearance and records it, it never treats it as live on its own.
export function isGraceOfferLive(offerRow, nowMs = Date.now()) {
  const end = graceOfferExpiresAtMs(offerRow);
  return end !== null && nowMs < end;
}

// Milliseconds left on the offer clock, or null when there is no
// offer row to count down from (the ball never renders then).
export function graceOfferRemainingMs(offerRow, nowMs = Date.now()) {
  const end = graceOfferExpiresAtMs(offerRow);
  if (end === null) return null;
  return Math.max(0, end - nowMs);
}

// The week-box use clock: 7 days from the pick (chosen_at). True
// while a week-box pick is still usable — no window yet and the
// 7 days have not passed. The server trigger is the authority (it
// activates when money is held within 7 days of the pick); this is the
// display-side mirror so the app can say the pick is dead.
export function graceWeekDeadlineMs(row) {
  if (!row || row.box !== "week" || !row.chosen_at) return null;
  const t = new Date(row.chosen_at).getTime();
  return Number.isFinite(t) ? t + GRACE_WEEK_USE_MS : null;
}

export function isWeekPickAlive(row, nowMs = Date.now()) {
  if (!row || row.box !== "week" || row.starts_at) return false;
  const end = graceWeekDeadlineMs(row);
  if (end === null) return false;
  return nowMs < end;
}

// Checked read of the offer row, same pattern as the grace row:
// { row, failed } — a failed read is NOT "no row".
export async function fetchGraceOfferRowChecked(userId) {
  if (!supabase || !userId) return { row: null, failed: !supabase };
  try {
    const { data, error } = await supabase
      .from("grace_offers")
      .select("user_id, offered_at")
      .eq("user_id", userId)
      .maybeSingle();
    if (error) return { row: null, failed: true };
    return { row: data || null, failed: false };
  } catch {
    return { row: null, failed: true };
  }
}

export async function fetchGraceOfferRow(userId) {
  const checked = await fetchGraceOfferRowChecked(userId);
  return checked.failed ? null : checked.row;
}

export async function refreshGraceOfferCache(userId) {
  if (!userId) return null;
  if (cachedOfferForUserId && cachedOfferForUserId !== userId) clearGraceOfferCache();
  const gen = ++offerGen;
  const checked = await fetchGraceOfferRowChecked(userId);
  if (gen !== offerGen) return getGraceOfferCache(userId);
  if (checked.failed) return getGraceOfferCache(userId);
  setGraceOfferCache(checked.row, userId);
  return checked.row;
}

// Record first appearance: insert the offer row (the server clock
// sets offered_at). Idempotent — a second call is a no-op
// (ignoreDuplicates) and the row is re-read, so the returned row
// always carries the server timestamp. Returns { row } or
// { error }. Callers treat an error as soft: the picker still
// shows (first appearance) and the pick save retries the ensure
// before inserting the grace row.
export async function ensureGraceOffer(userId) {
  if (!supabase || !userId) return { error: "Could not record the offer." };
  try {
    const { error: upsertError } = await supabase
      .from("grace_offers")
      .upsert({ user_id: userId }, { onConflict: "user_id", ignoreDuplicates: true });
    if (upsertError) return { error: "Could not record the offer." };
    const row = await fetchGraceOfferRow(userId);
    if (!row) return { error: "Could not record the offer." };
    setGraceOfferCache(row);
    return { row };
  } catch {
    return { error: "Could not record the offer." };
  }
}

// --- Picker minimised state: closing the picker shrinks it to a
// ball. The flag lives in localStorage (per user, survives reloads
// and navigation) and changes are broadcast to every mounted
// component (Home and the global ball in App.jsx), so tapping the
// ball re-opens the picker wherever the user is.
const pickerClosedListeners = new Set();

export function onGracePickerClosedChange(fn) {
  pickerClosedListeners.add(fn);
  return () => pickerClosedListeners.delete(fn);
}

function gracePickerClosedKey(userId) {
  return `gracePickerClosed:${userId}`;
}

export function isGracePickerClosed(userId) {
  if (!userId) return false;
  try {
    return localStorage.getItem(gracePickerClosedKey(userId)) === "1";
  } catch {
    return false;
  }
}

export function setGracePickerClosed(userId, closed) {
  if (!userId) return;
  try {
    localStorage.setItem(gracePickerClosedKey(userId), closed ? "1" : "0");
  } catch {
    // A storage failure only loses the minimised state — the
    // picker shows full again next visit. Never fatal.
  }
  pickerClosedListeners.forEach((fn) => {
    try {
      fn(userId, closed);
    } catch {
      // One broken listener must not break the others.
    }
  });
}

// True while the grace window is open: the row exists, the window
// has started, and now is before it ends. Pure — also used by the
// SQL-side reasoning in tests, and mirrored by pm_grace_active().
export function isGraceActive(row, nowMs = Date.now()) {
  if (!row || !row.starts_at || !row.ends_at) return false;
  const start = new Date(row.starts_at).getTime();
  const end = new Date(row.ends_at).getTime();
  if (!Number.isFinite(start) || !Number.isFinite(end)) return false;
  return start <= nowMs && nowMs < end;
}

// The synchronous read fees.js uses. False when there is no row,
// no window yet (week box before the qualifying order), or the
// window has ended.
export function graceFeeWaived() {
  if (!cachedForUserId || (cachedRow && cachedRow.user_id !== cachedForUserId)) return false; // null owner = fail closed
  return isGraceActive(cachedRow);
}

// Checked read, following the app's fetchVerificationRowChecked
// pattern: { row, failed } — a failed read is NOT "no row".
export async function fetchGraceRowChecked(userId) {
  if (!supabase || !userId) return { row: null, failed: !supabase };
  try {
    const { data, error } = await supabase
      .from("grace_periods")
      .select("user_id, box, chosen_at, starts_at, ends_at, qualifying_order_id")
      .eq("user_id", userId)
      .maybeSingle();
    if (error) return { row: null, failed: true };
    return { row: data || null, failed: false };
  } catch {
    return { row: null, failed: true };
  }
}

// Convenience read for the App loader: null on failure (the loader
// then keeps the last good cache instead of clearing it).
export async function fetchGraceRow(userId) {
  const checked = await fetchGraceRowChecked(userId);
  return checked.failed ? null : checked.row;
}

// Refresh the module cache from the server row. Returns the row
// (or null). Never throws; a failed refresh leaves the cache as
// it was, so a network blip cannot invent or erase a grace
// window mid-session.
let refreshGen = 0;
export async function refreshGraceCache(userId) {
  if (!userId) return null;
  if (cachedForUserId && cachedForUserId !== userId) clearGraceCache();
  const gen = ++refreshGen;
  const checked = await fetchGraceRowChecked(userId);
  // Night check 2026-12-14: a slow refresh for the previous signer
  // must not reinstall their row after a newer refresh ran.
  if (gen !== refreshGen) return cachedForUserId === userId ? cachedRow : null;
  if (checked.failed) return cachedForUserId === userId ? cachedRow : null;
  setGraceCache(checked.row, userId);
  return checked.row;
}

// Save the user's box pick. Inserts (user_id, box) only — the
// server trigger fills chosen_at / starts_at / ends_at, and the
// .select() returns the post-trigger row, which becomes the new
// cache. Returns { row } on success or { error } on failure
// (the picker shows the error and lets the user retry). A
// duplicate pick (row already exists) fails on the primary key
// and is reported as an error, not silently swallowed. A pick
// after the 24h offer window is refused by the §3 trigger —
// that error is surfaced plainly ("the offer has ended"),
// never as a connection problem.
export async function saveGraceChoice(userId, boxId) {
  if (!supabase || !userId || !GRACE_BOXES.some((b) => b.id === boxId)) {
    return { error: "Could not save your pick." };
  }
  // The §3 trigger refuses a pick with no live offer row, so make
  // sure the offer row exists first (first appearance records it;
  // this is the retry if that write failed). If it cannot be
  // recorded, report the error and let the user retry — the grace
  // insert would be refused anyway.
  const offer = await ensureGraceOffer(userId);
  if (offer.error || !offer.row) {
    return { error: "Could not save your pick — check your connection and try again." };
  }
  try {
    const { data, error } = await supabase
      .from("grace_periods")
      .insert({ user_id: userId, box: boxId })
      .select("user_id, box, chosen_at, starts_at, ends_at, qualifying_order_id")
      .single();
    if (error || !data) {
      if (String(error?.message || "").includes("grace offer has ended")) {
        return { error: "Sorry — the free-days offer ended after 24 hours. The picker is gone now." };
      }
      // Night deep check 2026-12-07: a double-tap (or two devices
      // at once) both pass the pick guard and the second insert
      // hits the user_id primary key (23505) — the pick itself
      // succeeded, so re-read the row and report success instead
      // of a failure that blocks every retry on an irreversible
      // one-pick-ever choice.
      if (error?.code === "23505") {
        const fresh = await fetchGraceRow(userId);
        if (fresh) {
          setGraceCache(fresh);
          return { row: fresh };
        }
      }
      return { error: "Could not save your pick — check your connection and try again." };
    }
    setGraceCache(data);
    return { row: data };
  } catch {
    return { error: "Could not save your pick — check your connection and try again." };
  }
}
