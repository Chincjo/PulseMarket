// Public Seller @ID (Milestone 87 draft). Safe-fail before SQL87:
// reads return empty, save says not switched on yet. No money here.
import { supabase } from "./supabase";

// 15s ceiling (same as lib/email withTimeout) so a hung connection
// never leaves a Seller ID check/save spinning for ever.
function withTimeout(promise, ms = 15000) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Network timed out — check your connection and try again.")), ms);
  });
  return Promise.race([promise.finally(() => { if (timer) clearTimeout(timer); }), timeout]);
}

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
  // Night 2026-12-27: phone anywhere in the ID (@shop8031234567,
  // @call08031234567) publishes a WhatsApp contact in the public @ID.
  if (/^[0-9_]+$/.test(handle) || (handle.match(/[0-9]/g) || []).length >= 10) // 2026-12-29: 10+ digits anywhere, even split by letters (@0803a1234567); foreign numbers too
    return "Seller ID cannot look like a phone number.";
  // 2026-12-27: leetspeak folds before the reserved test (@adm1n,
  // @0fficial, @supp0rt, @ver1fied, @r1chard); 1 reads as i and as
  // l (@pu1semarket), so both folds are tested. Digit suffixes match
  // the DB rule (@escrow1 rejected here too). @richardshop/@shop2024 pass.
  const fold = (one) => handle.replace(/[01345678]/g, (c) => ({ 0: "o", 1: one, 3: "e", 4: "a", 5: "s", 6: "g", 7: "t", 8: "b" })[c]);
  const reserved = (h) => {
    const squashed = h.replace(/_/g, "");
    const noTrail = squashed.replace(/[0-9]+$/, ""); // @adm1n1, @seller1, @root1
    return RESERVED_HANDLES.has(h) || RESERVED_HANDLES.has(squashed) || RESERVED_HANDLES.has(noTrail)
      // Night 2026-12-27: concatenation (@adminshop, @escrowshop,
      // @helpdesk, @customerservice, @pulse, @pmteam) walked past
      // segment anchoring. High-risk roots match anywhere.
      || /(^admin|admin$)/.test(squashed) || /escrow|wallet|security|moderator|administrator|helpdesk|helpcenter|customerservice|supportdesk/.test(squashed) // 2026-12-29: @badminton is a sport, not admin
      || /^(pulse|pmteam|marketpulse|securewallet)$/.test(noTrail)
      || /pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|gmail|yahoo|outlook|hotmail/.test(squashed)
      || /^(theadmin|admin[0-9]+|theteam|thestaff|theowner)$/.test(squashed)
      || /(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|rio|richard)(ng|s|official|team|support)?[0-9]*($|_)/.test(h)
      || /(^|_)(theadmin|mod_team|(team|staff|owner|system|help|rio|richard)_ng)($|_)/.test(h)
      // Morning 2026-12-28: anchored concatenations (@teamrio,
      // @pmowner, @helpme, @staffonly) without blocking ordinary
      // words like @teamworkshop / @helpfulshop / @modestshop.
      || /^(team|staff|owner|system|help|payment|payments|refund|mod)(pm|rio|richard|only|me|ng|official|team|support|desk|center|centre)$/.test(noTrail)
      || /^pm(team|staff|owner|system|help|payment|payments|refund|mod|rio|richard)$/.test(noTrail)
      || /^(rio|richard)(pm|team|staff|owner|official|support)$/.test(noTrail)
      // Night 2026-12-28: @pmteamng/@pulse_ng/@teamshop/@rioshop/@paymentshop
      || /^pm(team|staff|owner|support|official|help)(ng|s)?$/.test(noTrail)
      || /^(pulse|pm)(ng|team|staff|owner|support|official|help|shop|store)$/.test(noTrail)
      || /^(team|staff|rio|payment|payments|escrow|wallet|refund|support|official)(shop|store|ng)$/.test(noTrail)
      // Morning 2026-12-29: @helpmarket/@markethelp/@teammarket/
      // @sellerteam/@therichard/@pmreal/@realpm walked past.
      || /^(help|team|seller|support|official|real|the)?(market|pm)(help|team|support|official|real)?$/.test(noTrail) || /^(seller|help|support)(team|desk)$/.test(noTrail)
      || /^(the)?(richard|rio)(real|official)?$/.test(noTrail) && handle !== "richardshop"
      // Night 2026-12-29: staff/team impersonation (@theteamshop,
      // @realstaff, @realteam, @mystaff). Anchored, so honest
      // @teamwear/@badminton/@helpfulshop pass; @richardshop is
      // the example ID shown to sellers, so it stays allowed.
      || /^(the|real|my|official)?(team|staff|admin|support|help|owner|system|mod|rio|richard)(shop|store|ng|pm|official|team|support)?$/.test(noTrail) && handle !== "richardshop"
      // Night 2026-12-30: @richardshop lookalikes + team-sounding
      // IDs. Anchored, so @teamwear/@carefulshop pass; the exact
      // example @richardshop stays allowed (noTrail strips digits,
      // so @richardshop1 lands here too — exact handle exempted).
      || (/^richard(shop(ng|s|team)?|help)$/.test(noTrail) && handle !== "richardshop")
      // Morning 2026-12-31: leet folds landed exactly on the exempt
      // name (@r1chardshop, @richardsh0p passed) and
      // @therealrichardshop passed. Any handle containing the
      // example name is a lookalike unless it IS the exact name.
      || (squashed.includes("richardshop") && handle !== "richardshop")
      || /^(pmshopng|careteam|customercare|service(center|centre|desk)|trustandsafety|fraudteam|disputeteam|resolutionteam)$/.test(noTrail)
      // Night 2026-12-31: _ng/desk/bank impersonations walked past
      // (@seller_ng, @pulse_desk, @opayshop, @bankshop, @safeshop)
      // and 9-digit contact IDs (@shop803123456). Anchored so
      // honest @safewayshop/@trustygoods pass.
      || /^(seller|buyer|root|facebook|instagram|tiktok|telegram|whatsapp)(ng|desk|shop|store)?$/.test(noTrail)
      || /^(pulse|market|pm|help|support|care|service)(desk|center|centre)$/.test(noTrail)
      || /^(opay|palmpay|moniepoint|kuda|gtb|gtbank|bank|cash|money|safe|trust|secure)(shop|store|ng|desk)?$/.test(noTrail)
      || (handle.match(/[0-9]/g) || []).length >= 9;
  };
  const base = handle.replace(/[0-9]+$/, "");
  if (reserved(handle) || reserved(base) || reserved(fold("i")) || reserved(fold("l"))
      || reserved(base.replace(/[01345678]/g, (c) => ({ 0: "o", 1: "i", 3: "e", 4: "a", 5: "s", 6: "g", 7: "t", 8: "b" })[c]))
      || reserved(base.replace(/[01345678]/g, (c) => ({ 0: "o", 1: "l", 3: "e", 4: "a", 5: "s", 6: "g", 7: "t", 8: "b" })[c])))
    return "That Seller ID is reserved or looks like PulseMarket. Choose your own shop name.";
  return "";
}

export async function fetchSellerHandles(userIds) {
  const ids = [...new Set((userIds || []).filter(Boolean))].slice(0, 200);
  if (!supabase || !ids.length) return {};
  try {
    const { data, error } = await withTimeout(supabase.from("seller_handles")
      .select("user_id, handle").in("user_id", ids));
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
    const { data: free, error: rpcError } = await withTimeout(supabase.rpc("seller_handle_available", { p_handle: handle }));
    if (!rpcError && typeof free === "boolean") {
      if (free) return { available: true, message: `@${handle} is available. It becomes active after verification approval.` };
      const mine = ownUserId ? await fetchSellerHandle(ownUserId) : null;
      return mine === handle
        ? { available: true, message: "This is your current Seller ID." }
        : { available: false, taken: true, message: `@${handle} is already taken or reserved.` };
    }
  } catch { /* fall through to active-table check */ }
  const { data, error } = await withTimeout(supabase.from("seller_handles")
    .select("user_id, handle").eq("handle", handle).maybeSingle());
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
  const { data, error } = await withTimeout(supabase.from("seller_handles")
    .upsert({ user_id: userId, handle }, { onConflict: "user_id" })
    .select("user_id, handle").single());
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
    const { data, error } = await withTimeout(supabase.from("seller_handles")
      .select("user_id").eq("handle", handle).maybeSingle());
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
    const { error } = await withTimeout(supabase.from("seller_handle_requests")
      .upsert({ user_id: userId, handle }, { onConflict: "user_id" }));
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
    const { data, error } = await withTimeout(supabase.from("seller_handle_requests")
      .select("handle, expires_at").eq("user_id", userId).maybeSingle());
    if (error || !data) return null;
    return new Date(data.expires_at).getTime() > Date.now() ? data.handle : null;
  } catch { return null; }
}
