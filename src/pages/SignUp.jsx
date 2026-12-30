// Create student account (Richard, 2026-12-16) — separate page.
// Step 1 answers + account, step 2 is /verify (ID/selfie, team
// approval — never faked here). Bonus after verification: grace
// no-service-fee picker + one free 7-day boost (server-granted).
import { useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { useAuth } from "../lib/auth";
import { UNIVERSITY_NAMES } from "../lib/data";
import { EMAIL_RE } from "../lib/email";
import { fetchWelcomeBonus, saveSignupProfile } from "../lib/signup";
import { checkSellerHandleAvailable, normalizeSellerHandle, requestSellerHandle, validateSellerHandle } from "../lib/sellerHandle";
import { GhostButton, PrimaryButton, inputCls } from "../components/ui";
import Turnstile from "../components/Turnstile";
import { TURNSTILE_SITE_KEY } from "../lib/turnstile";

const LEVELS = ["100 level", "200 level", "300 level", "400 level", "500 level", "600 level", "Postgraduate", "Other"];
const shell = "pm-login-scene -mx-4 -mt-6 min-h-[calc(100svh-8rem)] bg-white px-4 pb-20 pt-8 text-neutral-950 sm:pt-12";
const card = "pm-login-card relative mx-auto w-full max-w-md space-y-5 overflow-hidden rounded-[28px] border border-[#D9E0E8] bg-white p-5 text-neutral-950 shadow-[0_18px_42px_rgb(255_107_74/0.16),0_4px_14px_rgb(0_0_0/0.06)] sm:p-6";
const inp = `${inputCls} pm-login-input mt-1 min-h-12 rounded-2xl text-base`;
const icon = (d) => (
  <svg aria-hidden="true" viewBox="0 0 24 24" className="h-7 w-7" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round"><path d={d} /></svg>
);
function tiltMove(e) {
  if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
  if (document.documentElement.classList.contains("low-data")) return;
  if (e.target.closest("input,button,a,iframe,textarea,select,label")) { e.currentTarget.style.transform = ""; return; }
  const r = e.currentTarget.getBoundingClientRect();
  const x = (e.clientX - r.left) / r.width - 0.5, y = (e.clientY - r.top) / r.height - 0.5;
  e.currentTarget.style.transform = `rotateX(${(-y * 4).toFixed(2)}deg) rotateY(${(x * 4).toFixed(2)}deg) translateY(-1px)`;
}
const tilt = { onPointerMove: tiltMove, onPointerLeave: (e) => { e.currentTarget.style.transform = ""; } };

function BonusCards({ status }) {
  const note = status === "available" ? "Your free boost is ready — use it from My listings."
    : status === "redeemed" ? "Free boost used. Grace picker still applies after verification."
    : "Both unlock after the team approves your verification. One per verified student.";
  return (
    <div className="space-y-2">
      <div className="grid grid-cols-2 gap-2 text-left">
        {[["M12 3v18M7 7c0-2 10-2 10 0s-10 3-10 6 10 4 10 2", "No service fee", "Pick grace days within 24 hours after verification."],
          ["M5 19 19 5M9 5h10v10", "Free 7-day boost", "Boost your first listing free."]].map(([d, t, b]) => (
          <div key={t} className="rounded-2xl border border-[#D9E0E8] bg-[#FFF1EC] p-3 text-[#072A4D]">
            {icon(d)}<p className="mt-1 text-sm font-black">{t}</p><p className="text-xs leading-5">{b}</p>
          </div>
        ))}
      </div>
      <p className="text-center text-xs font-semibold text-neutral-500">{note}</p>
    </div>
  );
}

export default function SignUp() {
  const { user, configured, signUpEmail, signInGoogle } = useAuth();
  const navigate = useNavigate();
  const [f, setF] = useState({ fullName: "", university: "", age: "", level: "", universityId: "", department: "", email: "", password: "", confirm: "", sellerId: "" });
  const [page, setPage] = useState(1);
  const [adult, setAdult] = useState(false);
  const [showPw, setShowPw] = useState(false);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [awaiting, setAwaiting] = useState(false);
  const [bonus, setBonus] = useState("");
  const [captchaToken, setCaptchaToken] = useState("");
  const [captchaReset, setCaptchaReset] = useState(0);
  const [sellerIdNote, setSellerIdNote] = useState("");
  const [sellerIdBusy, setSellerIdBusy] = useState(false);
  const [sellerIdTaken, setSellerIdTaken] = useState("");
  const [sellerIdChecked, setSellerIdChecked] = useState("");
  const inFlight = useRef(false);
  const set = (k) => (e) => setF((p) => ({ ...p, [k]: e.target.value }));
  const profile = () => ({ fullName: f.fullName.trim(), university: f.university.trim(), age: Number(f.age), level: f.level, universityId: f.universityId.trim(), department: f.department.trim(), sellerHandle: normalizeSellerHandle(f.sellerId) });

  // Returning from Google / email confirmation with answers saved:
  // store them server-side (safe-fail pre-M75), then go verify.
  useEffect(() => {
    if (!user) return;
    let pending = null;
    try { pending = JSON.parse(sessionStorage.getItem("pm-signup-profile") || "null"); } catch { /* ignore */ }
    // Night check 2026-12-16: pending answers are bound to the typed
    // email — on a shared phone they must never land on another signer.
    const p = (pending?.email && pending.email === (user.email || "").toLowerCase() ? pending.profile : null)
      || user.user_metadata?.signup_profile;
    fetchWelcomeBonus().then((b) => setBonus(b.status)).catch(() => {});
    const chosenId = p?.sellerHandle || user.user_metadata?.seller_handle;
    if (chosenId) requestSellerHandle(user.id, chosenId).catch(() => {});
    if (!p?.fullName) return;
    // 2026-12-18: only drop the saved answers once they are stored
    // server-side — before M75 the save safe-fails and removing
    // them lost the promised profile/bonus for Google sign-ups.
    // Either way go to Verify; it prefills and surfaces reg errors.
    saveSignupProfile(p)
      .then((saved) => { if (saved) sessionStorage.removeItem("pm-signup-profile"); })
      .catch(() => {})
      .finally(() => navigate("/verify", { replace: true }));
  }, [user?.id]); // eslint-disable-line react-hooks/exhaustive-deps

  function validatePage(n) {
    const p = profile();
    if (n === 1) {
      if (p.fullName.length < 2 || p.fullName.length > 100) return "Enter your full name (under 100 characters).";
      if (!EMAIL_RE.test(f.email.trim())) return "Enter a valid email address.";
      if (f.password.length < 6) return "Password must be at least 6 characters.";
      if (f.password !== f.confirm) return "The two passwords do not match.";
      if (!f.sellerId.trim()) return "Choose your Seller ID, like @richardshop.";
      const badId = validateSellerHandle(f.sellerId);
      if (badId) return badId;
      if (sellerIdTaken && sellerIdTaken === normalizeSellerHandle(f.sellerId))
        return `@${sellerIdTaken} is already taken or reserved. Choose another Seller ID.`;
    }
    if (n === 2) {
      if (p.university.length < 2 || p.university.length > 160) return "Enter your university (under 160 characters).";
      if (!Number.isInteger(p.age) || p.age < 16 || p.age > 100) return "PulseMarket is for students 16 or older — enter your age.";
      if (!p.level) return "Choose your level.";
      if (p.universityId.length < 3 || p.universityId.length > 60) return "Enter your university ID / reg number (under 60 characters).";
      if (p.department.length < 2 || p.department.length > 120) return "Enter your department (under 120 characters).";
    }
    if (n === 3) {
      if (!adult) return "Confirm you are 16 or older and agree to Terms and Privacy.";
      if (TURNSTILE_SITE_KEY && !captchaToken) return "Please confirm you are human first.";
    }
    return "";
  }
  const validate = () => validatePage(1) || validatePage(2) || validatePage(3);
  async function sellerIdReady() {
    const bad = validatePage(1);
    if (bad) { setError(bad); return false; }
    if (sellerIdChecked === normalizeSellerHandle(f.sellerId)) return true;
    setSellerIdBusy(true);
    try {
      const r = await checkSellerHandleAvailable(f.sellerId);
      setSellerIdNote(r.message);
      if (r.taken) { setSellerIdTaken(normalizeSellerHandle(f.sellerId)); setError(r.message); return false; }
      // Before SQL87 availability cannot be checked server-side;
      // the compulsory choice is saved pending and reserved then.
      setSellerIdChecked(normalizeSellerHandle(f.sellerId));
      return true;
    } catch { setError("Could not check that Seller ID — check your connection and try again."); return false; }
    finally { setSellerIdBusy(false); }
  }
  const next = async () => {
    if (page === 1 && !(await sellerIdReady())) return;
    const bad = validatePage(page); if (bad) setError(bad); else { setError(""); setPage(page + 1); }
  };
  const guard = () => {
    if (busy || inFlight.current) return false;
    if (!configured) { setError("Student accounts are being switched on — please check back shortly."); return false; }
    inFlight.current = true; setBusy(true); setError(""); return true;
  };
  const done = () => { inFlight.current = false; setBusy(false); };

  async function checkSellerId() {
    const badId = validateSellerHandle(f.sellerId);
    if (badId) { setSellerIdNote(badId); return; }
    setSellerIdBusy(true);
    try {
      const r = await checkSellerHandleAvailable(f.sellerId);
      setSellerIdNote(r.message);
      setSellerIdTaken(r.taken ? normalizeSellerHandle(f.sellerId) : "");
      if (!r.taken) setSellerIdChecked(normalizeSellerHandle(f.sellerId));
    } catch { setSellerIdNote("Could not check that Seller ID — check your connection and try again."); }
    finally { setSellerIdBusy(false); }
  }
  async function submit(e) {
    e.preventDefault();
    const bad = validate();
    if (bad) { setError(bad); return; }
    if (!guard()) return; // 2026-12-30 guard before the seller-ID await
    if (!(await sellerIdReady())) { done(); return; }
    try {
      const p = profile();
      try { sessionStorage.setItem("pm-signup-profile", JSON.stringify({ email: f.email.trim().toLowerCase(), profile: p })); } catch { /* metadata still carries them */ }
      const data = await signUpEmail(f.email.trim(), f.password, captchaToken, { signup_profile: p, full_name: p.fullName, seller_handle: p.sellerHandle });
      if (data?.session) {
        // Account exists now — a reg-taken save must not strand the
        // user here ("already registered" on retry). Verify shows it.
        try { if (await saveSignupProfile(p)) sessionStorage.removeItem("pm-signup-profile"); } catch { /* Verify surfaces it */ }
        await requestSellerHandle(data.session.user.id, p.sellerHandle).catch(() => {});
        navigate("/verify");
      }
      else setAwaiting(true); // answers ride in account metadata until confirmed
    } catch (err) {
      setError(/already in use/i.test(err?.message || "") ? err.message
        : /already registered/i.test(err?.message || "")
        ? "An account with that email already exists — please sign in instead."
        : /network|fetch|timed out/i.test(err?.message || "")
          ? "Could not reach the server. Check your connection and try again."
          : "Something went wrong. Please try again.");
    } finally { setCaptchaToken(""); setCaptchaReset((n) => n + 1); done(); }
  }
  async function google() {
    const bad = validatePage(1).replace(/Password.*|The two passwords.*/, "") || validatePage(2) || (!adult ? "Confirm you are 16 or older and agree to Terms and Privacy." : "");
    if (bad) { setError(bad); return; }
    // Google uses the same compulsory Seller ID chosen on page 1.
    const idBad = validateSellerHandle(f.sellerId);
    if (idBad) { setError(idBad); return; }
    if (!guard()) return; // 2026-12-30 guard before the seller-ID await
    setSellerIdBusy(true);
    try {
      const r = await checkSellerHandleAvailable(f.sellerId);
      setSellerIdNote(r.message);
      if (r.taken) { setSellerIdTaken(normalizeSellerHandle(f.sellerId)); setError(r.message); done(); return; }
    } catch { setError("Could not check that Seller ID — check your connection and try again."); done(); return; }
    finally { setSellerIdBusy(false); }
    try {
      sessionStorage.setItem("pm-signup-profile", JSON.stringify({ email: f.email.trim().toLowerCase(), profile: profile() }));
      await signInGoogle("/signup");
    } catch { setError("Google sign-up could not start — please use email and password."); }
    finally { done(); }
  }

  if (awaiting) return (
    <div className={shell}><div className={card} {...tilt}>
      <h1 className="text-3xl font-black">Account almost ready</h1>
      <p className="text-sm leading-6 text-neutral-500">We sent a confirmation link to <b>{f.email}</b>. Click it, sign in, then verify your student ID. Your bonus unlocks after approval.<> Your Seller ID <b>@{normalizeSellerHandle(f.sellerId)}</b> is saved and becomes active after verification approval.</></p>
      <BonusCards status="pending" />
      <Link to="/signin" className="block"><PrimaryButton className="pm-login-btn w-full">I confirmed — sign in</PrimaryButton></Link>
    </div></div>
  );
  if (user) return (
    <div className={shell}><div className={card} {...tilt}>
      <h1 className="text-3xl font-black">Your account is ready</h1>
      <p className="text-sm leading-6 text-neutral-500">Next step: verify your student ID or selfie. The team approves it — then your bonus unlocks.</p>
      {error ? <p role="alert" className="rounded-xl bg-red-50 p-3 text-sm font-semibold text-red-700">{error} Your student details were not saved — tell support on the Verify page if this stays.</p> : null}
      <BonusCards status={bonus} />
      <Link to="/verify" className="block"><PrimaryButton className="pm-login-btn w-full">Verify now</PrimaryButton></Link>
    </div></div>
  );

  const field = (label, node) => <label className="block text-sm font-bold">{label}{node}</label>;
  const titles = ["Create student account", "Student details", "Your bonus"];
  const subs = ["Page 1 of 3 · Your account", "Page 2 of 3 · Small info only", "Page 3 of 3 · Finish account"];
  return (
    <div className={shell}><div className={card} {...tilt}>
      <div className="text-center">
        <div aria-hidden="true" className="pm-login-logo mx-auto grid h-14 w-14 place-items-center rounded-2xl bg-gradient-to-br from-[#FF6B4A] to-[#0B3C6D] text-2xl font-black text-white ring-2 ring-[#D9E0E8]">P</div>
        <h1 className="mt-3 text-3xl font-black tracking-tight">{titles[page - 1]}</h1>
        <p className="mt-1 text-sm font-semibold text-neutral-500">{subs[page - 1]}</p>
        <div className="mt-4 h-2 overflow-hidden rounded-full bg-[#D9E0E8]"><div className="h-full rounded-full bg-[#0B3C6D] transition-all" style={{ width: `${page * 33.333}%` }} /></div>
      </div>
      <form onSubmit={(e) => { if (page < 3) { e.preventDefault(); next(); } else submit(e); }} className="space-y-3">
        {page === 1 && <>
          {field("Full name", <input value={f.fullName} onChange={set("fullName")} maxLength={100} autoComplete="name" placeholder="e.g. Obinna Richard" className={inp} />)}
          {field("Email", <input value={f.email} onChange={set("email")} type="email" autoComplete="email" placeholder="you@example.com" className={inp} />)}
          {field("Seller ID", <>
            <span className="mt-1 flex items-center rounded-2xl border border-neutral-300 bg-white px-3 focus-within:border-[#0B3C6D]">
              <span className="font-bold text-neutral-500">@</span>
              <input value={f.sellerId} maxLength={24} autoCapitalize="none" autoCorrect="off" placeholder="richardshop" aria-label="Seller ID"
                onChange={(e) => { setF((p) => ({ ...p, sellerId: normalizeSellerHandle(e.target.value) })); setSellerIdNote(""); setSellerIdTaken(""); setSellerIdChecked(""); }}
                className="min-h-12 w-full bg-transparent px-1 text-base outline-none" />
              <button type="button" disabled={sellerIdBusy || !f.sellerId} onClick={checkSellerId}
                className="min-h-11 shrink-0 px-2 text-sm font-bold text-[#0B3C6D] disabled:opacity-40">{sellerIdBusy ? "Checking…" : "Check"}</button>
            </span>
            <span className="mt-1 block text-xs font-semibold leading-5 text-neutral-500">Choose your public shop ID, like @richardshop. Same ID in PulseHub. It stays pending and becomes active only after verification approval.</span>
            {sellerIdNote ? <span role="status" className="mt-1 block text-xs font-bold leading-5 text-[#072A4D]">{sellerIdNote}</span> : null}
          </>)}
          {field("Password", <span className="relative block">
            <input value={f.password} onChange={set("password")} type={showPw ? "text" : "password"} autoComplete="new-password" placeholder="Create password" className={`${inp} pr-16`} />
            <button type="button" onClick={() => setShowPw((v) => !v)} className="absolute right-2 top-1/2 min-h-11 -translate-y-1/2 px-2 text-sm font-bold text-[#0B3C6D]">{showPw ? "Hide" : "Show"}</button></span>)}
          {field("Confirm password", <input value={f.confirm} onChange={set("confirm")} type={showPw ? "text" : "password"} autoComplete="new-password" placeholder="Repeat your password" className={inp} />)}
          <p className="text-center text-xs font-semibold text-neutral-500">Bonus after verification: no-service-fee grace + free boost</p>
        </>}
        {page === 2 && <>
          {field("University", <>
            <select value={f.university} onChange={set("university")} className={inp}>
              <option value="">Choose your university</option>
              {UNIVERSITY_NAMES.map((u) => <option key={u} value={u}>{u}</option>)}
            </select></>)}
          <div className="grid grid-cols-2 gap-2">
            {field("Age", <input value={f.age} onChange={set("age")} type="number" min="16" max="100" inputMode="numeric" placeholder="16+" className={inp} />)}
            {field("Level", <select value={f.level} onChange={set("level")} className={inp}>
              <option value="">Choose</option>{LEVELS.map((l) => <option key={l}>{l}</option>)}</select>)}
          </div>
          {field("University ID / reg number", <input value={f.universityId} onChange={set("universityId")} maxLength={60} placeholder="e.g. U2026/04115" className={inp} />)}
          {field("Department", <input value={f.department} onChange={set("department")} maxLength={120} placeholder="e.g. Geology and Mining Technology" className={inp} />)}
          <p className="text-center text-xs font-semibold text-neutral-500">Private — your age and university ID are never shown on your public profile.</p>
        </>}
        {page === 3 && <>
          <BonusCards status="pending" />
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" checked={adult} onChange={(e) => setAdult(e.target.checked)} className="mt-0.5 h-5 w-5 shrink-0 accent-[#0B3C6D]" />
            <span>I am 16 or older and I agree to the <Link to="/terms" className="font-bold text-[#0B3C6D] underline">Terms</Link> and <Link to="/privacy" className="font-bold text-[#0B3C6D] underline">Privacy Policy</Link>.</span>
          </label>
          <Turnstile onToken={setCaptchaToken} resetKey={captchaReset} />
          <p className="text-center text-xs font-semibold text-neutral-500">Next: verify student ID/selfie. Team approves, bonus unlocks.</p>
        </>}
        {error ? <p className="rounded-2xl border border-red-100 bg-red-50 p-3 text-sm text-red-700">{error}</p> : null}
        <div className="flex gap-2">
          {page > 1 && <GhostButton type="button" className="pm-login-ghost min-h-12 flex-1" onClick={() => { setError(""); setPage(page - 1); }}>Back</GhostButton>}
          {page < 3
            ? <PrimaryButton type="button" className="pm-login-btn min-h-12 flex-1 text-base" onClick={next}>Continue</PrimaryButton>
            : <PrimaryButton type="submit" className="pm-login-btn min-h-12 flex-1 text-base" disabled={busy}>{busy ? "Creating account…" : "Create my account"}</PrimaryButton>}
        </div>
      </form>
      {page === 3 && <><GhostButton className="pm-login-ghost min-h-12 w-full" onClick={google} disabled={busy}>Continue with Google</GhostButton>
      <p className="text-center text-xs font-semibold text-neutral-500">Use the same email you typed ({f.email || "page 1"}) for Google, so your student details and bonus stay attached.</p></>}
      <p className="text-center text-sm text-neutral-500">Already have an account? <Link to="/signin" className="font-bold text-[#0B3C6D] underline">Sign in</Link></p>
    </div></div>
  );
}
