// Public Seller @ID (Milestone 87 draft). Safe-fail before SQL87:
// reads return empty, save says not switched on yet. No money here.
import { supabase } from "./supabase";

export const RESERVED_HANDLES = new Set([
  "admin", "administrator", "support", "official", "pulsemarket", "pulsehub",
  "pulse_market", "pulse_hub", "team", "staff", "moderator", "mod", "help",
  "verified", "trusted", "topseller", "top_seller", "seller", "buyer",
  "system", "security", "payments", "payment", "wallet", "escrow", "refund",
  "whatsapp", "telegram", "instagram", "tiktok", "facebook", "gmail",
  "yahoo", "outlook", "hotmail", "root", "owner", "rio", "richard",
]);

export function normalizeSellerHandle(value) {
  return String(value || "").trim().replace(/^@+/, "").toLowerCase();
}

export function validateSellerHandle(value) {
  const handle = normalizeSellerHandle(value);
  if (!/^[a-z0-9_]{3,24}$/.test(handle))
    return "Use 3 to 24 letters, numbers or _ only. Example: @richardshop";
  if (/^[0-9_]+$/.test(handle) || /(^|_)(0|234)[789][01][0-9]{8}($|_)/.test(handle))
    return "Seller ID cannot look like a phone number.";
  const squashed = handle.replace(/_/g, "");
  if (RESERVED_HANDLES.has(handle) || RESERVED_HANDLES.has(squashed)
      || /pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|gmail|yahoo|outlook|hotmail/.test(squashed)
      || /(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|richard)(ng|s|official|team|support)?($|_)/.test(handle) // 2026-12-26: @escrowng/@admins slipped
      || /(^|_)(admin1|theadmin|mod_team|(team|staff|owner|system|help|rio|richard)_ng)($|_)/.test(handle))
    return "That Seller ID is reserved or looks like PulseMarket. Choose your own shop name.";
  return "";
}

export async function fetchSellerHandles(userIds) {
  const ids = [...new Set((userIds || []).filter(Boolean))].slice(0, 200);
  if (!supabase || !ids.length) return {};
  try {
    const { data, error } = await supabase.from("seller_handles")
      .select("user_id, handle").in("user_id", ids);
    if (error) return {};
    return Object.fromEntries((data || []).map((r) => [r.user_id, r.handle]));
  } catch { return {}; }
}

export async function fetchSellerHandle(userId) {
  if (!userId) return null;
  const map = await fetchSellerHandles([userId]);
  return map[userId] || null;
}

export async function checkSellerHandleAvailable(value, ownUserId) {
  const handle = normalizeSellerHandle(value);
  const problem = validateSellerHandle(handle);
  if (problem) return { available: false, message: problem };
  if (!supabase) return { available: false, notOn: true, message: "Seller ID is saved as pending. It becomes active after verification approval." };
  // RPC also sees pending reservations without exposing who holds them.
  try {
    const { data: free, error: rpcError } = await supabase.rpc("seller_handle_available", { p_handle: handle });
    if (!rpcError && typeof free === "boolean") {
      if (free) return { available: true, message: `@${handle} is available. It becomes active after verification approval.` };
      const mine = ownUserId ? await fetchSellerHandle(ownUserId) : null;
      return mine === handle
        ? { available: true, message: "This is your current Seller ID." }
        : { available: false, taken: true, message: `@${handle} is already taken or reserved.` };
    }
  } catch { /* fall through to active-table check */ }
  const { data, error } = await supabase.from("seller_handles")
    .select("user_id, handle").eq("handle", handle).maybeSingle();
  if (error) return { available: false, notOn: true, message: "Seller ID is saved as pending. It becomes active after verification approval." };
  if (data && data.user_id !== ownUserId)
    return { available: false, taken: true, message: `@${handle} is already taken.` };
  return { available: true, message: data ? "This is your current Seller ID." : `@${handle} is available.` };
}

export async function saveSellerHandle(userId, value) {
  const handle = normalizeSellerHandle(value);
  const problem = validateSellerHandle(handle);
  if (problem) throw new Error(problem);
  if (!supabase || !userId) throw new Error("Sign in first to claim your Seller ID.");
  const { data, error } = await supabase.from("seller_handles")
    .upsert({ user_id: userId, handle }, { onConflict: "user_id" })
    .select("user_id, handle").single();
  if (error) {
    const msg = String(error.message || "");
    if (/duplicate|unique/i.test(msg)) throw new Error(`@${handle} is already taken.`);
    if (/seller_handles|relation|schema cache/i.test(msg))
      throw new Error("Seller ID is not switched on yet.");
    throw new Error(msg || "Could not save your Seller ID — try again.");
  }
  return data.handle;
}

export async function findSellerIdByHandle(value) {
  const handle = normalizeSellerHandle(value);
  if (validateSellerHandle(handle) || !supabase) return null;
  try {
    const { data, error } = await supabase.from("seller_handles")
      .select("user_id").eq("handle", handle).maybeSingle();
    return error ? null : data?.user_id || null;
  } catch { return null; }
}

// Pending reservation chosen at sign-up. Never throws for a missing
// SQL87 table: account creation must not break before it runs. The
// ID is NOT public/active until verification approval (SQL trigger).
export async function requestSellerHandle(userId, value) {
  const handle = normalizeSellerHandle(value);
  if (!handle) return { status: "none", handle: "" };
  const problem = validateSellerHandle(handle);
  if (problem) return { status: "invalid", handle, message: problem };
  if (!supabase || !userId) return { status: "not-on", handle };
  try {
    const active = await fetchSellerHandle(userId);
    if (active) return { status: "active", handle: active };
    const { error } = await supabase.from("seller_handle_requests")
      .upsert({ user_id: userId, handle }, { onConflict: "user_id" });
    if (!error) {
      const nowActive = await fetchSellerHandle(userId);
      return nowActive === handle
        ? { status: "active", handle }
        : { status: "pending", handle, message: `@${handle} is reserved for you. It becomes active after verification approval.` };
    }
    const msg = String(error.message || "");
    if (/duplicate|unique|already taken|reserved/i.test(msg))
      return { status: "taken", handle, message: `@${handle} is already taken or reserved. Choose another in Profile.` };
    return { status: "not-on", handle };
  } catch { return { status: "not-on", handle }; }
}

export async function fetchSellerHandleRequest(userId) {
  if (!supabase || !userId) return null;
  try {
    const { data, error } = await supabase.from("seller_handle_requests")
      .select("handle, expires_at").eq("user_id", userId).maybeSingle();
    if (error || !data) return null;
    return new Date(data.expires_at).getTime() > Date.now() ? data.handle : null;
  } catch { return null; }
}
