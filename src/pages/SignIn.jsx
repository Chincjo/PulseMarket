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
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    try {
      const { error: updateError } = await withTimeout(supabase.auth.updateUser({ password: newPassword }));
      if (updateError) throw updateError;
      await supabase.auth.signOut({ scope: "others" }).catch(() => {});
      sessionStorage.removeItem("pm-recovery");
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
      const mfa = await mfaState();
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
    if (busy || !mfaFactor) return;
    setBusy(true); setError("");
    try {
      await verifyMfa(mfaFactor.id, mfaCode);
      navigate("/");
    } catch {
      setError("That code did not work. Check your authenticator app and try again.");
    } finally { setBusy(false); }
  }

  if (mfaFactor) {
    return (
      <div className="mx-auto max-w-sm space-y-5 pt-10">
        <h1 className="text-2xl font-bold">Two-step login</h1>
        <p className="text-neutral-500">Enter the 6-digit code from your authenticator app.</p>
        <form onSubmit={submitMfa} className="space-y-3">
          <input value={mfaCode} onChange={(e) => setMfaCode(e.target.value.replace(/\D/g, ""))}
            inputMode="numeric" maxLength={6} placeholder="6-digit code" className={inputCls} />
          {error ? <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p> : null}
          <PrimaryButton type="submit" className="w-full" disabled={busy || mfaCode.length !== 6}>
            {busy ? "Checking…" : "Confirm code"}
          </PrimaryButton>
        </form>
      </div>
    );
  }

  // Back from the reset link: set the new password here.
  if (recoveryMode) {
    return (
      <div className="mx-auto max-w-sm space-y-5 pt-10">
        <h1 className="text-2xl font-bold">Set a new password</h1>
        <p className="text-neutral-500">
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
              className={`${inputCls} mt-1`}
            />
          </label>
          <label className="block text-sm font-semibold">
            Confirm new password
            <input
              value={newConfirm}
              onChange={(e) => setNewConfirm(e.target.value)}
              type="password"
              placeholder="Repeat your new password"
              className={`${inputCls} mt-1`}
            />
          </label>
          {error ? (
            <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
              {error}
            </p>
          ) : null}
          <PrimaryButton
            type="submit"
            className="w-full"
            disabled={busy || !newPassword || !newConfirm}
          >
            {busy ? "Saving…" : "Save new password"}
          </PrimaryButton>
        </form>

        {/* Morning deep check 2026-12-02: the expired-link error said
            "request a new one" but there was no way to do it here —
            the student had to go back to sign-in first. The resend
            lives on this screen now (same forgotPassword as below). */}
        <div className="space-y-3 border-t border-neutral-200 pt-4 dark:border-neutral-800">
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
              className={`${inputCls} mt-1`}
            />
          </label>
          <Turnstile onToken={setCaptchaToken} resetKey={captchaReset} />
          <GhostButton className="w-full" onClick={forgotPassword} disabled={resetBusy || (TURNSTILE_SITE_KEY && !captchaToken)}>
            {resetSent ? "Send again" : resetBusy ? "Sending…" : "Send a new reset link"}
          </GhostButton>
          {resetSent ? (
            <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-900 dark:text-neutral-300">
              Check your inbox — a password reset link is on its way to {email.trim()}.
            </p>
          ) : null}
        </div>

        <GhostButton className="w-full" onClick={async () => {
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
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-sm space-y-5 pt-10">
      <h1 className="text-2xl font-bold">Sign in</h1>
      <p className="text-neutral-500">
        Welcome back. Sign in to continue to PulseMarket.
      </p>

      <form onSubmit={submit} className="space-y-3">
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
            className={`${inputCls} mt-1`}
          />
        </label>
        <label className="block text-sm font-semibold">
          Password
          <input
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            type="password"
            name="password"
            autoComplete="current-password"
            placeholder="Your password"
            className={`${inputCls} mt-1`}
          />
        </label>
        <Turnstile onToken={setCaptchaToken} resetKey={captchaReset} />
        {error ? (
          <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
            {error}
          </p>
        ) : null}
        <PrimaryButton
          type="submit"
          className="w-full"
          disabled={busy || !email.trim() || !password || (TURNSTILE_SITE_KEY && !captchaToken)}
        >
          {busy ? "Signing in…" : "Sign in"}
        </PrimaryButton>
      </form>

      <GhostButton className="w-full" onClick={google} disabled={busy}>
        Continue with Google
      </GhostButton>

      <Link
        to="/forgot-password"
        state={{ email: email.trim() }}
        className="flex min-h-11 w-full items-center justify-center text-center text-sm font-semibold text-brown underline"
      >
        Forgot your password?
      </Link>

      <p className="text-center text-sm text-neutral-500">
        New to PulseMarket?{" "}
        <Link to="/verify" className="font-semibold text-brown underline">
          Join & verify
        </Link>
      </p>
    </div>
  );
}
