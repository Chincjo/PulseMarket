import { supabase } from "./supabase";

// Safe-fail helpers for the 2026-12-15 finish batch. Until Richard
// approves and runs the draft SQL, RPCs return notOn and the UI says
// so plainly instead of faking security.
async function rpc(name, args) {
  if (!supabase) return { notOn: true };
  // Night check 2026-12-15: only PostgREST "function not in schema
  // cache" (PGRST202) means not switched on. Any other error (blocked
  // request, weak network) must fail CLOSED — the old broad match let
  // a blocked admin_pin_status request open the admin panel.
  const { data, error } = await Promise.race([
    supabase.rpc(name, args),
    new Promise((_, rej) => setTimeout(() => rej(new Error("Network is slow — please try again.")), 15000)),
  ]);
  if (error) {
    if (error.code === "PGRST202") // message match removed 2026-12-16: a missing helper inside a live RPC must not open admin
      return { notOn: true };
    throw new Error(error.message || "Something went wrong. Please try again.");
  }
  return { data };
}
export const adminPinStatus = () => rpc("admin_pin_status");
export const setAdminPin = (pin) => rpc("admin_set_pin", { p_pin: pin });
export const verifyAdminPin = (pin) => rpc("admin_verify_pin", { p_pin: pin });
export const lockAdminPin = () => rpc("admin_lock_pin");
export const fetchPayoutBank = () => rpc("my_payout_bank");
export const savePayoutBank = (bankName, accountNumber, accountName) =>
  rpc("save_payout_bank", {
    p_bank_name: bankName,
    p_account_number: accountNumber,
    p_account_name: accountName,
  });

const timed = (p) => Promise.race([p, new Promise((_, rej) =>
  setTimeout(() => rej(new Error("Network is slow — please try again.")), 15000))]);
export async function mfaState() {
  if (!supabase) return { notOn: true, factors: [] };
  const [{ data: aal, error: aalError }, { data: factors, error: factorError }] =
    await timed(Promise.all([
      supabase.auth.mfa.getAuthenticatorAssuranceLevel(),
      supabase.auth.mfa.listFactors(),
    ]));
  if (aalError || factorError) throw new Error("Could not check two-step login — please try again.");
  return {
    currentLevel: aal?.currentLevel || "aal1",
    nextLevel: aal?.nextLevel || "aal1",
    factors: factors?.totp || [],
  };
}
export async function enrollMfa() {
  const { data, error } = await timed(supabase.auth.mfa.enroll({
    factorType: "totp",
    friendlyName: "PulseMarket",
  }));
  if (error) throw error;
  return data;
}
export async function verifyMfa(factorId, code) {
  const { data: challenge, error: challengeError } =
    await timed(supabase.auth.mfa.challenge({ factorId }));
  if (challengeError) throw challengeError;
  const { error } = await timed(supabase.auth.mfa.verify({
    factorId,
    challengeId: challenge.id,
    code: String(code || "").trim(),
  }));
  if (error) throw error;
}
export async function unenrollMfa(factorId) {
  const { error } = await timed(supabase.auth.mfa.unenroll({ factorId }));
  if (error) throw error;
}
