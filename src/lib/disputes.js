// Milestone 12 — Disputes. A buyer reports a problem with an order
// and the PulseMarket team reviews it.
//
// Flow:
//   1. The buyer files a dispute from /dispute/:orderId. The report
//      needs a category, at least 20 characters of explanation, a
//      contact email, and at least one piece of in-app evidence for
//      the order (recorded with the Evidence Locker — never a gallery
//      video). A report with no evidence is refused, never filed.
//   2. Filing freezes the money: orders.frozen is set to true, so the
//      48-hour auto-release (Milestone 10, patched in
//      supabase/milestone-12.sql) skips the order while it is under
//      review. A security_log row ('dispute_filed') records the freeze.
//   3. The buyer sees ONLY "Report sent — under review" plus the
//      ticket ID (PM-TKT-####). The ticket number comes from the
//      Postgres sequence dispute_ticket_seq (see the SQL file — the
//      ticket_id column default builds it, so numbers are unique and
//      sequential and the app never invents one).
//   4. The team resolves disputes in the private /admin panel
//      (src/pages/Admin.jsx). Resolving a dispute does NOT move any
//      money by itself — money moves only through the existing manual
//      release / refund steps.
//
// The reporter can only ever see their own disputes, and only the
// ticket, status and category — never the team's internal notes.
// Those limits are enforced in the database (RLS, see
// supabase/milestone-12.sql) as well as here.
import { supabase } from "./supabase";
import { isOwnerEmail } from "./payments";
import { fetchEvidenceForOrder } from "./evidence";
import { logSecurityEvent } from "./handoff";
import { notifyUser } from "./notifications";

export const DISPUTE_CATEGORIES = [
  "Item not as described",
  "Item never arrived",
  "Item damaged",
  "Wrong item",
  "Seller unresponsive",
  "Payment problem",
  "Other",
];

// Milestone 51 — the written dispute agreement. The buyer must
// read it and tap "I agree" before a report opens (see the
// agreement page in src/pages/Dispute.jsx); "I don't agree" opens
// nothing. Wording is the agreed design (see
// dispute-return-flow-design.md, Step 2).
export const DISPUTE_AGREEMENT = [
  "Receive and check within 48 hours. You must receive the goods and check them within 48 hours of delivery — whether the item is like what you asked for, damaged, or not.",
  "Evidence from both sides. You send videos and pictures showing what is wrong with the parcel. The seller also sends videos and pictures of what they sent. This is for safety, so nobody can lie about the parcel.",
  "A refund means the parcel goes back. If the order is refunded, the same parcel is sent back to the seller.",
  "Return shipping is split equally. The cost of sending the parcel back is split between you and the seller.",
  "The split money goes to a PulseMarket account. You and the seller send your share into an account PulseMarket gives you. PulseMarket then books the return shipment with that money.",
  "If the buyer does not cooperate, the team can act. Within the 48 hours, if the buyer does not cooperate or misbehaves, the team has the right to hold the funds and send part of it to the seller.",
  "The same goes for the seller. The seller must also cooperate well with you and with the team: send their own videos and pictures, answer the team within the 48 hours, and accept the return when it comes back. If the seller does not cooperate or misbehaves, the team can withhold the seller's money and pause the seller's account until the matter is settled.",
  "This is PulseMarket's way of settling things. The team watches everything, so nobody's money gets scammed and nobody gets abused. The rules bind both sides, not one.",
];

// Milestone 51 — the 48-hour receive-and-inspect window, counted
// from delivery. Display only: a late report is still filed and
// the team weighs the lateness — the design sets the window as a
// duty on the buyer, not a hard refusal.
export const DISPUTE_WINDOW_HOURS = 48;

export function disputeWindowEndsAt(order) {
  // 2026-12-13: rejected return restarts window (M57)
  const at = Math.max(order?.delivered_at ? new Date(order.delivered_at).getTime()||0:0, order?.return_rejected_at ? new Date(order.return_rejected_at).getTime()||0:0) || NaN;
  if (Number.isNaN(at)) return null;
  return new Date(at + DISPUTE_WINDOW_HOURS * 60 * 60 * 1000);
}

export function disputeWindowOpen(order) {
  const ends = disputeWindowEndsAt(order);
  return ends ? Date.now() <= ends.getTime() : null;
}

// Milestone 51 — how a dispute ended, recorded on resolve (see
// milestone-51.sql §1). The refund-due flag the HIGH decision
// will add later reads this: a 'refund_return' outcome is the one
// that must block release until the refund is sent.
export const DISPUTE_OUTCOMES = ["refund_return", "release_full", "release_part", "other"];

export const DISPUTE_OUTCOME_LABELS = {
  refund_return: "Refund and return",
  release_full: "Release in full",
  release_part: "Release in part",
  other: "Other",
};

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

export function isOwnerUser(user) {
  return isOwnerEmail(user?.email);
}

async function currentUser() {
  if (!supabase) return null;
  const { data, error } = await supabase.auth.getUser();
  if (error) {
    dbError(error, "get current user");
    return null;
  }
  return data?.user || null;
}

// Night deep check 2026-12-01: the dispute reads below used to
// trust the userId they were passed — a caller passing another
// student's id could read their disputes, with only RLS as the
// backstop. The signed-in id is the truth: refuse on a CONFIRMED
// mismatch, and fail open when the session cannot be read (RLS
// still refuses the rows then). Same pattern as notifications.js.
// (fetchDisputeDetail / resolveDispute are team-only through
// requireOwner, so they need no caller check.)
async function userIdMatchesCaller(userId) {
  const me = await currentUser();
  if (!me) return true;
  return me.id === userId;
}

function isMissingTableError(error) {
  if (!error) return false;
  const code = String(error.code || "");
  const message = String(error.message || "");
  return (
    code === "42P01" ||
    code === "PGRST205" ||
    /relation .* does not exist|Could not find the table/i.test(message)
  );
}

// ---------------------------------------------------------------------------
// Filing a dispute (buyer only)
// ---------------------------------------------------------------------------

// Evidence gate — fails CLOSED. fetchEvidenceForOrder returns [] both
// when there is no evidence and when the evidence table does not exist
// yet, so an empty result is probed directly: a missing table is
// refused with the same "add evidence first" message instead of
// letting a report through with no proof behind it.
//
// The gate needs a VERIFIED dispute video (kind 'dispute',
// verified=true — a 10–20s clip recorded in the app). Before this fix
// ANY evidence row satisfied it: a handoff photo, a receipt photo, or
// the seller's packing video all let a dispute through with no video
// of the actual problem.
async function requireDisputeEvidence(orderId, buyerId, minCreatedAt = null) {
  const rows = await fetchEvidenceForOrder(orderId);
  // Night deep check 2026-11-29: a re-file after a resolved dispute
  // needs a NEW video — the same clip used to freeze the money
  // again, forever, one filing at a time. `minCreatedAt` is the last
  // resolved dispute's resolved_at; only a video recorded after it
  // counts.
  const isFresh = (r) =>
    !minCreatedAt ||
    (r.created_at && new Date(r.created_at).getTime() > new Date(minCreatedAt).getTime());
  // The dispute video must be the BUYER's — a seller's clip used
  // to satisfy the gate, because it checked kind + verified only.
  if (rows && rows.some((r) => r.kind === "dispute" && r.verified === true && (!buyerId || r.user_id === buyerId) && isFresh(r))) {
    return rows;
  }
  // No qualifying row — find out whether the table is missing or the
  // student simply has not recorded a dispute video yet. Filter by
  // the buyer when known, so a seller's video never satisfies it.
  let probeQuery = supabase
    .from("evidence")
    .select("id")
    .eq("order_id", orderId)
    .eq("kind", "dispute")
    .eq("verified", true);
  if (buyerId) probeQuery = probeQuery.eq("user_id", buyerId);
  if (minCreatedAt) probeQuery = probeQuery.gt("created_at", minCreatedAt);
  const { data, error } = await probeQuery.limit(1);
  if (error && isMissingTableError(error)) {
    throw new Error(
      "Add evidence first — record a short video of the problem in the app (Evidence Locker, dispute evidence, 10–20 seconds) before reporting it. The evidence table is not set up yet, so a report cannot be filed."
    );
  }
  if (error) throw error;
  if (data && data.length > 0) return data;
  throw new Error(
    minCreatedAt
      ? "Add evidence first — record a NEW short video of the problem in the app (Evidence Locker, dispute evidence, 10–20 seconds). The video from your last report was already used for a resolved report and cannot be used again."
      : "Add evidence first — record a short video of the problem in the app (Evidence Locker, dispute evidence, 10–20 seconds) before reporting it. A report needs a verified dispute video, not just any photo or video on the order."
  );
}

// Night deep check 2026-11-29: the Dispute page's "video ready"
// check used to count ANY verified dispute video on the order —
// including the seller's, or one already used for a resolved
// report — and then fileDispute refused the send. Mirror the
// fileDispute gate here (buyer's video, recorded after the last
// resolved dispute on this order) so the page only promises what
// the send can do. Returns { ready, lastResolvedAt }.
export async function fetchDisputeVideoReady(orderId, buyerId) {
  if (!supabase || !orderId) return { ready: false, lastResolvedAt: null };
  let lastResolvedAt = null;
  // Morning deep check 2026-12-02: this query used to ignore its
  // error, so a failed resolved-disputes read left lastResolvedAt
  // null and a video already used for a resolved report counted as
  // "ready" — the page enabled Send, then fileDispute refused it.
  // A failed check is not "ready".
  const { data: resolved, error: resolvedError } = await supabase
    .from("disputes")
    .select("resolved_at")
    .eq("order_id", orderId)
    .eq("status", "resolved")
    .order("resolved_at", { ascending: false })
    .limit(1);
  if (resolvedError) {
    return { ready: false, lastResolvedAt: null, failed: true };
  }
  lastResolvedAt = resolved?.[0]?.resolved_at || null;
  const rows = await fetchEvidenceForOrder(orderId);
  const ready = (rows || []).some(
    (r) =>
      r.kind === "dispute" &&
      r.verified === true &&
      (!buyerId || r.user_id === buyerId) &&
      (!lastResolvedAt ||
        (r.created_at &&
          new Date(r.created_at).getTime() > new Date(lastResolvedAt).getTime()))
  );
  return { ready, lastResolvedAt };
}

export async function fileDispute(orderId, { category, explanation, email, agreed }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");

  const user = await currentUser();
  if (!user) throw new Error("Sign in first to report a problem.");

  // Milestone 51 — the dispute agreement: the buyer must read it
  // and agree before a report opens. "I don't agree" never reaches
  // here — the page does not open the report at all.
  if (agreed !== true) {
    throw new Error("Read the dispute agreement and tap \"I agree\" before sending this report.");
  }

  const cleanCategory = String(category || "").trim();
  if (!DISPUTE_CATEGORIES.includes(cleanCategory)) {
    throw new Error("Choose what went wrong from the list.");
  }
  const cleanExplanation = String(explanation || "").trim();
  if (cleanExplanation.length < 20) {
    throw new Error("Explain what happened in at least 20 characters.");
  }
  if (cleanExplanation.length > 2000) {
    throw new Error("Keep your explanation under 2,000 characters.");
  }
  const cleanEmail = String(email || "").trim();
  if (cleanEmail.length > 120) {
    throw new Error("That email address is too long.");
  }
  if (!EMAIL_RE.test(cleanEmail)) {
    throw new Error("Enter a valid email address so the team can reach you.");
  }
  // Night deep check 2026-11-28: the reply address used to be any
  // typed address, so a dispute reply — which carries order and
  // money details — could be sent to a stranger's inbox. Replies go
  // to the buyer's verified account email only.
  if (cleanEmail.toLowerCase() !== String(user.email || "").toLowerCase()) {
    throw new Error("The reply email must be your account email.");
  }

  // Night deep check 2026-12-04: the select MUST include
  // payment_method — the cash check below reads it, and without the
  // column it was always undefined, so the morning's cash refusal
  // never fired and a delivered cash order could still be disputed
  // and frozen. (The morning fix added the check but not the column.)
  const { data: order, error: orderError } = await supabase
    .from("orders")
    .select("id, code, buyer_id, seller_id, status, frozen, return_status, payment_method")
    .eq("id", orderId)
    .maybeSingle();
  if (orderError) throw orderError;
  if (!order) throw new Error("Order not found.");
  if (order.buyer_id !== user.id) {
    throw new Error("Only the buyer of this order can report a problem with it.");
  }

  // A dispute freezes money, so there has to be money to freeze. On a
  // 'reserved' order nothing has been paid yet — the buyer cancels
  // instead of reporting — and filing on one would freeze it so it
  // could never even be cancelled. On a released / refunded /
  // cancelled order the money has already moved (or never moved), so
  // freezing achieves nothing; those go to the team by email.
  // (M56) M2: 'paid' is excluded too — the buyer has only claimed a
  // transfer, no money is held yet, and freezing the order would
  // stop the transfer ever being confirmed (confirmReceipt refuses
  // frozen orders). A paid order that goes wrong goes by email.
  if (!["held", "shipped", "delivered"].includes(order.status)) {
    if (order.status === "reserved") {
      throw new Error("This order has not started yet — cancel it from the order page if you no longer want it.");
    }
    if (order.status === "paid") {
      throw new Error("This order is waiting for the team to confirm your transfer arrived — email pulsemarketsupport@gmail.com with the order code and the team will look into it.");
    }
    throw new Error("This order is already closed — email pulsemarketsupport@gmail.com with the order code and the team will look into it.");
  }

  // Morning deep check 2026-12-04: cash orders are settled face to
  // face — there is no held money to freeze, so a dispute filed here
  // could never resolve through the ledger; it would only leave a
  // frozen order the team must clear by hand. Same refusal as
  // openReturn (shipping.js): cash goes to the team by email.
  if (order.payment_method === "cash") {
    throw new Error("Cash orders are settled face to face — there is no held money to freeze. Email pulsemarketsupport@gmail.com with the order code and the team will look into it.");
  }

  // One open case at a time: a dispute freezes the order, and
  // resolveReturn refuses frozen orders — so a team that opened a
  // dispute first could not resolve the return until the dispute
  // closed, and the two cases could disagree about the same money.
  // Finish (or close) the return first, then file a dispute if
  // something is still wrong.
  if (order.return_status === "opened") {
    throw new Error("A return is already open on this order — the PulseMarket team resolves the return first. File a dispute after that if something is still wrong.");
  }

  // One open report per order — a second report for the same order
  // just points at the ticket that already exists.
  const { data: existing, error: existingError } = await supabase
    .from("disputes")
    .select("ticket_id, status")
    .eq("order_id", orderId)
    .eq("reporter_id", user.id)
    .in("status", ["open", "under_review"])
    .order("created_at", { ascending: false })
    .limit(1);
  if (existingError) {
    if (isMissingTableError(existingError)) {
      throw new Error(
        "Reports are not set up yet — ask the PulseMarket team to run supabase/milestone-12.sql, then try again."
      );
    }
    throw existingError;
  }
  if (existing && existing.length > 0) {
    // Morning deep check 2026-12-14: if the first filing's freeze
    // failed, a retry must re-attempt it, not just refuse.
    if (!order.frozen) {
      const { data: frozenRow } = await supabase.from("orders")
        .update({ frozen: true, updated_at: new Date().toISOString() })
        .eq("id", orderId).select("id, frozen").maybeSingle()
        .then((r) => r, () => ({ data: null }));
      if (!frozenRow?.frozen) {
        throw new Error(
          `This order already has a report under review — ${existing[0].ticket_id} — but the money could not be frozen just now. Tell the PulseMarket team urgently with that ticket number.`
        );
      }
    }
    throw new Error(
      `This order already has a report under review — ${existing[0].ticket_id}.`
    );
  }

  // Night deep check 2026-11-29: one verified dispute video used to
  // freeze the same order's money forever, one filing at a time —
  // the team resolves, the buyer re-files with the SAME video, the
  // money freezes again. A re-file needs a video recorded AFTER the
  // last resolved dispute on this order.
  // Morning deep check 2026-12-03: this read used to ignore its
  // error, so a failed resolved-disputes read left lastResolvedAt
  // null and requireDisputeEvidence treated any old video as fresh
  // — the same hole fixed in fetchDisputeVideoReady on 2026-12-02.
  // Fail closed instead of filing on a stale video.
  let lastResolvedAt = null;
  {
    const { data: resolved, error: resolvedError } = await supabase
      .from("disputes")
      .select("resolved_at")
      .eq("order_id", orderId)
      .eq("status", "resolved")
      .order("resolved_at", { ascending: false })
      .limit(1);
    if (resolvedError) {
      throw new Error("Could not check your last report — try again.");
    }
    lastResolvedAt = resolved?.[0]?.resolved_at || null;
  }

  // Evidence first: no proof, no report. Never fails open.
  await requireDisputeEvidence(orderId, order.buyer_id, lastResolvedAt);

  // The ticket number is built by the database (ticket_id default in
  // supabase/milestone-12.sql: 'PM-TKT-' + the dispute_ticket_seq
  // sequence), so it is unique and sequential. The insert returns it.
  const { data: dispute, error: insertError } = await supabase
    .from("disputes")
    .insert({
      order_id: orderId,
      reporter_id: user.id,
      category: cleanCategory,
      explanation: cleanExplanation,
      email: cleanEmail,
      status: "open",
      // Milestone 51 — when the buyer agreed to the dispute
      // agreement (milestone-51.sql §1).
      agreement_accepted_at: new Date().toISOString(),
    })
    .select("ticket_id")
    .single();
  if (insertError) {
    if (isMissingTableError(insertError)) {
      throw new Error(
        "Reports are not set up yet — ask the PulseMarket team to run supabase/milestone-12.sql, then try again."
      );
    }
    // Night deep check 2026-11-27: a double-submit from two tabs
    // can both pass the open-dispute check above, then the second
    // insert hits the M16 partial unique index (one open dispute
    // per order — disputes_one_open_per_order_idx). The report IS
    // filed, so return the ticket that already exists instead of
    // showing a raw database error. (The race itself is already
    // closed server-side; this is only the user-facing path.)
    if (insertError.code === "23505") {
      const { data: raced } = await supabase
        .from("disputes")
        .select("ticket_id")
        .eq("order_id", orderId)
        .eq("reporter_id", user.id)
        .in("status", ["open", "under_review"])
        .order("created_at", { ascending: false })
        .limit(1);
      if (raced && raced.length > 0) {
        return { ticketId: raced[0].ticket_id };
      }
    }
    throw insertError;
  }

  // Freeze the money so nothing releases while the report is open.
  // If the freeze fails, remove the report again rather than leaving
  // an open report on unfrozen money — UNLESS the order is already
  // frozen. Milestone 21 freezes the order in the same transaction
  // as the dispute insert, so the follow-up freeze update can fail
  // while the order is already frozen: deleting the report then
  // would leave a frozen order with no dispute to resolve, and the
  // money would sit frozen until someone intervened by hand.
  // 2027-01-02: confirm a row actually changed — a 0-row update
  // (RLS/state moved) used to read as success and notify frozen.
  const { data: frozenRows, error: freezeError } = await supabase
    .from("orders")
    .update({ frozen: true, updated_at: new Date().toISOString() })
    .eq("id", orderId)
    .select("id, frozen");
  if (freezeError || !frozenRows?.length || !frozenRows[0].frozen) {
    const { data: fresh } = await supabase
      .from("orders")
      .select("frozen")
      .eq("id", orderId)
      .maybeSingle();
    if (!fresh?.frozen) {
      // Audit run-2 (M69): a dispute is never deleted — deleting it
      // erased the record and unfroze the money without the team.
      // The report stands; the team freezes the money by hand.
      throw new Error("Your report was filed but the money could not be frozen — contact the PulseMarket team so they can freeze it by hand.");
    }
    // Already frozen — the report stands; fall through to the audit
    // log below and return the ticket.
  }

  // Audit trail. Best effort — a logging failure must not undo a
  // report that is already filed and frozen.
  await logSecurityEvent(
    orderId,
    user.id,
    "dispute_filed",
    `Dispute ${dispute.ticket_id} filed (${cleanCategory}) for order ${order.code} — money frozen.`
  );

  // Morning deep check 2026-12-05: the seller was never told a
  // dispute had frozen their money — they only found out by
  // opening the order or the admin panel. Tell them now.
  // Morning deep check 2026-12-07: kind 'dispute' DOES bypass
  // the recipient's prefs — live insert_notification() (M39 §1,
  // carried forward in M44 §2) skips the prefs gate entirely
  // for kind 'dispute', and Settings shows the toggle disabled
  // ("always on"). The 2026-12-06 note claiming the opposite was
  // wrong — it misread the `if p_kind <> 'dispute'` gate. So an
  // opted-out seller still learns their money was frozen. The
  // money is safe either way (the freeze still applies).
  // notifyUser never throws.
  notifyUser(order.seller_id, {
    kind: "dispute",
    title: "A problem was reported",
    body: `The buyer reported a problem with order ${order.code} (${cleanCategory}) — the money is frozen while the PulseMarket team reviews it.`,
    link: `/order/${orderId}`,
    orderId,
  });

  return { ticketId: dispute.ticket_id };
}

// ---------------------------------------------------------------------------
// Reporter's own disputes — ticket + status + category only. The
// team's internal notes (resolution_note) are never selected here.
// ---------------------------------------------------------------------------

const REPORTER_COLUMNS = "id, ticket_id, order_id, status, category, created_at";

// Night deep check 2026-11-29: the Dispute page only needs THIS
// order's open report, but it used to fetch the reporter's whole
// list (capped at 100) and search it — an open report past row 100
// was invisible and the buyer could file a second one. One direct
// query, no cap involved.
export async function fetchMyOpenDisputeForOrder(orderId, userId) {
  if (!supabase || !orderId || !userId) return null;
  if (!(await userIdMatchesCaller(userId))) return null;
  const { data, error } = await supabase
    .from("disputes")
    .select(REPORTER_COLUMNS)
    .eq("order_id", orderId)
    .eq("reporter_id", userId)
    .in("status", ["open", "under_review"])
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch my open dispute for order");
    return null;
  }
  return data || null;
}

export async function fetchMyDisputes(userId, { before } = {}) {
  if (!supabase || !userId) return [];
  if (!(await userIdMatchesCaller(userId))) return [];
  let query = supabase
    .from("disputes")
    .select(REPORTER_COLUMNS)
    .eq("reporter_id", userId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  // Night deep check 2026-11-29: the old hard 100-row cap silently
  // dropped older disputes. Page like every other list (`<=` so a
  // same-instant row is never skipped; callers dedupe by id).
  if (before) query = query.lte("created_at", before);
  const { data, error } = await query.limit(100);
  if (error) {
    dbError(error, "fetch my disputes");
    return [];
  }
  const rows = data || [];
  rows.hasMore = rows.length === 100;
  return rows;
}

export async function fetchDisputeByTicket(ticketId, userId) {
  if (!supabase || !ticketId || !userId) return null;
  if (!(await userIdMatchesCaller(userId))) return null;
  const { data, error } = await supabase
    .from("disputes")
    .select(REPORTER_COLUMNS)
    .eq("ticket_id", String(ticketId).trim().toUpperCase())
    .eq("reporter_id", userId)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch dispute by ticket");
    return null;
  }
  return data;
}

// ---------------------------------------------------------------------------
// Team-only reads (private /admin panel). RLS enforces owner-only
// access in the database too — these helpers also check the signed-in
// email first so a non-owner never even sends the query.
// ---------------------------------------------------------------------------

async function requireOwner() {
  const user = await currentUser();
  if (!isOwnerUser(user)) {
    throw new Error("This page is not available.");
  }
  return user;
}

// M70: full rows (incl. team-internal resolution_note) come from
// the owner-only admin_disputes RPC — the column is no longer
// selectable directly, so reporters cannot read it. Falls back to
// the old select only if the RPC is not live yet.
async function adminDisputes(args) {
  const { data, error } = await supabase.rpc("admin_disputes", args);
  if (!error) return data || [];
  if (error.code !== "PGRST202" && error.code !== "42883") throw error;
  return null;
}

export async function fetchAllDisputes() {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const rows = await adminDisputes({});
  if (rows) return rows;
  const { data, error } = await supabase.from("disputes").select("*")
    .order("created_at", { ascending: false }).limit(1000);
  if (error) throw error;
  return data || [];
}

export async function fetchOpenDisputes() {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const rows = await adminDisputes({ p_status: "open" });
  if (rows) return rows;
  const { data, error } = await supabase.from("disputes").select("*")
    .in("status", ["open", "under_review"])
    .order("created_at", { ascending: false }).limit(1000);
  if (error) throw error;
  return data || [];
}

export async function fetchDisputeDetail(disputeId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const rows = await adminDisputes({ p_id: disputeId });
  if (rows) return rows[0] || null;
  const { data, error } = await supabase.from("disputes").select("*")
    .eq("id", disputeId).maybeSingle();
  if (error) throw error;
  return data;
}

// Resolving a dispute records the outcome only. It does NOT move any
// money — money moves only through the existing manual release /
// refund steps, which the team runs separately. Resolving DOES unfreeze
// the order: the freeze exists to stop money moving WHILE the dispute
// is open, and the manual release/refund steps refuse a frozen order —
// so the freeze must be lifted here or the money could never move
// after a resolution.
// Milestone 51: the team picks an outcome (refund_return /
// release_full / release_part / other), recorded in
// disputes.resolution_outcome (milestone-51.sql §1). Until the HIGH
// decision is made, resolving 'refund_return' does NOT block a
// release by itself — the team must send the refund by hand right
// after resolving, before anyone releases.
export async function resolveDispute(disputeId, { resolutionNote, outcome }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!disputeId) throw new Error("Missing dispute.");
  const note = String(resolutionNote || "").trim();
  if (note.length < 5) {
    throw new Error("Write a short note saying how this was resolved.");
  }
  if (note.length > 1000) {
    throw new Error("Keep the resolution note under 1,000 characters.");
  }
  if (!DISPUTE_OUTCOMES.includes(outcome)) {
    throw new Error("Choose how this dispute ended: refund and return, release in full, release in part, or other.");
  }
  const user = await requireOwner();
  // Morning deep check 2026-11-30: resolving must never unfreeze
  // money another dispute still holds. The database trigger
  // unfreezes on a real open→resolved transition (safe — only one
  // open dispute per order), but the app-side unfreeze below runs
  // in a separate round-trip: a buyer can file a NEW dispute in
  // that window, and re-resolving an old ticket (the retry branch)
  // would unfreeze a freeze that belongs to the newer dispute.
  // Refuse plainly so the team resolves the still-open one instead.
  // Morning deep check 2026-12-03: returns true when another
  // dispute is still open on this order. Fails CLOSED on a read
  // error — a failed check must never be read as "no other report",
  // or a live dispute's freeze would be lifted by mistake.
  async function hasOtherOpenDispute(orderId) {
    const { data, error } = await supabase
      .from("disputes")
      .select("id")
      .eq("order_id", orderId)
      .in("status", ["open", "under_review"])
      .limit(1);
    if (error) {
      throw new Error("Could not check for other reports — try again.");
    }
    return (data || []).length > 0;
  }
  // Morning deep check 2026-12-03: put the freeze back on an order
  // and CONFIRM it landed. Throws a distinct error telling the team
  // to freeze the order by hand when the write or the confirmation
  // fails — an order must never sit unfrozen with a live dispute
  // because a re-freeze write silently failed.
  async function refreezeOrder(orderId) {
    const { data: refrozenRows, error: refreezeError } = await supabase
      .from("orders")
      .update({ frozen: true, updated_at: new Date().toISOString() })
      .eq("id", orderId)
      .select("id, frozen");
    if (refreezeError || !refrozenRows?.length || !refrozenRows[0].frozen) {
      throw new Error(
        `Could not put the freeze back on order ${orderId} — freeze it by hand in the database before doing anything else with this order.`
      );
    }
    const { data: refrozen, error: checkError } = await supabase
      .from("orders")
      .select("frozen")
      .eq("id", orderId)
      .maybeSingle();
    if (checkError || !refrozen?.frozen) {
      throw new Error(
        `Could not confirm the freeze is back on order ${orderId} — freeze it by hand in the database before doing anything else with this order.`
      );
    }
  }
  async function assertNoOtherOpenDispute(orderId) {
    if (await hasOtherOpenDispute(orderId)) {
      throw new Error(
        "Another dispute is still open for this order — resolve that one first. The money stays frozen until then."
      );
    }
  }
  // Night deep check 2026-12-01: the pre-update check above is not
  // enough — a dispute filed in the window between the check and
  // the update would have its freeze lifted by this stale unfreeze.
  // Re-check AFTER the update, and put the freeze back if one
  // appeared (the re-freeze is best-effort; the error still
  // surfaces, so the team resolves the new dispute).
  async function unfreezeUnlessNewDispute(orderId) {
    await assertNoOtherOpenDispute(orderId);
    // 2027-01-02: 0 rows changed = not unfrozen — throw plainly
    // instead of notifying "money is no longer frozen".
    const { data: unfrozenRows, error: unfreezeError } = await supabase
      .from("orders")
      .update({ frozen: false, updated_at: new Date().toISOString() })
      .eq("id", orderId)
      .select("id, frozen");
    if (unfreezeError) throw unfreezeError;
    if (!unfrozenRows?.length || unfrozenRows[0].frozen) {
      throw new Error("The money could not be unfrozen — no order row changed. The team must unfreeze it by hand before anything else moves.");
    }
    try {
      await assertNoOtherOpenDispute(orderId);
    } catch (err) {
      // Morning deep check 2026-12-03: the re-freeze write used to
      // be fire-and-forget — if it failed, the order stayed unfrozen
      // with a live dispute and the error thrown was the re-check
      // one, hiding the real problem. refreezeOrder confirms the
      // freeze landed and says plainly to freeze it by hand when
      // it did not.
      await refreezeOrder(orderId);
      throw err;
    }
  }
  // Morning deep check 2026-12-06: resolving used to tell nobody —
  // the buyer who filed the report and the seller whose money was
  // frozen only found out by re-opening the order, and the reporter
  // view never shows the resolution note. Tell both, the same way
  // fileDispute tells the seller and resolveReturn tells both.
  // Morning deep check 2026-12-07: kind 'dispute' bypasses the
  // recipient's prefs (live insert_notification, M39 §1 — the
  // prefs gate is skipped for kind 'dispute', and Settings shows
  // the toggle disabled, "always on"). The 2026-12-06 note
  // claiming a party who turned "Return / dispute" off would NOT
  // get this notice was wrong. The gate's open-dispute check
  // still exempts the team, so a resolve notice passes even
  // though the dispute is now closed. The note itself stays out of the message — it is
  // the team's record, not the outcome. notifyUser never throws;
  // a failed order read just skips the notices.
  async function notifyResolved(orderId, ticketId) {
    const { data: orderRow } = await supabase
      .from("orders")
      .select("id, code, buyer_id, seller_id")
      .eq("id", orderId)
      .maybeSingle();
    if (!orderRow) return;
    const body = `Report ${ticketId} for order ${orderRow.code} was resolved — the money is no longer frozen. Release or refund is a separate step the team does by hand.`;
    // Night deep check 2026-12-06: await the notices (they never
    // throw — notifyUser returns null on failure) so the marker
    // below is only written once the notices were actually
    // attempted. A failed attempt still counts as sent for the
    // marker: kind 'dispute' bypasses the recipient's prefs, so
    // there is no prefs drop to retry around — re-notifying would
    // only double-notify.
    await Promise.allSettled([
      notifyUser(orderRow.buyer_id, {
        kind: "dispute",
        title: "Your report was resolved",
        body,
        link: `/order/${orderId}`,
        orderId,
      }),
      notifyUser(orderRow.seller_id, {
        kind: "dispute",
        title: "A report was resolved",
        body,
        link: `/order/${orderId}`,
        orderId,
      }),
    ]);
  }
  // Night deep check 2026-12-06: did a resolve already send the
  // "resolved" notices for this dispute? The security log records
  // it (the 'dispute_resolved_notified' marker written below) —
  // the retry branches check this before notifying, so two admins
  // resolving at once (or a resolve retried after a crash between
  // unfreeze and notify) cannot double-notify, and a first resolve
  // that died before notifying is still completed by the retry. A
  // failed check fails OPEN (notify again): a duplicate notice is
  // a minor annoyance, a lost one leaves a party in the dark.
  async function hasResolutionNotice(orderId, ticketId) {
    if (!supabase) return false;
    try {
      // (M56) lib M2: the match used to be `%PM-TKT-1%`, which also
      // matches PM-TKT-12 — a resolve of ticket 12 was skipped as
      // "already notified" because ticket 1 had been. Match the
      // exact marker sentence the resolve writes below.
      const { data } = await supabase
        .from("security_log")
        .select("id")
        .eq("order_id", orderId)
        .eq("action", "dispute_resolved_notified")
        .like("detail", `%Dispute ${ticketId} resolved — resolution notices sent.%`)
        .limit(1);
      return (data || []).length > 0;
    } catch {
      return false;
    }
  }
  // Resolving twice used to re-run the unfreeze and write a second
  // 'dispute_resolved' log row for a dispute that was already closed.
  const current = await fetchDisputeDetail(disputeId);
  if (!current) throw new Error("Report not found.");
  if (current.status === "resolved") {
    // Milestone 51: a dispute resolved before outcomes were
    // recorded has none on file — a retry with an outcome fills
    // the gap. A recorded outcome is never rewritten here. A failed fill
    // is surfaced (2026-12-30) so the team retries it.
    if (current.resolution_outcome && outcome && current.resolution_outcome !== outcome) {
      throw new Error(`This dispute was already resolved as "${current.resolution_outcome}" — your "${outcome}" was not recorded. Refresh and follow the recorded outcome.`);
    }
    if (!current.resolution_outcome) {
      // Night 2026-12-30: supabase-js returns { error }, it does not
      // throw — the old try/catch silently lost a failed fill.
      const { error: fillError } = await supabase.from("disputes").update({ resolution_outcome: outcome }).eq("id", disputeId).is("resolution_outcome", null);
      if (fillError) throw new Error("The dispute is resolved, but recording its outcome failed — try resolving again so the outcome is saved before money moves.");
    }
    // A first resolve can leave the dispute resolved but the order
    // still frozen: the unfreeze below runs AFTER the dispute row
    // is saved, so if it failed the money was frozen with no open
    // dispute left to resolve. Refusing here would brick the money
    // for ever, so retry the unfreeze instead of throwing.
    // Night deep check 2026-12-02: a failed frozen re-read used to
    // fall through as "not frozen" and return success without
    // retrying the unfreeze. Fail loudly instead.
    const { data: ord, error: ordError } = await supabase
      .from("orders")
      .select("id, frozen")
      .eq("id", current.order_id)
      .maybeSingle();
    if (ordError) {
      throw new Error("Could not check whether this order is still frozen — try resolving again.");
    }
    if (ord?.frozen) {
      await unfreezeUnlessNewDispute(current.order_id);
      // The first resolve died before it could notify (notify runs
      // after the unfreeze) — this retry finished the work, so tell
      // both parties now. When the order is NOT frozen the first
      // resolve already ran to completion, so no second notice.
      // Night deep check 2026-12-06: only when no resolve has
      // recorded sending them yet (hasResolutionNotice) — two
      // admins resolving at once would otherwise double-notify.
      if (!(await hasResolutionNotice(current.order_id, current.ticket_id))) {
        await notifyResolved(current.order_id, current.ticket_id);
        try {
          await logSecurityEvent(
            current.order_id,
            user.id,
            "dispute_resolved_notified",
            `Dispute ${current.ticket_id} resolved — resolution notices sent.`
          );
        } catch {
          // Marker lost — a further retry may re-notify. Benign.
        }
      }
    } else {
      // Morning deep check 2026-12-03: this branch used to return
      // success on an unfrozen order without asking whether a NEW
      // dispute had been filed since — the new dispute's freeze
      // belongs to it, and the money must stay frozen until that
      // one is resolved. Re-freeze only on a CONFIRMED open
      // dispute; a failed check throws instead of guessing.
      if (await hasOtherOpenDispute(current.order_id)) {
        await refreezeOrder(current.order_id);
      } else if (!(await hasResolutionNotice(current.order_id, current.ticket_id))) {
        // Morning deep check 2026-12-07: the first resolve can
        // die after unfreezing but before notifying (a crash in
        // that window, or the log write above failing before it
        // was made best-effort) — the dispute is resolved and
        // the order unfrozen, but nobody was told. This retry
        // tells both parties now. Only when no NEW dispute
        // re-froze the order: the notice says the money is no
        // longer frozen, which is false again after a re-freeze.
        await notifyResolved(current.order_id, current.ticket_id);
        try {
          await logSecurityEvent(
            current.order_id,
            user.id,
            "dispute_resolved_notified",
            `Dispute ${current.ticket_id} resolved — resolution notices sent.`
          );
        } catch {
          // Marker lost — a further retry may re-notify. Benign.
        }
      }
    }
    return current;
  }
  const { data, error } = await supabase
    .from("disputes")
    .update({
      status: "resolved",
      resolution_note: note,
      resolution_outcome: outcome,
      resolved_at: new Date().toISOString(),
    })
    .eq("id", disputeId)
    .in("status", ["open", "under_review"])
    .select("id, ticket_id, order_id, reporter_id, category, explanation, email, status, created_at, resolved_at, resolution_outcome, agreement_accepted_at")
    .single();
  if (error) {
    // Morning deep check 2026-11-28: two admins resolving one
    // dispute at the same time used to end with the second admin
    // seeing a raw database error — the update matched 0 rows
    // because the first admin had already resolved it. Re-read:
    // if it is already resolved, return that row instead of failing.
    if (error.code === "PGRST116") {
      const again = await fetchDisputeDetail(disputeId).catch(() => null);
      if (again && again.status === "resolved") {
        // Milestone 51: same as the already-resolved branch above
        // — a retry with an outcome fills a missing one, never
        // rewrites a recorded one. A failed fill is surfaced, same as above.
        if (again.resolution_outcome && outcome && again.resolution_outcome !== outcome) {
          throw new Error(`This dispute was already resolved as "${again.resolution_outcome}" — your "${outcome}" was not recorded. Refresh and follow the recorded outcome.`);
        }
        if (!again.resolution_outcome) {
          const { error: fillError } = await supabase.from("disputes").update({ resolution_outcome: outcome }).eq("id", disputeId).is("resolution_outcome", null);
          if (fillError) throw new Error("The dispute is resolved, but recording its outcome failed — try resolving again so the outcome is saved before money moves.");
        }
        // Morning deep check 2026-12-02: this branch used to return
        // without the frozen check the fresh-call branch above does —
        // if the first resolve died between flipping the dispute and
        // unfreezing the order, this reported success while the money
        // stayed frozen with no open dispute left to resolve. Retry
        // the unfreeze here too.
        // Night deep check 2026-12-02: a failed frozen re-read used
        // to fall through as "not frozen" and return success without
        // retrying the unfreeze. Fail loudly instead.
        const { data: ord, error: ordError } = await supabase
          .from("orders")
          .select("id, frozen")
          .eq("id", again.order_id)
          .maybeSingle();
        if (ordError) {
          throw new Error("Could not check whether this order is still frozen — try resolving again.");
        }
        if (ord?.frozen) {
          await unfreezeUnlessNewDispute(again.order_id);
          // Same as the already-resolved branch above: the first
          // resolve died before notifying, so this retry tells
          // both parties — but only when no resolve has recorded
          // sending them yet (hasResolutionNotice), so two admins
          // resolving at once do not double-notify.
          if (!(await hasResolutionNotice(again.order_id, again.ticket_id))) {
            await notifyResolved(again.order_id, again.ticket_id);
            try {
              await logSecurityEvent(
                again.order_id,
                user.id,
                "dispute_resolved_notified",
                `Dispute ${again.ticket_id} resolved — resolution notices sent.`
              );
            } catch {
              // Marker lost — a further retry may re-notify. Benign.
            }
          }
        } else {
          // Morning deep check 2026-12-03: same as the fresh-call
          // branch above — an unfrozen order with a NEW dispute
          // filed since must be frozen again until that one is
          // resolved. Re-freeze only on a CONFIRMED open dispute.
          if (await hasOtherOpenDispute(again.order_id)) {
            await refreezeOrder(again.order_id);
          } else if (!(await hasResolutionNotice(again.order_id, again.ticket_id))) {
            // Morning deep check 2026-12-07: same gap as the
            // fresh-call branch — the first resolve died after
            // unfreezing but before notifying. Tell both parties
            // now, only when no NEW dispute re-froze the order.
            await notifyResolved(again.order_id, again.ticket_id);
            try {
              await logSecurityEvent(
                again.order_id,
                user.id,
                "dispute_resolved_notified",
                `Dispute ${again.ticket_id} resolved — resolution notices sent.`
              );
            } catch {
              // Marker lost — a further retry may re-notify. Benign.
            }
          }
        }
        return again;
      }
    }
    throw error;
  }
  // Unfreeze the order so the manual release/refund can run. If this
  // fails, throw — the dispute row is already resolved, and the owner
  // can resolve again (the update is idempotent) to retry the unfreeze.
  // (Morning deep check 2026-11-30: check first that no NEW dispute
  // was filed in the window after the resolve above — its freeze
  // belongs to that dispute, not this one. Night deep check
  // 2026-12-01: unfreezeUnlessNewDispute also re-checks AFTER the
  // update and re-freezes if one appeared in that window.)
  await unfreezeUnlessNewDispute(data.order_id);
  // Morning deep check 2026-12-07: this log write used to run
  // bare — a failed write threw BEFORE notifyResolved below, so
  // the dispute was resolved and the order unfrozen but nobody
  // was told, and a retried resolve then assumed "not frozen
  // means the first resolve ran to completion". Best effort now:
  // the resolve itself is done, so a lost log row must not skip
  // the notices (and the retry branches below cover a crash in
  // the same window).
  try {
    await logSecurityEvent(
      data.order_id,
      user.id,
      "dispute_resolved",
      `Dispute ${data.ticket_id} resolved — ${note}`
    );
  } catch {
    // Log lost — the resolve and the notices below still run.
  }
  // Night deep check 2026-12-07: the retry branches already guard
  // this window, but the fresh path did not — a NEW dispute filed
  // between the unfreeze above and the notices below would leave
  // both parties told "the money is no longer frozen" while the
  // new dispute had frozen it again. Re-check first: when a new
  // dispute is open, put the freeze back (its own filing may have
  // failed to) and skip the notices — the new dispute's filing
  // notice already told both sides the money is frozen, and the
  // next resolve tells them when it is really free. A failed
  // check throws here, and a retried resolve finishes the work
  // through the already-resolved branch.
  if (await hasOtherOpenDispute(data.order_id)) {
    await refreezeOrder(data.order_id);
  } else {
    await notifyResolved(data.order_id, data.ticket_id);
    // Night deep check 2026-12-06: record that the notices went
    // out, so a retried resolve (or a second admin) does not send
    // them again — see hasResolutionNotice above. Best effort: the
    // resolve itself is done, so a failed marker write must not
    // throw.
    try {
      await logSecurityEvent(
        data.order_id,
        user.id,
        "dispute_resolved_notified",
        `Dispute ${data.ticket_id} resolved — resolution notices sent.`
      );
    } catch {
      // Marker lost — a retry may re-notify. Benign.
    }
  }
  return { ...data, resolution_note: note };
}

export async function fetchSecurityLog(limit = 100) {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  const { data, error } = await supabase
    .from("security_log")
    .select("id, action, order_id, user_id, detail, created_at")
    .order("created_at", { ascending: false })
    .limit(Math.max(1, Math.min(100, Number(limit) || 100)));
  if (error) throw error;
  return data || [];
}

export async function fetchFrozenOrders() {
  if (!supabase) throw new Error("Supabase is not configured.");
  await requireOwner();
  // Morning deep check 2026-11-28: the old read had no limit, so
  // PostgREST silently stopped at its 1000-row default and frozen
  // orders past that were invisible to the team. Page through
  // every frozen order.
  const out = [];
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("orders")
      .select("*")
      .eq("frozen", true)
      .order("created_at", { ascending: false })
      // Morning deep check 2026-12-03: tiebreak, same as
      // fetchAllDisputes above (fetchStuckMoneyOrders, 2026-12-02).
      .order("id", { ascending: false })
      .range(from, from + PAGE - 1);
    if (error) {
      // The orders.frozen column comes from supabase/milestone-12.sql.
      // If it has not been run yet, there is nothing frozen to show.
      if (/column .*frozen.* does not exist/i.test(String(error.message || ""))) return [];
      throw error;
    }
    out.push(...(data || []).map(({ delivery_pin: _pin, ...o }) => o)); // PIN is buyer-only
    if (!data || data.length < PAGE) break;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Milestone 51 — return shipping for a dispute outcome, and sending
// part of the held money to the seller.
//
// Return shipping: the cost of sending the parcel back is split
// equally between buyer and seller after any GIG discount is taken
// off first. The odd naira, if any, goes to the seller. Both sides
// send their share into a PulseMarket account (manual, Moniepoint
// bridge) — the app records the split and each payment, it never
// moves money itself. The equal split applies to DISPUTE outcomes
// only; the standalone return flow (resolveReturn, shipping.js)
// keeps its fault-based rule.
// ---------------------------------------------------------------------------

// Pure split: throws on a bad cost or discount instead of guessing.
// (M56) L7: a blank or non-numeric cost used to become a ₦0 free
// return — Number("") and Number("abc") are both 0 via `|| 0` —
// so a mistyped cost filed a free return. Refuse it instead.
export function computeReturnSplit(cost, gigDiscount = 0) {
  if (String(cost ?? "").trim() === "" || Number.isNaN(Number(cost))) {
    throw new Error("Enter the return shipping cost first.");
  }
  if (String(gigDiscount ?? "").trim() === "" || Number.isNaN(Number(gigDiscount))) {
    throw new Error("Enter the GIG discount — 0 if there is none.");
  }
  const c = Math.floor(Number(cost));
  const d = Math.floor(Number(gigDiscount));
  // Night deep check 2026-12-09: a genuinely free return (GIG
  // waived it, or the seller hand-delivers it) could not be
  // recorded — cost had to be over 0 and the discount under it.
  // Cost 0 with discount 0 is a real split: both shares 0.
  // Morning deep check 2026-12-11: a FULLY discounted return
  // (discount == cost, net 0) still could not be recorded — the
  // check refused d >= c even though the database (M54 §7/§8)
  // already allows discount == cost and books a net-0 return
  // with two ₦0 shares. Only a discount ABOVE the cost is
  // impossible.
  if (c === 0) {
    if (d !== 0) throw new Error("A free return has no GIG discount — leave the discount at 0.");
    return { cost: 0, gigDiscount: 0, net: 0, buyerShare: 0, sellerShare: 0 };
  }
  if (c < 0) throw new Error("Enter the return shipping cost first.");
  if (d < 0) throw new Error("The GIG discount cannot be below 0.");
  if (d > c) throw new Error("The GIG discount cannot be more than the whole cost.");
  const net = c - d;
  const buyerShare = Math.floor(net / 2);
  return { cost: c, gigDiscount: d, net, buyerShare, sellerShare: net - buyerShare };
}

export async function recordReturnShipping(orderId, { cost, gigDiscount = 0, disputeId = null }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");
  await requireOwner();
  // Night deep check 2026-12-09: a re-save used to rewrite the
  // cost/shares under paid stamps — the record then claimed a
  // share was paid at an amount that was never paid. Refuse any
  // edit once the return is booked or either share is marked paid.
  // (M56) lib M3: the checked read — the plain read swallows a
  // failed read as null, which skipped this guard entirely.
  const existing = await fetchReturnShippingChecked(orderId);
  if (existing) {
    if (existing.booked_at) throw new Error("This return is already booked — the split can no longer be changed.");
    if (existing.buyer_paid_at || existing.seller_paid_at) {
      throw new Error("One side's share is already marked paid — the split can no longer be changed.");
    }
  }
  const split = computeReturnSplit(cost, gigDiscount);
  const { data, error } = await supabase
    .from("return_shipping")
    .upsert(
      {
        order_id: orderId,
        // (2026-12-12 morning check) A re-save without an id used
        // to erase the dispute link; keep the recorded one.
        dispute_id: disputeId ?? existing?.dispute_id ?? null,
        cost: split.cost,
        gig_discount: split.gigDiscount,
        buyer_share: split.buyerShare,
        seller_share: split.sellerShare,
      },
      { onConflict: "order_id" }
    )
    .select()
    .single();
  if (error) throw error;
  // Audit trail (milestone-51.sql §3 whitelisted this action).
  const me = await currentUser();
  await logSecurityEvent(
    orderId,
    me?.id,
    "return_shipping_set",
    `Return shipping split set for order ${orderId}: cost ${split.cost}, GIG discount ${split.gigDiscount}, buyer ${split.buyerShare}, seller ${split.sellerShare}.`
  );
  return data;
}

export async function fetchReturnShipping(orderId) {
  if (!supabase || !orderId) return null;
  const { data, error } = await supabase
    .from("return_shipping")
    .select("*")
    .eq("order_id", orderId)
    .maybeSingle();
  if (error) {
    dbError(error, "fetch return shipping");
    return null;
  }
  return data;
}

// Checked version of fetchReturnShipping — a failed read THROWS
// instead of returning null, so a caller that guards on the row
// cannot mistake "could not read" for "no row yet".
// (M56) lib M3: recordReturnShipping's booked/paid guard used the
// plain read — a failed read returned null, the guard was skipped,
// and the upsert rewrote a booked or paid split.
export async function fetchReturnShippingChecked(orderId) {
  if (!supabase || !orderId) return null;
  const { data, error } = await supabase
    .from("return_shipping")
    .select("*")
    .eq("order_id", orderId)
    .maybeSingle();
  if (error) throw error;
  return data;
}

// The team records that one side sent their share into the
// PulseMarket account. Payment itself is manual (Moniepoint
// bridge) — this only stamps the time the team confirmed it.
export async function markReturnSharePaid(orderId, side) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");
  await requireOwner();
  if (side !== "buyer" && side !== "seller") throw new Error("Choose buyer or seller.");
  const col = side === "buyer" ? "buyer_paid_at" : "seller_paid_at";
  // Morning deep check 2026-12-10: the stamp used to be
  // overwritten on every call — a double-tap race or direct call
  // re-stamped the payment time. Marking a paid share again is a
  // no-op, and the update only touches an unstamped row.
  const existing = await fetchReturnShipping(orderId);
  if (!existing) throw new Error("Save the return shipping split first.");
  if (existing[col]) return existing;
  const { data, error } = await supabase
    .from("return_shipping")
    .update({ [col]: new Date().toISOString() })
    .eq("order_id", orderId)
    .is(col, null)
    .select()
    .single();
  if (error) {
    // Lost a race with another team member marking the same share
    // — the stamp is already there, so this is done, not an error.
    const again = await fetchReturnShipping(orderId);
    if (again?.[col]) return again;
    throw error;
  }
  // Audit trail (milestone-51.sql §3 whitelisted this action).
  const me = await currentUser();
  await logSecurityEvent(
    orderId,
    me?.id,
    "return_share_paid",
    `Return shipping ${side} share marked paid for order ${orderId}.`
  );
  return data;
}

// Night deep check 2026-12-09: the "book the return" step existed
// only in the milestone-51.sql §2 comment — no app function ever
// set booked_at / booking_ref, so the V2 test's "try to book —
// expect a refusal" had nothing behind it. Team-only: both shares
// must be in first, and booking locks the split (recordReturnShipping
// refuses edits on a booked return).
export async function markReturnBooked(orderId, bookingRef) {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");
  await requireOwner();
  const ref = String(bookingRef || "").trim();
  if (!ref) throw new Error("Enter the booking reference before booking the return.");
  // (M56) L8: the ref used to be slice(0, 120)'d silently — a
  // pasted ref lost its tail with no warning. Refuse an overlong
  // ref instead; the Admin input already caps at 120, so this only
  // bites a direct call.
  if (ref.length > 120) throw new Error("The booking reference is too long — keep it under 120 characters.");
  const row = await fetchReturnShipping(orderId);
  if (!row) throw new Error("Save the return shipping split first.");
  if (row.booked_at) throw new Error("This return is already booked.");
  // 2026-12-30: a net-0 split (discount covers all) needs no
  // paid stamps — DB already allowed booking it; app now matches.
  if ((Number(row.buyer_share) > 0 && !row.buyer_paid_at) ||
      (Number(row.seller_share) > 0 && !row.seller_paid_at)) {
    throw new Error("Both shares must be marked paid before the return can be booked.");
  }
  const { data, error } = await supabase
    .from("return_shipping")
    .update({ booked_at: new Date().toISOString(), booking_ref: ref })
    .eq("order_id", orderId)
    .is("booked_at", null)
    .select()
    .single();
  if (error) throw error;
  const me = await currentUser();
  await logSecurityEvent(
    orderId,
    me?.id,
    "return_booked",
    `Return booked for order ${orderId} (ref ${ref}).`
  );
  return data;
}

// ---------------------------------------------------------------------------
// Milestone 51 — send part of the held money to the seller while a
// dispute is open (the buyer is not cooperating). Server-side
// (milestone-51.sql §5): team only, open dispute required, capped
// at what the seller is still owed. Returns the seller's remaining
// payout after this release.
// ---------------------------------------------------------------------------

const partialReleaseInFlight = new Set();
export async function partialReleaseToSeller(orderId, amount, reason = "") {
  if (!supabase) throw new Error("Supabase is not configured.");
  if (!orderId) throw new Error("Missing order.");
  // (2026-12-12 morning check) No double-submit protection: a
  // double-tap or retry sent the partial twice (the RPC caps
  // only the cumulative amount owed). One in flight per order.
  if (partialReleaseInFlight.has(orderId)) {
    throw new Error("A partial release for this order is already running — wait for it to finish.");
  }
  const raw = String(amount ?? "").trim();
  if (!/^\d+$/.test(raw)) {
    throw new Error("Enter a whole amount over 0 to send to the seller.");
  }
  const n = Number(raw);
  if (n <= 0) throw new Error("Enter an amount over 0 to send to the seller.");
  const cleanReason = String(reason || "").trim();
  if (cleanReason.length > 280) {
    throw new Error("Keep the reason under 280 characters.");
  }
  partialReleaseInFlight.add(orderId);
  try {
    await requireOwner();
    const { data, error } = await supabase.rpc("partial_release_order", {
      p_order_id: orderId,
      p_amount: n,
      p_reason: cleanReason || null,
    });
    if (error) throw error;
    return data;
  } finally {
    partialReleaseInFlight.delete(orderId);
  }
}
