// Sign-in page — separate from the home page, no bottom navigation.
// Returning students sign in here; new students go to Join & verify.
import { useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { useAuth } from "../lib/auth";
import { supabase } from "../lib/supabase";
import { GhostButton, PrimaryButton, inputCls } from "../components/ui";
import { EMAIL_RE, withTimeout } from "../lib/email";
import Turnstile from "../components/Turnstile";
import { TURNSTILE_SITE_KEY } from "../lib/turnstile";
import { mfaState, verifyMfa } from "../lib/securityFinish";

const shellCls = "pm-login-scene -mx-4 -mt-6 min-h-[calc(100svh-8rem)] bg-white px-4 pb-20 pt-8 text-neutral-950 sm:pt-12";
const cardCls = "pm-login-card relative mx-auto w-full max-w-sm space-y-5 overflow-hidden rounded-[28px] border border-[#D9E0E8] bg-white p-5 text-neutral-950 shadow-[0_18px_42px_rgb(255_107_74/0.16),0_4px_14px_rgb(0_0_0/0.06)] sm:p-6";
const loginInputCls = `${inputCls} pm-login-input mt-1 rounded-2xl`;
const errorCls = "rounded-2xl border border-red-100 bg-red-50 p-3 text-sm text-red-700";

// 3D login card tilt (Richard, 2026-12-15): very gentle, max
// about 2 degrees, card rests straight. Skips form controls so
// typing, tapping and the CAPTCHA never move under the finger.
function tiltMove(e) {
  if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
  if (document.documentElement.classList.contains("low-data")) return;
  if (e.target.closest("input,button,a,iframe,textarea,select")) { e.currentTarget.style.transform = ""; return; }
  const r = e.currentTarget.getBoundingClientRect();
  const x = (e.clientX - r.left) / r.width - 0.5;
  const y = (e.clientY - r.top) / r.height - 0.5;
  e.currentTarget.style.transform = `rotateX(${(-y * 4).toFixed(2)}deg) rotateY(${(x * 4).toFixed(2)}deg) translateY(-1px)`;
}
const tiltReset = (e) => { e.currentTarget.style.transform = ""; };
const tiltProps = { onPointerMove: tiltMove, onPointerLeave: tiltReset, onPointerUp: tiltReset };

function Brand({ title, sub }) {
  return (
    <div className="space-y-3">
      <div className="flex items-center gap-3">
        <div aria-hidden="true" className="pm-login-logo grid h-12 w-12 shrink-0 place-items-center rounded-2xl bg-gradient-to-br from-[#FF6B4A] to-[#0B3C6D] text-2xl font-black text-white ring-2 ring-[#D9E0E8] shadow-[0_10px_22px_rgb(255_107_74/0.30)]">P</div>
        <div>
          <p className="text-sm font-black uppercase tracking-[0.18em] text-neutral-950">PulseMarket</p>
          <p className="text-xs font-bold text-[#0B3C6D]">Buy &amp; sell safely</p>
        </div>
      </div>
      <div>
        <h1 className="text-3xl font-black tracking-tight">{title}</h1>
        <p className="mt-1 text-sm leading-6 text-neutral-500">{sub}</p>
      </div>
    </div>
  );
}

function TrustLine() {
  return <p className="rounded-2xl border-l-4 border-[#0B3C6D] bg-[#E8EFF7] px-4 py-3 text-center text-sm font-bold text-[#072A4D] shadow-[inset_0_1px_0_rgb(255_255_255/0.7)]">Money held until you confirm.</p>;
}

function friendlyError(err) {
  const msg = err?.message || "";
  if (/invalid login credentials/i.test(msg))
    return "That email or password does not match our records. Check them and try again.";
  if (/email not confirmed/i.test(msg))
    return "Please confirm your email first — check your inbox for the confirmation link.";
  if (/provider is not enabled/i.test(msg))
    return "Google sign-in is not switched on yet — please use your email and password for now.";
  if (/network|fetch failed/i.test(msg))
    return "Could not reach the server. Check your connection and try again.";
  // Night deep check 2026-12-01 (MINOR-3): an expired reset link
  // used to fail with the generic "Something went wrong" — the
  // student had no idea the link itself was dead. Supabase's
  // updateUser with no live recovery session throws
  // AuthSessionMissingError ("Auth session missing!", confirmed in
  // the installed @supabase/auth-js errors) — that is the expired
  // (or already-used) link, so say so plainly.
  if (/auth session missing/i.test(msg))
    return "This reset link has expired — request a new one.";
  // Morning deep check 2026-12-01 (m29): an unmapped auth error
  // used to surface Supabase's raw message here — technical wording
  // the student cannot act on. Fall back to the plain generic
  // message instead of showing the raw text.
  return "Something went wrong. Please try again.";
}

export default function SignIn() {
  const { configured, signInEmail, signInGoogle, signOut, user } = useAuth();
  const navigate = useNavigate();
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [captchaToken, setCaptchaToken] = useState("");
  const [captchaReset, setCaptchaReset] = useState(0);
  // Morning deep check 2026-12-02: synchronous in-flight guard for
  // the handlers below — the state flags only flip AFTER a re-render,
  // so a same-tick double-tap passed them twice. One ref covers all
  // of them: no two may run at once.
  const inFlightRef = useRef(false);
  const emailRef = useRef(null);
  // Browser autofill can fill the box without firing onChange, so
  // React state stays empty while the email is on screen. Always
  // read the box itself (and sync state) before validating.
  function currentEmail() {
    const v = (emailRef.current?.value ?? email).trim();
    if (v !== email) setEmail(v);
    return v;
  }
  // Milestone 20 (APP-16): password reset — sends a reset link to
  // the email typed above, nothing more. The link returns to this
  // page, where the student sets a new password.
  const [resetSent, setResetSent] = useState(false);
  const [resetBusy, setResetBusy] = useState(false);
  // The return half of the reset: the student arrives back here
  // from the link in their inbox and sets the new password. The
  // old page had NO way to do this — the link landed on the plain
  // sign-in form and the reset dead-ended.
  const [recoveryMode, setRecoveryMode] = useState(false);
  const [newPassword, setNewPassword] = useState("");
  const [newConfirm, setNewConfirm] = useState("");
  const [mfaFactor, setMfaFactor] = useState(null);
  const [mfaCode, setMfaCode] = useState("");
  const [step, setStep] = useState(1);
  const [showPassword, setShowPassword] = useState(false);

  useEffect(() => {
    // The recovery session can be detected before this page mounts,
    // so the event alone is not enough — check the link itself too.
    let subscription;
    if (supabase) {
      const { data } = supabase.auth.onAuthStateChange((event) => {
        if (event === "PASSWORD_RECOVERY") setRecoveryMode(true);
      });
      subscription = data?.subscription;
    }
    // Implicit flow: #access_token=...&type=recovery. A bare ?code=
    // used to trigger recovery mode too, but any PKCE link can land
    // here with a code — a Google sign-in or an email confirmation
    // would then wrongly show "Set a new password" instead of the
    // sign-in form. Recovery is detected by the PASSWORD_RECOVERY
    // event above (fired once the client exchanges the code) or by
    // an explicit type=recovery on the link itself.
    // Morning deep check 2026-12-14: the flag is bound to the
    // recovery user — a bare timestamp let a different signed-in
    // user on this phone open the set-new-password form.
    try {
      const rec = JSON.parse(sessionStorage.getItem("pm-recovery") || "null");
      if (rec?.at && rec.at <= Date.now() && Date.now() - rec.at < 15 * 60 * 1000
          && rec.uid && user?.id === rec.uid) {
        setRecoveryMode(true);
      }
    } catch { /* malformed flag: no recovery mode */ }
    return () => {
      subscription?.unsubscribe();
    };
  }, [user?.id]); // eslint-disable-line

  async function saveNewPassword(e) {
    e.preventDefault();
    // Morning deep check 2026-12-01 (m28): entry guard, like
    // submit() and google() below — `busy` is only set after the
    // validation above, so two fast taps both ran the update.
    if (busy) return;
    setError("");
    if (newPassword.length < 6) {
      setError("Password must be at least 6 characters.");
      return;
    }
    if (newPassword !== newConfirm) {
      setError("The two passwords do not match.");
      return;
    }
    if (!supabase) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    let recoveryOk = false;
    try {
      const rec = JSON.parse(sessionStorage.getItem("pm-recovery") || "null");
      recoveryOk = Boolean(rec?.at && Date.now() - rec.at < 15 * 60 * 1000 && rec.uid && user?.id === rec.uid);
    } catch { recoveryOk = false; }
    if (!recoveryOk) {
      // 2026-12-29: sign the recovery session out on this device
      // BEFORE leaving recovery mode — an expired link must not
      // leave the account signed in for the next person on a
      // shared phone. If sign-out fails, stay here and say so.
      if (inFlightRef.current) return;
      inFlightRef.current = true; setBusy(true);
      try {
        const { error: outError } = await withTimeout(supabase.auth.signOut({ scope: "local" }));
        if (outError) throw outError;
        sessionStorage.removeItem("pm-recovery");
        setRecoveryMode(false);
        setError("That reset link has expired — ask for a new one.");
      } catch {
        setError("That reset link has expired, and we could not sign this device out — check your connection and tap again. Do not hand this phone to anyone yet.");
      } finally { inFlightRef.current = false; setBusy(false); }
      return;
    }
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    try {
      const { error: updateError } = await withTimeout(supabase.auth.updateUser({ password: newPassword }));
      if (updateError) throw updateError;
      sessionStorage.removeItem("pm-recovery");
      // 2026-12-29: timed, and a failure is shown instead of
      // swallowed — other devices may still be signed in.
      try {
        const { error: othersError } = await withTimeout(supabase.auth.signOut({ scope: "others" }));
        if (othersError) throw othersError;
      } catch {
        setRecoveryMode(false);
        setError("Your password was changed, but we could not sign out your other devices — they may still be signed in. Sign in and change your password again, or contact support.");
        return;
      }
      navigate("/");
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  async function forgotPassword() {
    // Night deep check 2026-12-01 (MINOR-4): once resetSent was
    // true the button stayed disabled for the whole session, so a
    // student whose link never arrived (or expired) could not ask
    // for another one without reloading. Resending is allowed now
    // — resetBusy still guards the double-tap, so one tap still
    // sends one email.
    if (resetBusy) return;
    setError("");
    setResetSent(false);
    const addr = currentEmail();
    if (!EMAIL_RE.test(addr)) {
      setError("Enter your email address first, then tap Forgot password.");
      return;
    }
    if (!supabase) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    if (TURNSTILE_SITE_KEY && !captchaToken) {
      setError("Please confirm you are human first.");
      return;
    }
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setResetBusy(true);
    try {
      const { error: resetError } = await withTimeout(
        supabase.auth.resetPasswordForEmail(addr, {
          redirectTo: `${window.location.origin}/signin`,
          captchaToken: captchaToken || undefined,
        })
      );
      if (resetError) throw resetError;
      setResetSent(true);
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      setCaptchaToken(""); setCaptchaReset((n) => n + 1);
      inFlightRef.current = false;
      setResetBusy(false);
    }
  }

  function continueStep(e) {
    e.preventDefault();
    setError("");
    if (!EMAIL_RE.test(currentEmail())) {
      setError("Enter a valid email address.");
      return;
    }
    setStep(2);
  }

  async function submit(e) {
    e.preventDefault();
    // Entry guard: the button only disables after a re-render, so
    // two fast taps ran sign-in twice.
    if (busy) return;
    setError("");
    if (!configured) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    // A whitespace-only email used to reach Supabase and come back as
    // a confusing "invalid credentials" error.
    const addr = currentEmail();
    if (!EMAIL_RE.test(addr)) {
      setError("Enter a valid email address.");
      return;
    }
    if (!password) {
      setError("Enter your password.");
      return;
    }
    if (TURNSTILE_SITE_KEY && !captchaToken) {
      setError("Please confirm you are human first.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    try {
      await signInEmail(addr, password, captchaToken);
      let mfa;
      try { mfa = await mfaState(); }
      catch (e) { await signOut().catch(() => {}); throw e; }
      const factor = mfa.factors?.find((f) => f.status === "verified");
      if (mfa.currentLevel === "aal1" && mfa.nextLevel === "aal2" && factor) {
        setMfaFactor(factor);
        return;
      }
      navigate("/");
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      setCaptchaToken(""); setCaptchaReset((n) => n + 1);
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  async function google() {
    // Entry guard: a double-tap started Google sign-in twice.
    if (busy) return;
    setError("");
    if (!configured) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    try {
      await signInGoogle();
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  async function submitMfa(e) {
    e.preventDefault();
    if (busy || inFlightRef.current || !mfaFactor) return;
    inFlightRef.current = true;
    setBusy(true); setError("");
    try {
      await withTimeout(verifyMfa(mfaFactor.id, mfaCode));
      navigate("/");
    } catch {
      setError("That code did not work. Check your authenticator app and try again.");
    } finally { inFlightRef.current = false; setBusy(false); }
  }

  if (mfaFactor) {
    return (
      <div className={shellCls}><div className={cardCls} {...tiltProps}>
        <Brand title="Two-step login" sub="Enter the 6-digit code from your authenticator app." />
        <form onSubmit={submitMfa} className="space-y-3">
          <input value={mfaCode} onChange={(e) => setMfaCode(e.target.value.replace(/\D/g, ""))}
            inputMode="numeric" maxLength={6} placeholder="6-digit code" className={loginInputCls} />
          {error ? <p className={errorCls}>{error}</p> : null}
          <PrimaryButton type="submit" className="pm-login-btn w-full" disabled={busy || mfaCode.length !== 6}>
            {busy ? "Checking…" : "Confirm code"}
          </PrimaryButton>
        </form>
        <button type="button" disabled={busy}
          onClick={async () => { try { await signOut("local"); setMfaFactor(null); setMfaCode(""); } catch { setError("Could not sign out — you are still signed in. Try again."); } }}
          className="mt-3 min-h-11 w-full text-sm font-semibold text-brown underline">
          Sign out instead
        </button>
        <TrustLine />
      </div></div>
    );
  }

  // Back from the reset link: set the new password here.
  if (recoveryMode) {
    return (
      <div className={shellCls}><div className={cardCls} {...tiltProps}>
        <Brand title="Set a new password" sub="Choose a strong new password for your account." />
        <p className="text-sm leading-6 text-neutral-500">
          You came from the password reset link. Choose a new password
          for {user?.email ? <strong>{user.email}</strong> : "your PulseMarket account"}.
          If that is not your email, tap Back to sign in — do not save.
        </p>

        <form onSubmit={saveNewPassword} className="space-y-3">
          <label className="block text-sm font-semibold">
            New password
            <input
              value={newPassword}
              onChange={(e) => setNewPassword(e.target.value)}
              type="password"
              placeholder="At least 6 characters"
              className={loginInputCls}
            />
          </label>
          <label className="block text-sm font-semibold">
            Confirm new password
            <input
              value={newConfirm}
              onChange={(e) => setNewConfirm(e.target.value)}
              type="password"
              placeholder="Repeat your new password"
              className={loginInputCls}
            />
          </label>
          {error ? (
            <p className={errorCls}>
              {error}
            </p>
          ) : null}
          <PrimaryButton
            type="submit"
            className="pm-login-btn w-full"
            disabled={busy || !newPassword || !newConfirm}
          >
            {busy ? "Saving…" : "Save new password"}
          </PrimaryButton>
        </form>

        {/* Morning deep check 2026-12-02: the expired-link error said
            "request a new one" but there was no way to do it here —
            the student had to go back to sign-in first. The resend
            lives on this screen now (same forgotPassword as below). */}
        <div className="space-y-3 border-t border-neutral-200 pt-4">
          <p className="text-sm text-neutral-500">
            Did your link expire? Send yourself a new one.
          </p>
          <label className="block text-sm font-semibold">
            Email address
            <input
              ref={emailRef}
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              onInput={(e) => setEmail(e.target.value)}
              type="email"
              name="email"
              autoComplete="email"
              inputMode="email"
              placeholder="you@example.com"
              className={loginInputCls}
            />
          </label>
          <div className="pm-login-captcha w-full overflow-hidden rounded-2xl border border-[#D9E0E8] bg-[#F4F6F9] p-2 [&_iframe]:max-w-full"><Turnstile onToken={setCaptchaToken} resetKey={captchaReset} /></div>
          <GhostButton className="pm-login-ghost w-full" onClick={forgotPassword} disabled={resetBusy || (TURNSTILE_SITE_KEY && !captchaToken)}>
            {resetSent ? "Send again" : resetBusy ? "Sending…" : "Send a new reset link"}
          </GhostButton>
          {resetSent ? (
            <p className="rounded-xl border border-[#D9E0E8] bg-[#FFF1EC] p-3 text-sm text-[#072A4D]">
              Check your inbox — a password reset link is on its way to {email.trim()}.
            </p>
          ) : null}
        </div>

        <GhostButton className="pm-login-ghost w-full" onClick={async () => {
          // 2026-12-15 HIGH: exit recovery only AFTER the recovery
          // session is really signed out (local scope, timed, error
          // shown) — offline failure used to leave the account
          // signed in for the next person on a shared phone.
          try {
            await signOut("local");
            sessionStorage.removeItem("pm-recovery");
            if (window.location.hash) history.replaceState(null, "", window.location.pathname + window.location.search);
            setRecoveryMode(false);
          } catch { setError("Could not sign out of the reset session — check your connection and try again. Do not hand this phone to anyone yet."); }
        }}>
          Back to sign in
        </GhostButton>
        <TrustLine />
      </div></div>
    );
  }

  return (
    <div className={shellCls}>
      <div className={cardCls} {...tiltProps}>
        <Brand
          title={step === 1 ? "Buy & sell safely" : "Welcome back"}
          sub={step === 1 ? "Verified people, open fees, and money held until you confirm." : "Enter your password to continue to PulseMarket."}
        />
        <div aria-label={`Sign in step ${step} of 2`} className="flex items-center gap-2">
          {[1, 2].map((n) => (
            <span key={n} className={`h-1.5 flex-1 rounded-full ${step >= n ? "bg-[#0B3C6D] shadow-[0_2px_8px_rgb(255_107_74/0.45)]" : "bg-[#D9E0E8]"}`} />
          ))}
          <span className="text-xs font-bold text-neutral-500">Step {step} of 2</span>
        </div>

        {step === 1 ? (
          <div key="step1" className="pm-login-step space-y-5">
            <form onSubmit={continueStep} className="space-y-3">
              <label className="block text-sm font-semibold">
                Email address
                <input
                  ref={emailRef}
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                  onInput={(e) => setEmail(e.target.value)}
                  type="email"
                  name="email"
                  autoComplete="email"
                  inputMode="email"
                  placeholder="you@example.com"
                  className={loginInputCls}
                />
              </label>
              {error ? <p className={errorCls}>{error}</p> : null}
              <PrimaryButton type="submit" className="pm-login-btn w-full" disabled={busy || !email.trim()}>
                Continue
              </PrimaryButton>
            </form>
            <div className="flex items-center gap-3 text-xs font-bold uppercase tracking-wide text-neutral-400">
              <span className="h-px flex-1 bg-[#D9E0E8]" /> or <span className="h-px flex-1 bg-[#D9E0E8]" />
            </div>
            <GhostButton className="pm-login-ghost w-full" onClick={google} disabled={busy}>
              <span aria-hidden="true" className="grid h-6 w-6 place-items-center rounded-full border border-neutral-300 text-sm font-black text-black">G</span>
              Continue with Google
            </GhostButton>
            <Link to="/signup" className="flex min-h-11 w-full items-center justify-center rounded-full border border-[#0B3C6D] bg-[#FFF1EC] px-4 py-2 text-sm font-bold text-[#0B3C6D] shadow-[0_6px_18px_rgb(255_107_74/0.14)] transition hover:-translate-y-0.5">
              New here? Create student account
            </Link>
          </div>
        ) : (
          <div key="step2" className="pm-login-step space-y-5">
            <div className="flex items-center justify-between gap-3 rounded-2xl border border-[#D9E0E8] bg-[#FFF1EC] px-4 py-3">
              <div className="min-w-0">
                <p className="text-xs font-bold uppercase tracking-wide text-neutral-400">Signing in as</p>
                <p className="truncate text-sm font-bold">{email.trim()}</p>
              </div>
              <button type="button" onClick={() => { setStep(1); setError(""); setCaptchaToken(""); setCaptchaReset((n) => n + 1); }} className="shrink-0 text-sm font-bold text-[#0B3C6D] underline">
                Change
              </button>
            </div>
            <form onSubmit={submit} className="space-y-3">
              <div>
                <label htmlFor="pm-password" className="block text-sm font-semibold">Password</label>
                <div className="relative mt-1">
                  <input
                    id="pm-password"
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    type={showPassword ? "text" : "password"}
                    name="password"
                    autoComplete="current-password"
                    placeholder="Your password"
                    className={`${loginInputCls} pr-14`}
                  />
                  <button
                    type="button"
                    onClick={() => setShowPassword((v) => !v)}
                    aria-label={showPassword ? "Hide password" : "Show password"}
                    className="absolute right-2 top-1/2 grid h-9 w-11 -translate-y-1/2 place-items-center rounded-full text-lg"
                  >
                    {showPassword ? "🙈" : "👁"}
                  </button>
                </div>
                <Link to="/forgot-password" state={{ email: email.trim() }} className="mt-2 inline-flex min-h-8 items-center text-sm font-bold text-[#0B3C6D] underline">
                  Forgot your password?
                </Link>
              </div>
              <div className="pm-login-captcha w-full overflow-hidden rounded-2xl border border-[#D9E0E8] bg-[#F4F6F9] p-2 [&_iframe]:max-w-full">
                <Turnstile onToken={setCaptchaToken} resetKey={captchaReset} />
              </div>
              {error ? <p className={errorCls}>{error}</p> : null}
              <PrimaryButton type="submit" className="pm-login-btn w-full" disabled={busy || !email.trim() || !password || (TURNSTILE_SITE_KEY && !captchaToken)}>
                {busy ? "Signing in…" : "Sign in"}
              </PrimaryButton>
              <GhostButton className="pm-login-ghost w-full" onClick={() => { setStep(1); setError(""); }} disabled={busy}>
                Back
              </GhostButton>
            </form>
          </div>
        )}
        <TrustLine />
      </div>
    </div>
  );
}
