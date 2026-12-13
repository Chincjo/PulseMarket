import { useRef, useState } from "react";
import { Link } from "react-router-dom";
import { GhostButton, PrimaryButton } from "../components/ui";
import { useAuth } from "../lib/auth";

export default function Profile({ user, verification }) {
  const { signOut } = useAuth();
  // Morning deep check 2026-12-01 (m17): the sign-out button had no
  // busy guard — a double-tap fired sign-out twice.
  const [signingOut, setSigningOut] = useState(false);
  // Night deep check 2026-12-01: synchronous ref guard — the
  // `signingOut` state only disables the button after a re-render,
  // so two taps in the same tick both fired. Same pattern as
  // sendRef in ChatThread.
  const signOutRef = useRef(false);
  // Morning deep check 2026-12-05: a failed sign-out used to fail
  // silently — the button just stopped spinning and the student
  // stayed signed in with no message. Say so plainly.
  const [signOutError, setSignOutError] = useState("");

  async function handleSignOut() {
    if (signOutRef.current) return;
    signOutRef.current = true;
    setSigningOut(true);
    setSignOutError("");
    try {
      await signOut();
    } catch {
      setSignOutError("Could not sign out — check your connection and try again.");
    } finally {
      signOutRef.current = false;
      setSigningOut(false);
    }
  }
  return (
    <div className="space-y-4">
      <div className="flex items-center gap-3">
        <div className="flex h-14 w-14 items-center justify-center rounded-full bg-brown text-lg font-bold text-white">
          {(user?.email?.[0] || "P").toUpperCase()}
        </div>
        <div className="flex-1">
          <p className="font-bold">{user?.email || "Guest"}</p>
          <p className="text-sm text-neutral-500">
            {verification?.accountType === "ordinary"
              ? verification?.fullName || verification?.country || "Not verified yet"
              : verification?.university || "Not verified yet"}
            {verification ? ` · ${verification.status}` : ""}
          </p>
        </div>
        {/* The badge means APPROVED only — a student still under
            review or rejected used to see "Verified student" too,
            while the line below already showed their real status. */}
        {verification?.status === "approved" ? (
          <span className="rounded-full bg-brown-soft px-2.5 py-1 text-xs font-bold text-brown-dark">
            {verification?.accountType === "ordinary" ? "Verified seller" : "Verified student"}
          </span>
        ) : null}
      </div>

      <div className="flex gap-2">
        <Link to="/settings" className="flex-1">
          <GhostButton className="w-full">Settings</GhostButton>
        </Link>
        <Link to="/dashboard" className="flex-1">
          <GhostButton className="w-full">My listings</GhostButton>
        </Link>
        <Link to="/notifications" className="flex-1">
          <GhostButton className="w-full">Notifications</GhostButton>
        </Link>
        <Link to="/plans" className="flex-1">
          <GhostButton className="w-full">Plans &amp; Boost</GhostButton>
        </Link>
      </div>

      {!user ? (
        <div className="rounded-2xl border border-neutral-200 p-4 text-center dark:border-neutral-800">
          <p className="font-bold">Join PulseMarket</p>
          <p className="mt-1 text-sm text-neutral-500">
            Create an account and verify who you are to buy and sell.
          </p>
          <Link to="/verify" className="mt-3 inline-block">
            <PrimaryButton>Join — get verified</PrimaryButton>
          </Link>
        </div>
      ) : (
        <div className="space-y-2">
          <div className="flex justify-between rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            <span className="text-neutral-500">Email</span>
            <span className="font-semibold">{user.email}</span>
          </div>
          {verification ? (
            <>
              {verification.accountType === "ordinary" ? (
                <div className="flex justify-between rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
                  <span className="text-neutral-500">Country</span>
                  <span className="font-semibold">
                    {verification.country} • Currency: {verification.currency || "NGN"} • Locked
                  </span>
                </div>
              ) : (
                <div className="flex justify-between rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
                  <span className="text-neutral-500">University (locked)</span>
                  <span className="font-semibold">{verification.university}</span>
                </div>
              )}
              <div className="flex justify-between rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
                <span className="text-neutral-500">Invite code</span>
                <Link to="/invite" className="font-semibold text-brown underline">
                  {verification.inviteCode || "Get your invite code"}
                </Link>
              </div>
            </>
          ) : null}
          <button
            onClick={handleSignOut}
            disabled={signingOut}
            className="w-full rounded-full border border-neutral-300 px-4 py-2.5 text-sm font-semibold disabled:opacity-50 dark:border-neutral-700"
          >
            {signingOut ? "Signing out…" : "Sign out"}
          </button>
          {signOutError ? (
            <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">{signOutError}</p>
          ) : null}
        </div>
      )}
    </div>
  );
}
