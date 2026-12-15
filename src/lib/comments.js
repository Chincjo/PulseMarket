import { supabase } from "./supabase";

export const COMMENT_KINDS = [
  { id: "bought", label: "I bought this" },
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
  if (BLOCKED.some((w) => lower.includes(` ${w} `) || lower.includes(w)))
    return "Please remove harsh or hateful words. Share your opinion respectfully.";
  if (/(https?:\/\/|www\.|wa\.me|t\.me)/i.test(body))
    return "Links are not allowed in comments. Chat inside PulseMarket instead.";
  if (/(\+?234|0)[789][01]\d{8}/.test(body.replace(/\s/g, "")))
    return "Phone numbers are not allowed in comments. Chat inside PulseMarket instead.";
  return "";
}

export async function fetchListingComments(listingId) {
  if (!supabase || !listingId) return { rows: [], failed: true };
  const { data, error } = await supabase
    .from("listing_comments")
    .select("id, listing_id, user_id, kind, body, status, created_at")
    .eq("listing_id", listingId)
    .eq("status", "approved")
    .order("created_at", { ascending: false })
    .limit(50);
  if (error) return { rows: [], failed: true };
  return { rows: data || [], failed: false };
}

export async function postListingComment({ listingId, userId, kind, body }) {
  const problem = commentProblem(body);
  if (problem) throw new Error(problem);
  if (!supabase) throw new Error("Comments are being switched on — please check back shortly.");
  const { data, error } = await supabase
    .from("listing_comments")
    .insert({ listing_id: listingId, user_id: userId, kind, body: body.trim() })
    .select("id, listing_id, user_id, kind, body, status, created_at")
    .single();
  if (error) throw new Error("Could not post your comment yet. Please try again.");
  return data;
}

export async function reportListingComment(commentId, userId) {
  if (!supabase) throw new Error("Reporting is being switched on.");
  const { error } = await supabase
    .from("listing_comment_reports")
    .insert({ comment_id: commentId, reporter_id: userId });
  if (error) throw new Error("Could not report this comment. Please try again.");
}
