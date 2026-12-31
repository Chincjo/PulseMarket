// Swap section (Richard, 2026-12-13) — a swap item is a normal
// listing with listing_type 'swap' (milestone-59.sql), so Buy,
// checkout, chat and the money hold work on it unchanged. Offers
// live in swap_offers. No money moves here: accepting an offer
// only marks it accepted — how both items ship is still to be
// designed with Richard, so nothing here invents that flow.
// Before milestone-59.sql runs, every call below fails soft:
// reads return [] / failed, writes throw a plain "not switched
// on yet" message. Sell is untouched either way.
import { supabase } from "./supabase";
import { ngnRateFor } from "./data";
import { SUGGEST_PRICE } from "./fees";
import { LISTING_PHOTOS_BUCKET, hasFakeTrustMark } from "./listings";
import { hasContactDetails } from "./contactGuard";
import { isListingExpired } from "./plans";
import { withTimeout } from "./email"; // 2026-12-30 swap calls had no ceiling

// Damage scale Richard asked for: value drops with dents and
// scratches. The seller picks the honest level; photos + video
// on the listing let the other side check it.
export const DAMAGE_LEVELS = [
  { value: "none", label: "No dents or scratches", factor: 1 },
  { value: "light", label: "Light scratches", factor: 0.9 },
  { value: "dents", label: "Dents / visible wear", factor: 0.75 },
  { value: "heavy", label: "Heavy damage", factor: 0.55 },
];

// Rough category starting points (NGN) when the seller does not
// know the new price. Estimates only — shown as an estimate.
const CATEGORY_BASE_NGN = {
  "Phones & gadgets": 80000, Electronics: 60000, Fashion: 8000,
  "Books & study": 5000, "Home & hostel": 15000, "Beauty & care": 5000,
  "Sports & fitness": 10000, "Food & snacks": 2000, Services: 10000,
  Tickets: 5000, Vehicles: 800000, Other: 10000,
};

// Transparent estimate: (new price, or category base) x condition
// share x damage factor. Returns 0 when there is nothing to go on.
export function estimateSwapValue({ newPrice, condition, category, damage, currency = "NGN" }) {
  const cond = SUGGEST_PRICE[condition];
  if (cond === undefined || !category) return 0;
  const dmg = DAMAGE_LEVELS.find((d) => d.value === damage)?.factor ?? 1;
  const rate = ngnRateFor(currency || "NGN");
  const cap = Math.max(1, Math.round(50000000 / rate));
  const raw = Number(newPrice);
  const base = Number.isFinite(raw) && raw > 0
    ? Math.min(raw, cap)
    : Math.round((CATEGORY_BASE_NGN[category] ?? 10000) / rate);
  return Math.min(cap, Math.max(0, Math.round(base * cond * dmg)));
}

// Richard: a price way above our estimate turns the box red and
// says "Overpriced". "Way above" = more than 1.5x the estimate.
export const OVERPRICED_RATIO = 1.5;
export function isOverpriced(price, estimate) {
  return estimate > 0 && Number(price) > estimate * OVERPRICED_RATIO;
}

// Market-based estimate (Richard, 2026-12-13): swap_estimate is
// only the formula rough guide. The OFFICIAL estimate is set by
// the team after checking real store prices (Back Market, Jumia,
// Konga, Slot…) against the photos/video condition, via /admin
// and the owner-only set_swap_estimate RPC (milestone-59 §5).
// Until then the listing is 'pending team estimate'.
export function officialSwapEstimate(listing) {
  return listing?.swap_estimate_status === "done" && listing?.swap_official_estimate > 0
    ? listing.swap_official_estimate : 0;
}
// What the Overpriced box compares against: official when set,
// else the rough guide (labelled as such in the UI).
export function swapEstimateFor(listing) {
  return officialSwapEstimate(listing) || listing?.swap_estimate || 0;
}

const notOn = (err) =>
  /relation .* does not exist|Could not find the (table|function)|column .* does not exist|schema cache/i.test(err?.message || "");

// Condition video: same public bucket + own-folder rule as listing
// photos, so the existing storage policies cover it.
export async function uploadSwapVideo(userId, file) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!file) return null;
  if (file.type && !file.type.startsWith("video/")) {
    throw new Error("That file is not a video — choose a video file.");
  }
  if (file.size > 50 * 1024 * 1024) {
    throw new Error("That video is too big — keep swap videos under 50MB.");
  }
  const ext = (file.name.split(".").pop() || "").toLowerCase().replace(/[^a-z0-9]/g, "");
  if (!["mp4", "mov", "webm"].includes(ext)) // bucket MIME list rejects m4v/3gp — refuse honestly here
    throw new Error("That file is not a video — choose an MP4, MOV or WebM video.");
  const path = `${userId}/swap-${Date.now()}.${ext}`;
  const { error } = await withTimeout(supabase.storage
    .from(LISTING_PHOTOS_BUCKET)
    .upload(path, file, { contentType: file.type?.startsWith("video/") ? file.type : `video/${ext === "mov" ? "quicktime" : ext}`, upsert: false }), 60000);
  if (error) throw error;
  return supabase.storage.from(LISTING_PHOTOS_BUCKET).getPublicUrl(path).data.publicUrl;
}

export async function fetchSwapListingsChecked(limit = 100) {
  if (!supabase) return { rows: [], failed: true };
  const { data, error } = await withTimeout(supabase
    .from("listings").select("*")
    .eq("status", "active").eq("listing_type", "swap")
    // 2026-12-19: expiry in the query — 100 expired-newest used to
    // starve the page while live items sat past the limit.
    .or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`)
    .order("created_at", { ascending: false })
    .limit(Math.max(1, Math.min(200, Number(limit) || 100))));
  if (error) return { rows: [], failed: true, notOn: notOn(error) };
  // Expired swap items leave the browse list too (30-day life).
  return { rows: (data || []).filter((l) => !isListingExpired(l)), failed: false };
}

// Fairness meter (Richard, 2026-12-13): compare the listed
// item's estimate with the offered item's estimate (+ any top-up
// money the offerer adds). Top-up = cash added on top of an item
// to balance unequal values, e.g. a ₦80k phone for a ₦100k phone
// + ₦20k top-up. Returns who is short and by how much.
export function swapFairness(listingEstimate, offerEstimate, topUp = 0) {
  const a = Number(listingEstimate) || 0;
  const b = (Number(offerEstimate) || 0) + (Number(topUp) || 0);
  if (!a || !b) return null;
  const diff = a - b; // >0: offer side is short
  return { listing: a, offer: b, diff, fair: Math.abs(diff) <= a * 0.05 };
}

// Offers expire 48h after they are sent (server stamps
// expires_at). No pg_cron: like auto-release, the app sweeps
// overdue pending offers it can see whenever they load; the DB
// guard only allows 'expired' once expires_at has passed, so a
// wrong phone clock cannot expire an offer early.
export const SWAP_OFFER_HOURS = 48;
export function swapOfferExpired(offer, nowMs = Date.now()) {
  return offer?.status === "pending" && offer?.expires_at
    && new Date(offer.expires_at).getTime() <= nowMs;
}
export async function expireOverdueSwapOffers(offers) {
  const due = (offers || []).filter((o) => swapOfferExpired(o));
  // Morning deep check 2026-12-14: return only rows actually flipped.
  // Returning due.length when every update failed (offline, RLS,
  // phone clock ahead) made SwapPanel reload-and-retry forever.
  // The status predicate also stops the sweep overwriting an offer
  // accepted a moment earlier.
  // Morning 2026-12-31: 15s ceiling per update — a hung sweep used
  // to hang SwapPanel load() with offers never shown.
  const results = await Promise.all(due.map((o) =>
    Promise.race([
      supabase.from("swap_offers").update({ status: "expired" })
        .eq("id", o.id).eq("status", "pending").select("id")
        .then(({ data, error }) => (!error && data?.length ? 1 : 0), () => 0),
      new Promise((res) => setTimeout(() => res(0), 15000)),
    ])));
  return results.reduce((a, b) => a + b, 0);
}

// Offer your own item (with optional top-up money to balance
// values), or money only. Status starts 'pending'; the listing
// owner accepts/declines, the offerer can withdraw. Accepting
// moves NO money automatically: any top-up is paid through the
// PulseMarket hold (manual Moniepoint bridge) and released only
// when both sides confirm receipt — the team confirms first.
export async function createSwapOffer({ listingId, offererId, offerType, title, description, photos, moneyAmount, topUpAmount, offerEstimate, currency }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  // Night deep check 2026-12-21: type-specific fields were trusted.
  if (!["item", "money"].includes(offerType)) throw new Error("That offer type is not allowed.");
  if (offerType === "money" && (!Number.isInteger(Number(moneyAmount)) || Number(moneyAmount) <= 0))
    throw new Error("Put the money you are offering (whole numbers only).");
  if (offerType === "item" && !String(title || "").trim())
    throw new Error("Name the item you are offering.");
  // Offer photos must be own-folder listing-bucket URLs, like listing
  // photos — another seller's photo made a fake offer look real.
  for (const ph of photos || []) {
    const s = String(ph);
    if (!s.startsWith(`${supabase.supabaseUrl || ""}/storage/v1/object/public/${LISTING_PHOTOS_BUCKET}/${offererId}/`) || s.includes(".."))
      throw new Error("That photo link is not allowed.");
  }
  // 2026-12-15: %-encoded paths bypass the media delete guard.
  if ((photos || []).some((ph) => /[%\\]/.test(String(ph)))) throw new Error("That photo link is not allowed.");
  // 2026-12-18: offer text had NO guard — contact details and fake
  // trust marks went straight to the owner.
  if (hasContactDetails(`${title || ""} ${description || ""}`))
    throw new Error("Do not put phone numbers or links in a swap offer — chat inside PulseMarket instead.");
  if (hasFakeTrustMark(`${title || ""} ${description || ""}`))
    throw new Error("Do not put verified ticks or seller badges in a swap offer — PulseMarket shows the real badge itself.");
  if ((photos || []).length > 4 || String(title || "").length > 120 || String(description || "").length > 1000)
    throw new Error("Keep the offer title under 120 characters, description under 1,000, and at most 4 photos.");
  const cap = Math.max(1, Math.round(50000000 / (ngnRateFor(currency || "NGN") || 1))); // 2026-12-24 currency-aware
  for (const n of [moneyAmount, topUpAmount, offerEstimate])
    if (n != null && (!Number.isInteger(Number(n)) || Number(n) < 0 || Number(n) > cap))
      throw new Error("That money amount does not look right — whole numbers only.");
  const { data, error } = await withTimeout(supabase.from("swap_offers").insert({
    listing_id: listingId, offerer_id: offererId, offer_type: offerType,
    offer_title: title || null, offer_description: description || null,
    offer_photos: photos || [], money_amount: offerType === "money" ? Number(moneyAmount) : null,
    top_up_amount: offerType === "item" && topUpAmount > 0 ? topUpAmount : null,
    offer_estimate: offerType === "item" && offerEstimate > 0 ? offerEstimate : null,
  }).select().single());
  if (error) {
    throw new Error(notOn(error)
      ? "Swap is not switched on yet — the owner is setting it up. Try again soon."
      : error.message || "Could not send your offer. Try again.");
  }
  return data;
}

// RLS decides who sees what: the listing owner sees every offer,
// an offerer sees only their own.
export async function fetchSwapOffers(listingId) {
  if (!supabase || !listingId) return [];
  const { data, error } = await withTimeout(supabase
    .from("swap_offers").select("*")
    .eq("listing_id", listingId)
    .order("created_at", { ascending: false }).limit(100));
  if (error) { if (notOn(error)) return []; throw new Error("Could not load swap offers."); }
  const rows = data || [];
  // Night deep check 2026-12-21: 100 newer offers could bury the
  // accepted one and its exchange steps. Fetch it separately.
  if (!rows.some((o) => o.status === "accepted")) {
    const { data: acc } = await supabase.from("swap_offers").select("*")
      .eq("listing_id", listingId).eq("status", "accepted").limit(1);
    if (acc?.length) rows.unshift(acc[0]);
  }
  return rows;
}

// /admin queue: swap items still waiting for the team estimate,
// oldest first. Pre-SQL this fails soft as notOn.
export async function fetchPendingSwapEstimates() {
  if (!supabase) return { rows: [], notOn: true };
  const { data, error } = await supabase
    .from("listings").select("*")
    .eq("listing_type", "swap").eq("swap_estimate_status", "pending")
    .order("created_at", { ascending: true }).limit(100);
  if (error) return { rows: [], notOn: notOn(error), error: error.message };
  return { rows: data || [], notOn: false };
}

// Owner-only in the database (pm_is_owner inside the RPC); the
// note carries sources + condition reasoning shown to users.
export async function setSwapEstimate(listingId, estimate, note, conditionChecked = false) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("set_swap_estimate", {
    p_listing_id: listingId, p_estimate: Math.round(Number(estimate)),
    p_note: (note || "").trim() || null,
    p_condition_checked: !!conditionChecked,
  });
  if (error) throw new Error(notOn(error)
    ? "Swap estimates are not switched on yet — milestone-59 has not run."
    : error.message || "Could not set that estimate.");
  return true;
}

// Team-only (M72 §F/§H): accepted swaps + cancel a stuck one.
export async function fetchAcceptedSwaps() {
  if (!supabase) return { rows: [], notOn: true };
  const { data, error } = await supabase.rpc("admin_list_accepted_swaps");
  if (error) return { rows: [], notOn: notOn(error), error: error.message };
  return { rows: data || [], notOn: false };
}
export async function adminCancelSwap(offerId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("admin_cancel_swap", { p_offer_id: offerId });
  if (error) throw new Error(notOn(error)
    ? "Swap cancel is not switched on yet — milestone-72 has not run."
    : error.message || "Could not cancel that swap.");
  return true;
}

export async function adminResolveSwapDispute(offerId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("admin_resolve_swap_dispute", { p_offer_id: offerId });
  if (error) throw new Error(notOn(error)
    ? "Swap dispute resolve is not switched on yet \u2014 milestone-90 has not run."
    : error.message || "Could not resolve that swap dispute.");
  return true;
}

// Team-only top-up moves (milestone-83): due->held when the money
// lands, held->released after both received, ->refunded on cancel.
export async function adminSetSwapTopup(offerId, status) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await supabase.rpc("admin_set_swap_topup", { p_offer_id: offerId, p_status: status });
  if (error) throw new Error(notOn(error)
    ? "Top-up buttons are not switched on yet — milestone-83 has not run."
    : error.message || "Could not move that top-up.");
  return true;
}

export async function setSwapOfferStatus(offerId, status) {
  if (!supabase) throw new Error("Supabase is not configured.");
  // Morning deep check 2026-12-14: only pending offers move, and
  // only to a real end state — a double-tap / second tab used to
  // last-writer-win (accepted -> declined, expired -> accepted).
  if (!["accepted", "declined", "withdrawn"].includes(status)) {
    throw new Error("That offer change is not allowed.");
  }
  let q = supabase.from("swap_offers").update({ status })
    .eq("id", offerId).eq("status", "pending");
  // Night check 2026-12-14: an expired offer must not be acceptable
  // just because nobody loaded the panel to flip it to expired.
  if (status === "accepted") q = q.gt("expires_at", new Date().toISOString());
  const { data, error } = await withTimeout(q.select().maybeSingle());
  if (error) throw new Error(error.code === "23505"
    ? "Another offer on this item was just accepted — refresh and check."
    : error.message || "Could not update that offer.");
  if (!data) throw new Error("That offer already changed — refresh and check its state.");
  return data;
}

// Accepted-swap steps (shipping protection): each side marks
// their own parcel shipped / the other's parcel received. The
// DB guard stamps the times server-side and refuses fakes;
// top-up paid/held/released is team-only in the database.
export async function updateSwapExchange(offerId, patch) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const allowed = ["owner_shipped_at", "offerer_shipped_at",
    "owner_received_at", "offerer_received_at", "exchange_status"];
  const clean = Object.fromEntries(
    Object.entries(patch || {}).filter(([k]) => allowed.includes(k)));
  if (!Object.keys(clean).length) throw new Error("Nothing to update.");
  // Night deep check 2026-12-21: one step at a time, real values only
  // (a patch could stamp both sides shipped+received at once).
  if (Object.keys(clean).length > 1) throw new Error("One swap step at a time — refresh and try again.");
  if (clean.exchange_status !== undefined && clean.exchange_status !== "disputed")
    throw new Error("That swap change is not allowed.");
  // 2026-12-15: predicate on current state — a stale tab could
  // confirm receipt after a dispute opened, or dispute after both
  // confirmed. Only accepted, undisputed swaps move.
  let q = supabase.from("swap_offers").update(clean)
    .eq("id", offerId).eq("status", "accepted");
  q = clean.exchange_status === "disputed"
    ? q.or("exchange_status.is.null,exchange_status.neq.disputed")
    : q.or("exchange_status.is.null,exchange_status.neq.disputed");
  const { data, error } = await withTimeout(q.select().maybeSingle());
  if (!error && !data) throw new Error("This swap has moved on — refresh to see its current state.");
  if (error) throw new Error(notOn(error)
    ? "Swap is not switched on yet — the owner is setting it up."
    : error.message || "Could not update the swap.");
  return data;
}
