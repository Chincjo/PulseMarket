// Milestones 3 + 4 — Supabase data layer for verification, listings,
// watchlist and boost. Every function returns null / [] and logs the error
// when the tables do not exist yet (owner has not run the SQL), so the app
// shows an honest "not switched on yet" message instead of crashing.
import { supabase } from "./supabase";
import { hasContactDetails } from "./contactGuard";
import { isOwnerEmail } from "./payments";
import { assertRealPhoto, assertSellerClearOfDebt } from "./shipping";
import {
  CATEGORIES,
  CONDITIONS,
  COUNTRIES,
  GENERIC_MEETUP_SPOTS,
  SAFE_MEETUP_SPOTS,
  UNIVERSITY_NAMES,
  currencyForCountry,
  ngnRateFor,
  universityState,
} from "./data";
import { formatMoney } from "./fees";
import { notifyUser } from "./notifications";
import { fetchSellerHandles } from "./sellerHandle";
import { isListingExpired } from "./plans";
import { validParcelWeightKg, weightFields } from "./gigRates";

export const LISTING_PHOTOS_BUCKET = "listing-photos";

// Milestone 17 — student ID photos live in this PRIVATE bucket, never
// in a public one. The values stored in verifications.id_front_url /
// id_back_url are the storage PATHS (e.g. "<uid>/front-....jpg"), not
// public URLs: a private bucket has no working public URL, and the
// team opens the photos with a signed URL made from the path
// (verificationIdPhotoUrl below).
export const VERIFICATION_IDS_BUCKET = "verification-ids";

// Largest ID photo the app will upload (MB). The Verify form checks
// this when the photo is picked too; the upload checks again so a
// crafted call cannot skip it.
export const MAX_VERIFICATION_PHOTO_MB = 10;

// Highest listing price the app will publish or save (₦). The Sell
// form and the edit form cap at this amount, but updateListing() /
// createListingRow() are callable from anywhere — without the cap
// here a price of ₦999,999,999 sailed through (the database only
// checks price > 0).
export const MAX_LISTING_PRICE = 50000000;

// Night deep check 2026-11-29: the ₦50,000,000 cap is in the
// LISTING's currency — applied raw, it allowed a $50,000,000
// listing. The cap in any currency is 50,000,000 ÷ NGN-per-unit,
// minimum 1 (same conversion as the fee rules in lib/fees.js).
export function maxPriceFor(currency = "NGN") {
  return Math.max(1, Math.round(MAX_LISTING_PRICE / ngnRateFor(currency || "NGN")));
}

// The transport name on a listing (listings.courier, column name
// unchanged) is free text the seller types — a courier, bus company,
// airline or cargo company. There is no allowlist: any non-empty
// name up to 120 characters is accepted.

// Validate the VALUES of listing fields present in `patch` and return
// a cleaned copy (price normalised to a whole number). Throws a plain
// Error on the first bad value. Identity fields (seller, university,
// state, views) are never in an allowed key set — see
// validateListingKeys — so they cannot reach this check at all.
// `currency` is the listing's currency: the price cap is ₦50,000,000
// converted into it (night deep check 2026-11-29 — the raw cap
// allowed a $50,000,000 listing). Callers that do not know the
// currency pass nothing and get the NGN cap.
// Morning deep check 2026-12-18: one impersonation test for every
// public surface. NFKC folds fullwidth; the Cyrillic fold stops
// "Vеrified" lookalikes; no-space forms (VerifiedSeller, TopSeller)
// and ✅/☑ ticks beside a name count too — they read as the badge.
export function looksLikePulseMarket(text) {
  const s = String(text || "").normalize("NFKC")
    .replace(/[аеоірсхуАЕОІРСХУ]/g, (c) => "aeoipcxyAEOIPCXY"["аеоірсхуАЕОІРСХУ".indexOf(c)]);
  return /pulse[\s._-]*market|\b(team|official|verified|support|admin|trusted)\b|top[\s-]*seller|verified[\s-]*seller|trusted[\s-]*seller|(?:✓|✔|✅|☑|🛡|🏆)/i.test(s)
    || /(verified|trusted|official|top)(seller|store|shop)/i.test(s.replace(/[\s._-]/g, ""));
}
// Fake trust marks in ordinary public text (title/description):
// tick/shield/trophy symbols and badge phrases. Plain words like
// "verified original charger" stay honest and pass.
export function hasFakeTrustMark(text) {
  // 2026-12-19: strip zero-width + fold Cyrillic — "Verified\u200bSeller"
  // and "Vеrified seller" rendered as the badge but passed.
  const s = String(text || "").normalize("NFKC")
    .replace(/[\u200b-\u200f\u2060\ufeff]/g, "")
    .replace(/[аеоірсхуАЕОІРСХУ]/g, (c) => "aeoipcxyAEOIPCXY"["аеоірсхуАЕОІРСХУ".indexOf(c)]);
  return /(?:✓|✔|✅|☑|🛡|🏆)/.test(s)
    || /\b(verified|trusted|top|official)\s+(seller|store|shop)\b/i.test(s)
    || /(verified|trusted|top)(seller|store|shop)/i.test(s.replace(/[\s._-]/g, ""));
}
// The label a new listing carries. Student rows store no name, so
// the old "Verified seller" fallback was rejected by our own
// impersonation check and students could not publish at all
// (2026-12-18). First name when clean, else neutral "Seller".
export function sellerLabelFor(verification) {
  const first = String(verification?.fullName || "").trim().split(/\s+/)[0] || "";
  if (!first || first.length > 60 || looksLikePulseMarket(first)
      || first.includes("@") || /^\+?[0-9][0-9\s-]*$/.test(first)) return "Seller";
  return first;
}

function checkListingValues(patch, currency = "NGN", ownerId = null) {
  const clean = { ...patch };
  // 2026-12-16: public listing text must not carry contact details —
  // a WhatsApp number in the description bypassed chat/comment rules.
  for (const k of ["title", "description", "swap_wants", "courier", "state", "seller_label"]) {
    const v = String(clean[k] || "");
    // 2026-12-19: join ALL public fields — number split across
    // title/courier or description/state passed each alone.
    if (hasContactDetails(v) || hasContactDetails(["title","description","swap_wants","courier","state","seller_label"].map((j)=>String(clean[j]||"")).join(" ")))
      throw new Error("Do not put phone numbers or links in a listing — chat inside PulseMarket instead.");
  }
  for (const k of ["title", "description", "swap_wants", "state", "courier"]) {
    if (clean[k] !== undefined && hasFakeTrustMark(clean[k]))
      throw new Error("Do not put verified ticks or seller badges in a listing — PulseMarket shows the real badge itself.");
  }
  if (clean.title !== undefined) {
    const t = String(clean.title || "").trim();
    if (!t || t.length > 120) {
      throw new Error("Keep the item name between 1 and 120 characters.");
    }
    clean.title = t;
  }
  if (clean.price !== undefined) {
    // Morning deep check 2026-12-06: this used to round a decimal
    // price (8500.6 → 8501) while the error below claims a whole
    // number is required — the UI enforces it, but the lib is the
    // real gate for a crafted call. Refuse instead of rounding.
    const n = Number(clean.price);
    const cap = maxPriceFor(currency);
    if (!Number.isFinite(n) || !Number.isInteger(n) || n < 1 || n > cap) {
      throw new Error(
        `Price must be a whole number between ${formatMoney(1, currency)} and ${formatMoney(cap, currency)}.`
      );
    }
    clean.price = n;
  }
  if (clean.seller_label !== undefined && clean.seller_label !== null) {
    // Night deep check 2026-11-28: the label is display-only but
    // shown in bold on the listing, in chat and at checkout — and
    // createListingRow took it verbatim from the caller, so a
    // crafted call could label a listing "PulseMarket Team" and
    // look like the platform itself. The app derives it from the
    // seller's email, so anything else is refused here.
    const s = String(clean.seller_label || "").trim();
    if (!s || s.length > 60) {
      throw new Error("Keep the seller name between 1 and 60 characters.");
    }
    if (looksLikePulseMarket(s)) {
      throw new Error("That seller name looks like PulseMarket itself — use your own name.");
    }
    clean.seller_label = s;
  }
  if (clean.condition !== undefined && !CONDITIONS.includes(clean.condition)) {
    throw new Error("Choose a condition from the list.");
  }
  if (clean.category !== undefined && !CATEGORIES.includes(clean.category)) {
    throw new Error("Choose a category from the list.");
  }
  if (clean.description !== undefined) {
    const d = String(clean.description || "").trim();
    if (d.length < 20 || d.length > 2000) {
      throw new Error("Describe the item in 20 to 2,000 characters.");
    }
    clean.description = d;
  }
  if (
    clean.ships_to !== undefined &&
    !["same_state", "nationwide"].includes(clean.ships_to)
  ) {
    // Night deep check 2026-11-29: "anywhere in Nigeria" is stale —
    // since Milestone 25 ordinary sellers are worldwide and
    // "nationwide" means cross-border for them.
    throw new Error("Choose who can buy this: same state/region, or anywhere.");
  }
  if (clean.delivery_methods !== undefined) {
    const m = clean.delivery_methods;
    if (
      !Array.isArray(m) ||
      m.length !== 1 ||
      (m[0] !== "meetup" && m[0] !== "shipping")
    ) {
      throw new Error("Choose how the buyer gets it: meet in person or shipping.");
    }
  }
  if (["parcel_weight_kg","item_weight_kg","packaging_weight_kg"].some(k=>clean[k]!==undefined)) {
    const f=weightFields({normal:clean.item_weight_kg,packaging:clean.packaging_weight_kg,
      total:clean.parcel_weight_kg,totalOnly:clean.item_weight_kg==null});
    if ((clean.parcel_weight_kg!=null||clean.item_weight_kg!=null)&&!f.parcel_weight_kg)
      throw new Error("Enter normal item weight + packaging weight in kg, or the total weight (above 0, up to 200).");
    Object.assign(clean,f);
  }
  if (clean.courier !== undefined && clean.courier !== null) {
    const c = String(clean.courier).trim();
    if (c.length > 120) {
      throw new Error("Keep the transport name under 120 characters.");
    }
    clean.courier = c || null;
  }
  if (clean.state !== undefined && clean.state !== null) {
    // Morning deep check 2026-12-03: no length cap on the region —
    // the Sell form caps its input at 120, but a direct call could
    // store an unbounded region string. Same 120 ceiling as the
    // transport name above. Student states come from
    // universityState() (short names) and ordinary regions are
    // free text, so this is a ceiling, never a value change.
    const s = String(clean.state).trim();
    if (s.length > 120) {
      throw new Error("Keep the region under 120 characters.");
    }
    clean.state = s;
  }
  if (
    clean.meetup_spot !== undefined &&
    clean.meetup_spot !== null &&
    !SAFE_MEETUP_SPOTS.includes(clean.meetup_spot) &&
    !GENERIC_MEETUP_SPOTS.includes(clean.meetup_spot)
  ) {
    throw new Error("Choose a safe meetup spot from the list.");
  }
  if (clean.photos !== undefined) {
    const photos = clean.photos;
    // Morning deep check 2026-12-02: photos used to be any 1–4
    // non-empty strings, so a crafted call could store any web URL
    // as a listing "photo" — someone else's picture of an item the
    // seller does not have. Listing photos must be the public URLs
    // of the listing-photos bucket (what uploadListingPhotos below
    // returns); anything else is refused here, at the shared choke
    // point for create + edit.
    // Night deep check 2026-12-02: the bucket prefix alone was not
    // enough — photo URLs are visible on every listing, so a seller
    // could copy another seller's photo URL and publish an item
    // they do not have. uploadListingPhotos writes
    // "<userId>/..." paths, so every photo must live under this
    // listing's own seller id. A missing ownerId refuses outright
    // (fail closed); both callers always have the seller id.
    const prefix =
      supabase?.supabaseUrl
        ? `${supabase.supabaseUrl}/storage/v1/object/public/${LISTING_PHOTOS_BUCKET}/`
        : null;
    if (
      !Array.isArray(photos) ||
      photos.length < 1 ||
      photos.length > 4 ||
      photos.some((p) => typeof p !== "string" || !p.trim() || (prefix && !p.startsWith(prefix)))
    ) {
      throw new Error("A listing needs 1 to 4 photos from the PulseMarket photo upload.");
    }
    if (prefix && !ownerId) {
      throw new Error("A listing needs 1 to 4 photos from the PulseMarket photo upload.");
    }
    if (prefix && photos.some((p) => !p.slice(prefix.length).startsWith(`${ownerId}/`))) {
      throw new Error("A listing can only use photos you uploaded yourself.");
    }
    // (2026-12-12 morning check) "<my-id>/../<victim-id>/x.jpg"
    // passed the prefix check and resolved to the victim's photo.
    if (photos.some((p) => p.includes("..") || p.includes("%") || p.includes("\\"))) {
      throw new Error("A listing can only use photos you uploaded yourself.");
    }
    if (new Set(photos).size !== photos.length) {
      throw new Error("Each listing photo must be a different photo.");
    }
  }
  // Swap section (2026-12-13): a swap item is a listing with
  // listing_type 'swap'. Estimate/wants/video only make sense on
  // one; a sell listing carrying them is refused.
  if (clean.listing_type !== undefined && !["sell", "swap"].includes(clean.listing_type)) {
    throw new Error("A listing is either sell or swap.");
  }
  if (clean.swap_estimate !== undefined && clean.swap_estimate !== null) {
    const n = Number(clean.swap_estimate);
    if (!Number.isInteger(n) || n < 0 || n > maxPriceFor(currency)) {
      throw new Error("That swap estimate does not look right.");
    }
    clean.swap_estimate = n;
  }
  // A new swap item starts 'pending team estimate'; the official
  // estimate/note are team-only (RPC) and never client-set.
  if (clean.swap_estimate_status !== undefined && clean.swap_estimate_status !== null
      && clean.swap_estimate_status !== "pending") {
    throw new Error("A new swap item starts with a pending team estimate.");
  }
  if (clean.swap_wants !== undefined && clean.swap_wants !== null) {
    const w = String(clean.swap_wants).trim();
    if (w.length > 200) throw new Error("Keep what you want in exchange under 200 characters.");
    clean.swap_wants = w || null;
  }
  if (clean.swap_video_url !== undefined && clean.swap_video_url !== null) {
    // Same own-folder rule as photos: the video must be the public
    // URL of an upload under this seller's own folder.
    const prefix = supabase?.supabaseUrl
      ? `${supabase.supabaseUrl}/storage/v1/object/public/${LISTING_PHOTOS_BUCKET}/`
      : null;
    const v = String(clean.swap_video_url);
    if ((prefix && (!v.startsWith(prefix) || !v.slice(prefix.length).startsWith(`${ownerId}/`)))
        || v.includes("..") || /[%\\]/.test(v) || v.length > 500) {
      throw new Error("A swap video must be a video you uploaded yourself.");
    }
    clean.swap_video_url = v;
  }
  if (clean.status !== undefined && !["active", "reserved", "sold"].includes(clean.status)) {
    throw new Error("A listing status can only be active, reserved or sold.");
  }
  return clean;
}

function validateListingKeys(patch, allowed) {
  for (const key of Object.keys(patch)) {
    if (!allowed.has(key)) {
      throw new Error(`That field cannot be changed on a listing.`);
    }
  }
}

// Boost (Richard, 2026-12-13): one flat price — ₦500 for 7 days,
// top of the feed with a Boosted badge. Paid by hand into the
// PulseMarket account; the team confirms in /admin and only then
// does the boost apply (purchase_boost queue, milestone-60 sets
// the 7-day window server-side). The old ₦1,000/3-day tier is no
// longer sold; confirmBoostPurchase still honours a legacy
// pending ₦1,000 request at its old 72 hours.
export const BOOST_TIERS = [
  { amount: 500, hours: 168, label: "₦500 · 7 days" },
];

// 2026-12-15: legacy rows still store email/phone-prefix labels
// (pre-2026-12-14). Never display those — or an impersonation
// label — raw; fall back to "Verified seller".
export function displaySellerLabel(label) {
  const s = String(label || "").trim();
  if (!s || s.includes("@") || /^\+?[0-9][0-9\s-]*$/.test(s)
      || looksLikePulseMarket(s)) return "Seller";
  return s.slice(0, 60);
}

export function isBoosted(listing) {
  if (!listing?.boosted_until) return false;
  return new Date(listing.boosted_until).getTime() > Date.now();
}

// Boosted listings first, then newest first.
export function sortListings(list) {
  return [...list].sort((a, b) => {
    const ab = isBoosted(a) ? 1 : 0;
    const bb = isBoosted(b) ? 1 : 0;
    if (ab !== bb) return bb - ab;
    return new Date(b.created_at) - new Date(a.created_at);
  });
}

// A listing is visible to a buyer in `buyerState` when it is in their state
// (meet in person / same-state shipping) or the seller ships nationwide.
// Milestone 25: when the buyer's and seller's countries are known and
// differ, only nationwide listings cross the border — a same-state-only
// listing never reaches a buyer in another country.
export function visibleTo(listing, buyerState, buyerCountry = null) {
  // Night deep check 2026-12-04: listings created before Milestone
  // 25 carry country null — they are Nigerian (only verified
  // students could list before then), so treat a missing country
  // as Nigeria instead of skipping the check and showing a
  // same-state-only Nigerian listing to a foreign buyer.
  const listingCountry = listing.country || "Nigeria";
  if (buyerCountry && listingCountry !== buyerCountry) {
    return listing.ships_to === "nationwide";
  }
  if (!buyerState) return true;
  // Night check 2027-01-01: ordinary sellers typed free-text region
  // ("Rivers State", "port harcourt") — exact match hid same-state
  // listings. Normalise case + trailing "state" for comparison.
  const normState = (v) => String(v || "").trim().toLowerCase().replace(/\s+state$/, "");
  return normState(listing.state) === normState(buyerState) || listing.ships_to === "nationwide";
}

// Milestone 40 (D-M3) — agreed-terms snapshot. When an offer is
// accepted, the deal as agreed is saved on the conversation
// (conversations.agreed_terms, written ONLY by the respond_offer
// RPC at accept time — a participant cannot write it directly,
// see milestone-40.sql §5). Checkout and createOrder read the
// SNAPSHOT, not the live listing, so a seller changing the delivery
// details after the agreement cannot force held payment + fees on
// a deal the chat still promises as cash with no fee. A new offer
// accept writes a fresh snapshot; cancelling the order clears it
// with the agreed price (pm_clear_agreed_price_on_order_cancel).
// A deal lives 48 hours from acceptance (Richard, 2026-12-06):
// after that the snapshot and the agreed price lapse, checkout
// and createOrder fall back to the live listing, the chat banner
// shows the deal as expired, and a fresh offer is needed — see
// liveAgreedTerms / agreedPriceLive below. The 7-day
// offer-expiry rule still bounds when a snapshot can be CREATED
// (a stale offer cannot be accepted). Each snapshot field applies
// only when present — a missing field falls back to the live
// listing, so an older listing with no courier (or no
// delivery_methods) never becomes un-orderable because the
// snapshot has nothing to say about it. The price is stored for
// the record only: checkout still charges min(agreed price,
// listing price), so a seller who LOWERED the price after the
// agreement still charges the lower price.
// Read a stored snapshot back into its parts. A stored value that
// is not an object, or has no usable price, is no snapshot at all
// — the caller falls back to the live listing, exactly as before
// the snapshot existed. Malformed fields are dropped one by one,
// never the whole snapshot.
export function parseAgreedTerms(raw) {
  let obj = raw;
  if (typeof obj === "string") {
    try {
      obj = JSON.parse(obj);
    } catch {
      return null;
    }
  }
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) return null;
  const price = Number(obj.price);
  if (!Number.isFinite(price) || price <= 0) return null;
  const methods = Array.isArray(obj.delivery_methods)
    ? obj.delivery_methods.filter((m) => m === "meetup" || m === "shipping")
    : null;
  return {
    price,
    deliveryMethods: methods && methods.length > 0 ? methods : null,
    shipsTo:
      obj.ships_to === "same_state" || obj.ships_to === "nationwide" ? obj.ships_to : null,
    courier:
      typeof obj.courier === "string" && obj.courier.trim() ? obj.courier.trim() : null,
    meetupSpot:
      typeof obj.meetup_spot === "string" && obj.meetup_spot.trim()
        ? obj.meetup_spot.trim()
        : null,
    acceptedAt: typeof obj.accepted_at === "string" ? obj.accepted_at : null,
  };
}

// Milestone 40 (D-M3, 48-hour deal expiry — Richard, 2026-12-06):
// an accepted deal lives 48 hours from the accept time stamped
// on the snapshot, then it lapses and a fresh offer is needed.
// The server enforces the same 48 hours in
// pm_validate_order_insert (milestone-40.sql §3), so the app and
// the database agree on when a deal is dead.
export const AGREED_DEAL_EXPIRY_MS = 48 * 60 * 60 * 1000;

// True when the deal the snapshot records has lapsed: no accept
// time, an unreadable one, or one more than 48 hours old. A
// timestamp slightly in the future (a device clock ahead of the
// server) is fresh, not expired — only a real 48-hour age lapses
// a deal, so a just-accepted deal never reads as expired.
export function agreedDealExpired(acceptedAt) {
  if (typeof acceptedAt !== "string" || !acceptedAt) return true;
  const t = new Date(acceptedAt).getTime();
  if (!Number.isFinite(t)) return true;
  return Date.now() - t > AGREED_DEAL_EXPIRY_MS;
}

// The snapshot as a LIVE deal, or null when there is none or it
// has lapsed. Callers fall back to the live listing for a null —
// the same fallback as a snapshot that was never written.
export function liveAgreedTerms(raw) {
  const terms = parseAgreedTerms(raw);
  if (!terms) return null;
  return agreedDealExpired(terms.acceptedAt) ? null : terms;
}

// The agreed PRICE is live only while the deal is: a snapshot
// with an accept time lapses 48 hours after it, and the price
// lapses with it. A price with NO snapshot is dead (M66): clearing
// then resetting an old accepted amount used to strip the expiry
// and revive it forever, so only a fresh respond_offer snapshot
// honours a price — the server enforces the same at order insert.
export function agreedPriceLive(agreedPrice, rawTerms) {
  if (agreedPrice == null) return false;
  const terms = parseAgreedTerms(rawTerms);
  if (!terms) return false;
  return !agreedDealExpired(terms.acceptedAt);
}

// True when a PRESENT snapshot field differs from the live listing
// — the seller changed the delivery details after the agreement.
// A missing snapshot field cannot drift (it falls back to the live
// listing), and a missing live value cannot be compared either.
export function agreedTermsDrifted(rawTerms, listing) {
  const terms = parseAgreedTerms(rawTerms);
  if (!terms || !listing) return false;
  if (terms.deliveryMethods && Array.isArray(listing.delivery_methods)) {
    const live = listing.delivery_methods;
    if (
      terms.deliveryMethods.length !== live.length ||
      terms.deliveryMethods.some((m) => !live.includes(m))
    ) {
      return true;
    }
  }
  if (terms.shipsTo && listing.ships_to && terms.shipsTo !== listing.ships_to) return true;
  if (terms.courier) {
    const live = typeof listing.courier === "string" ? listing.courier.trim() : "";
    if (terms.courier !== live) return true;
  }
  if (terms.meetupSpot) {
    const live = typeof listing.meetup_spot === "string" ? listing.meetup_spot.trim() : "";
    if (terms.meetupSpot !== live) return true;
  }
  return false;
}

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

// ---------------------------------------------------------------------------
// Verification (Milestone 3)
// ---------------------------------------------------------------------------

export async function fetchVerificationRow(userId) {
  const { row } = await fetchVerificationRowChecked(userId);
  return row;
}

// Milestone 22: same read as fetchVerificationRow, but the caller can
// tell a failed read apart from "no row". That matters before a
// submit: a failed read used to look exactly like a first-time
// submitter, so an already-approved student could re-submit photos
// and end up "pending review" on the device while the team still saw
// the old row. Callers that only need the row keep using
// fetchVerificationRow above.
export async function fetchVerificationRowChecked(userId) {
  if (!supabase || !userId) return { row: null, failed: true };
  const { data, error } = await supabase
    .from("verifications")
    .select("*")
    .eq("user_id", userId)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch verification");
    return { row: null, failed: true };
  }
  if (!data) return { row: null, failed: false };
  return {
    row: {
      userId: data.user_id,
      email: null,
      university: data.university,
      studentEmail: data.student_email,
      studentId: data.student_id,
      status: data.status,
      flagged: data.flagged === true, // night check 2026-12-26: Home gates grace on this
      inviteCode: data.invite_code,
      submittedAt: data.created_at,
      // Storage paths in the private verification-ids bucket (see
      // VERIFICATION_IDS_BUCKET above), or null when no photos are on
      // file — e.g. a student who verified before Milestone 17.
      idFrontUrl: data.id_front_url || null,
      idBackUrl: data.id_back_url || null,
      // Milestone 25: ordinary (non-student) verification fields.
      accountType: data.account_type || "student",
      country: data.country || null,
      currency: data.currency || "NGN",
      fullName: data.full_name || null,
      facePhotoUrl: data.face_photo_url || null,
      govIdFrontUrl: data.gov_id_front_url || null,
      // and their optional short note — null unless rejected.
      rejectionReason: data.rejection_reason || null,
      rejectionNote: data.rejection_note || null,
    },
    failed: false,
  };
}

export async function saveVerificationRow(userId, rec) {
  if (!supabase || !userId) return false;
  // A referral to your own invite code can never count — drop it
  // instead of saving a self-referral.
  const referredBy =
    rec.referredBy && rec.inviteCode && rec.referredBy === rec.inviteCode
      ? null
      : rec.referredBy;
  // A verification row is written once and then locked: university,
  // student id, status and invite code are never overwritten from the
  // app afterwards — not even by a re-save carrying different values.
  // Only a missing referred_by may still be filled in. (Milestone 15
  // rule, kept for Milestone 17: a re-save must never overwrite an
  // approved row. A rejected student re-submits through the
  // resubmit_verification RPC, not through this function.)
  const { data: existing, error: readError } = await supabase
    .from("verifications")
    .select("user_id, referred_by, invite_code")
    .eq("user_id", userId)
    .maybeSingle();
  if (readError) {
    dbError(readError, "read verification before save");
    return false;
  }
  if (existing) {
    // Your own invite code can never count as your referrer — check
    // against the code already on the row, not only the code in this
    // request: on a re-save the request may carry no invite code at
    // all, and the top-of-function check would be skipped while the
    // row's own code still matches the referral.
    const ownCode = existing.invite_code || rec.inviteCode || null;
    const cleanReferredBy =
      referredBy && ownCode && referredBy === ownCode ? null : referredBy;
    if (cleanReferredBy && !existing.referred_by) {
      const { error } = await supabase
        .from("verifications")
        .update({ referred_by: cleanReferredBy })
        .eq("user_id", userId);
      if (error) {
        dbError(error, "save referral code");
        return false;
      }
    }
    return true;
  }
  // Status is ALWAYS "pending review" from the app, whatever the local
  // record claims: a student must never be able to ask for — or
  // re-save their way into — any other status. Only the PulseMarket
  // team can change it (the database trigger refuses anything else,
  // this just stops the app from ever sending a privileged value).
  // Milestone 17: the two ID photo paths go on the row too, so the
  // team can open them when they review the student. They are storage
  // paths in the private verification-ids bucket, never public URLs.
  // Milestone 25: ordinary rows carry account_type 'ordinary' with
  // full name + country + face photo (and optional government ID);
  // student rows carry university + student ID as before. Status is
  // ALWAYS "pending review" from the app, whatever the local record
  // claims (see below).
  const isOrdinary = rec.accountType === "ordinary";
  // Night deep check 2026-11-29: a student row used to take the
  // university, student email and full name verbatim — a typo'd
  // university locked the student out of selling (createListingRow
  // refuses any university not on the list) until the team fixed
  // the row by hand. Validate before the first save: the university
  // must be on the list, the student ID must be present, and a
  // student email must look like an email. An ordinary row's full
  // name must be 1–100 characters (the country check below already
  // covers the ordinary country).
  if (!isOrdinary) {
    if (!UNIVERSITY_NAMES.includes(rec.university)) {
      dbError(new Error("Choose your university from the list."), "save verification");
      return false;
    }
    if (!String(rec.studentId || "").trim()) {
      dbError(new Error("Enter your student ID."), "save verification");
      return false;
    }
    if (rec.studentEmail && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(String(rec.studentEmail).trim())) {
      dbError(new Error("That student email does not look right."), "save verification");
      return false;
    }
  } else if (!String(rec.fullName || "").trim() || String(rec.fullName).trim().length > 100) {
    dbError(new Error("Enter your full name (1–100 characters)."), "save verification");
    return false;
  }
  // Night deep check 2026-11-28: an ordinary row's country and
  // currency used to be taken verbatim — any typed string became
  // the locked country and an unmatched code silently fell back to
  // USD. Only a country from the list may be saved, with the
  // currency that country maps to. (The database enforces the same
  // from milestone-26; this refuses it in the app first.)
  if (isOrdinary) {
    const match = COUNTRIES.find((c) => c.name === rec.country);
    if (!match || (rec.currency || "NGN") !== currencyForCountry(match.code)) {
      dbError(
        new Error("Choose your country from the list."),
        "save verification"
      );
      return false;
    }
  }
  // (2026-12-12 morning check) Photo paths were trusted verbatim:
  // a direct call could file the same photo front+back, no photo
  // at all, or a path inside another user's folder. Paths must
  // live under this user's own folder, with no traversal.
  const ownPath = (path) =>
    typeof path === "string" &&
    path.startsWith(`${userId}/`) &&
    !path.includes("..") && !path.includes("%") &&
    !path.includes("\\") && !path.includes("//") &&
    path.length <= 300;
  const photoCheck = isOrdinary
    ? ownPath(rec.facePhotoUrl) && (!rec.govIdFrontUrl || ownPath(rec.govIdFrontUrl)) && rec.facePhotoUrl !== rec.govIdFrontUrl
    : ownPath(rec.idFrontUrl) && ownPath(rec.idBackUrl) && rec.idFrontUrl !== rec.idBackUrl;
  if (!photoCheck) {
    dbError(new Error("Add your verification photos in the app first."), "save verification");
    return false;
  }
  const { error } = await supabase.from("verifications").upsert({
    user_id: userId,
    account_type: isOrdinary ? "ordinary" : "student",
    university: isOrdinary ? null : rec.university,
    student_id: isOrdinary ? null : rec.studentId,
    student_email: isOrdinary ? null : rec.studentEmail || null,
    country: isOrdinary ? rec.country : "Nigeria",
    // Night deep check 2026-11-29: a student row used to save
    // whatever currency the caller passed, unchecked — a crafted
    // call could price a Nigerian student's listings in USD. Only
    // ordinary rows carry a country-mapped currency; students are
    // always NGN.
    currency: isOrdinary ? rec.currency || "NGN" : "NGN",
    full_name: isOrdinary ? rec.fullName : null,
    face_photo_url: isOrdinary ? rec.facePhotoUrl || null : null,
    gov_id_front_url: isOrdinary ? rec.govIdFrontUrl || null : null,
    invite_code: rec.inviteCode,
    status: "pending review",
    id_front_url: isOrdinary ? null : rec.idFrontUrl || null,
    id_back_url: isOrdinary ? null : rec.idBackUrl || null,
  });
  if (error) {
    dbError(error, "save verification");
    return false;
  }
  // Milestone 11: referral attribution, saved as a separate update so
  // a missing referred_by column (milestone-11.sql not run yet) can
  // never break the verification save itself.
  if (referredBy) {
    const { error: refError } = await supabase
      .from("verifications")
      .update({ referred_by: referredBy })
      .eq("user_id", userId);
    if (refError) {
      dbError(refError, "save referral code");
      // 2026-12-24: surface a real DB refusal to the caller instead
      // of silent true. A missing referred_by column (pre-M11) stays
      // soft so the verification save itself never breaks.
      const missingCol = refError.code === "PGRST204" || refError.code === "42703"
        || /referred_by/.test(refError.message || "") && /column|schema cache/i.test(refError.message || "");
      if (!missingCol) return "referral-refused";
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// Verification approval flow (Milestone 17)
// ---------------------------------------------------------------------------
//
// A student is verified only when verifications.status is 'approved'.
// Anything else — 'pending review', 'rejected', or no row at all —
// is not verified, and the app gates on that everywhere (App.jsx,
// createListingRow below, chat.js startConversation). Students who
// verified before this flow existed were grandfathered to 'approved'
// by milestone-17.sql, so they are unaffected.
//
// The ID photos live in the PRIVATE verification-ids bucket at
// <user-id>/front-<timestamp>.jpg and <user-id>/back-<timestamp>.jpg.
// The bucket is private, so the app never builds a public URL for
// them: the team opens them with a short-lived signed URL
// (verificationIdPhotoUrl). The paths are what saveVerificationRow
// and resubmit_verification store in id_front_url / id_back_url.

// Team-only helpers check the signed-in email first (same pattern as
// disputes.js requireOwner) so a non-owner never even sends the query;
// the database (RLS + SECURITY DEFINER RPCs in milestone-17.sql)
// enforces it again server-side.
async function requireOwner() {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await supabase.auth.getUser();
  if (error || !data?.user || !isOwnerEmail(data.user.email)) {
    throw new Error("This page is not available.");
  }
  return data.user;
}

// Uploads both ID photos to the private verification-ids bucket and
// returns { frontPath, backPath } — the storage paths to store on the
// verification row. Mirrors the evidence.js upload pattern: the file
// must be a photo under the size limit, and if the second upload
// fails the first file is removed again so a failed submit leaves no
// orphan behind. Throws a plain Error; the caller must NOT save a
// verification row claiming photos exist when this throws.
export async function uploadVerificationIdPhotos(userId, frontFile, backFile) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!userId) throw new Error("Sign in first to upload your ID photos.");
  if (!frontFile || !backFile) {
    throw new Error("Add a photo of the front and back of your student ID.");
  }
  for (const [file, side] of [
    [frontFile, "front"],
    [backFile, "back"],
  ]) {
    if (file.type && !file.type.startsWith("image/")) {
      throw new Error(
        `The ${side} of your ID must be a photo — take a photo in the app.`
      );
    }
    if (file.size > MAX_VERIFICATION_PHOTO_MB * 1024 * 1024) {
      throw new Error(
        `That photo is too big — keep ID photos under ${MAX_VERIFICATION_PHOTO_MB}MB.`
      );
    }
    // The MIME check above is skipped when a file carries no type
    // at all, so a renamed document could sail through as an ID
    // photo. The magic-byte check catches it — same check as the
    // listing and waybill photos.
    await assertRealPhoto(file, `ID ${side}`);
  }
  // Milestone 20 (APP-12): the front and back photos must be two
  // different files — the same photo twice used to sail through
  // (the server RPC only compares the stored URLs, which are always
  // different paths). Same object, or byte-for-byte the same file,
  // is refused before anything is uploaded.
  if (frontFile === backFile) {
    throw new Error(
      "The front and back photos must be different files — add a photo of each side of your ID."
    );
  }
  if (
    frontFile.size === backFile.size &&
    typeof frontFile.arrayBuffer === "function" &&
    typeof backFile.arrayBuffer === "function"
  ) {
    const [frontBytes, backBytes] = await Promise.all([
      frontFile.arrayBuffer(),
      backFile.arrayBuffer(),
    ]);
    const a = new Uint8Array(frontBytes);
    const b = new Uint8Array(backBytes);
    let same = a.length === b.length;
    for (let i = 0; same && i < a.length; i++) {
      if (a[i] !== b[i]) same = false;
    }
    if (same) {
      throw new Error(
        "The front and back photos must be different files — add a photo of each side of your ID."
      );
    }
  }
  const stamp = Date.now();
  const frontPath = `${userId}/front-${stamp}.jpg`;
  const backPath = `${userId}/back-${stamp}.jpg`;
  const { error: frontError } = await supabase.storage
    .from(VERIFICATION_IDS_BUCKET)
    .upload(frontPath, frontFile, { contentType: "image/jpeg", upsert: false });
  if (frontError) throw frontError;
  const { error: backError } = await supabase.storage
    .from(VERIFICATION_IDS_BUCKET)
    .upload(backPath, backFile, { contentType: "image/jpeg", upsert: false });
  if (backError) {
    // Best effort: a failed submit must not leave an orphan photo
    // behind (same as uploadEvidence in evidence.js).
    await supabase.storage.from(VERIFICATION_IDS_BUCKET).remove([frontPath]);
    throw backError;
  }
  return { frontPath, backPath };
}

// Milestone 25 — uploads the ordinary user's selfie (required) and
// optional government ID photo to the SAME private verification-ids
// bucket as student ID photos. Mirrors uploadVerificationIdPhotos:
// 10MB cap, real-photo check, and the two photos must be different
// files when both are present. Returns { facePath, govIdPath } — the
// storage paths to store on the verification row.
export async function uploadFaceVerificationPhotos(userId, selfieFile, govIdFile) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!userId) throw new Error("Sign in first to upload your photos.");
  if (!selfieFile) {
    throw new Error("Add a selfie photo — the team checks it before approving you.");
  }
  const files = govIdFile
    ? [
        [selfieFile, "selfie"],
        [govIdFile, "government ID"],
      ]
    : [[selfieFile, "selfie"]];
  for (const [file, side] of files) {
    if (file.type && !file.type.startsWith("image/")) {
      throw new Error(`The ${side} photo must be a photo — take a photo in the app.`);
    }
    if (file.size > MAX_VERIFICATION_PHOTO_MB * 1024 * 1024) {
      throw new Error(
        `That photo is too big — keep verification photos under ${MAX_VERIFICATION_PHOTO_MB}MB.`
      );
    }
    await assertRealPhoto(file, side);
  }
  if (govIdFile) {
    if (selfieFile === govIdFile) {
      throw new Error(
        "The selfie and the government ID photo must be different files."
      );
    }
    if (
      selfieFile.size === govIdFile.size &&
      typeof selfieFile.arrayBuffer === "function" &&
      typeof govIdFile.arrayBuffer === "function"
    ) {
      const [aBytes, bBytes] = await Promise.all([
        selfieFile.arrayBuffer(),
        govIdFile.arrayBuffer(),
      ]);
      const a = new Uint8Array(aBytes);
      const b = new Uint8Array(bBytes);
      let same = a.length === b.length;
      for (let i = 0; same && i < a.length; i++) {
        if (a[i] !== b[i]) same = false;
      }
      if (same) {
        throw new Error(
          "The selfie and the government ID photo must be different files."
        );
      }
    }
  }
  const stamp = Date.now();
  const facePath = `${userId}/face-${stamp}.jpg`;
  const { error: faceError } = await supabase.storage
    .from(VERIFICATION_IDS_BUCKET)
    .upload(facePath, selfieFile, { contentType: "image/jpeg", upsert: false });
  if (faceError) throw faceError;
  let govIdPath = null;
  if (govIdFile) {
    govIdPath = `${userId}/govid-${stamp}.jpg`;
    const { error: govError } = await supabase.storage
      .from(VERIFICATION_IDS_BUCKET)
      .upload(govIdPath, govIdFile, { contentType: "image/jpeg", upsert: false });
    if (govError) {
      await supabase.storage.from(VERIFICATION_IDS_BUCKET).remove([facePath]);
      throw govError;
    }
  }
  return { facePath, govIdPath };
}

// Best-effort removal of ID photos, e.g. when the re-submit RPC
// fails after the new photos were already uploaded. Never throws.
export async function removeVerificationIdPhotos(paths) {
  if (!supabase) return;
  const clean = (paths || []).filter(Boolean);
  if (clean.length === 0) return;
  await supabase.storage.from(VERIFICATION_IDS_BUCKET).remove(clean);
}

// Milestone 19 — the fixed list of rejection reasons. A rejection
// must carry one of these (the review_verification RPC refuses a
// reject without one); the free-text note is separate and optional.
export const VERIFICATION_REJECTION_REASONS = [
  "blurry",
  "wrong document",
  "name mismatch",
  "expired",
  "other",
  // Milestone 25 — face-verification reasons (ordinary users).
  "blurry selfie",
  "face not clear",
  "face does not match ID",
];

// Milestone 19 (Decision 2) — a student whose verification is still
// 'pending review' replaces their own ID photos while waiting.
// Uploads FIRST, then calls the replace_verification_photos RPC;
// if the RPC fails, the new photos are removed again so no row
// change happens and nothing is left orphaned in the bucket —
// exactly the upload-then-RPC pattern resubmitVerification uses.
// Status stays 'pending review'; the row's updated_at moves, so
// the student goes to the back of the review queue (the team
// reviews the newest photos). Throws a plain Error on failure.
export async function replaceVerificationPhotos(userId, frontFile, backFile) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!userId) throw new Error("Sign in first to replace your ID photos.");
  let photoPaths;
  try {
    photoPaths = await uploadVerificationIdPhotos(userId, frontFile, backFile);
  } catch (err) {
    // Validation failures (too big, not a photo, magic-byte fail,
    // same file twice) are plain Errors thrown by the upload helper
    // — pass the real reason on, so the student knows what to fix.
    // A storage/network failure arrives as a Supabase error object,
    // not an Error, and gets the plain connection message instead.
    if (err instanceof Error) throw err;
    throw new Error("Your ID photos could not be uploaded. Please check your connection and try again.");
  }
  try {
    const { error } = await supabase.rpc("replace_verification_photos", {
      p_front_url: photoPaths.frontPath,
      p_back_url: photoPaths.backPath,
    });
    if (error) throw error;
  } catch (err) {
    await removeVerificationIdPhotos([photoPaths.frontPath, photoPaths.backPath]);
    throw new Error(
      err?.message ||
        "Could not replace your ID photos. Please check your connection and try again."
    );
  }
  return photoPaths;
}

// Rejected student submits new ID photos: the SECURITY DEFINER RPC
// (milestone-17.sql) puts their row back to 'pending review' with
// the new photo paths. It — not the app — decides who may re-submit,
// so a student can never re-approve themselves this way.
//
// Milestone 25 follow-up: this RPC assumes student ID front/back
// photos and cannot be redefined (never-redefine list), so ordinary
// users re-submit through resubmitFaceVerification below instead.
export async function resubmitVerification(frontPath, backPath, details = null) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!frontPath || !backPath) {
    throw new Error("Add a photo of the front and back of your student ID.");
  }
  // Morning 2026-12-28: corrected university / student ID / student
  // email travel with the resubmit (draft milestone-93). Before that
  // SQL is live the new signature does not exist: fall back to the
  // photos-only RPC only when nothing was corrected, otherwise stop
  // plainly instead of silently discarding the correction.
  const { error } = await supabase.rpc("resubmit_verification", {
    p_front_url: frontPath,
    p_back_url: backPath,
    p_university: details?.university || null,
    p_student_id: details?.studentId || null,
    p_student_email: details?.studentEmail ?? null,
  });
  if (!error) return true;
  if (/could not find the function|schema cache|PGRST202/i.test(`${error.code || ""} ${error.message || ""}`)) {
    if (details?.changed)
      throw new Error("Correcting your student details is not switched on yet — email pulsemarketsupport@gmail.com and the team will fix them with you.");
    const retry = await supabase.rpc("resubmit_verification", {
      p_front_url: frontPath,
      p_back_url: backPath,
    });
    if (retry.error) throw retry.error;
    return true;
  }
  throw error;
}

// Milestone 25 follow-up — rejected ORDINARY user submits a new
// selfie (+ optional government ID). The new SECURITY DEFINER RPC
// resubmit_face_verification (milestone-25.sql) puts their row back
// to 'pending review' with the new photo paths; it — not the app —
// decides who may re-submit. The gov ID path may be null.
export async function resubmitFaceVerification(facePath, govIdPath, details = null) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!facePath) {
    throw new Error("Add a selfie photo.");
  }
  // Morning 2026-12-28: corrected name / country / currency travel
  // with the resubmit (draft milestone-93); same safe fallback as
  // the student flow above.
  const { error } = await supabase.rpc("resubmit_face_verification", {
    p_face_path: facePath,
    p_gov_id_path: govIdPath || null,
    p_full_name: details?.fullName || null,
    p_country: details?.country || null,
    p_currency: details?.currency || null,
  });
  if (!error) return true;
  if (/could not find the function|schema cache|PGRST202/i.test(`${error.code || ""} ${error.message || ""}`)) {
    if (details?.changed)
      throw new Error("Correcting your name or country is not switched on yet — email pulsemarketsupport@gmail.com and the team will fix them with you.");
    const retry = await supabase.rpc("resubmit_face_verification", {
      p_face_path: facePath,
      p_gov_id_path: govIdPath || null,
    });
    if (retry.error) throw retry.error;
    return true;
  }
  throw error;
}

// Milestone 25 follow-up — an ordinary user still under review
// replaces their selfie (+ optional government ID) while waiting.
// Mirrors replaceVerificationPhotos: uploads FIRST, then calls the
// new replace_face_verification_photos RPC; if the RPC fails, the
// new photos are removed again so no row change happens and nothing
// is left orphaned in the bucket. Status stays 'pending review';
// the row's updated_at moves, so the user goes to the back of the
// review queue. Throws a plain Error on failure.
export async function replaceFaceVerificationPhotos(userId, selfieFile, govIdFile) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!userId) throw new Error("Sign in first to replace your photos.");
  let photoPaths;
  try {
    photoPaths = await uploadFaceVerificationPhotos(userId, selfieFile, govIdFile);
  } catch (err) {
    if (err instanceof Error) throw err;
    throw new Error("Your photos could not be uploaded. Please check your connection and try again.");
  }
  try {
    const { error } = await supabase.rpc("replace_face_verification_photos", {
      p_face_path: photoPaths.facePath,
      p_gov_id_path: photoPaths.govIdPath || null,
    });
    if (error) throw error;
  } catch (err) {
    await removeVerificationIdPhotos(
      [photoPaths.facePath, photoPaths.govIdPath].filter(Boolean)
    );
    throw new Error(
      err?.message ||
        "Could not replace your photos. Please check your connection and try again."
    );
  }
  return photoPaths;
}

// All verifications waiting for the team, longest-waiting first.
// Milestone 19: ordered by updated_at, not created_at — a student
// who replaces their photos while waiting (or resubmits after a
// rejection) gets a fresh updated_at, so they go to the back of the
// queue and the team reviews the newest photos. Falls back to the
// old created_at order when the Milestone 19 SQL has not run yet
// (no updated_at column), so the queue keeps working during the
// deploy window instead of erroring.
export async function fetchPendingVerifications() {
  const rows = await fetchPendingVerificationsInner();
  // M70 duplicate/evasion warnings (best effort, team queue only).
  try {
    const { data } = await supabase.rpc("admin_duplicate_warnings");
    const byId = Object.fromEntries((data || []).map((r) => [r.user_id, r.warning]));
    for (const r of rows) if (byId[r.user_id]) r.duplicate_warning = byId[r.user_id];
  } catch { /* warnings are advisory; queue still loads */ }
  // M75 signup profile (age/reg/department) for the approval
  // cross-check; fail-soft before M75 runs (owner policy there).
  try {
    const ids = rows.map((r) => r.user_id);
    if (ids.length) {
      const { data } = await supabase.from("student_signup_profiles")
        .select("user_id, full_name, university, age, level, university_id, department")
        .in("user_id", ids);
      const byId = Object.fromEntries((data || []).map((r) => [r.user_id, r]));
      for (const r of rows) if (byId[r.user_id]) r.signup_profile = byId[r.user_id];
    }
  } catch { /* profile is advisory; queue still loads */ }
  return rows;
}

async function fetchPendingVerificationsInner() {
  if (!supabase) return [];
  await requireOwner();
  const selectCols =
    "user_id, account_type, university, student_id, student_email, country, currency, full_name, face_photo_url, gov_id_front_url, status, id_front_url, id_back_url, created_at, updated_at, rejection_reason, rejection_note";
  // (M56) L16: the read had no limit, so PostgREST silently stopped
  // at its 1000-row default and the team never saw the oldest
  // pending verifications. Page through all of them (same pattern
  // as fetchHeldOrders in orders.js), with user_id as the tiebreak
  // so same-instant rows cannot be skipped or repeated.
  const all = [];
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("verifications")
      .select(selectCols)
      .eq("status", "pending review")
      .order("updated_at", { ascending: true })
      .order("created_at", { ascending: true })
      .order("user_id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (!error) {
      all.push(...(data || []));
      if (!data || data.length < PAGE) return all;
      continue;
    }
    if (from > 0) throw error;
    if (/updated_at|account_type|country|currency|full_name|face_photo_url|gov_id_front_url/i.test(error.message || "")) {
      const retryAll = [];
      for (let rFrom = 0; ; rFrom += PAGE) {
        const retry = await supabase
          .from("verifications")
          .select(
            "user_id, university, student_id, student_email, status, id_front_url, id_back_url, created_at"
          )
          .eq("status", "pending review")
          .order("created_at", { ascending: true })
          .order("user_id", { ascending: true })
          .range(rFrom, rFrom + PAGE - 1);
        if (retry.error) throw retry.error;
        retryAll.push(...(retry.data || []));
        if (!retry.data || retry.data.length < PAGE) break;
      }
      return retryAll;
    }
    throw error;
  }
}

// Team decision on one student. The SECURITY DEFINER RPC
// (milestone-17.sql, extended in milestone-19) is the only thing
// that may change a status — the app never updates
// verifications.status directly.
// Milestone 19: rejecting NEEDS a reason from
// VERIFICATION_REJECTION_REASONS, plus an optional short note
// (280 characters max) for the student. Approving clears any
// earlier reason and note. The reason/note arguments are optional
// here only so an approval call stays a two-argument call; a
// reject without a reason is refused — by this helper and by the
// RPC — with a plain error.
export async function reviewVerification(userId, status, reason = null, note = null, snapshot = null) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!userId) throw new Error("Missing student.");
  if (status !== "approved" && status !== "rejected") {
    throw new Error("Choose approve or reject.");
  }
  const cleanReason = reason == null ? null : String(reason).trim();
  const cleanNote = note == null ? null : String(note).trim();
  if (status === "rejected") {
    if (!VERIFICATION_REJECTION_REASONS.includes(cleanReason)) {
      throw new Error("Choose a reason for the rejection.");
    }
    if (cleanNote !== null && cleanNote.length > 280) {
      throw new Error("Keep the note to the student under 280 characters.");
    }
  }
  await requireOwner();
  // Audit run-2 (M69): the decision binds to the exact row the team
  // reviewed. If the submission changed since it was opened, the
  // server refuses and the team reloads — no approving a swapped
  // photo/identity sight unseen.
  if (!snapshot?.updated_at) {
    throw new Error("Reload the team panel and review this verification again.");
  }
  const pick = (k) => snapshot[k] ?? null;
  const { error } = await supabase.rpc("review_verification_snapshot", {
    p_user_id: userId,
    p_status: status,
    p_reason: status === "rejected" ? cleanReason : null,
    p_note: status === "rejected" ? cleanNote || null : null,
    p_expected_updated_at: snapshot.updated_at,
    p_snapshot: {
      account_type: pick("account_type"), university: pick("university"),
      student_id: pick("student_id"), student_email: pick("student_email"),
      country: pick("country"), currency: pick("currency"),
      full_name: pick("full_name"), face_photo_url: pick("face_photo_url"),
      gov_id_front_url: pick("gov_id_front_url"),
      id_front_url: pick("id_front_url"), id_back_url: pick("id_back_url"),
      status: pick("status"),
    },
  });
  if (error) throw error;
  // Night deep check 2026-12-06: the student was never told their
  // verification had been approved or rejected — they only found
  // out by opening the app and trying to post. Tell them now.
  // notifyUser never throws, so a failed notice cannot undo the
  // decision. (A student who turned "Return / dispute" off still
  // gets this — kind 'system' is a different toggle.)
  notifyUser(userId, {
    kind: "system",
    title:
      status === "approved"
        ? "Your verification was approved"
        : "Your verification was not approved",
    body:
      status === "approved"
        ? "You are verified — you can now post items and chat with buyers and sellers."
        : `Your verification was not approved (${cleanReason || "no reason given"}).${
            cleanNote ? ` The team wrote: ${cleanNote}` : ""
          } You can submit again with different photos.`,
    link: "/verify",
  });
  return true;
}

// Milestone 51 — pause / unpause a seller's account. The team
// withholds the account when the seller does not cooperate with a
// dispute: send their evidence, answer within 48 hours, accept the
// return. A flagged student cannot start new chats (M19) or post
// new listings (M25) until the matter is settled. The SECURITY
// DEFINER RPC (milestone-51.sql §6) is the only thing that may
// change verifications.flagged — the app never updates it directly.
// The student is told, like a verification decision.
export async function setVerificationFlagged(userId, flagged, reason = null) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!userId) throw new Error("Missing student.");
  const cleanReason = reason == null ? null : String(reason).trim();
  if (cleanReason !== null && cleanReason.length > 280) {
    throw new Error("Keep the reason under 280 characters.");
  }
  await requireOwner();
  const { error } = await supabase.rpc("set_verification_flagged", {
    p_user_id: userId,
    p_flagged: flagged === true,
    p_reason: cleanReason,
  });
  if (error) throw error;
  notifyUser(userId, {
    kind: "system",
    title: flagged === true ? "Your account is paused" : "Your account is active again",
    body:
      flagged === true
        ? `Your account is paused while the PulseMarket team settles a dispute${cleanReason ? ` (${cleanReason})` : ""}. You cannot sell or list until it is settled.`
        : "Your account is active again — you can sell and list.",
    link: "/dashboard",
  });
  return true;
}

// Milestone 51 — whether a student's account is paused, for the
// /admin dispute detail. Team only; a missing verification row
// reads as not paused.
export async function fetchVerificationFlagged(userId) {
  if (!supabase || !userId) return false;
  await requireOwner();
  const { data, error } = await supabase
    .from("verifications")
    .select("flagged")
    .eq("user_id", userId)
    .maybeSingle();
  if (error) throw error;
  return data?.flagged === true;
}

// Signed URL for one ID photo in the private bucket. Team only —
// the only caller is the /admin photo viewer. Storage RLS also
// refuses a non-team caller, but never mint a signed URL for a
// photo the caller was not allowed to ask for: a signed URL, once
// minted, is a bearer link that works for anyone who holds it
// until it expires. The link works for `expiresInSeconds`
// (default 1 hour) and then stops working — the photo is never
// public. Returns null when there is no photo.
export async function verificationIdPhotoUrl(path, expiresInSeconds = 3600) {
  if (!supabase || !path) return null;
  await requireOwner();
  const { data, error } = await supabase.storage
    .from(VERIFICATION_IDS_BUCKET)
    .createSignedUrl(path, expiresInSeconds);
  if (error) throw error;
  return data?.signedUrl || null;
}

// ---------------------------------------------------------------------------
// Listings (Milestone 4)
// ---------------------------------------------------------------------------

// Fix 2 (Richard, 2026-12-13): the old test listing must never show
// in any feed. Filtered here, in the query layer, so Home, Search,
// Trending, Just dropped and boosted can never surface it. The row
// itself is deleted in milestone-61.sql at the SQL stage; this
// filter covers the window before that runs (and stays harmless
// after — the id simply never matches again).
export const TEST_LISTING_ID = "7e7ba0ac-c895-41d7-896e-0a572e0b7a42";
const isFeedListing = (l) =>
  l.id !== TEST_LISTING_ID && l.listing_type !== "swap" && !isListingExpired(l);

// M70 trust ladder: batch-attach server-counted sales (distinct
// buyers, released only) so listing cards can show real tiers.
// Best effort — a missing RPC leaves seller_sales unset.
async function attachSellerSales(rows) {
  const ids = [...new Set((rows || []).map((r) => r.seller_id).filter(Boolean))];
  if (!supabase || !ids.length) return rows;
  // Seller @ID (M87): best effort, table may not exist yet.
  const handles = await fetchSellerHandles(ids);
  for (const r of rows) if (handles[r.seller_id]) r.seller_handle = handles[r.seller_id];
  const { data, error } = await supabase.rpc("seller_sales_counts", { p_ids: ids.slice(0, 200) });
  if (error) return rows;
  const byId = Object.fromEntries((data || []).map((r) => [r.seller_id, r]));
  for (const r of rows) {
    r.seller_sales = byId[r.seller_id]?.sales ?? 0;
    // 2026-12-18: the RPC already returns verified; dropping it
    // meant the card tick never showed and tiers showed for
    // flagged/rejected sellers. Unknown stays unknown (no tick).
    if (byId[r.seller_id]) r.seller_verified = byId[r.seller_id].verified === true;
  }
  return rows;
}

export async function fetchActiveListings(limit = 200) {
  if (!supabase) return [];
  const { data, error } = await supabase
    .from("listings")
    .select("*")
    .eq("status", "active")
    .neq("listing_type", "swap")
    .or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`)
    .order("created_at", { ascending: false })
    .limit(Math.max(1, Math.min(200, Number(limit) || 200)));
  if (error) {
    dbError(error, "fetch listings");
    return [];
  }
  return attachSellerSales((data || []).filter(isFeedListing));
}

// Morning deep check 2026-12-01: checked version of
// fetchActiveListings — the caller can tell a FAILED read apart
// from "no listings" (the plain version returns [] on error, so
// Search showed "No listings match yet" on a network blip).
export async function fetchActiveListingsChecked(limit = 200) {
  if (!supabase) return { rows: [], failed: true };
  const { data, error } = await supabase
    .from("listings")
    .select("*")
    .eq("status", "active")
    .neq("listing_type", "swap")
    .or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`)
    .order("created_at", { ascending: false })
    .limit(Math.max(1, Math.min(200, Number(limit) || 200)));
  if (error) {
    dbError(error, "fetch listings");
    return { rows: [], failed: true };
  }
  return { rows: await attachSellerSales((data || []).filter(isFeedListing)), failed: false };
}

// Night deep check 2026-12-02: boosted listings older than the
// fetched window never appeared anywhere — Home fetches 60 and
// Search 200 newest-first, and sortListings only boosts inside
// that window, so a boosted listing past the window was invisible
// for its whole 24/72h. This fetches the live boosts separately
// (same { rows, failed } shape) so callers can merge them in.
export async function fetchBoostedListingsChecked(limit = 200) {
  if (!supabase) return { rows: [], failed: true };
  const { data, error } = await supabase
    .from("listings")
    .select("*")
    .eq("status", "active")
    .neq("listing_type", "swap")
    .or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`)
    .gt("boosted_until", new Date().toISOString())
    .order("boosted_until", { ascending: true }) // soonest-expiring first: paid boosts must not fall past the cap
    .limit(Math.max(1, Math.min(200, Number(limit) || 200)));
  if (error) {
    dbError(error, "fetch boosted listings");
    return { rows: [], failed: true };
  }
  return { rows: await attachSellerSales((data || []).filter(isFeedListing)), failed: false };
}

// Nearby map: server radius RPC (draft SQL not run yet). Falls back
// to [] until nearby_listings exists, so weak-network Home stays safe.
export async function fetchNearbyListings(lat, lng, radiusKm = 10) {
  if (!supabase || !Number.isFinite(lat) || !Number.isFinite(lng)) return { rows: [], failed: true };
  const { data, error } = await supabase.rpc("nearby_listings", {
    p_lat: lat, p_lng: lng,
    p_radius_km: Math.max(1, Math.min(50, Number(radiusKm) || 10)),
  });
  if (error) { dbError(error, "fetch nearby listings"); return { rows: [], failed: true }; }
  return { rows: await attachSellerSales((data || []).filter(isFeedListing)), failed: false };
}

// One query for many listings (e.g. Evidence Locker titles) —
// never one fetch per listing.
export async function fetchListingsByIds(ids) {
  const clean = [...new Set((ids || []).filter(Boolean))];
  if (!supabase || clean.length === 0) return [];
  // Morning deep check 2026-12-02: the id list was fed to one
  // unbounded .in() query. Chunk it (200 per query, like the other
  // list fetches) so a large caller cannot build one giant query.
  const out = [];
  for (let i = 0; i < clean.length; i += 200) {
    const batch = clean.slice(i, i + 200);
    const { data, error } = await supabase
      .from("listings")
      .select("id, title")
      .in("id", batch);
    if (error) {
      dbError(error, "fetch listings by ids");
      // Titles are cosmetic — return what loaded so far instead of
      // dropping every title on one failed batch.
      return out;
    }
    out.push(...(data || []));
  }
  return out;
}

export async function fetchListing(id) {
  if (!supabase || !id) return null;
  const { data, error } = await supabase
    .from("listings")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  if (error) return dbError(error, "fetch listing");
  if (data) await attachSellerSales([data]);
  return data;
}

// Morning deep check 2026-12-01: checked version of fetchListing
// — the caller can tell a FAILED read apart from a missing listing
// (the plain version returns null for both, so ListingDetail said
// "no longer available" on a network blip).
export async function fetchListingChecked(id) {
  if (!supabase || !id) return { row: null, failed: true };
  // Night 2026-12-27: a mistyped/non-UUID link errored in PostgREST
  // and showed "try again" forever; it is simply not a listing.
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))
    return { row: null, failed: false };
  const { data, error } = await supabase
    .from("listings")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch listing");
    return { row: null, failed: true };
  }
  if (data) await attachSellerSales([data]);
  return { row: data || null, failed: false };
}

// Night deep check 2026-12-22: composite (created_at,id) cursor —
// created_at alone loops forever when >page rows share a timestamp.
function beforeCursor(query, before) {
  if (!before) return query;
  const ts = typeof before === "object" ? before.created_at : before;
  const id = typeof before === "object" ? before.id : null;
  if (id && /^[0-9a-f-]{36}$/i.test(id) && /^[0-9T:.+Z-]+$/.test(ts || "")) {
    return query.or(`created_at.lt.${ts},and(created_at.eq.${ts},id.lt.${id})`);
  }
  return query.lte("created_at", ts);
}
export async function fetchMyListings(userId, { before } = {}) {
  if (!supabase || !userId) return [];
  let query = supabase
    .from("listings")
    .select("*")
    .eq("seller_id", userId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  // Night deep check 2026-11-29: `<=` (not `<`) — two listings
  // stamped in the same instant straddled the page boundary and the
  // second one was never returned. Callers dedupe by id.
  query = beforeCursor(query, before);
  const { data, error } = await query.limit(200); // A seller's own list is bounded like every other list fetch.
  if (error) {
    dbError(error, "fetch my listings");
    return [];
  }
  const rows = data || [];
  // Cursor for the Dashboard "Load more": true when a full page came
  // back, so another page may exist.
  rows.hasMore = rows.length === 200;
  return rows;
}

// Morning deep check 2026-12-01: checked version of fetchMyListings
// — the caller can tell a FAILED read apart from "no listings".
export async function fetchMyListingsChecked(userId, { before } = {}) {
  if (!supabase || !userId) return { rows: [], failed: true };
  let query = supabase
    .from("listings")
    .select("*")
    .eq("seller_id", userId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  query = beforeCursor(query, before);
  const { data, error } = await query.limit(200);
  if (error) {
    dbError(error, "fetch my listings");
    return { rows: [], failed: true };
  }
  const rows = data || [];
  rows.hasMore = rows.length === 200;
  return { rows, failed: false };
}

export async function createListingRow(row) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!row || !row.seller_id) throw new Error("Missing seller.");
  // The row's seller must be the signed-in student. The function
  // used to check that seller's verification and then insert, so a
  // crafted call could publish a listing under another student's
  // name with only RLS in the way. (This file has no currentUser()
  // helper — this is the same supabase.auth.getUser() call
  // updateListing uses.)
  const { data: authData } = await supabase.auth.getUser();
  const caller = authData?.user || null;
  if (!caller || caller.id !== row.seller_id) {
    throw new Error("You can only post a listing as yourself.");
  }
  // A listing is only ever published by a student whose verification
  // is APPROVED on the server. The Sell page shows the form from the
  // device copy of the record, but that copy lives in localStorage
  // and anyone can write it — the server row is the check that
  // counts, and mere existence of a row is not enough: a student
  // still under review, or one who was rejected, must not sell.
  // Fail closed when the check itself fails: the insert would be the
  // next call, so a broken check must not let a listing through
  // unchecked.
  const { data: verification, error: verificationError } = await supabase
    .from("verifications")
    .select("user_id, account_type, university, country, currency, status, flagged")
    .eq("user_id", row.seller_id)
    .maybeSingle();
  if (verificationError) {
    throw new Error("Could not check your verification — try again.");
  }
  if (!verification) {
    throw new Error("Only verified sellers can sell — finish verification first.");
  }
  if (verification.status === "rejected") {
    throw new Error(
      "Your verification was not approved — submit it again with clear photos to sell."
    );
  }
  if (verification.status !== "approved") {
    throw new Error(
      "Your verification is under review — you can sell once the team approves it."
    );
  }
  // A flagged account (5 wrong handoff codes) is under team review:
  // no new listings until the team clears it — the same rule as
  // startConversation in chat.js, and the same as the buyer side
  // of the order rules. The database listing-insert trigger checks
  // flagged too (pm_validate_listing_insert, milestone-25 §5, kept
  // in milestone-28 §5), so a direct API insert is refused as well.
  // (Morning deep check 2026-11-30: the old comment here said the
  // trigger did not check flagged yet — it has since milestone-25.)
  if (verification.flagged) {
    throw new Error(
      "Your account is under review — contact support before posting a new listing."
    );
  }
  // Morning deep check 2026-11-28: the seller-debt gate was only
  // wired in Sell.jsx, so a crafted call to createListingRow — or
  // any other caller — could publish a listing while the seller
  // still owes money from an earlier order. The gate belongs here
  // (shipping.js exports it; listings.js already imports from
  // shipping.js, so no cycle).
  await assertSellerClearOfDebt(row.seller_id);
  validateListingKeys(
    row,
    new Set([
      "seller_id",
      "seller_label",
      "title",
      "description",
      "price",
      "condition",
      "category",
      "university",
      "state",
      "country",
      "currency",
      "ships_to",
      "delivery_methods",
      "courier",
      "parcel_weight_kg","item_weight_kg","packaging_weight_kg",
      "meetup_spot",
      "photos",
      "status",
      "listing_type",
      "swap_estimate",
      "swap_estimate_status",
      "swap_video_url",
      "swap_wants",
      // Fresh-copy fields only: duplicateListing() copies a listing
      // with its boost cleared and views reset. A NEW listing is
      // never born boosted or already viewed — those values must be
      // exactly the fresh ones, or the row is rejected.
      "boost_tier",
      "boosted_until",
      "views",
    ])
  );
  if (row.boost_tier !== undefined && row.boost_tier !== null) {
    throw new Error("A new listing cannot start boosted — boost it after it is live.");
  }
  if (row.boosted_until !== undefined && row.boosted_until !== null) {
    throw new Error("A new listing cannot start boosted — boost it after it is live.");
  }
  if (row.views !== undefined && row.views !== 0) {
    throw new Error("A new listing starts with 0 views.");
  }
  const clean = checkListingValues(row, verification.currency || "NGN", row.seller_id);
  // A new listing is always born 'active' — a passed-in status of
  // 'sold' or 'reserved' used to sail through validation and land
  // in the insert as-is.
  clean.status = "active";
  // Milestone 25: a listing carries the seller's locked country and
  // currency. Students keep university + state; ordinary sellers have
  // no university — their country is locked instead and `state` is
  // their free-text region. A listing must match the seller's own
  // verification on whichever identity they verified with.
  const isOrdinarySeller = verification.account_type === "ordinary";
  for (const field of [
    "title",
    "price",
    "condition",
    "category",
    "description",
    "state",
    "ships_to",
    "delivery_methods",
    "photos",
    "status",
  ]) {
    if (clean[field] === undefined || clean[field] === null || clean[field] === "") {
      throw new Error(`A listing needs a ${field}.`);
    }
  }
  if (isOrdinarySeller) {
    if (!clean.country) {
      throw new Error("A listing needs a country.");
    }
    if (clean.country !== verification.country) {
      throw new Error(
        "A listing must use your verified country — you verified in " +
          verification.country +
          "."
      );
    }
    if (clean.university) {
      throw new Error("An ordinary seller's listing has no university.");
    }
  } else {
    if (!clean.university) {
      throw new Error("A listing needs a university.");
    }
    if (!UNIVERSITY_NAMES.includes(clean.university)) {
      throw new Error("Choose your university from the list.");
    }
    // Milestone 22: the university is locked at verification. A
    // UNIPORT-verified student used to be able to post as "University
    // of Lagos" — the listing then showed the wrong state, state
    // filtering and same-state rules broke, and the shipping zone was
    // priced from the spoofed state. The database trigger is the
    // backstop (milestone-22.sql); this refuses it in the app first.
    if (clean.university !== verification.university) {
      throw new Error(
        "A listing must use your verified university — you verified as a student of " +
          verification.university +
          "."
      );
    }
    if (universityState(clean.university) !== clean.state) {
      throw new Error("The state does not match that university.");
    }
    if (clean.country && clean.country !== "Nigeria") {
      throw new Error("A student listing is in Nigeria.");
    }
  }
  // Currency is the seller's locked currency (NGN for students).
  clean.currency = verification.currency || "NGN";
  clean.country = isOrdinarySeller ? verification.country : "Nigeria";
  if (
    clean.delivery_methods[0] === "meetup" &&
    (clean.meetup_spot === undefined || clean.meetup_spot === null)
  ) {
    throw new Error("Choose a safe meetup spot.");
  }
  if (
    clean.delivery_methods[0] === "shipping" &&
    (clean.courier === undefined || clean.courier === null || !String(clean.courier).trim())
  ) {
    throw new Error("Type the name of the transport you will send it with.");
  }
  if (clean.delivery_methods[0] === "shipping" && !validParcelWeightKg(clean.parcel_weight_kg)) {
    throw new Error("Enter the parcel weight in kg — GIG shipping is priced by weight. Weigh the item with its packaging.");
  }
  if (clean.delivery_methods[0] !== "shipping") clean.parcel_weight_kg = clean.parcel_weight_kg ?? null;
  const { data, error } = await supabase
    .from("listings")
    .insert(clean)
    .select()
    .single();
  if (error) throw error;
  return data;
}

// How many orders are still open on a listing (reserved, paid,
// held, shipped or delivered). Count, don't fetch: the old code
// fetched the first 100 orders, so a listing with more than 100
// orders could be put back to active while a live order sat past
// the first page.
export async function fetchOpenOrderCount(listingId) {
  if (!supabase || !listingId) return 0;
  const { count, error } = await supabase
    .from("orders")
    .select("id", { count: "exact", head: true })
    .eq("listing_id", listingId)
    .in("status", ["reserved", "paid", "held", "shipped", "delivered"]);
  if (error) {
    // Morning deep check 2026-12-04: the raw Supabase error used to
    // reach the buyer/seller verbatim through setStatus /
    // doReactivate — a connection failure read like a database error.
    throw new Error("Could not check this listing — try again.");
  }
  return count || 0;
}

// Whether a non-seller participant may move a listing's status, for
// the status-only path in updateListing() (Milestone 22). The move
// must match the caller's own order on this listing: 'reserved'
// while their order is reserved/paid (placing the order), 'sold'
// once it is delivered/released (confirming delivery / releasing
// the money), and 'active' once it is cancelled/refunded — and
// only when no other open order sits on the listing, so a past
// buyer cannot free a listing while another buyer's order is open.
// A caller with no order on the listing may not move it at all.
async function statusMoveAllowedForParticipant(listingId, callerId, targetStatus) {
  if (!supabase || !listingId || !callerId) return false;
  const { data, error } = await supabase
    .from("orders")
    .select("id, status")
    .eq("listing_id", listingId)
    .eq("buyer_id", callerId);
  if (error) return false;
  const statuses = (data || []).map((o) => o.status);
  if (targetStatus === "reserved") {
    return statuses.some((s) => s === "reserved" || s === "paid");
  }
  if (targetStatus === "sold") {
    return statuses.some((s) => s === "delivered" || s === "released");
  }
  if (targetStatus === "active") {
    if (!statuses.some((s) => s === "cancelled" || s === "refunded")) return false;
    try {
      return (await fetchOpenOrderCount(listingId)) === 0;
    } catch {
      return false;
    }
  }
  return false;
}

export async function updateListing(id, patch, opts = {}) {
  if (!supabase || !id) throw new Error("Missing listing.");
  if (!patch || typeof patch !== "object" || Object.keys(patch).length === 0) {
    throw new Error("Nothing to update.");
  }
  // Boost fields are only ever set through boostListing() (which
  // computes the tier and the expiry itself). A direct call with a
  // boosted_until is how a free permanent boost used to be set.
  const allowed = new Set([
    "title",
    "price",
    "condition",
    "category",
    "description",
    "ships_to",
    "delivery_methods",
    "courier",
    "parcel_weight_kg","item_weight_kg","packaging_weight_kg",
    "meetup_spot",
    "photos",
    "status",
  ]);
  if (opts.allowBoost) {
    allowed.add("boost_tier");
    allowed.add("boosted_until");
  }
  validateListingKeys(patch, allowed);
  // The listing's currency prices the cap in checkListingValues —
  // read the row once here and reuse it in both branches below.
  // Night deep check 2026-12-04: the plain read returns null for
  // a failed read AND a missing listing, so a network blip during
  // an edit said "Listing not found." Use the checked read.
  const { row: listing, failed: listingFailed } = await fetchListingChecked(id);
  if (listingFailed) throw new Error("Could not check this listing — try again.");
  if (!listing) throw new Error("Listing not found.");
  // Night 2026-12-30: a packaging-only patch used to null the item
  // and parcel weights (checkListingValues saw no item weight and
  // read it as total-only). Merge the stored item weight in; with
  // none stored, refuse plainly instead of wiping the weights.
  if (patch.packaging_weight_kg !== undefined && patch.item_weight_kg === undefined
      && patch.parcel_weight_kg === undefined) {
    if (listing.item_weight_kg == null)
      throw new Error("Enter the normal item weight too — packaging weight alone cannot price shipping.");
    patch = { ...patch, item_weight_kg: listing.item_weight_kg };
  }
  const clean = checkListingValues(patch, listing.currency || "NGN", listing.seller_id);
  if (clean.boost_tier !== undefined && ![500, 1000].includes(clean.boost_tier)) {
    throw new Error("Unknown boost tier.");
  }
  if (clean.boosted_until !== undefined) {
    const until = new Date(clean.boosted_until).getTime();
    // Cap = the paid window + 1h clock-skew room (M56 L21):
    // ₦500 buys 7 days (168h, Richard 2026-12-13); a legacy
    // ₦1,000 request still gets its old 72 hours. Compare against
    // the caller's server-time base when given.
    const baseMs = opts.serverNowMs || Date.now();
    const capHours = clean.boost_tier === 1000 ? 73 : 169;
    if (
      Number.isNaN(until) ||
      until <= baseMs ||
      until > baseMs + capHours * 60 * 60 * 1000
    ) {
      throw new Error("A boost can last at most 7 days from now.");
    }
  }
  // A status-only patch is a system transition (an order was placed,
  // paid, delivered or cancelled) made by whichever side the order
  // flow runs as — the database trigger and the listing policies
  // still decide who may move it. Any other change is an edit, and
  // only the seller — or the PulseMarket team, who fix listings by
  // hand — makes those: before this fix any caller could rewrite
  // another student's price, university or state, or set a free
  // boost, straight through this helper. (Milestone 20, APP-10:
  // the team account is now allowed too; order participants still
  // only move the status through the order flows, never edit.)
  // Milestone 22: a status-only patch by anyone who is NOT the
  // seller or the team used to skip the ownership check entirely,
  // so a buyer from a cancelled order months ago could flip a live
  // listing to 'sold' (or a reserved one back to 'active') just by
  // calling this helper. The move must now match the caller's own
  // order on this listing: 'reserved' only while their order is
  // reserved/paid, 'sold' only once it is delivered/released, and
  // 'active' only once it is cancelled/refunded with no other open
  // order on the listing. The database trigger enforces the same
  // mapping (milestone-22.sql); this refuses it in the app first.
  const keys = Object.keys(clean);
  const isStatusOnly = keys.length === 1 && keys[0] === "status";
  // Morning deep check 2026-12-14: adding a harmless field used
  // to skip the status rules ({status:"active",description}).
  // Status moves only as a status-only system transition.
  if (!isStatusOnly && keys.includes("status") && clean.status !== listing.status) {
    throw new Error("An item's status moves with its order, not in an edit.");
  }
  if (isStatusOnly) {
    const { data: authData } = await supabase.auth.getUser();
    const caller = authData?.user || null;
    const isOwner = isOwnerEmail(caller?.email);
    if (caller && (isOwner || caller.id === listing.seller_id)) {
      // Seller / team: any status move the trigger allows.
      // Night deep check 2026-12-08: the seller half of that
      // had no app-side open-order check — the pages
      // (ListingDetail / Dashboard setStatus) refuse a manual
      // 'sold' / 'reserved' / 'active' move while an order is
      // open, but a direct call to this helper skipped it. Refuse
      // the same moves here. The order flows pass { system: true }
      // (createOrder flips to 'reserved', delivery / release flip
      // to 'sold', cancel / refund flip back to 'active') — those
      // are the status moving with the order, not by hand. The
      // team stays exempt: they fix listings by hand.
      // 2026-12-19 night: accepted swap has no order, so the
      // open-order check below missed owner Mark sold / Back to
      // active stranding a live swap (money held). Fail closed.
      if (!isOwner && caller.id === listing.seller_id && !opts.system && ["sold", "reserved", "active"].includes(clean.status)) {
        const { data: accSwap, error: accSwapError } = await supabase
          .from("swap_offers").select("id, owner_received_at, offerer_received_at").eq("listing_id", id).eq("status", "accepted").limit(1);
        if (accSwapError) throw new Error("Could not check this listing — try again.");
        // 2026-12-20: accepted row stays 'accepted' forever; once
        // BOTH sides received, Mark sold is the close-out (M77 allows
        // it) — blocking it stranded the listing reserved for ever.
        const swapRow = (accSwap || [])[0];
        const swapDone = swapRow && swapRow.owner_received_at && swapRow.offerer_received_at;
        if (swapRow && !(swapDone && clean.status === "sold")) throw new Error("This item has an accepted swap — it stays reserved until the swap finishes or the team cancels it.");
      }
      if (
        !isOwner &&
        caller.id === listing.seller_id &&
        !opts.system &&
        ["sold", "reserved", "active"].includes(clean.status) &&
        (await fetchOpenOrderCount(id)) > 0
      ) {
        throw new Error("This item has an open order on it — its status moves with the order, not by hand.");
      }
    } else {
      if (!caller) throw new Error("Sign in first to change a listing.");
      const allowed = await statusMoveAllowedForParticipant(id, caller.id, clean.status);
      if (!allowed) {
        throw new Error("Only the seller can change a listing's status.");
      }
    }
  }
  if (!isStatusOnly) {
    const { data: authData } = await supabase.auth.getUser();
    const caller = authData?.user || null;
    const isOwner = isOwnerEmail(caller?.email);
    if (!caller || (!isOwner && caller.id !== listing.seller_id)) {
      throw new Error("Only the seller can edit this listing.");
    }
    // Night deep check 2026-11-28: the deal fields (price, delivery
    // methods, courier, meetup spot, ships-to) must not change while
    // an order is open on the listing — the buyer agreed to the
    // listing as it stood, and a mid-order flip (meetup -> shipping,
    // or a price change) would leave buyer and listing disagreeing.
    // Night deep check 2026-11-29: photos and title join them — the
    // database already freezes them mid-order (milestone-23 §1,
    // DB-13), but the app let the seller try and get a raw database
    // error. Condition and description stay editable by Richard's
    // decision (L7): the dispute team reads the listing as it
    // stands. Status-only patches are system transitions and are
    // not affected (they take the isStatusOnly path above).
    const dealKeys = ["price", "delivery_methods", "courier", "parcel_weight_kg","item_weight_kg","packaging_weight_kg", "meetup_spot", "ships_to", "photos", "title", "category"];
    if (keys.some((k) => dealKeys.includes(k))) {
      // 2026-12-19: accepted swap = reserved on purpose, never reactivate.
  const { data: accSwap, error: accSwapError } = await supabase
    .from("swap_offers").select("id, owner_received_at, offerer_received_at").eq("listing_id", id)
    .eq("status", "accepted").limit(1);
  if (accSwapError) throw new Error("Could not check this listing — try again.");
  const swapRow = (accSwap || [])[0];
  if (swapRow && !(swapRow.owner_received_at && swapRow.offerer_received_at)) {
    throw new Error("This item has an accepted swap — it stays reserved until the swap finishes or the team cancels it.");
  }
  if ((await fetchOpenOrderCount(id)) > 0) {
        // Night 2026-12-30 (mirror M97 §8): weight/category-only
        // edits stay allowed while EVERY open order is reserved
        // with shipping still unpriced — the team prices from the
        // corrected weight. Any other deal key stays blocked.
        const weightKeys = ["parcel_weight_kg", "item_weight_kg", "packaging_weight_kg", "category"];
        const onlyWeight = keys.filter((k) => dealKeys.includes(k)).every((k) => weightKeys.includes(k));
        let mayFixWeight = false;
        if (onlyWeight) {
          const { data: openOrders, error: openError } = await supabase
            .from("orders").select("status, delivery_method, shipping_fee")
            .eq("listing_id", id)
            .in("status", ["reserved", "paid", "held", "shipped", "delivered"]);
          if (openError) throw new Error("Could not check this listing — try again.");
          mayFixWeight = (openOrders || []).length > 0 && openOrders.every((o) =>
            o.status === "reserved" && o.delivery_method === "shipping" && !(Number(o.shipping_fee) > 0));
        }
        if (!mayFixWeight)
          throw new Error("This item has an open order — the price, photos, title and delivery details cannot be changed until the order is finished.");
      }
      // Night deep check 2026-12-09: a sold listing's order is no
      // longer "open", so the check above let the seller rewrite
      // the price and title AFTER the sale — the public record of
      // what the buyer bought no longer matched the order. A sold
      // listing's deal fields are frozen; the team stays exempt
      // (they fix listings by hand).
      if (listing.status === "sold" && !isOwner) {
        throw new Error("This item is sold — its price, photos, title and delivery details can no longer be changed.");
      }
    }
  }
  // Morning deep check 2026-12-22: a partial patch could leave an
  // undeliverable listing (meetup with no spot / shipping with no
  // transport) — create checks the pair, update never did. Judge
  // the merged row, like create does.
  if (!isStatusOnly) {
    const merged = { ...listing, ...clean };
    const methods = Array.isArray(merged.delivery_methods) ? merged.delivery_methods : [];
    if (methods.includes("meetup") && !merged.meetup_spot) {
      throw new Error("Choose a safe meetup spot.");
    }
    if (methods.includes("shipping") && !String(merged.courier || "").trim()) {
      throw new Error("Type the name of the transport you will send it with.");
    }
    if (methods.includes("shipping") && !opts.allowBoost && !validParcelWeightKg(merged.parcel_weight_kg)) {
      throw new Error("Enter the parcel weight in kg — GIG shipping is priced by weight. Weigh the item with its packaging.");
    }
  }
  let query = supabase.from("listings").update(clean).eq("id", id);
  // Night check 2027-01-01: only write if status is still what we
  // checked — a reserve/sale landing between check and write must
  // not be overwritten. Boost apply keeps its own guard below.
  if (!opts.boostGuardIso && listing.status) query = query.eq("status", listing.status);
  if (opts.boostGuardIso) {
    // (2026-12-12 morning check) Conditional boost apply: only
    // while the listing is still active with no live boost, so
    // two team confirms cannot both land and overwrite.
    query = query
      .eq("status", "active")
      .or(`boosted_until.is.null,boosted_until.lte.${opts.boostGuardIso}`);
  }
  const { data, error } = await query.select().maybeSingle();
  if (error) throw error;
  if (!data) {
    throw new Error(opts.boostGuardIso
      ? "This listing already has a live boost or is no longer active — confirming again would take the money without applying a new boost. Refund the buyer instead."
      : "That change did not go through — the listing may have changed. Reload and try again.");
  }
  return data;
}

// Put a listing back to 'active' — but never while an open order
// sits on it. The seller's "Back to active" button used to flip a
// reserved listing live even with a buyer mid-order: the listing
// then looked available while the one-open-order index refused the
// next buyer with a confusing "just reserved by someone else"
// error. Cancelling still flips the listing back (cancelOrder sets
// the order cancelled first, so no open order remains by then).
export async function reactivateListing(id) {
  if (!supabase || !id) throw new Error("Missing listing.");
  // Morning deep check 2026-12-04: "sold" is terminal — the M29
  // trigger refuses any status change on a sold listing, so without
  // this the tap failed with a raw database error. A sold item stays
  // sold even after the money is released; it must not go live again
  // for a second buyer to reserve and pay for.
  // Night deep check 2026-12-04: checked read — a failed read
  // during a reactivate said "Listing not found." instead of
  // "try again".
  const { row: listing, failed: listingFailed } = await fetchListingChecked(id);
  if (listingFailed) throw new Error("Could not check this listing — try again.");
  if (!listing) throw new Error("Listing not found.");
  if (listing.status === "sold") {
    throw new Error("This item is sold — a sold listing cannot go back on sale.");
  }
  // Count, don't fetch (see fetchOpenOrderCount): a listing with
  // more than 100 orders could otherwise be put back to active
  // while a live order sat past the first page.
  if ((await fetchOpenOrderCount(id)) > 0) {
    throw new Error(
      "This item has an open order on it — it stays reserved until that order is cancelled, delivered or refunded."
    );
  }
  // Morning 2026-12-31: relisting bypassed the seller-debt gate
  // (insert-only) — a seller owing money could sell again.
  await assertSellerClearOfDebt(listing.seller_id);
  return updateListing(id, { status: "active" });
}

export async function deleteListing(id) {
  if (!supabase || !id) throw new Error("Missing listing.");
  // Only the listing's seller — or the PulseMarket team — may
  // delete it. updateListing checks this; deleteListing had no
  // app-side check at all, so any signed-in caller could delete
  // another student's listing (RLS was the only backstop).
  // Night deep check 2026-12-04: checked read — a failed read
  // during a delete said "Listing not found." instead of
  // "try again".
  const { row: listing, failed: listingFailed } = await fetchListingChecked(id);
  if (listingFailed) throw new Error("Could not check this listing — try again.");
  if (!listing) throw new Error("Listing not found.");
  const { data: authData } = await supabase.auth.getUser();
  const caller = authData?.user || null;
  const isOwner = isOwnerEmail(caller?.email);
  if (!caller || (!isOwner && caller.id !== listing.seller_id)) {
    throw new Error("Only the seller can delete this listing.");
  }
  // Deleting a listing cascades in the database: every order for it
  // (and their handoff, checkpoints and evidence) is deleted too.
  // Refuse while ANY order history exists — a seller with an order
  // on the listing marks it sold instead. A listing whose orders
  // were all cancelled used to be deletable, and the cancelled
  // orders (plus their handoff, checkpoint and evidence rows)
  // vanished with it — cancelled history is still history. Count,
  // don't fetch: the old code fetched the first 100 orders, so a
  // listing with more than 100 orders could be deleted while a live
  // order sat past the first page.
  const { count, error: ordersError } = await supabase
    .from("orders")
    .select("id", { count: "exact", head: true })
    .eq("listing_id", id);
  if (ordersError) throw ordersError;
  if ((count || 0) > 0) {
    throw new Error(
      "This listing has orders on it — mark it sold instead of deleting it, so the order history stays."
    );
  }
  // Audit run-2 (M69): chats and swap offers cascade too — deleting
  // erased that evidence. The server refuses as well.
  // 2026-12-23: boost_purchases cascades too — a paid/pending boost
  // record must not vanish with the listing.
  for (const table of ["conversations", "swap_offers", "boost_purchases"]) {
    const { count: n, error: e } = await supabase
      .from(table).select("id", { count: "exact", head: true })
      .eq("listing_id", id);
    if (e) throw new Error("Could not check this listing — try again.");
    if ((n || 0) > 0) {
      throw new Error(
        "This listing has chats, swap offers or a boost record on it — mark it sold instead of deleting it, so the history stays."
      );
    }
  }
  const { data: deleted, error } = await supabase.from("listings").delete().eq("id", id).select("id");
  if (error) throw error;
  // Night deep check 2026-12-20: delete RLS is seller-only, so a
  // team delete removed 0 rows and the UI still said done.
  if (!deleted?.length) throw new Error("This listing could not be deleted — only the seller can delete it. Mark it sold instead.");
}

// Best-effort removal of just-uploaded listing media after a
// failed create (Swap/SwapPanel orphaned uploads on every retry).
export async function removeUploadedListingMedia(urls) {
  if (!supabase?.supabaseUrl || !(urls || []).length) return;
  try {
    const prefix = `${supabase.supabaseUrl}/storage/v1/object/public/${LISTING_PHOTOS_BUCKET}/`;
    const paths = urls.filter((u) => typeof u === "string" && u.startsWith(prefix))
      .map((u) => u.slice(prefix.length));
    if (paths.length) await supabase.storage.from(LISTING_PHOTOS_BUCKET).remove(paths);
  } catch { /* cleanup must never mask the original error */ }
}

export async function duplicateListing(listing) {
  // 2026-12-17: duplicating a reserved / accepted-swap item made a
  // second sellable copy of the same physical item (double-sell).
  // 2026-12-18: never trust the caller's possibly-stale status —
  // refetch, and fail closed if the swap check cannot run. A swap
  // both sides received is finished and no longer blocks.
  let status = listing.status;
  if (supabase) {
    const { data, error } = await supabase.from("listings")
      .select("status").eq("id", listing.id).maybeSingle();
    if (error || !data) throw new Error("Could not check this listing — try again before duplicating it.");
    status = data.status;
  }
  if (status === "reserved")
    throw new Error("This item is reserved for a buyer or swap — finish that deal before duplicating it.");
  if (await fetchOpenOrderCount(listing.id) > 0)
    throw new Error("This item has an open order — finish that deal before duplicating it.");
  if (supabase) {
    const { data, error } = await supabase.from("swap_offers")
      .select("owner_received_at, offerer_received_at")
      .eq("listing_id", listing.id).eq("status", "accepted");
    if (error) throw new Error("Could not check this listing — try again before duplicating it.");
    if ((data || []).some((o) => !o.owner_received_at || !o.offerer_received_at))
      throw new Error("This item has an accepted swap — finish that swap before duplicating it.");
    // Morning deep check 2026-12-29: a live agreed bargain or pending
    // swap offers also mean one physical item is spoken for —
    // duplicating made a second sellable copy (double-sell).
    // 2026-12-30: agreed price/terms live on conversations, not
    // listings — the old select named columns that do not exist,
    // so every Duplicate tap failed. Mirror agreedPriceLive.
    const { data: convs, error: liveErr } = await supabase.from("conversations")
      .select("agreed_price, agreed_terms").eq("listing_id", listing.id)
      .not("agreed_price", "is", null).limit(20);
    if (liveErr) throw new Error("Could not check this listing — try again before duplicating it.");
    if ((convs || []).some((c) => agreedPriceLive(c.agreed_price, c.agreed_terms)))
      throw new Error("This item has a live agreed bargain — finish that deal before duplicating it.");
    // Stale pending offers (past the 7-day accept window) no
    // longer block — they can never be accepted.
    const { data: pend, error: pendErr } = await supabase.from("swap_offers")
      .select("id").eq("listing_id", listing.id).eq("status", "pending")
      .gt("created_at", new Date(Date.now() - 7 * 24 * 3600 * 1000).toISOString()).limit(1);
    if (pendErr) throw new Error("Could not check this listing — try again before duplicating it.");
    if (pend?.length)
      throw new Error("This item has pending swap offers — finish or decline them before duplicating it.");
  }
  const copy = {
    seller_id: listing.seller_id,
    seller_label: listing.seller_label,
    // "(copy)" is 7 characters — a title of 114+ characters would
    // push the copy over the 120-character limit and
    // createListingRow would refuse it. Truncate so a long-titled
    // listing can still be duplicated.
    title: `${listing.title} (copy)`.slice(0, 120),
    description: listing.description,
    price: listing.price,
    condition: listing.condition,
    category: listing.category,
    university: listing.university,
    // (2026-12-12 morning check) Ordinary sellers could never
    // duplicate: create requires a country and the copy dropped
    // it (and the currency).
    country: listing.country,
    currency: listing.currency,
    state: listing.state,
    ships_to: listing.ships_to,
    delivery_methods: listing.delivery_methods,
    courier: listing.courier,
    parcel_weight_kg: listing.parcel_weight_kg ?? null, item_weight_kg: listing.item_weight_kg ?? null, packaging_weight_kg: listing.packaging_weight_kg ?? null,
    meetup_spot: listing.meetup_spot,
    photos: listing.photos,
    // 2026-12-15: a duplicated swap listing silently became a sell
    // listing. Carry the swap fields; estimate resets to pending
    // server-side on insert.
    listing_type: listing.listing_type || "sell",
    swap_video_url: listing.swap_video_url || null,
    swap_wants: listing.swap_wants || null,
    status: "active",
    boost_tier: null,
    boosted_until: null,
    views: 0,
  };
  return createListingRow(copy);
}

export async function bumpViews(listing) {
  if (!supabase || !listing?.id) return;
  // Morning deep check 2026-11-30 (M6): the old read-then-write
  // was RLS-dead for strangers (the listings UPDATE policy only
  // permits seller/team/order participants) yet unlimited for the
  // seller, and two viewers at once lost an increment. The M20
  // bump_listing_view RPC counts one view per user per listing per
  // day, server-side. Views are cosmetic: if the RPC is missing
  // (M20 SQL not run yet) or the bump fails, just skip it — never
  // fall back to a direct update.
  try {
    const { error } = await supabase.rpc("bump_listing_view", {
      p_listing_id: listing.id,
    });
    if (error) throw error;
  } catch {
    return;
  }
}

// Boost: team-confirmed manual payment (see M20 note below).
//
// Milestone 20 (M-2): a boost is no longer self-granted. The
// purchase_boost RPC records a pending boost_purchases row (the team
// confirms the payment in /admin, then the boost is applied), so a
// seller can no longer set a free 72h boost by direct API and renew
// it forever. The RPC lives in the Milestone 20 SQL; until that SQL
// runs it does not exist, so the request is refused instead of
// falling back to a direct update (the old fallback granted a free
// boost with no payment — removed in the morning deep check
// 2026-11-30). Any other error is re-thrown. On RPC success the listing is NOT boosted yet:
// the plain message says so, and ListingDetail shows it instead of
// "Boosted until …".
export async function boostListing(id, tierAmount) {
  const tier = BOOST_TIERS.find((t) => t.amount === tierAmount);
  if (!tier) throw new Error("Unknown boost tier.");
  try {
    const { error: rpcError } = await supabase.rpc("purchase_boost", {
      p_listing_id: id,
      p_tier: tier.amount,
    });
    if (rpcError) throw rpcError;
    const listing = await fetchListing(id);
    return {
      ...(listing || { id }),
      boostRequested: true,
      boostMessage:
        "Boost requested — pay ₦500 into the PulseMarket account (ask support for the account details if you do not have them). The team confirms payment, then your 7-day boost starts.",
    };
  } catch (err) {
    const code = String(err?.code || "");
    const message = String(err?.message || "");
    const rpcMissing =
      code === "PGRST202" ||
      code === "42883" ||
      /could not find the function/i.test(message) ||
      /function .*purchase_boost.* does not exist/i.test(message);
    if (rpcMissing) {
      // Morning deep check 2026-11-30 (M5): the old fallback
      // granted a FREE boost by direct update whenever the RPC was
      // missing — no payment, no active-status check, no live-boost
      // check, and the expiry came from the phone's clock. Refuse
      // instead; a boost is only ever granted through purchase_boost.
      throw new Error("Boosts are not switched on yet — the team is setting them up. Try again soon.");
    }
    throw err;
  }
}

// Milestone 20 (M-2): the team's boost queue — pending
// boost_purchases rows, oldest first, so the earliest request is
// confirmed first. Team only; the table and the RPC arrive with
// the Milestone 20 SQL, so until then this throws and /admin shows
// a plain note instead of a queue.
export async function fetchBoostRequests() {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  // (M56) L16: no limit, so PostgREST silently stopped at its
  // 1000-row default and the oldest pending boost requests never
  // showed. Page through all of them.
  const all = [];
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("boost_purchases")
      .select("*")
      .eq("status", "pending_payment")
      .order("created_at", { ascending: true })
      .order("id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (error) throw error;
    all.push(...(data || []));
    if (!data || data.length < PAGE) break;
  }
  return all;
}

// Milestone 20 (M-2): confirm a pending boost purchase. Marks the
// row 'paid', then applies the boost to the listing (same tier and
// expiry the old direct path set). No bank details anywhere — the
// team confirms the payment arrived by hand outside the app. If the
// boost itself fails after the row is marked paid, the error says so
// plainly and confirming again retries the boost (the row is
// already paid, so it is not marked twice).
export async function confirmBoostPurchase(row) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!row?.id) throw new Error("Missing boost request.");
  await requireOwner();
  const tierAmount =
    row.boost_tier ?? row.tier ?? row.amount ?? row.tier_amount ?? null;
  const tier =
    BOOST_TIERS.find((t) => t.amount === Number(tierAmount)) ||
    (Number(tierAmount) === 1000 ? { amount: 1000, hours: 72 } : null);
  if (!tier || !row.listing_id) {
    throw new Error(
      "Boost request is missing its tier or listing — apply the boost by hand."
    );
  }
  // Marking paid is the claim on this request: it must match a row
  // still 'pending_payment', or a second confirm (double-tap, or two
  // team members at once) would silently pass and re-apply the boost
  // below. A retry after a FAILED apply still works: the row is
  // already paid, so this update matches nothing — but the listing
  // then carries no trace of this tier, so the apply runs again.
  const { data: markedPaid, error: paidError } = await supabase
    .from("boost_purchases")
    .update({ status: "paid" })
    .eq("id", row.id)
    .eq("status", "pending_payment")
    .select("id");
  if (paidError) throw paidError;
  const claimed = (markedPaid?.length || 0) > 0;
  // 2026-12-20: !claimed also happens when the seller CANCELLED the
  // pending request (new Dashboard button) while the team queue was
  // open — falling through applied the boost free. Only a row that
  // is really 'paid' (retry after failed apply) may continue.
  if (!claimed) {
    const { data: cur, error: curError } = await supabase
      .from("boost_purchases").select("status").eq("id", row.id).maybeSingle();
    if (curError || !cur) throw new Error("Could not check this boost request — try confirming again.");
    if (cur.status !== "paid") throw new Error("This boost request was cancelled — do not confirm it. If the seller paid, refund them.");
  }
  // A second confirm of the same request (double-tap, or two team
  // members at once) must not extend the boost: the row is already
  // 'paid', so the update above matched nothing — but the boost may
  // already be live from the first confirm. Skip re-applying
  // whenever ANY boost is currently live on the listing — a stale
  // re-confirm of a different tier used to overwrite the live boost
  // with this row's tier. A retry after a FAILED apply still works:
  // the listing is not boosted then, so it applies.
  const listingRes = await fetchListingChecked(row.listing_id);
  if (listingRes.failed) {
    // Morning deep check 2026-12-02: fetchListing returns null on
    // BOTH "not found" and "read failed", so a network blip during
    // a confirm used to tell the team to refund a live, paid-for
    // boost. A failed read is "try confirming again", not "refund".
    throw new Error("Could not check whether this boost applied — try confirming again.");
  }
  const listing = listingRes.row;
  // Night deep check 2026-12-06: the seller was never told their
  // confirmed boost was live — they only found out by seeing the
  // listing move. Tell them, but ONLY when this confirm applied
  // the boost (the two paths below): a re-confirm of a boost that
  // is already live must not notify again. notifyUser never throws.
  const notifyBoostLive = () => {
    if (!listing?.seller_id) return;
    notifyUser(listing.seller_id, {
      kind: "boost",
      title: "Your boost is live",
      body: `Your ${tier.hours >= 168 ? "7-day" : `${tier.hours}-hour`} boost is now live on "${listing.title || "your listing"}" — it shows first until it ends.`,
      link: `/listing/${row.listing_id}`,
    });
  };
  if (!listing) {
    // The listing is gone (deleted) — the boost can never apply, so
    // say so plainly instead of the generic "marked paid but did not
    // apply" message, which invites confirming again forever.
    throw new Error(
      "This listing no longer exists — the boost cannot be applied. Refund the buyer if they paid."
    );
  }
  // Morning deep check 2026-11-30 (H1): the M26 trigger
  // pm_apply_paid_boost applies the boost the moment this row is
  // marked paid — so on the normal first confirm the listing is
  // ALREADY boosted when it is re-read below, and the old code
  // threw "Refund the buyer instead" for a boost the seller already
  // has. If the trigger stamped THIS purchase (boost_applied_at
  // set), the boost is live and this confirm is done. Only when
  // this confirm just claimed the row is the stamp read: a
  // re-confirm of an older paid row falls through to the guards
  // below, so it can never silently report success for a boost
  // that has since expired.
  if (claimed) {
    const { data: purchaseRow, error: stampError } = await supabase
      .from("boost_purchases")
      .select("boost_applied_at")
      .eq("id", row.id)
      .maybeSingle();
    // Night deep check 2026-11-30: a failed stamp read used to fall
    // through silently — with a live boost on the listing the guard
    // below then threw "Refund the buyer instead" for a boost that
    // is live and correctly paid for. A failed read must say so
    // plainly and invite a retry instead. The one exception is a
    // missing column (M26 not run yet): then there is no stamp to
    // read, and the old fall-through to the apply below is right.
    if (stampError) {
      const stampMsg = String(stampError.message || "");
      const missingColumn =
        stampError.code === "42703" ||
        /column .*boost_applied_at.*does not exist/i.test(stampMsg);
      if (!missingColumn) {
        throw new Error(
          "Could not check whether this boost applied — try confirming again."
        );
      }
    } else if (purchaseRow?.boost_applied_at) {
      notifyBoostLive();
      return true;
    }
  }
  if (
    listing.boosted_until &&
    new Date(listing.boosted_until).getTime() > Date.now()
  ) {
    // A re-confirm of a row that is ALREADY paid (claimed is false)
    // is harmless: the boost is already live from the first
    // confirm, so report success. But if THIS confirm just claimed
    // the row (claimed is true), the seller has paid for a second
    // boost while one is live — and this confirm would mark it paid
    // and return success without applying anything, keeping the
    // money for a boost the seller never got. Refuse plainly so the
    // team refunds it instead.
    if (claimed) {
      throw new Error(
        "This listing already has a live boost — confirming this purchase would take the money without applying a new boost. Refund the buyer instead."
      );
    }
    // Re-confirm is only success when THIS purchase applied (stamp
    // checked above); a different purchase's live boost must not
    // hide that this seller paid and got nothing.
    throw new Error(
      "This boost purchase is marked paid but was never applied (another boost is live). Refund the buyer instead — do not confirm it as done."
    );
  }
  // (The listing-status check now sits after the expired-boost
  // trace below — night deep check 2026-12-03.)
  if (!claimed && listing && listing.boost_tier === tier.amount && listing.boosted_until) {
    // Already paid AND this tier was already applied for this
    // listing (its boost has since expired): confirming again
    // would grant a fresh boost for free. Refuse plainly — the
    // team can apply a new boost by hand if one is really needed.
    // (A failed apply leaves no such trace on the listing, so a
    // genuine retry still reaches the apply below.)
    // Night deep check 2026-11-30: the listing trace alone does
    // NOT prove this purchase was the one that applied — an earlier
    // purchase of the same tier leaves the exact same trace after
    // it expires, and refusing then leaves a paid seller with no
    // boost. Only refuse when this row carries the apply stamp
    // (M26 trigger stamped it), or when no other purchase for this
    // listing carries one (the trace then most likely came from
    // this row's own first confirm, before M26). When another
    // purchase row carries the stamp, the expired boost was theirs
    // and this purchase never got its boost — fall through and
    // apply it. A failed stamp read refuses too (safe direction:
    // no free boost; the team retries).
    const { data: thisStamp } = await supabase
      .from("boost_purchases")
      .select("boost_applied_at")
      .eq("id", row.id)
      .maybeSingle();
    if (thisStamp?.boost_applied_at) {
      throw new Error(
        "This boost was already confirmed and its boost has ended — confirming again would grant a new boost for free. Apply a new boost by hand if one is needed."
      );
    }
    const { data: otherStamps } = await supabase
      .from("boost_purchases")
      .select("id")
      .eq("listing_id", row.listing_id)
      .neq("id", row.id)
      .not("boost_applied_at", "is", null)
      .limit(1);
    if (!(otherStamps || []).length) {
      throw new Error(
        "This boost was already confirmed and its boost has ended — confirming again would grant a new boost for free. Apply a new boost by hand if one is needed."
      );
    }
  }
  // Night deep check 2026-12-03: this check used to sit BEFORE the
  // expired-boost trace above — a re-confirm of a boost that was
  // already delivered (applied, expired, listing then reserved)
  // wrongly said "refund the buyer" for a boost the seller already
  // got. The trace check now runs first and refuses those with the
  // right words; only a purchase that never applied reaches here.
  // Morning deep check 2026-12-03: a boost confirmed after the
  // listing went reserved or sold was applied (or left a paid row
  // behind) for visibility the seller never got. Refuse it, in the
  // same words as the listing-gone branch above: the boost can
  // never apply, so the team refunds the buyer. This sits after
  // the live-boost branch above on purpose: a re-confirm of a
  // boost that is already live still returns true — the boost was
  // already delivered, so no refund is owed.
  if (listing.status && listing.status !== "active") {
    throw new Error(
      "This listing is no longer active — the boost cannot be applied. Refund the buyer if they paid."
    );
  }
  // (M56) L21 + lib M1: re-check the listing right before applying,
  // on SERVER time (pm_server_now, same pattern as autoRelease.js).
  // The guards above read the listing before the stamp checks, so
  // two confirms running at once (two team members, two purchases)
  // could both pass them and the second would overwrite the first's
  // boost while the seller paid twice. A failed server-time read
  // stops the confirm instead of falling back to the team device's
  // clock — a fast clock would end a paid boost early.
  const serverNowMs = await fetchServerNowMs();
  if (serverNowMs === null) {
    throw new Error("Could not check the time — try confirming again.");
  }
  const freshRes = await fetchListingChecked(row.listing_id);
  if (freshRes.failed || !freshRes.row) {
    throw new Error("Could not check whether this boost applied — try confirming again.");
  }
  if (
    freshRes.row.boosted_until &&
    new Date(freshRes.row.boosted_until).getTime() > serverNowMs
  ) {
    if (claimed) {
      throw new Error(
        "This listing already has a live boost — confirming this purchase would take the money without applying a new boost. Refund the buyer instead."
      );
    }
    return true;
  }
  try {
    await updateListing(
      row.listing_id,
      {
        boost_tier: tier.amount,
        boosted_until: new Date(
          serverNowMs + tier.hours * 60 * 60 * 1000
        ).toISOString(),
      },
      {
        allowBoost: true,
        serverNowMs,
        boostGuardIso: new Date(serverNowMs).toISOString(),
      }
    );
  } catch (err) {
    throw new Error(
      `Boost marked paid, but the boost itself did not apply (${err?.message || "try confirming again"}).`
    );
  }
  notifyBoostLive();
  return true;
}

// Server time, for money/visibility decisions that must not depend
// on the team's device clock. Null when it cannot be read —
// callers stop instead of falling back (autoRelease.js pattern).
async function fetchServerNowMs() {
  try {
    const { data, error } = await supabase.rpc("pm_server_now");
    if (error || !data) return null;
    const ms = new Date(data).getTime();
    return Number.isNaN(ms) ? null : ms;
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// Listing photos — upload downscaled JPEGs to the listing-photos bucket.
// ---------------------------------------------------------------------------

async function dataUrlToBlob(dataUrl) {
  // Morning deep check 2026-12-02: this used to fetch() ANY string,
  // so a direct caller could pass an https:// link and publish a
  // downloaded photo as a listing photo. Only a data:image: URL
  // may come through (same guard as evidence.js toBlob).
  // Night deep check 2026-12-02: note honestly what that gate does
  // NOT prove — a data: URL is just a base64-encoded file, so any
  // downloaded photo re-encoded as data: passes it too. It refuses
  // web links, not fakes; the backstop is the team's spot-check of
  // unboxing videos, with server-side attestation as the future fix.
  if (typeof dataUrl !== "string" || !dataUrl.startsWith("data:image/")) {
    throw new Error("Add photos with the in-app camera or photo picker first.");
  }
  const res = await fetch(dataUrl);
  return res.blob();
}

export async function uploadListingPhotos(userId, dataUrls) {
  if (!supabase) throw new Error("Supabase is not configured.");
  // A listing holds at most 4 photos — passing more used to upload
  // all of them and silently drop the extras.
  if (!dataUrls || dataUrls.length === 0) {
    throw new Error("Add at least 1 photo.");
  }
  if (dataUrls.length > 4) {
    throw new Error("A listing can have at most 4 photos.");
  }
  const urls = [];
  const uploadedPaths = [];
  try {
    for (let i = 0; i < dataUrls.length; i++) {
      const blob = await dataUrlToBlob(dataUrls[i]);
      if (blob.size > 10 * 1024 * 1024) {
        throw new Error("That photo is too big — keep listing photos under 10MB.");
      }
      // Milestone 20 (APP-10): the file must actually be a photo —
      // a renamed video or document used to sail through on its MIME
      // type alone. Same magic-byte check as the waybill photos.
      await assertRealPhoto(blob, "listing");
      const path = `${userId}/${Date.now()}-${i}-${Math.random().toString(36).slice(2,8)}.jpg`; // 2026-12-24 no same-ms collision
      const { error } = await supabase.storage
        .from(LISTING_PHOTOS_BUCKET)
        .upload(path, blob, { contentType: "image/jpeg", upsert: false });
      if (error) throw error;
      uploadedPaths.push(path);
      const { data } = supabase.storage
        .from(LISTING_PHOTOS_BUCKET)
        .getPublicUrl(path);
      urls.push(data.publicUrl);
    }
  } catch (err) {
    // A failure part-way used to leave the photos already uploaded
    // orphaned in the bucket. Remove them before rethrowing, so a
    // failed publish leaves nothing behind.
    if (uploadedPaths.length > 0) {
      await supabase.storage.from(LISTING_PHOTOS_BUCKET).remove(uploadedPaths);
    }
    throw err;
  }
  return urls;
}

// ---------------------------------------------------------------------------
// Watchlist (saved items)
// ---------------------------------------------------------------------------

export async function fetchWatchlistIds(userId) {
  if (!supabase || !userId) return [];
  const { data, error } = await supabase
    .from("watchlist")
    .select("listing_id")
    .eq("user_id", userId)
    .limit(500); // Bound: only used to test membership for one listing.
  if (error) {
    dbError(error, "fetch watchlist");
    return [];
  }
  return (data || []).map((r) => r.listing_id);
}

// Night deep check 2026-12-04: fetchWatchlistIds reads an
// unordered, capped 500 rows to test membership for ONE listing —
// a user with 500+ saved items could see "Save" on an item already
// saved. Ask the database for that one row instead.
export async function isWatchlisted(userId, listingId) {
  if (!supabase || !userId || !listingId) return false;
  const { data, error } = await supabase
    .from("watchlist")
    .select("listing_id")
    .eq("user_id", userId)
    .eq("listing_id", listingId)
    .limit(1);
  if (error) {
    dbError(error, "check watchlist");
    return false;
  }
  return (data || []).length > 0;
}

const timedRace = (p, ms = 15000) => Promise.race([p,
  new Promise((_, rej) => setTimeout(() => rej(new Error("timed out")), ms))]);

export async function setWatchlisted(userId, listingId, saved) {
  if (!supabase || !userId) return false;
  if (saved) {
    const { error } = await timedRace(supabase
      .from("watchlist")
      .insert({ user_id: userId, listing_id: listingId })).catch(() => ({ error: { message: "timed out" } })); // 2026-12-30
    if (error) {
      // Already saved — a double tap, or the same save from another
      // device, hits the (user, listing) key. That is a success, not
      // an error: the item is on the watchlist either way.
      if (error.code === "23505") return true;
      dbError(error, "save to watchlist");
      return false;
    }
  } else {
    const { error } = await timedRace(supabase
      .from("watchlist")
      .delete()
      .eq("user_id", userId)
      .eq("listing_id", listingId)).catch(() => ({ error: { message: "timed out" } }));
    if (error) {
      dbError(error, "remove from watchlist");
      return false;
    }
  }
  return true;
}
