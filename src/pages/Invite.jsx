// Milestone 11 — Invite page (route /invite, added by the
// coordinator). Shows the signed-in student's invite code big, a copy
// button, a share message, and how many students joined with their
// code. The count is honest: 0 means nobody has joined with the code
// yet; when the count cannot be read (owner has not run
// supabase/milestone-11.sql yet) the page says so instead of showing
// a fake 0. Support: pulsemarketsupport@gmail.com.
import { useEffect, useState } from "react";
import { Link } from "react-router-dom";
import { useAuth } from "../lib/auth";
import { fetchReferralCount, getInviteCodeState } from "../lib/ratings";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";

export default function Invite() {
  const { user } = useAuth();
  const [code, setCode] = useState(null);
  const [count, setCount] = useState(null);
  // Morning deep check 2026-12-01 (m41): the referral count is a
  // separate read from the invite code — a failed count read used
  // to hide the code that had loaded fine.
  const [countFailed, setCountFailed] = useState(false);
  const [loading, setLoading] = useState(true);
  const [noVerification, setNoVerification] = useState(false);
  const [verifStatus, setVerifStatus] = useState(null);
  const [copied, setCopied] = useState(false);
  const [shared, setShared] = useState(false);
  const [error, setError] = useState("");
  const [copyError, setCopyError] = useState("");

  useEffect(() => {
    let alive = true;
    async function load() {
      if (!user) {
        setLoading(false);
        return;
      }
      try {
        const { code: inviteCode, status } = await getInviteCodeState(user.id);
        if (!alive) return;
        setVerifStatus(status);
        if (!inviteCode) {
          setNoVerification(true);
          setLoading(false);
          return;
        }
        setCode(inviteCode);
        // A late fetch heals the page: the timer below may have set
        // the error while this read was still in flight.
        setError("");
        // Morning deep check 2026-12-01 (m41): the count read fails
        // on its own — the code above still shows when it does.
        try {
          // 2027-01-02: the count read had no ceiling — a hung read
          // spun "Loading how many people joined…" for ever (the
          // page timer only set the code error, already hidden).
          const joined = await Promise.race([
            fetchReferralCount(inviteCode),
            new Promise((resolve) => setTimeout(() => resolve(null), 15000)),
          ]);
          if (!alive) return;
          // 2026-12-31: fetchReferralCount returns null on error
          // (never throws) — null used to spin "Loading…" forever.
          if (joined === null) setCountFailed(true);
          else { setCount(joined); setCountFailed(false); }
        } catch {
          if (!alive) return;
          setCountFailed(true);
        }
      } catch (err) {
        if (alive) setError(err?.message || "Could not load your invite code. Try again.");
      } finally {
        clearTimeout(loadTimer);
        if (alive) setLoading(false);
      }
    }
    // Night deep check 2026-12-04: ~15s ceiling — a hung fetch
    // used to sit on "Loading your invite code…" for ever. Cleared
    // when the read settles; a late fetch still heals the page
    // (the success path above clears the error).
    const loadTimer = setTimeout(() => {
      // No user: the load returned early without clearing the
      // timer (it never entered the try), so guard here instead of
      // showing a load error to a signed-out visit.
      if (alive && user) {
        setError((prev) => prev || "Could not load your invite code. Check your connection and try again.");
        setCountFailed(true); // 2027-01-02: count still unknown at the ceiling
        setLoading(false);
      }
    }, 15000);
    load();
    return () => {
      alive = false;
      clearTimeout(loadTimer);
    };
  }, [user]);

  if (loading) {
    return <p className="py-10 text-center text-sm text-neutral-500">Loading your invite code…</p>;
  }

  if (error && !code) { // night 2026-12-28: loaded code stays visible
    return (
      <EmptyState
        title="Could not load your invite code"
        body={error}
        action={
          <div className="flex flex-wrap justify-center gap-2">
            <GhostButton onClick={() => window.location.reload()}>Try again</GhostButton>
            <Link to="/dashboard">
              <GhostButton>Back to dashboard</GhostButton>
            </Link>
          </div>
        }
      />
    );
  }

  if (!user) {
    return (
      <EmptyState
        title="Sign in to invite students"
        body="Your invite code lives on your verified student account. Sign in first, then come back here."
        action={
          <Link to="/signin">
            <PrimaryButton>Sign in</PrimaryButton>
          </Link>
        }
      />
    );
  }

  if (noVerification || !code) {
    // A null code means either "no verification row yet" or "the
    // code could not be created just now" — the old page blamed
    // verification for both and offered no way back but /verify.
    return (
      <EmptyState
        title={verifStatus && verifStatus !== "rejected" ? "Your invite code is not ready yet" : "No invite code yet"}
        body={verifStatus === "rejected"
          ? "Your verification was not approved, so there is no invite code yet. Submit verification again with clear photos, and your code will show here once the team approves it."
          : verifStatus
            ? "Your verification is still waiting for team approval. Your invite code will show here as soon as you are approved — please wait for the team to check it."
            : "Your invite code is created with your student verification. Finish verification and your code will show here — or try loading it again if you are already verified."}
        action={
          <div className="flex flex-wrap justify-center gap-2">
            <Link to="/verify">
              <PrimaryButton>Verify as a student</PrimaryButton>
            </Link>
            <GhostButton onClick={() => window.location.reload()}>Try again</GhostButton>
          </div>
        }
      />
    );
  }

  const shareMessage = `Join PulseMarket with my invite code ${code} — verified people buy and sell safely: ${window.location.origin}/signup?invite=${encodeURIComponent(code)}`; // 2026-12-30 code rides the link

  async function copyCode() {
    setCopyError("");
    setCopied(false);
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(code);
      } else {
        const area = document.createElement("textarea");
        area.value = code;
        document.body.appendChild(area);
        try {
          area.select();
          if (!document.execCommand("copy")) throw new Error("copy failed");
        } finally {
          document.body.removeChild(area);
        }
      }
      setCopied(true);
    } catch {
      setCopyError("Could not copy — long-press the code to copy it by hand.");
    }
  }

  async function shareInvite() {
    setError("");
    setShared(false);
    if (navigator.share) {
      try {
        await navigator.share({ text: shareMessage });
        setShared(true);
      } catch {
        // The student closed the share sheet — not an error.
      }
      return;
    }
    await copyCode();
    setShared(false);
  }

  return (
    <div className="space-y-8">
      <div>
        <h1 className="text-2xl font-bold">Invite people</h1>
        <p className="mt-1 text-sm text-neutral-500">
          Share your invite code — every person who joins with it is
          counted here.
        </p>
      </div>

      <section className="rounded-2xl border border-neutral-200 bg-white p-5 text-center dark:border-neutral-800 dark:bg-[#0F172A]">
        <p className="text-sm text-neutral-500">Your invite code</p>
        <p className="mt-2 text-4xl font-bold tracking-widest text-brown">
          {code}
        </p>
        <div className="mt-4 flex flex-wrap justify-center gap-2">
          <PrimaryButton onClick={copyCode}>
            {copied ? "Copied ✓" : "Copy code"}
          </PrimaryButton>
          <GhostButton onClick={shareInvite}>
            {shared ? "Shared ✓" : "Share invite"}
          </GhostButton>
        </div>
        {copyError && (
          <p className="mx-auto mt-3 max-w-md rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">
            {copyError}
          </p>
        )}
      </section>

      <section className="rounded-2xl border border-neutral-200 bg-neutral-50 p-4 dark:border-neutral-800 dark:bg-neutral-950">
        <p className="text-sm font-bold">Share message</p>
        <p className="mt-1 text-sm text-neutral-600 dark:text-neutral-300">
          {shareMessage}
        </p>
      </section>

      <section className="rounded-2xl border border-neutral-200 bg-white p-4 dark:border-neutral-800 dark:bg-[#0F172A]">
        <p className="text-sm font-bold">Students who joined with your code</p>
        {countFailed ? (
          <p className="mt-1 text-sm text-neutral-500">
            Could not load how many people joined — your code above still works. Try loading the page again.
          </p>
        ) : count === null ? (
          <p className="mt-1 text-sm text-neutral-500">
Loading how many people joined…
          </p>
        ) : (
          <p className="mt-1 text-2xl font-bold">
            {count}{" "}
            <span className="text-base font-semibold text-neutral-500">
              {count === 1 ? "person" : "people"}
            </span>
          </p>
        )}
        {count === 0 && (
          <p className="mt-1 text-sm text-neutral-500">
            Nobody has joined with your code yet — share it with people
            you know.
          </p>
        )}
      </section>
    </div>
  );
}
