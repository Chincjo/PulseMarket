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
import { PLANS, fetchMyPlans, planBoostsLeft, requestPlan } from "../lib/plans";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";
import { useAuth } from "../lib/auth";

const fmtDate = (iso) =>
  iso ? new Date(iso).toLocaleDateString("en-NG", { day: "numeric", month: "short", year: "numeric" }) : "";

export default function Plans() {
  const { user } = useAuth();
  const [plans, setPlans] = useState([]);
  const [loading, setLoading] = useState(true);
  const [notOn, setNotOn] = useState(false);
  const [busy, setBusy] = useState(null);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const busyRef = useRef(false);

  async function reload() {
    if (!user) return;
    const res = await fetchMyPlans(user.id);
    setPlans(res.rows);
    setNotOn(res.notOn);
    setLoading(false);
  }
  useEffect(() => { reload(); /* eslint-disable-next-line */ }, [user]);

  const active = plans.find((p) => p.status === "active" && new Date(p.expires_at) > new Date());
  const pending = plans.find((p) => p.status === "pending_payment");

  async function choose(plan) {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy(plan.months);
    setError(""); setNotice("");
    try {
      await requestPlan(plan.months);
      setNotice(
        `Plan requested: ${plan.label} for ${formatMoney(plan.amount, "NGN")}. ` +
        "Pay into the PulseMarket account (ask support for the account details if you do not have them), " +
        "then the team confirms and switches your plan on."
      );
      await reload();
    } catch (err) {
      setError(err?.message || "Could not request that plan. Try again.");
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
      ) : pending ? (
        <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
          <p className="font-bold">Plan waiting for payment confirmation</p>
          <p className="mt-1 text-neutral-500">
            {pending.plan_months === 12 ? "1 year" : `${pending.plan_months} months`} ·{" "}
            {formatMoney(pending.amount, "NGN")}. Pay into the PulseMarket account;
            the team switches it on once the payment arrives.
          </p>
        </div>
      ) : null}

      <div className="space-y-3">
        {PLANS.map((plan) => (
          <div key={plan.months}
            className={`flex items-center gap-3 rounded-2xl border p-4 ${plan.months === 6 ? "brown-fade border-brown shadow-[0_6px_20px_rgb(74_46_21/0.22)] dark:text-neutral-100" : "border-neutral-200 dark:border-neutral-800"}`}>
            <div className="flex-1">
              <p className="font-bold">
                {plan.label} — {formatMoney(plan.amount, "NGN")}
                {plan.months === 6 ? <span className="ml-2 rounded-full bg-brown px-2 py-0.5 text-xs font-bold text-white">Most popular</span> : null}
              </p>
              <p className="text-sm text-neutral-500">
                Listings live the whole {plan.label} · {plan.months} included boosts
                (1/month, ₦500 value each) · team posting help
              </p>
            </div>
            <PrimaryButton onClick={() => choose(plan)} busy={busy === plan.months} busyLabel="Requesting…" disabled={busy !== null || !!pending}>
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

      {!user ? (
        <EmptyState title="Sign in first" body="Plans belong to your seller account."
          action={<Link to="/signin"><PrimaryButton>Sign in</PrimaryButton></Link>} />
      ) : null}
    </div>
  );
}
