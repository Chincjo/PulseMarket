// Student sign-up profile + welcome bonus (Richard, 2026-12-16).
// Bonus = existing grace no-service-fee picker after verification
// PLUS one free 7-day boost, granted server-side only (M75 draft).
// Before M75 runs every call here safe-fails: account creation and
// verification still work, the boost simply shows as pending.
import { supabase } from "./supabase";
import { withTimeout } from "./email";

const notOn = (err) => err?.code === "PGRST202" || err?.code === "42883";

// Save the sign-up answers (name/school/age/level/university-id/department (private)).
// Returns true when stored server-side, false before M75 / offline.
export async function saveSignupProfile(p) {
  if (!supabase || !p) return false;
  try {
    const { error } = await withTimeout(supabase.rpc("save_signup_profile", {
      p_full_name: p.fullName, p_university: p.university,
      p_age: p.age, p_level: p.level, p_university_id: p.universityId, p_department: p.department,
    }));
    if (!error) { try { await withTimeout(supabase.auth.updateUser({ data: { signup_profile: null } })); } catch { /* stored server-side already */ } return true; }
    if (/already in use|Check your student details/i.test(error.message || "")) throw new Error(error.message);
    return false;
  } catch (e) { if (/already in use|Check your student details/i.test(e?.message || "")) throw e; return false; }
}

// { status: 'pending'|'available'|'redeemed'|'none'|'not-on' }
export async function fetchWelcomeBonus() {
  if (!supabase) return { status: "not-on" };
  try {
    const { data, error } = await withTimeout(supabase.rpc("welcome_bonus_status"));
    if (error) return { status: notOn(error) ? "not-on" : "error" };
    return { status: data || "none" };
  } catch { return { status: "error" }; }
}

// Spend the one free boost. Server checks verified + one-per-user
// atomically; the client can never grant it by itself.
export async function redeemWelcomeBoost(listingId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { error } = await withTimeout(supabase.rpc("redeem_welcome_boost", { p_listing_id: listingId }));
  if (error) throw new Error(notOn(error)
    ? "Your free welcome boost is not switched on yet — it activates after verification once the team switches it on."
    : error.message || "Could not use your free boost.");
  return true;
}
