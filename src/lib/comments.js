import { supabase } from "./supabase";
import { hasContactDetails } from "./contactGuard";
import { hasFakeTrustMark } from "./listings";
const timed = (p) => Promise.race([p, new Promise((_, rej) =>
  setTimeout(() => rej(new Error("Network is slow — please try again.")), 15000))]);

// "bought" removed 2026-12-24: no comments SQL enforces a completed
// order yet, so anyone could claim it. Re-add only with that check.
export const COMMENT_KINDS = [
  { id: "want", label: "I want to buy" },
  { id: "opinion", label: "Just my opinion" },
];

// Client filter is only a first gate. The database trigger in the
// comments SQL draft repeats the block server-side, and reported
// comments go to team review. Keep the list focused on abuse/hate,
// not ordinary disagreement.
const BLOCKED = [
  "fuck", "bitch", "bastard", "idiot", "stupid fool", "useless fool",
  "kill yourself", "go and die", "hate you", "scammer thief",
];

export function commentProblem(text) {
  const body = String(text || "").trim();
  if (body.length < 2) return "Write a short comment first.";
  if (body.length > 500) return "Keep your comment under 500 characters.";
  const lower = ` ${body.toLowerCase().replace(/[^a-z0-9 ]/g, " ")} `;
  if (BLOCKED.some((w) => new RegExp(`\\b${w}\\b`).test(lower))) // boundaries: "hate your price" is not abuse
    return "Please remove harsh or hateful words. Share your opinion respectfully.";
  if (hasFakeTrustMark(body)) // 2026-12-24 same check as listings/ratings
    return "Do not put verified ticks or seller badges in comments — PulseMarket shows the real badge itself.";
  if (hasContactDetails(body))
    return "Keep chat inside PulseMarket — no phone numbers, links or other apps in comments.";
  return "";
}

export async function fetchListingComments(listingId) {
  if (!supabase || !listingId) return { rows: [], failed: true };
  const { data, error } = await timed(supabase
    .from("listing_comments")
    .select("id, listing_id, user_id, kind, body, status, created_at")
    .eq("listing_id", listingId)
    .eq("status", "approved")
    .order("created_at", { ascending: false })
    .limit(50)).catch(() => ({ data: null, error: true }));
  if (error) return { rows: [], failed: true,
    notOn: error?.code === "PGRST205" || error?.code === "42P01" || /listing_comments/.test(error?.message || "") };
  return { rows: data || [], failed: false };
}

export async function postListingComment({ listingId, userId, kind, body }) {
  if (kind === "bought") throw new Error("The bought label is off until PulseMarket can check completed orders.");
  if (!COMMENT_KINDS.some((k) => k.id === kind)) throw new Error("Choose a comment type first.");
  const problem = commentProblem(body);
  if (problem) throw new Error(problem);
  if (!supabase) throw new Error("Comments are being switched on — please check back shortly.");
  const { data, error } = await timed(supabase
    .from("listing_comments")
    .insert({ listing_id: listingId, user_id: userId, kind, body: String(body).trim() })
    .select("id, listing_id, user_id, kind, body, status, created_at")
    .single()).catch(() => ({ data: null, error: true }));
  if (error) throw new Error(error?.code === "PGRST205" || error?.code === "42P01"
    ? "Comments are being switched on — please check back shortly."
    : "Could not post your comment yet. Please try again.");
  return data;
}

const reporting = new Set(); // double-tap guard (2026-12-24)
export async function reportListingComment(commentId, userId) {
  if (!supabase) throw new Error("Reporting is being switched on.");
  const key = `${commentId}:${userId}`;
  if (reporting.has(key)) return;
  reporting.add(key);
  try {
    const { error } = await timed(supabase
      .from("listing_comment_reports")
      .insert({ comment_id: commentId, reporter_id: userId })).catch(() => ({ error: true }));
    if (error) throw new Error("Could not report this comment. Please try again.");
  } finally { reporting.delete(key); }
}
