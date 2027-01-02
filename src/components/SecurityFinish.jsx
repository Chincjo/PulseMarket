import { useCallback, useEffect, useRef, useState } from "react";
import { GhostButton, PrimaryButton, inputCls } from "./ui";
import { useAuth } from "../lib/auth";
import { isOwnerUser } from "../lib/disputes";
import {
  adminPinStatus, enrollMfa, fetchPayoutBank, lockAdminPin, mfaState,
  savePayoutBank, setAdminPin, unenrollMfa, verifyAdminPin, verifyMfa,
} from "../lib/securityFinish";

const card = "rounded-[18px] border border-neutral-200 bg-neutral-50 p-5 dark:border-neutral-800 dark:bg-[#13263F]";

// Owner PIN gate. PIN is never stored in the browser: the server
// keeps only a bcrypt hash, wrong tries lock, unlock lives 15 min
// in memory + server row, idle 15 min relocks.
export function AdminPinGate({ children }) {
  const { user } = useAuth();
  const [box, setBox] = useState({ uid: null, s: "checking" }); // checking|notOn|setup|locked|open|error
  const state = box.uid === (user?.id || null) ? box.s : "checking"; // never carry "open" across accounts
  const uid = user?.id || null;
  const setState = useCallback((s) => setBox((b) => ({ uid, s: typeof s === "function" ? s(b.uid === uid ? b.s : "checking") : s })), [uid]);
  const [pin, setPin] = useState("");
  const [pin2, setPin2] = useState("");
  const [msg, setMsg] = useState("");
  const [busy, setBusy] = useState(false);
  const idle = useRef(null);
  const inFlight = useRef(false);
  const check = useCallback((showChecking) => {
    if (showChecking) setState("checking");
    adminPinStatus()
      .then((r) => {
        if (r.notOn) setState("notOn");
        else if (!r.data?.is_set) setState("setup");
        else setState(r.data?.unlocked ? "open" : "locked");
      })
      .catch(() => setState("error")); // fail closed, never open
  }, [setState]);
  const relock = useCallback(() => {
    setState((s) => (s === "open" ? "locked" : s));
    lockAdminPin().catch(() => setTimeout(() => lockAdminPin().catch(() => {}), 5000));
  }, [setState]);
  useEffect(() => {
    if (!isOwnerUser(user)) return;
    let live = true;
    adminPinStatus()
      .then((r) => {
        if (!live) return;
        if (r.notOn) setState("notOn");
        else if (!r.data?.is_set) setState("setup");
        else setState(r.data?.unlocked ? "open" : "locked");
      })
      .catch(() => live && setState("error"));
    return () => { live = false; };
  }, [user, setState]);
  // Server unlock is a fixed 15 min; recheck so an active owner is
  // sent back to the PIN screen instead of hitting failing RPCs.
  useEffect(() => {
    if (state !== "open") return;
    const t = setInterval(() => {
      adminPinStatus().then((r) => {
        if (!r.notOn && r.data?.is_set && !r.data?.unlocked) setState("locked");
      }).catch(() => {});
    }, 60000);
    return () => clearInterval(t);
  }, [state, setState]);
  useEffect(() => {
    if (state !== "open") return;
    const arm = () => {
      clearTimeout(idle.current);
      idle.current = setTimeout(relock, 15 * 60 * 1000);
    };
    arm();
    window.addEventListener("pointerdown", arm);
    window.addEventListener("keydown", arm);
    return () => {
      clearTimeout(idle.current);
      window.removeEventListener("pointerdown", arm);
      window.removeEventListener("keydown", arm);
    };
  }, [state, relock]);

  async function submit(e) {
    e.preventDefault();
    if (busy || inFlight.current) return;
    if (!/^\d{6,12}$/.test(pin)) { setMsg("PIN must be 6–12 digits."); return; }
    if (state === "setup" && pin !== pin2) { setMsg("PINs do not match."); return; }
    inFlight.current = true;
    setBusy(true); setMsg("");
    try {
      const r = state === "setup" ? await setAdminPin(pin) : await verifyAdminPin(pin);
      if (r.notOn) { setState("notOn"); return; }
      // Draft SQL returns {unlocked:false,error} for a wrong PIN so the
      // failed-tries counter commits (raising would roll it back).
      if (r.data?.unlocked !== true) { setMsg(r.data?.error || "Wrong PIN."); return; }
      setPin(""); setPin2(""); setState("open");
    } catch (err) { setMsg(err.message); }
    finally { inFlight.current = false; setBusy(false); }
  }
  if (!isOwnerUser(user)) return children; // panel shows its own not-available page; no PIN banner leak
  if (state === "error")
    return (<div className="mx-auto max-w-sm space-y-3 px-4 py-10 text-sm">
      <p className="text-neutral-500">Could not check the admin lock. Admin stays locked until the check works.</p>
      <PrimaryButton className="w-full" onClick={() => check(true)}>Try again</PrimaryButton></div>);
  if (state === "checking")
    return <p className="mx-auto max-w-3xl px-4 py-6 text-sm text-neutral-500">Checking admin lock…</p>;
  if (state === "notOn")
    return (<>
      <p className="mx-auto max-w-3xl px-4 pt-6 text-sm text-brown-dark dark:text-[#FFB59F]">
        Admin PIN lock is built but not switched on yet — it starts after the security SQL is approved and run.
      </p>{children}</>);
  if (state === "open") return children;
  return (
    <div className="mx-auto max-w-sm space-y-4 px-4 py-10">
      <h1 className="text-xl font-bold">{state === "setup" ? "Set your admin PIN" : "Admin locked"}</h1>
      <p className="text-sm text-neutral-500">
        {state === "setup"
          ? "Only you should know this PIN. It is stored only as a server hash, never in this phone."
          : "Enter your admin PIN. Five wrong tries lock admin for 15 minutes."}
      </p>
      <form onSubmit={submit} className="space-y-3">
        <input value={pin} onChange={(e) => setPin(e.target.value.replace(/\D/g, ""))}
          type="password" inputMode="numeric" autoComplete="off" maxLength={12}
          placeholder="Admin PIN" className={inputCls} />
        {state === "setup" && (
          <input value={pin2} onChange={(e) => setPin2(e.target.value.replace(/\D/g, ""))}
            type="password" inputMode="numeric" autoComplete="off" maxLength={12}
            placeholder="Repeat PIN" className={inputCls} />)}
        {msg ? <p className="text-sm text-red-600">{msg}</p> : null}
        <PrimaryButton type="submit" className="w-full" disabled={busy}>
          {busy ? "Checking…" : state === "setup" ? "Set PIN and open admin" : "Unlock admin"}
        </PrimaryButton>
      </form>
    </div>
  );
}

// PARKED 2026-12-20: Richard had the authenticator login removed
// from Settings as 'not effective' — do NOT re-mount MfaSettings/
// PayoutBankCard without his fresh approval.
// Two-step login (authenticator app). Enrollment only takes effect
// after the 6-digit code verifies; sign-in challenge is in SignIn.
export function MfaSettings() {
  const [state, setState] = useState(null);
  const [enroll, setEnroll] = useState(null);
  const [code, setCode] = useState("");
  const [msg, setMsg] = useState("");
  const [busy, setBusy] = useState(false);
  const load = useCallback(() => mfaState().then(setState).catch(() => setState({ notOn: true, factors: [] })), []);
  useEffect(() => { load(); }, [load]);
  const verified = state?.factors?.find((f) => f.status === "verified");
  async function run(fn, done, clearEnroll = true) {
    if (busy) return; setBusy(true); setMsg("");
    try { await fn(); setMsg(done); if (clearEnroll) setEnroll(null); setCode(""); await load(); }
    catch (err) { setMsg(err.message || "Could not finish. Try again."); }
    finally { setBusy(false); }
  }
  if (!state) return <p className="text-sm text-neutral-500">Checking two-step login…</p>;
  if (state.notOn) return <p className="text-sm text-neutral-500">Two-step login is not available on this connection yet.</p>;
  return (
    <div className="space-y-3 text-sm">
      <p className="text-neutral-500">
        {verified
          ? "Two-step login is ON. Sign-in asks for your authenticator code after your password."
          : "Add an authenticator app code after your password. Keep the app safe — without it, sign-in needs team help."}
      </p>
      {enroll ? (
        <div className="space-y-3">
          {enroll.totp?.qr_code ? <img src={enroll.totp.qr_code} alt="Authenticator QR code" className="h-44 w-44 rounded-xl bg-white p-2" /> : null}
          <p className="break-all text-xs text-neutral-500">Or type this key in your authenticator app: {enroll.totp?.secret}</p>
          <input value={code} onChange={(e) => setCode(e.target.value.replace(/\D/g, ""))}
            inputMode="numeric" maxLength={6} placeholder="6-digit code" className={inputCls} />
          <PrimaryButton disabled={busy || code.length !== 6}
            onClick={() => run(() => verifyMfa(enroll.id, code), "Two-step login is now ON.")}>
            Confirm code
          </PrimaryButton>
        </div>
      ) : verified ? (
        <GhostButton disabled={busy}
          onClick={() => window.confirm("Turn off two-step login?") &&
            run(() => unenrollMfa(verified.id), "Two-step login is OFF.")}>
          Turn off two-step login
        </GhostButton>
      ) : (
        <PrimaryButton disabled={busy}
          onClick={() => run(async () => setEnroll(await enrollMfa()), "Scan the QR code, then confirm the 6-digit code.", false)}>
          Set up two-step login
        </PrimaryButton>
      )}
      {msg ? <p className="font-semibold text-brown-dark dark:text-[#FFB59F]">{msg}</p> : null}
    </div>
  );
}

// Seller payout bank. Full number goes only to the server RPC,
// which stores it privately and returns masked digits only.
export function PayoutBankCard() {
  const [row, setRow] = useState(undefined);
  const [bank, setBank] = useState("");
  const [number, setNumber] = useState("");
  const [name, setName] = useState("");
  const [msg, setMsg] = useState("");
  const [busy, setBusy] = useState(false);
  const [loadFailed, setLoadFailed] = useState(false);
  const load = useCallback(() => fetchPayoutBank()
    .then((r) => { setLoadFailed(false); const d = r.notOn ? null : r.data || null;
      setRow(d ? { ...d, cooling_active: !!(d.cooling_until && new Date(d.cooling_until) > new Date()) } : null); })
    // Night 2026-12-31: a failed load is not "no bank saved" —
    // re-saving on that guess resets approval + 48h cooling.
    .catch(() => { setLoadFailed(true); setRow(null); }), []);
  useEffect(() => { load(); }, [load]);
  async function save(e) {
    e.preventDefault();
    if (busy || loadFailed) return; // 2027-01-02: never re-save over an unread bank
    if (!bank.trim() || !/^\d{10}$/.test(number) || name.trim().length < 3) {
      setMsg("Enter bank name, 10-digit account number, and the exact account name.");
      return;
    }
    setBusy(true); setMsg("");
    try {
      const r = await savePayoutBank(bank.trim(), number, name.trim());
      if (r.notOn) setMsg("Payout bank verification is built but not switched on yet.");
      else { setMsg("Saved for team name check. Payouts wait for approval + 48-hour cooling."); setNumber(""); await load(); }
    } catch (err) { setMsg(err.message); }
    finally { setBusy(false); }
  }
  return (
    <section className={card}>
      <h2 className="text-lg font-bold">Payout bank</h2>
      <p className="mt-1 text-sm text-neutral-500">
        {row === undefined ? "Checking…"
          : loadFailed ? "Could not load your payout bank — check your connection before saving anything."
          : row ? `${row.bank_name} · ••••${row.account_last4} · ${row.account_name} · ${row.status}` +
              (row.cooling_active
                ? ` · cooling until ${new Date(row.cooling_until).toLocaleString("en-NG")}` : "") +
              (row.admin_note ? ` · Team note: ${row.admin_note}` : "")
          : "No payout bank saved yet."}
      </p>
      <p className="mt-2 text-sm text-neutral-500">
        Account name must match your verified name. Team checks it before payouts.
        Changing bank resets approval and starts 48-hour cooling. Never enter BVN, PIN, OTP or bank password.
      </p>
      <form onSubmit={save} className="mt-4 space-y-3">
        <input value={bank} onChange={(e) => setBank(e.target.value)} placeholder="Bank name" className={inputCls} />
        <input value={number} onChange={(e) => setNumber(e.target.value.replace(/\D/g, ""))}
          inputMode="numeric" maxLength={10} placeholder="10-digit account number" className={inputCls} />
        <input value={name} onChange={(e) => setName(e.target.value)} placeholder="Exact account name" className={inputCls} />
        {msg ? <p className="text-sm font-semibold text-brown-dark dark:text-[#FFB59F]">{msg}</p> : null}
        {loadFailed ? <GhostButton type="button" onClick={load}>Try loading again</GhostButton> : null}
        <PrimaryButton type="submit" disabled={busy || loadFailed}>{busy ? "Saving…" : loadFailed ? "Load your bank first" : "Save for team check"}</PrimaryButton>
      </form>
    </section>
  );
}
