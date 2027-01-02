// Plans & Boost (Richard, 2026-12-13) — obvious buttons from
// Sell, Dashboard/My listings, Profile and each own listing.
// Free listings live 30 days and renew free. Boost is ₦500 for
// 7 days. Paid plans keep listings live for the whole plan and
// include 1 boost per month, plus posting help from the team.
// Payment is by hand into the PulseMarket account (manual
// Moniepoint bridge); the team activates after confirming it.
import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { PLANS, cancelOwnPlanRequest, currentPlan, fetchMyPlans, planBoostsLeft, requestPlan } from "../lib/plans";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";
import { useAuth } from "../lib/auth";
import { withTimeout } from "../lib/email";
import { fetchVerificationRowChecked } from "../lib/listings";

const fmtDate = (iso) =>
  iso ? new Date(iso).toLocaleDateString("en-NG", { day: "numeric", month: "short", year: "numeric" }) : "";

export default function Plans() {
  const { user } = useAuth();
  const [plans, setPlans] = useState([]);
  const [loading, setLoading] = useState(true);
  const [notOn, setNotOn] = useState(false);
  const [busy, setBusy] = useState(null);
  const [error, setError] = useState("");
  const [loadFailed, setLoadFailed] = useState(false);
  // 2027-01-02: a timed-out request may still land after the
  // auto-reload — Choose stays blocked until a later reload the
  // seller taps for succeeds and shows the true state.
  const [requestUncertain, setRequestUncertain] = useState(false);
  const [notice, setNotice] = useState("");
  const busyRef = useRef(false);
  // 2027-01-01: plans belong to verified sellers — an unverified
  // seller used to be able to request (and pay for) one.
  const [verif, setVerif] = useState({ uid: null, status: null });
  const verifStatus = user && verif.uid === user.id ? verif.status : null; // null=checking
  useEffect(() => {
    if (!user) return;
    let alive = true;
    Promise.race([fetchVerificationRowChecked(user.id),
      new Promise((_, rej) => setTimeout(() => rej(new Error("timeout")), 15000))])
      .then(({ row, failed }) => { if (alive) setVerif({ uid: user.id, status: failed ? "failed" : row?.status || "none" }); })
      .catch(() => { if (alive) setVerif({ uid: user.id, status: "failed" }); });
    return () => { alive = false; };
  }, [user]);
  const notVerified = Boolean(user) && verifStatus !== null && verifStatus !== "approved";

  async function reload(clearUncertain = false) {
    if (!user) { setLoading(false); return false; }
    try {
      const res = await Promise.race([fetchMyPlans(user.id),
        new Promise((_, rej) => setTimeout(() => rej(new Error("timeout")), 15000))]); // 2026-12-23 load ceiling
      setPlans(res.rows);
      setNotOn(res.notOn);
      // 2026-12-15: a failed load must keep Choose disabled (a
      // pending/active plan may exist server-side), and a good
      // reload clears the old error.
      if (res.error && !res.notOn) { setLoadFailed(true); setError("Could not load your plan — check your connection and refresh before choosing again."); return false; }
      setLoadFailed(false);
      if (clearUncertain) { setRequestUncertain(false); setError(""); }
      else if (!requestUncertain) setError("");
      return true;
    } catch {
      setLoadFailed(true);
      setError("Could not load your plan — check your connection and refresh before choosing again.");
      return false;
    } finally { setLoading(false); }
  }
  useEffect(() => { reload(); /* eslint-disable-next-line */ }, [user]);

  const active = currentPlan(plans);
  const pending = plans.find((p) => p.status === "pending_payment");
  const [nowMs] = useState(() => Date.now());
  const stacked = plans.find((p) => p.status === "active" && p.starts_at && new Date(p.starts_at).getTime() > nowMs); // 2026-12-30

  async function choose(plan) {
    if (!user) { setError("Sign in first — plans belong to your seller account."); return; }
    if (busyRef.current || loadFailed || requestUncertain || pending || stacked || notVerified || verifStatus === null) return; // 2026-12-30; 2027-01-01 stacked/unverified too
    // No-auto-renew terms stated before every purchase (2026-12-16).
    if (!window.confirm(
      `${plan.label} plan — ${formatMoney(plan.amount, "NGN")}, paid once by hand. ` +
      "It does NOT auto-renew and no card is charged: when it ends, it ends " +
      "unless you choose and pay again." +
      (active ? " Your current plan keeps running; this one starts after it ends." : "") +
      " Continue?"
    )) return;
    busyRef.current = true;
    setBusy(plan.months);
    setError(""); setNotice("");
    try {
      await withTimeout(requestPlan(plan.months)); // 2026-12-29: 15s ceiling
      setNotice(
        `Plan requested: ${plan.label} for ${formatMoney(plan.amount, "NGN")}. ` +
        "Pay into the PulseMarket account (ask support for the account details if you do not have them), " +
        "then the team confirms and switches your plan on."
      );
      await reload();
    } catch (err) {
      // On timeout the request may still have landed — reload so
      // the pending row shows and Choose stays blocked (2026-12-30).
      // 2027-01-02: that auto-reload does NOT unblock Choose (the
      // request can land after it) — only a later successful
      // refresh the seller taps for does.
      if (/timed out/i.test(err?.message || "")) { setRequestUncertain(true); await reload(); }
      setError(/timed out/i.test(err?.message || "")
        ? "That timed out — your plan request may still have gone through. Tap Refresh my plan below and check above before requesting again, so you do not request or pay twice."
        : err?.message || "Could not request that plan. Try again.");
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  }

  return (
    <div className="space-y-8">
      <div>
        <h1 className="text-2xl font-bold">Plans &amp; Boost</h1>
        <p className="mt-1 text-sm text-neutral-500">
          Free listings stay live for 30 days, then expire — renew free from
          My listings. A boost is ₦500 for 7 days at the top of the feed.
          Paid plans keep your listings live for the whole plan, include
          1 free boost every month, and the team helps you post.
        </p>
      </div>

      {notice ? <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">{notice}</p> : null}
      {error ? <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p> : null}
      {(requestUncertain || loadFailed) && user ? (
        <GhostButton disabled={busy !== null} onClick={() => reload(true)}>Refresh my plan</GhostButton>
      ) : null}
      {notOn ? (
        <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
          Plans are not switched on yet — the team is setting them up. Prices below are final.
        </p>
      ) : null}

      {loading && user ? (
        <p className="text-sm text-neutral-500">Loading your plan…</p>
      ) : active ? (
        <div className="rounded-2xl border border-brown bg-brown-soft p-4 text-sm text-brown-dark">
          <p className="font-bold">Your plan is active</p>
          <p className="mt-1">
            {active.plan_months === 12 ? "1 year" : `${active.plan_months} months`} plan ·
            ends {fmtDate(active.expires_at)} · {planBoostsLeft(active)} included boost
            {planBoostsLeft(active) === 1 ? "" : "s"} left.
          </p>
          <p className="mt-1">Use a boost from My listings — tap “Use plan boost” on any live item.</p>
        </div>
      ) : null}
      {!loading && stacked ? (
        <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
          Another plan is already paid and starts {fmtDate(stacked.starts_at)} — you do not need to buy again yet.
        </p>
      ) : null}
      {notVerified ? (
        <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
          {verifStatus === "failed"
            ? "Could not check your verification — check your connection and reload before choosing a plan."
            : verifStatus === "rejected"
              ? "Your verification was not approved. Submit it again first — plans open once the team approves you as a seller."
              : verifStatus === "none"
                ? "Verify as a seller first — plans open once the team approves your verification."
                : "Your verification is still waiting for team approval. Plans open once you are approved — please wait."}{" "}
          <Link to="/verify" className="font-semibold text-brown underline">Verification</Link>
        </p>
      ) : null}
      {!loading && pending ? (
        <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
          <p className="font-bold">Plan waiting for payment confirmation</p>
          <p className="mt-1 text-neutral-500">
            {pending.plan_months === 12 ? "1 year" : `${pending.plan_months} months`} ·{" "}
            {formatMoney(pending.amount, "NGN")}. Pay into the PulseMarket account;
            the team switches it on once the payment arrives.
          </p>
          <GhostButton className="mt-2" disabled={busy !== null} onClick={async () => {
            if (busyRef.current || !window.confirm("Cancel this plan request?")) return;
            busyRef.current = true; setBusy("cancel");
            try { await withTimeout(cancelOwnPlanRequest()); setNotice("Plan request cancelled."); await reload(); }
            catch (err) { if (/timed out/i.test(err?.message || "")) await reload(); setError(/timed out/i.test(err?.message || "")
              ? "That timed out — the cancellation may still have gone through. Refresh this page and check whether the request is still showing before cancelling again."
              : err?.message || "Could not cancel that plan request."); }
            finally { busyRef.current = false; setBusy(null); }
          }}>Cancel request</GhostButton>
        </div>
      ) : null}

      <div className="space-y-3">
        {PLANS.map((plan) => (
          <div key={plan.months}
            className={`flex items-center gap-3 rounded-2xl border p-4 ${plan.months === 6 ? "navy-fade shadow-[0_6px_20px_rgb(11_60_109/0.22)] dark:text-neutral-100" : "border-neutral-200 dark:border-neutral-800"}`}>
            <div className="flex-1">
              <p className="font-bold">
                {plan.label} — {formatMoney(plan.amount, "NGN")}
              </p>
              <p className="text-sm text-neutral-500">
                Listings live the whole {plan.label} · {plan.months} included boosts
                (1/month, ₦500 value each) · team posting help
              </p>
            </div>
            <PrimaryButton onClick={() => choose(plan)} busy={busy === plan.months} busyLabel="Requesting…" disabled={!user || busy !== null || !!pending || !!stacked || notVerified || verifStatus === null || loadFailed || requestUncertain || notOn || (loading && !!user)}>
              Choose
            </PrimaryButton>
          </div>
        ))}
      </div>

      <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
        <p className="font-bold">Boost one item — ₦500 · 7 days</p>
        <p className="mt-1 text-neutral-500">
          No plan needed. Open My listings and tap “Boost ₦500” on the item,
          pay into the PulseMarket account, and the team starts your boost
          once payment is confirmed. Boosted items show first for 7 full days
          with a Boosted label — buyers see yours before everyone else's.
        </p>
        <div className="mt-3 flex flex-wrap gap-2">
          <Link to="/dashboard"><PrimaryButton>My listings</PrimaryButton></Link>
          <Link to="/sell"><GhostButton>Sell an item</GhostButton></Link>
        </div>
      </div>

      <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
        <p className="font-bold">No auto-renew. No hidden charges.</p>
        <ul className="mt-1 list-disc space-y-1 pl-5 text-neutral-500">
          <li>Boosts and plans are one-off prepaid purchases. You pay by hand; the team switches it on after confirming payment.</li>
          <li>Nothing renews by itself and no card is ever charged. When a boost (7 days) or plan ends, it ends — buy again only if you want to.</li>
          <li>A plan bought while another is active starts after the current one ends; it does not replace or shorten it.</li>
          <li>If we fail to switch on a paid boost or plan, contact support and we will switch it on or refund that payment. A boost/plan already used is not refunded because an item did not sell.</li>
          <li>Free listings expire after 30 days and renew free. Full rules: <Link to="/terms" className="font-semibold text-brown underline">Terms of Use</Link>.</li>
        </ul>
      </div>

      {!user ? (
        <EmptyState title="Sign in first" body="Plans belong to your seller account."
          action={<Link to="/signin"><PrimaryButton>Sign in</PrimaryButton></Link>} />
      ) : null}
    </div>
  );
}
