// Listing life, boost and paid plans (Richard, 2026-12-13).
// Free listings live 30 days, then expire (hidden from feeds;
// owner renews free for 30 more days). Boost is a flat ₦500 for
// 7 days (existing purchase_boost queue, team confirms payment).
// Paid plans = posting help + longer listing life + included
// boosts (1 per month). No automatic payment: the seller pays by
// hand into the PulseMarket account (manual Moniepoint bridge),
// the team activates in /admin. Before milestone-60.sql runs,
// reads fail soft and writes say "not switched on yet".
import { supabase } from "./supabase";
import { isOwnerEmail } from "./payments";

export const FREE_LISTING_DAYS = 30;
export const BOOST_PRICE = 500;
export const BOOST_DAYS = 7;

export const PLANS = [
  { months: 2, amount: 1500, label: "2 months" },
  { months: 4, amount: 2500, label: "4 months" },
  { months: 6, amount: 3500, label: "6 months" },
  { months: 8, amount: 4500, label: "8 months" },
  { months: 12, amount: 6000, label: "1 year" },
];

const notOn = (err) =>
  /relation .* does not exist|Could not find the table|column .* does not exist|schema cache|Could not find the function|function .* does not exist/i
    .test(err?.message || "") || err?.code === "PGRST202" || err?.code === "42883";

const NOT_ON = "Plans & renewals are not switched on yet — the team is setting them up. Try again soon.";

// A listing expires when its expires_at passes. Rows from before
// milestone-60 have no expires_at: never treat those as expired
// in the app (the SQL backfills them with a fresh 30 days).
export function isListingExpired(listing, nowMs = Date.now()) {
  if (!listing?.expires_at || listing.status !== "active") return false;
  return new Date(listing.expires_at).getTime() <= nowMs;
}

export function listingDaysLeft(listing, nowMs = Date.now()) {
  if (!listing?.expires_at) return null;
  return Math.ceil((new Date(listing.expires_at).getTime() - nowMs) / 86400000);
}

// Owner countdown: "12 days 4 hours left", "3 hours 20 mins
// left", "Expired". Null when the listing has no expiry yet.
export function expiryCountdown(listing, nowMs = Date.now()) {
  if (!listing?.expires_at || listing.status !== "active") return null;
  const ms = new Date(listing.expires_at).getTime() - nowMs;
  if (ms <= 0) return "Expired";
  const mins = Math.floor(ms / 60000);
  const days = Math.floor(mins / 1440);
  const hours = Math.floor((mins % 1440) / 60);
  if (days >= 1) return `${days} day${days === 1 ? "" : "s"} ${hours} hour${hours === 1 ? "" : "s"} left`;
  if (hours >= 1) return `${hours} hour${hours === 1 ? "" : "s"} ${mins % 60} mins left`;
  return `${Math.max(1, mins)} mins left`;
}

// Expiry warnings at 7 / 3 / 1 days before expiry: the RPC
// writes the in-app notification and queues an email for the
// team to send (no server email service exists in this repo).
// Once per threshold per expiry cycle — unique in the DB, so
// calling this on every sign-in/hour cannot spam. Fail soft.
export const EXPIRY_WARNING_DAYS = [7, 3, 1];
export async function sweepExpiryWarnings() {
  if (!supabase) return 0;
  try {
    const { data, error } = await supabase.rpc("sweep_listing_expiry_warnings");
    if (error) return 0;
    return Number(data) || 0;
  } catch { return 0; }
}

// /admin: queued expiry-warning emails for the team to send by
// hand (Gmail), then mark sent. No automatic email exists.
export async function fetchExpiryEmailQueue() {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const { data, error } = await supabase
    .from("listing_expiry_warnings").select("*")
    .eq("email_status", "queued")
    .order("created_at", { ascending: true }).limit(100);
  if (error) throw new Error(notOn(error)
    ? "Expiry warnings are not switched on yet — milestone-60 has not run."
    : error.message || "Could not load expiry emails.");
  return data || [];
}

export async function markExpiryEmailSent(id) {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const { error } = await supabase.rpc("mark_expiry_email_sent", { p_id: id });
  if (error) throw new Error(error.message || "Could not mark that email sent.");
  return true;
}

// 2026-12-15: newest-first find(active) picked a stacked FUTURE
// plan and hid the current plan's boosts. Current = started,
// unexpired, earliest expiry (same pick as the M72 RPC).
export function currentPlan(rows) {
  const now = Date.now();
  // 2026-12-29: a null starts_at/expires_at is NOT current
  // (mirror the server) — it used to read as started/never-ending.
  return (rows || []).filter((p) => p.status === "active"
    && p.starts_at && new Date(p.starts_at).getTime() <= now
    && p.expires_at && new Date(p.expires_at).getTime() > now)
    .sort((a, b) => new Date(a.expires_at || 0) - new Date(b.expires_at || 0))[0] || null;
}

export function planBoostsLeft(plan) {
  if (!plan || plan.status !== "active") return 0;
  if (!plan.starts_at || !plan.expires_at) return 0; // 2026-12-29: null dates = no boosts (mirror server)
  const now = Date.now();
  const starts = new Date(plan.starts_at).getTime();
  if (starts > now) return 0; // stacked plan not started yet (M72)
  if (new Date(plan.expires_at).getTime() <= now) return 0;
  // M72: 1 included boost per month, not a lump pool — mirror the RPC
  // so the UI never promises a boost the server will refuse.
  const unlocked = Math.min(plan.boosts_total || 0,
    Math.floor((now - starts) / (30.44 * 86400000)) + 1);
  return Math.max(0, unlocked - (plan.boosts_used || 0));
}

async function requireOwner() {
  const { data } = await supabase.auth.getUser();
  if (!isOwnerEmail(data?.user?.email)) {
    throw new Error("Only the PulseMarket team can do that.");
  }
}

// The seller's plans, newest first (active, pending and past).
export async function fetchMyPlans(userId) {
  if (!supabase || !userId) return { rows: [], notOn: false };
  const { data, error } = await supabase
    .from("seller_plans").select("*")
    .eq("user_id", userId)
    .order("created_at", { ascending: false }).limit(100); // 2026-12-19 night: 20 buried a live plan under cancelled rows
  if (error) return { rows: [], notOn: notOn(error), error: error.message };
  return { rows: data || [], notOn: false };
}

// 2027-01-02: client-side idempotency — one in-flight request at
// a time. A caller that timed out and retries joins the same RPC
// instead of sending a second plan request.
let planRequestInFlight = null; // { months, promise }
export async function requestPlan(months) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!PLANS.some((p) => p.months === months)) throw new Error("Choose a plan.");
  if (planRequestInFlight) {
    if (planRequestInFlight.months === months) return planRequestInFlight.promise;
    throw new Error("A plan request is already being sent — wait for it to finish before choosing again.");
  }
  const promise = (async () => {
    const { error } = await supabase.rpc("request_seller_plan", { p_months: months });
    if (error) throw new Error(notOn(error) ? NOT_ON : error.message || "Could not request that plan.");
    return true;
  })();
  planRequestInFlight = { months, promise };
  try { return await promise; }
  finally { if (planRequestInFlight?.promise === promise) planRequestInFlight = null; }
}

// Free renew: +30 days, only when expired or within 7 days of
// expiry (server rule — renewing early cannot stack years).
export async function renewListing(listingId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await supabase.rpc("renew_listing", { p_listing_id: listingId });
  if (error) throw new Error(notOn(error) ? NOT_ON : error.message || "Could not renew this listing.");
  return data; // new expires_at
}

// Use one included plan boost on a listing (7 days, top of feed).
export async function redeemPlanBoost(listingId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("redeem_plan_boost", { p_listing_id: listingId });
  if (error) throw new Error(notOn(error) ? NOT_ON : error.message || "Could not use a plan boost.");
  return true;
}

// /admin queue: plan requests waiting for payment confirmation.
export async function fetchPlanRequests() {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const { data, error } = await supabase
    .from("seller_plans").select("*")
    .eq("status", "pending_payment")
    .order("created_at", { ascending: true }).limit(100);
  if (error) throw new Error(notOn(error)
    ? "Plans are not switched on yet — milestone-60 has not run."
    : error.message || "Could not load plan requests.");
  return data || [];
}

export async function activatePlan(requestId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const { error } = await supabase.rpc("activate_seller_plan", { p_request_id: requestId });
  if (error) throw new Error(notOn(error)
    ? "Plans are not switched on yet — milestone-60 has not run."
    : error.message || "Could not activate that plan.");
  return true;
}

export async function cancelPlanRequest(requestId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const { error } = await supabase.rpc("cancel_seller_plan", { p_request_id: requestId });
  if (error) throw new Error(error.message || "Could not cancel that plan request.");
  return true;
}

// Cancel my own pending plan request (M72) — before this a
// mistaken request blocked new ones until the team cancelled it.
export async function cancelOwnBoostRequest(listingId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("cancel_own_boost_request", { p_listing_id: listingId });
  if (error) throw new Error(notOn(error) ? "Cancelling a boost request is not switched on yet — message PulseMarket support." : error.message || "Could not cancel that boost request.");
  return true;
}

// 2027-01-01: which of the seller's listings actually have a
// pending boost request, so Dashboard only shows "Cancel pending
// boost" where one exists. failed=true hides the button.
export async function fetchMyPendingBoostListingIds(userId) {
  if (!supabase || !userId) return { ids: [], failed: true };
  const { data, error } = await supabase
    .from("boost_purchases")
    .select("listing_id")
    .eq("seller_id", userId)
    .eq("status", "pending_payment")
    .limit(1000);
  if (error) return { ids: [], failed: true };
  return { ids: [...new Set((data || []).map((r) => r.listing_id).filter(Boolean))], failed: false };
}

export async function cancelOwnPlanRequest() {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("cancel_own_plan_request");
  if (error) throw new Error(notOn(error) ? "Cancelling a plan request is not switched on yet — message PulseMarket support and the team will cancel it for you." : error.message || "Could not cancel that plan request.");
  return true;
}
