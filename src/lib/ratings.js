// Milestone 11 — Ratings after completed deals + invite codes.
// Every read function returns null / [] / 0-shaped data and logs the
// error when the tables do not exist yet (owner has not run
// supabase/milestone-11.sql), so the app says so honestly instead of
// crashing. Write functions throw a clear Error instead.
//
// Ratings: a buyer rates the seller once, only when the order status
// is 'released'. The database enforces it twice — a UNIQUE constraint
// on ratings.order_id and the RLS INSERT policy in milestone-11.sql —
// and this file checks the same rules up front so the buyer gets a
// plain-English error instead of a database error. Milestone 20
// (APP-7 / M-25): a 'delivered' CASH order can be rated too — cash
// ends at 'delivered', so cash buyers could never rate before. The
// database policy still requires 'released' until the Milestone 20
// SQL widens it, so a refused cash rating is caught below and shown
// as a plain "not switched on yet" message instead of a crash.
//
// Referrals: invite codes look like PM-XXXXXX (same pattern as the
// seller handoff code in handoff.js — 6 uppercase letters/digits,
// no I, O, 0 or 1, so the code cannot be misread off a phone screen).
// getOrCreateInviteCode reads the student's verifications row; the
// Milestone 3 + 4 policy "Students update their own verification"
// lets the owner update their own row, so a missing code can be
// filled in from the app. fetchReferralCount calls the
// count_referrals database function (see milestone-11.sql): the
// verifications SELECT policy only lets a student read their own row,
// so a plain client-side count would always read 0.
import { supabase } from "./supabase";
import { hasContactDetails } from "./contactGuard";
import { displaySellerLabel, fetchVerificationRow, hasFakeTrustMark } from "./listings";
import { notifyUser } from "./notifications";

// Invite codes: 'PM-' + 6 uppercase letters/digits (no I, O, 0 or 1).
export function generateInviteCode() {
  const chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  const bytes = new Uint32Array(6);
  if (typeof crypto !== "undefined" && crypto.getRandomValues) {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 6; i++) bytes[i] = Math.floor(Math.random() * 0xffffffff);
  }
  let code = "PM-";
  for (let i = 0; i < 6; i++) {
    code += chars[bytes[i] % chars.length];
  }
  return code;
}

const MAX_COMMENT_LENGTH = 280;

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

async function currentUserId() {
  if (!supabase) return null;
  const { data, error } = await supabase.auth.getUser();
  if (error) {
    dbError(error, "get current user");
    return null;
  }
  return data?.user?.id || null;
}

async function readOrder(id) {
  if (!supabase || !id) return null;
  const { data, error } = await supabase
    .from("orders")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  // Morning deep check 2026-12-02: a failed read used to return null
  // exactly like a missing order, so submitRating threw the
  // misleading "Order not found." A failed read throws instead — the
  // buyer retries instead of giving up on rating.
  if (error) {
    dbError(error, "fetch order for rating");
    throw new Error("Could not load this order — check your connection and try again.");
  }
  return data;
}

// ---------------------------------------------------------------------------
// Ratings
// ---------------------------------------------------------------------------

// Buyer only, only when the order status is 'released' — or when it
// is a 'delivered' CASH order (Milestone 20, APP-7: cash ends at
// 'delivered', so cash buyers could never rate). 1–5 stars, one
// rating per order. Returns the inserted rating row.
export async function submitRating(orderId, { stars, comment } = {}) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");
  const rating = Number(stars);
  if (!Number.isInteger(rating) || rating < 1 || rating > 5) {
    throw new Error("Choose 1 to 5 stars.");
  }
  const text = String(comment || "").trim();
  if (hasContactDetails(text))
    throw new Error("Do not put phone numbers or links in a rating — chat inside PulseMarket instead.");
  if (hasFakeTrustMark(text))
    throw new Error("Do not put verified ticks or seller badges in a rating — PulseMarket shows the real badge itself.");
  if (text.length > MAX_COMMENT_LENGTH) {
    throw new Error(`Keep your comment under ${MAX_COMMENT_LENGTH} characters.`);
  }
  const userId = await currentUserId();
  if (!userId) throw new Error("Sign in first to rate this order.");
  const order = await readOrder(orderId);
  if (!order) throw new Error("Order not found.");
  if (order.buyer_id !== userId) {
    throw new Error("Only the buyer can rate this order.");
  }
  // Night deep check 2026-11-29: a buyer rating their own order
  // (buyer == seller) used to sail through — the check above only
  // asks "are you the buyer". An order like that should never
  // exist, but if one ever does, it must not be rateable.
  if (order.buyer_id === order.seller_id) {
    throw new Error("You cannot rate your own order.");
  }
  const isCashDelivered =
    order.status === "delivered" && order.payment_method === "cash";
  if (order.status !== "released" && !isCashDelivered) {
    throw new Error(
      "You can rate this seller once the order is released — or once a cash order is delivered."
    );
  }
  const existing = await fetchMyRatingForOrder(orderId);
  if (existing) {
    throw new Error("You have already rated this order.");
  }
  const { data, error } = await supabase
    .from("ratings")
    .insert({
      order_id: order.id,
      rater_id: userId,
      rated_id: order.seller_id,
      listing_id: order.listing_id || null,
      stars: rating,
      comment: text || null,
    })
    .select()
    .single();
  if (error) {
    // Unique constraint on order_id — the buyer already rated it
    // (e.g. from another phone at the same time).
    if (error.code === "23505") {
      throw new Error("You have already rated this order.");
    }
    // Milestone 20 (APP-7): the old database policy still requires
    // 'released', so a cash-delivered rating is refused until the
    // Milestone 20 SQL widens it. Say so plainly instead of
    // showing a database error — nothing broke, nothing was saved.
    // Milestone 22: only a policy refusal (42501) means "not
    // switched on yet". Any other failure (network, a different
    // RLS rule) used to be reported the same way, hiding the real
    // cause — those now surface as themselves.
    if (isCashDelivered && error.code === "42501") {
      throw new Error(
        "Ratings for cash orders are not switched on yet — the team is turning it on in the next update. Your rating was not saved."
      );
    }
    throw error;
  }
  // Milestone 10: tell the seller they were rated.
  notifyUser(order.seller_id, {
    kind: "rating",
    title: "You got a rating",
    body: `The buyer of order ${order.code} rated you ${rating} star${rating === 1 ? "" : "s"}.`,
    link: `/order/${order.id}`,
    orderId: order.id,
  });
  return data;
}

// Average (rounded to 1 decimal) + count for a seller. { average: 0,
// count: 0 } when the seller has no ratings yet — "New seller · No
// ratings yet", not a fake score. Milestone 20 (APP-15): pages past
// 1000 rows instead of silently averaging only the first 1000 — a
// seller with more than 1000 ratings used to show a wrong average.
export async function fetchSellerRating(sellerId) {
  if (!supabase || !sellerId) return { average: 0, count: 0 };
  const PAGE = 1000;
  let rows = [];
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("ratings")
      .select("stars, rater_id, created_at")
      .eq("rated_id", sellerId)
      // Night deep check 2026-12-03: offset paging with no order
      // at all — a rating landing mid-page could shift rows and
      // double-count or skip one, skewing the average. Same
      // tiebreak as the dispute/order pagers.
      .order("created_at")
      .order("id")
      .range(from, from + PAGE - 1);
    if (error) {
      dbError(error, "fetch seller rating");
      // Morning deep check 2026-12-03: this used to return
      // { average: 0, count: 0 } on a read error — identical to a
      // genuinely unrated seller, so the page claimed "No ratings
      // yet" for a failed read. Null now means "could not check";
      // the caller hides the rating line instead.
      return null;
    }
    rows = rows.concat(data || []);
    if (!data || data.length < PAGE) break;
  }
  if (rows.length === 0) return { average: 0, count: 0 };
  // Deep check 2026-12-21: count only each rater's latest rating —
  // repeat cash deals from one alt account used to farm the star
  // average. Rows arrive oldest-first, so later wins.
  const latestByRater = new Map();
  for (const r of rows) latestByRater.set(r.rater_id || r.created_at, r.stars || 0);
  const counted = [...latestByRater.values()];
  const sum = counted.reduce((total, s) => total + s, 0);
  return {
    average: Math.round((sum / counted.length) * 10) / 10,
    count: counted.length,
  };
}

// All ratings for a seller, newest first. There is no public profile
// table, so the rater label is the handle the rater uses on their own
// listings (listings.seller_label); a rater who never listed shows as
// "Student". A label is never invented from an email or a user id.
export async function fetchRatingsForSeller(sellerId, { before } = {}) {
  if (!supabase || !sellerId) return [];
  // Cursor pagination, same shape as fetchNotifications: pass the
  // created_at of the oldest row already shown as `before` to page
  // further back. No cursor keeps the old behaviour (newest 100).
  let query = supabase
    .from("ratings")
    .select("*")
    .eq("rated_id", sellerId)
    .order("created_at", { ascending: false })
    // Morning deep check 2026-12-04: id tiebreak — rows stamped in
    // the same instant could otherwise repeat or be skipped across
    // pages (the `lte` cursor + dedupe only covers one page).
    .order("id", { ascending: false });
  if (before && typeof before === "object" && before.id && /^[0-9a-f-]{36}$/i.test(before.id)) {
    query = query.or(`created_at.lt.${before.created_at},and(created_at.eq.${before.created_at},id.lt.${before.id})`);
  } else if (before) query = query.lte("created_at", before);
  const { data, error } = await query.limit(100);
  if (error) {
    dbError(error, "fetch ratings for seller");
    return [];
  }
  // Night deep check 2026-11-29: `lte` (not `lt`) so a rating
  // stamped in the same instant as the cursor is not skipped for
  // ever — the boundary row comes back twice, so dedupe by id here.
  const seen = new Set();
  const rows = (data || []).filter((r) => {
    if (seen.has(r.id)) return false;
    seen.add(r.id);
    return true;
  });
  if (rows.length === 0) return [];
  const raterIds = [...new Set(rows.map((r) => r.rater_id).filter(Boolean))];
  const labels = {};
  if (raterIds.length > 0) {
    const { data: listings, error: listingsError } = await supabase
      .from("listings")
      .select("seller_id, seller_label")
      .in("seller_id", raterIds)
      .order("created_at", { ascending: false })
      .limit(500);
    if (listingsError) {
      dbError(listingsError, "fetch rater labels");
    } else {
      for (const listing of listings || []) {
        if (listing.seller_id && !labels[listing.seller_id]) {
          labels[listing.seller_id] = displaySellerLabel(listing.seller_label);
        }
      }
    }
  }
  const mapped = rows.map((r) => ({
    id: r.id,
    orderId: r.order_id,
    raterId: r.rater_id,
    raterLabel: labels[r.rater_id] || "Student",
    stars: r.stars,
    comment: r.comment,
    createdAt: r.created_at,
  }));
  // Same as fetchNotifications: a full page means there may be
  // older ratings to page to with { before }.
  mapped.hasMore = rows.length === 100;
  return mapped;
}

// The signed-in buyer's rating for one order, or null when they have
// not rated it yet.
export async function fetchMyRatingForOrder(orderId) {
  if (!supabase || !orderId) return null;
  const userId = await currentUserId();
  if (!userId) return null;
  const { data, error } = await supabase
    .from("ratings")
    .select("*")
    .eq("order_id", orderId)
    .eq("rater_id", userId)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch my rating for order");
    return null;
  }
  return data || null;
}

// ---------------------------------------------------------------------------
// Referrals / invite codes
// ---------------------------------------------------------------------------

// Returns the student's invite code, creating one when their
// verification row has none. Returns null when Supabase is not
// configured, when the student has no verification row yet (verify
// first — Verify.jsx creates the row), or when the update fails. A
// code collision (unique index) is rare; retry with a fresh code.
export async function getOrCreateInviteCode(userId) {
  const { code } = await getInviteCodeState(userId);
  return code;
}

// 2027-01-01: the invite code only shows once verification is
// APPROVED — a pending/rejected row used to hand out a working
// code. Returns { code, status } so the page can say "wait".
export async function getInviteCodeState(userId) {
  if (!supabase || !userId) return { code: null, status: null };
  const row = await fetchVerificationRow(userId);
  if (!row) return { code: null, status: null };
  if (row.status !== "approved") return { code: null, status: row.status || null };
  const existing = String(row.inviteCode || "").trim();
  if (existing) return { code: existing, status: row.status };
  let lastError = null;
  for (let attempt = 0; attempt < 3; attempt++) {
    const code = generateInviteCode();
    // Only claim the code while the row still has none: two tabs (or
    // devices) creating a code at once used to each generate one and
    // the last write won — the loser then showed a code that was not
    // on the row. With the guard the first write wins; a caller
    // that lost the race re-reads the row and returns the code that
    // is actually on it. The guard covers both NULL and "" — a row
    // holding "" instead of NULL could otherwise never get a code:
    // every attempt matched 0 rows and returned null for ever
    // (night deep check 2026-11-28).
    let claimed = false;
    let guardError = null;
    for (const guard of [null, ""]) {
      const query = supabase
        .from("verifications")
        .update({ invite_code: code })
        .eq("user_id", userId);
      if (guard === null) query.is("invite_code", null);
      else query.eq("invite_code", "");
      const { data, error } = await query.select("user_id");
      if (!error && data && data.length > 0) {
        claimed = true;
        break;
      }
      if (error) {
        guardError = error;
        break;
      }
      // 0 rows matched this guard — try the other one (or the
      // re-read below finds the code another tab just claimed).
    }
    if (claimed) return { code, status: row.status };
    if (guardError && guardError.code !== "23505") {
      lastError = guardError;
      break;
    }
    lastError = guardError;
    const fresh = await fetchVerificationRow(userId);
    if (fresh?.inviteCode && fresh.status === "approved") return { code: String(fresh.inviteCode).trim(), status: fresh.status };
  }
  dbError(lastError, "create invite code");
  return { code: null, status: row.status };
}

// How many students joined with this invite code (verifications rows
// whose referred_by equals the code). Returns null when the count
// cannot be determined — Supabase not configured, or the owner has
// not run supabase/milestone-11.sql yet (count_referrals lives there).
// Null means "unknown", never 0: showing 0 for a count that was never
// read would be a lie.
export async function fetchReferralCount(code) {
  if (!supabase || !code) return null;
  const { data, error } = await supabase.rpc("count_referrals", {
    p_code: code,
  });
  if (error) {
    dbError(error, "fetch referral count");
    return null;
  }
  return typeof data === "number" ? data : null;
}
