import { useRef, useState } from "react";
import { Link } from "react-router-dom";
import { useAuth } from "../lib/auth";

// Profile renovation (Richard, 2026-12-13): grouped settings-style
// rows, generous spacing — no squeezed pill buttons.
const ICONS = {
  listings: "M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z",
  boost: "M4 20 20 4M9 4h11v11",
  wallet: "M3 7a2 2 0 0 1 2-2h13a1 1 0 0 1 1 1v2M3 7v10a2 2 0 0 0 2 2h15a1 1 0 0 0 1-1v-8a1 1 0 0 0-1-1H5a2 2 0 0 1-2-2ZM16.5 14h.01",
  bell: "M18 9a6 6 0 1 0-12 0c0 6-2.5 7-2.5 7h17S18 15 18 9ZM10 20a2.2 2.2 0 0 0 4 0",
  gear: "M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6ZM12 2v3M12 19v3M2 12h3M19 12h3M4.9 4.9l2.1 2.1M17 17l2.1 2.1M19.1 4.9 17 7M7 17l-2.1 2.1",
  gift: "M4 11h16v9H4zM12 11v9M4 7h16v4H4zM12 7a3 3 0 1 1 3-3c0 2-3 3-3 3ZM12 7a3 3 0 1 0-3-3c0 2 3 3 3 3Z",
  help: "M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18ZM9.5 9.5A2.5 2.5 0 1 1 12 12.5V14M12 17h.01",
  info: "M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18ZM12 11v6M12 7.5h.01",
};
function Icon({ d }) {
  return (
    <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor"
      strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"
      className="shrink-0 text-brown">
      <path d={d} />
    </svg>
  );
}
const rowCls =
  "flex min-h-14 w-full items-center gap-3 px-[18px] py-3 text-left text-[15px] font-medium";
function Row({ icon, label, to, onClick, last }) {
  const inner = (
    <>
      <Icon d={ICONS[icon]} />
      <span className="flex-1">{label}</span>
      <span aria-hidden="true" className="text-lg text-neutral-400">›</span>
    </>
  );
  const cls = `${rowCls} ${last ? "" : "border-b border-neutral-200 dark:border-neutral-800"}`;
  return to ? (
    <Link to={to} className={cls}>{inner}</Link>
  ) : (
    <button type="button" onClick={onClick} className={cls}>{inner}</button>
  );
}
function Group({ title, children }) {
  return (
    <section>
      <h2 className="mb-2 px-1 text-[13px] font-semibold uppercase tracking-wide text-neutral-500">
        {title}
      </h2>
      <div className="overflow-hidden rounded-[18px] border border-neutral-200 bg-neutral-50 dark:border-neutral-800 dark:bg-[#161616]">
        {children}
      </div>
    </section>
  );
}

export default function Profile({ user, verification }) {
  const { signOut } = useAuth();
  const [signingOut, setSigningOut] = useState(false);
  const signOutRef = useRef(false);
  const [signOutError, setSignOutError] = useState("");
  const [supportCopied, setSupportCopied] = useState(false);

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
  // Same as Settings/footer: tap copies the support email,
  // no clipboard → open a mail to support instead.
  async function handleSupport() {
    try {
      if (!navigator.clipboard?.writeText) throw new Error("no clipboard");
      await navigator.clipboard.writeText("pulsemarketsupport@gmail.com");
      setSupportCopied(true);
      setTimeout(() => setSupportCopied(false), 2000);
    } catch {
      window.location.href = "mailto:pulsemarketsupport@gmail.com";
    }
  }

  const approved = verification?.status === "approved";
  const detail =
    verification?.accountType === "ordinary"
      ? verification?.fullName || verification?.country
      : verification?.university;

  return (
    <div className="space-y-8 pb-24">
      <div className="pt-3 text-center">
        <div className="mx-auto flex h-[84px] w-[84px] items-center justify-center rounded-full bg-brown text-[34px] font-bold text-white">
          {(user?.email?.[0] || "P").toUpperCase()}
        </div>
        <p className="mt-3 break-all text-lg font-bold">{user?.email || "Guest"}</p>
        {detail ? <p className="mt-0.5 text-sm text-neutral-500">{detail}</p> : null}
        <p className="mt-2.5">
          <span className="inline-block rounded-full border border-brown bg-brown-soft px-3.5 py-1 text-[13px] font-semibold text-brown-dark dark:bg-[#2a1c0e] dark:text-[#e8b07d]">
            {approved
              ? `✓ ${verification?.accountType === "ordinary" ? "Verified seller" : "Verified student"}`
              : verification
                ? `Verification ${verification.status}`
                : "Not verified yet"}
          </span>
        </p>
        {!approved ? (
          <Link
            to="/verify"
            className="pressable mt-4 flex min-h-12 items-center justify-center rounded-[14px] bg-brown px-5 text-[15px] font-bold text-white shadow-[0_2px_10px_rgb(74_46_21/0.25)]"
          >
            Get verified
          </Link>
        ) : null}
      </div>

      <Group title="My shop">
        <Row icon="listings" label="Dashboard" to="/dashboard" />
        <Row icon="wallet" label="Wallet" to="/wallet" />
        <Row icon="boost" label="Plans & Boost" to="/plans" last />
      </Group>

      <Group title="Account">
        <Row icon="bell" label="Notifications" to="/notifications" />
        <Row icon="gear" label="Settings" to="/settings" />
        <Row icon="gift" label="Invite friends" to="/invite" last />
      </Group>

      <Group title="Grow">
        <div className="space-y-2 px-[18px] py-4 text-sm text-neutral-600 dark:text-neutral-300">
          <p><b className="text-neutral-900 dark:text-white">🎁 Referral boosts</b> — invite friends; boost credits land after their first sale, never cash. <Link to="/invite" className="font-bold text-brown-dark underline dark:text-brown-soft">Invite</Link></p>
          <p><b className="text-neutral-900 dark:text-white">🎓 Campus ambassador</b> — bring sellers, earn boost credits after real sales. Coming soon.</p>
          <p><b className="text-neutral-900 dark:text-white">📦 Bundle & save</b> — buy 2+ from one seller, one shipping. Coming soon.</p>
          <p><b className="text-neutral-900 dark:text-white">🔴 Friday live drop</b> — live on TikTok/Instagram, buy through the app. Live auctions later.</p>
          <p><b className="text-neutral-900 dark:text-white">🛡 Trust ladder</b> — Verified ✓ → Trusted (10 sales) → Top Seller (20 sales).</p>
        </div>
      </Group>

      <Group title="Help">
        <Row
          icon="help"
          label={supportCopied ? "Support email copied" : "Support"}
          onClick={handleSupport}
        />
        <Row icon="info" label="About, Terms & Privacy" to="/settings" last />
      </Group>

      {user ? (
        <div className="pt-1">
          <button
            type="button"
            onClick={handleSignOut}
            disabled={signingOut}
            className="flex min-h-14 w-full items-center rounded-[18px] border border-neutral-200 bg-neutral-50 px-[18px] text-[15px] font-semibold text-red-600 disabled:opacity-50 dark:border-neutral-800 dark:bg-[#161616] dark:text-red-400"
          >
            {signingOut ? "Signing out…" : "Sign out"}
          </button>
          {signOutError ? (
            <p className="mt-2 rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700 dark:bg-red-950 dark:text-red-300">
              {signOutError}
            </p>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}
