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
import { LISTING_PHOTOS_BUCKET } from "./listings";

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
  const base = Number(newPrice) > 0
    ? Number(newPrice)
    : Math.round((CATEGORY_BASE_NGN[category] ?? 10000) / rate);
  return Math.max(0, Math.round(base * cond * dmg));
}

// Richard: a price way above our estimate turns the box red and
// says "Overpriced". "Way above" = more than 1.5x the estimate.
export const OVERPRICED_RATIO = 1.5;
export function isOverpriced(price, estimate) {
  return estimate > 0 && Number(price) > estimate * OVERPRICED_RATIO;
}

const notOn = (err) =>
  /relation .* does not exist|Could not find the table|column .* does not exist|schema cache/i.test(err?.message || "");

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
  const ext = (file.name.split(".").pop() || "mp4").toLowerCase().replace(/[^a-z0-9]/g, "") || "mp4";
  const path = `${userId}/swap-${Date.now()}.${ext}`;
  const { error } = await supabase.storage
    .from(LISTING_PHOTOS_BUCKET)
    .upload(path, file, { contentType: file.type || "video/mp4", upsert: false });
  if (error) throw error;
  return supabase.storage.from(LISTING_PHOTOS_BUCKET).getPublicUrl(path).data.publicUrl;
}

export async function fetchSwapListingsChecked(limit = 100) {
  if (!supabase) return { rows: [], failed: true };
  const { data, error } = await supabase
    .from("listings").select("*")
    .eq("status", "active").eq("listing_type", "swap")
    .order("created_at", { ascending: false })
    .limit(Math.max(1, Math.min(200, Number(limit) || 100)));
  if (error) return { rows: [], failed: true, notOn: notOn(error) };
  return { rows: data || [], failed: false };
}

// Offer your own item, or money. Status starts 'pending'; the
// listing owner accepts/declines, the offerer can withdraw.
// Accepting moves no money and ships nothing (flow TBD).
export async function createSwapOffer({ listingId, offererId, offerType, title, description, photos, moneyAmount }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await supabase.from("swap_offers").insert({
    listing_id: listingId, offerer_id: offererId, offer_type: offerType,
    offer_title: title || null, offer_description: description || null,
    offer_photos: photos || [], money_amount: moneyAmount ?? null,
  }).select().single();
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
  const { data, error } = await supabase
    .from("swap_offers").select("*")
    .eq("listing_id", listingId)
    .order("created_at", { ascending: false }).limit(100);
  if (error) return [];
  return data || [];
}

export async function setSwapOfferStatus(offerId, status) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await supabase
    .from("swap_offers").update({ status }).eq("id", offerId).select().single();
  if (error) throw new Error(error.message || "Could not update that offer.");
  return data;
}
