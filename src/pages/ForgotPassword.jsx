// Forgot password — its own page (Richard, 2026-12-13): only the
// email space and a Continue button. The reset link returns to
// /signin, where SignIn's recovery mode sets the new password.
import { useRef, useState } from "react";
import { Link, useLocation } from "react-router-dom";
import { supabase } from "../lib/supabase";
import { EMAIL_RE, withTimeout } from "../lib/email";
import { PrimaryButton, inputCls } from "../components/ui";

export default function ForgotPassword() {
  const location = useLocation();
  const [email, setEmail] = useState(location.state?.email || "");
  const [error, setError] = useState("");
  const [sentTo, setSentTo] = useState("");
  const [busy, setBusy] = useState(false);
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

  async function submit(e) {
    e.preventDefault();
    if (busy || inFlightRef.current) return;
    setError("");
    const addr = currentEmail();
    if (!EMAIL_RE.test(addr)) {
      setError("Enter a valid email address.");
      return;
    }
    if (!supabase) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    inFlightRef.current = true;
    setBusy(true);
    try {
      const { error: resetError } = await withTimeout(
        supabase.auth.resetPasswordForEmail(addr, {
          redirectTo: `${window.location.origin}/signin`,
        })
      );
      if (resetError) throw resetError;
      setSentTo(addr);
    } catch (err) {
      const msg = err?.message || "";
      setError(
        /rate limit|too many/i.test(msg)
          ? "Too many tries — wait a few minutes, then try again."
          : /network|fetch failed|timed out/i.test(msg)
            ? "Could not reach the server. Check your connection and try again."
            : "Something went wrong. Please try again."
      );
    } finally {
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  return (
    <div className="mx-auto max-w-sm space-y-5 pt-10">
      <h1 className="text-2xl font-bold">Forgot your password?</h1>
      <p className="text-neutral-500">
        Type your email and press Continue. We will send you a link
        to set a new password.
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
            autoFocus
            placeholder="you@example.com"
            className={`${inputCls} mt-1`}
          />
        </label>
        {error ? (
          <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
            {error}
          </p>
        ) : null}
        {sentTo ? (
          <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-900 dark:text-neutral-300">
            Check your email — a password reset link is on its way to{" "}
            <strong>{sentTo}</strong>. If you do not see it in a few
            minutes, check your Spam folder, then press Continue again
            to resend.
          </p>
        ) : null}
        <PrimaryButton type="submit" className="w-full" disabled={busy}>
          {busy ? "Sending…" : sentTo ? "Send again" : "Continue"}
        </PrimaryButton>
      </form>

      <p className="text-center text-sm text-neutral-500">
        Remembered it?{" "}
        <Link
          to="/signin"
          className="inline-flex min-h-11 items-center font-semibold text-brown underline"
        >
          Back to sign in
        </Link>
      </p>
    </div>
  );
}
