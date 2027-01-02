import { moneyJourney } from "../lib/moneyJourney";
import { formatMoney } from "../lib/fees";

const fmt = (t) => {
  const d = t && new Date(t);
  return d && !Number.isNaN(d.getTime()) ? d.toLocaleString("en-NG", { day: "numeric", month: "short", hour: "numeric", minute: "2-digit" }) : null;
};

// MIX A+B+C: clean solid bg, bento hero,
// animated rail, icon steps, floating current step. CSS only,
// weak-phone safe, reduced-motion / Low-Data go fully static.
// Display only — never moves money, never settles a dispute.
const ICONS = {
  held: <path d="M12 3l7 3v5c0 4.6-3 7.7-7 9-4-1.3-7-4.4-7-9V6l7-3z" />,
  drop: <path d="M12 3l8 4.5v9L12 21l-8-4.5v-9L12 3zm0 0v9m0 0l8-4.5M12 12L4 7.5" />,
  moving: <path d="M4 19c5 0 3-6 8-6s3-6 8-6M4 19a2 2 0 1 0 0 .01M20 7a2 2 0 1 0 0 .01" />,
  confirm: <path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12zm9.5 2.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5z" />,
  paid: <path d="M3 7.5A2.5 2.5 0 0 1 5.5 5H19a1 1 0 0 1 1 1v11a1 1 0 0 1-1 1H5.5A2.5 2.5 0 0 1 3 15.5v-8zm13.5 6h.01M3 9h17" />,
  meet: <path d="M12 21s-6.5-5.3-6.5-10A6.5 6.5 0 0 1 12 4.5 6.5 6.5 0 0 1 18.5 11C18.5 15.7 12 21 12 21zm0-8.5a2 2 0 1 0 0-4 2 2 0 0 0 0 4z" />,
  inspect: <path d="M10.5 4a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13zm5 11.5L21 21" />,
  pay: <path d="M3 7a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7zm9 8.5a3.5 3.5 0 1 0 0-7 3.5 3.5 0 0 0 0 7z" />,
};
const Icon = ({ k }) => (
  <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">{ICONS[k] || ICONS.held}</svg>
);

function Shell({ children }) {
  return (
    <section aria-label="Money Journey" className="mj">
      {children}
    </section>
  );
}

export default function MoneyJourney({ order, role = "buyer", error = "", disputeOutcome = null }) {
  if (error) return (
    <Shell>
      <div className="mj-glass mj-head"><h2>Money Journey</h2></div>
      <p role="alert" className="mj-alert">{error}</p>
    </Shell>
  );
  if (!order) return (
    <Shell>
      <div className="mj-glass mj-head"><h2>Money Journey</h2></div>
      <p className="mj-empty">No order yet. When you buy or sell, every money step will show here.</p>
    </Shell>
  );

  const j = moneyJourney(order, role, disputeOutcome);
  const total = j.steps.length;
  const done = j.steps.filter((s) => s.state === "done").length;
  const pct = total ? Math.round((done / total) * 100) : 0; // done/total, so step 3 of 5 = 40%
  const cur = j.steps[j.current];
  const R = 26, C = 2 * Math.PI * R;

  return (
    <Shell>
      <div className="mj-glass mj-head">
        <h2>Money Journey</h2>
        <span className="mj-mode">{j.mode}</span>
      </div>

      <div className="mj-bento">
        <div className="mj-hero">
          <p className="mj-kicker">{j.ended ? "Journey ended" : cur ? `Now · step ${j.current + 1} of ${total}` : "Journey complete"}</p>
          <p className="mj-hero-title">{j.ended ? j.action : cur ? cur.label : j.action} // 2026-12-31 cash complete is not "Seller paid"</p>
          <p className="mj-hero-note">{j.ended ? "No money is moving on this order." : cur ? cur.note : "Every step is done."}</p>
        </div>
        <div className="mj-ring-tile" role="img" aria-label={`Journey progress ${pct} percent, ${done} of ${total} steps done`}>
          <svg viewBox="0 0 64 64" className="mj-ring" aria-hidden="true">
            <defs><linearGradient id="mj-grad" x1="0" y1="0" x2="1" y2="1">
              <stop offset="0%" stopColor="#0B3C6D" /><stop offset="100%" stopColor="#FF6B4A" />
            </linearGradient></defs>
            <circle cx="32" cy="32" r={R} className="mj-ring-bg" />
            <circle cx="32" cy="32" r={R} className="mj-ring-fill" stroke="url(#mj-grad)"
              strokeDasharray={C} strokeDashoffset={C - (C * pct) / 100} />
          </svg>
          <strong>{pct}%</strong><span>{done}/{total} done</span>
        </div>
      </div>

      {j.money && (
        <div className="mj-glass" aria-label="Order money timeline">
          <p className="mj-kicker">Order money timeline</p>
          {/* Night 2026-12-31: wording follows the real money state —
              reserved is not "buyer paid", released/ended has
              nothing locked. */}<p className="mj-hero-note">{j.money.state === "not_paid"
              ? `Buyer will pay ${formatMoney(j.money.buyerPaid, j.money.currency)} in total (PulseMarket fee ${formatMoney(j.money.serviceFee, j.money.currency)}, shipping ${formatMoney(j.money.shipping, j.money.currency)}). Nothing is held yet.`
              : j.money.state === "awaiting_confirmation"
              ? `Buyer says they paid ${formatMoney(j.money.buyerPaid, j.money.currency)} in total — awaiting team confirmation. Nothing is held until the team confirms it arrived.`
              : j.money.state === "released"
              ? `Buyer paid ${formatMoney(j.money.buyerPaid, j.money.currency)} in total. Held money has been released to the seller's available balance; withdrawal needs team approval.`
              : j.money.state === "ended"
              ? `This order ended. Buyer total was ${formatMoney(j.money.buyerPaid, j.money.currency)}; no money is locked as seller pending on it.`
              : `Buyer paid ${formatMoney(j.money.buyerPaid, j.money.currency)} → PulseMarket fee separated ${formatMoney(j.money.serviceFee, j.money.currency)} → shipping separated ${formatMoney(j.money.shipping, j.money.currency)} → seller pending balance ${formatMoney(j.money.sellerPending, j.money.currency)} (locked until buyer confirms or 48 hours pass with no dispute) → available balance → withdrawal after team approval.`}</p>
        </div>
      )}
      {j.pauseNote && <p role="status" className="mj-pause">{j.pauseNote}</p>}

      <ol className="mj-steps" style={{ "--mj-fill": `${total > 1 ? (Math.min(Math.max(j.current, 0), total - 1) / (total - 1)) * 100 : 100}%` }}>
        <span className="mj-rail" aria-hidden="true"><i className="mj-rail-fill" /><b className="mj-pulse-dot" /></span>
        {j.steps.map((s, i) => (
          <li key={s.key} aria-current={s.state === "current" ? "step" : undefined}
            className={`mj-step is-${s.state}`} style={{ "--mj-i": i }}>
            <span className="mj-orb" aria-hidden="true">
              <Icon k={s.key} />
              {s.state === "done" && <em>✓</em>}
            </span>
            <div className="mj-step-card">
              <p className="mj-step-title">{s.label}{s.state === "current" && <span className="sr-only"> (current step)</span>}</p>
              <p className="mj-step-note">{s.note}</p>
              {fmt(s.time) && <p className="mj-step-time">{fmt(s.time)}</p>}
            </div>
            <span className="mj-state" aria-hidden="true">{s.state === "done" ? "Done" : s.state === "current" ? "Now" : "Next"}</span>
          </li>
        ))}
      </ol>

      <div className="mj-glass mj-action" role="status">
        <span className="mj-action-orb" aria-hidden="true"><Icon k={cur?.key || "paid"} /></span>
        <div>
          <p className="mj-action-title">Who acts next</p>
          <p className="mj-action-text">{j.action}</p>
          {j.autoReleaseNote && <p className="mj-action-note">{j.autoReleaseNote}</p>}
        </div>
      </div>
    </Shell>
  );
}
