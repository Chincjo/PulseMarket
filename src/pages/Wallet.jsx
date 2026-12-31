// Wallet — bank-style design (Richard, 2026-12-13, design 2).
// Balances come only from real money movements, per currency.
// Withdrawals are paid manually by the PulseMarket team — asking
// for one moves nothing; money leaves only when the team pays.
import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { fetchLedgerChecked, getBalancesChecked } from "../lib/wallet";
import { OWNER_EMAIL } from "../lib/payments";
import { useAuth } from "../lib/auth";
import { GhostButton } from "../components/ui";

const KIND_LABELS = {
  hold: "Payment on hold",
  release: "Sale released",
  refund: "Refund",
  shipping_advance: "Shipping money released",
  partial_release: "Part released to you",
  withdrawal: "Withdrawal",
  debt: "Debt",
  repayment: "Repayment",
};
const ICONS = {
  lock: "M7 11V8a5 5 0 0 1 10 0v3M5 11h14v10H5zM12 15v2",
  coming: "M4 20 20 4M9 4h11v11",
  check: "M4 12.5 9.5 18 20 6.5",
};
function RowIcon({ d }) {
  return (
    <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor"
      strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"
      className="shrink-0 text-brown">
      <path d={d} />
    </svg>
  );
}
const cardCls =
  "overflow-hidden rounded-[18px] border border-neutral-200 bg-neutral-50 dark:border-neutral-800 dark:bg-[#13263F]";
function BalanceRow({ icon, label, sub, amount, last }) {
  return (
    <div className={`flex min-h-14 items-center gap-3 px-[18px] py-3 ${last ? "" : "border-b border-neutral-200 dark:border-neutral-800"}`}>
      <RowIcon d={ICONS[icon]} />
      <span className="flex-1">
        <span className="block text-[15px] font-medium">{label}</span>
        <span className="block text-xs text-neutral-500">{sub}</span>
      </span>
      <span className="text-[15px] font-bold">{amount}</span>
    </div>
  );
}

function withTimeout(promise, ms = 15000) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out")), ms);
  });
  return Promise.race([promise.finally(() => { if (timer) clearTimeout(timer); }), timeout]);
}

export default function Wallet() {
  const { user } = useAuth();
  // Night deep check 2026-11-29: balances are PER CURRENCY — the
  // old shape ({ held, available }) added dollars to naira and
  // labelled everything ₦. getBalancesChecked returns
  // { byCurrency: { NGN: { held, available }, USD: {...} } }.
  const [balances, setBalances] = useState({ byCurrency: {} });
  const [ledger, setLedger] = useState([]);
  const [ledgerHasMore, setLedgerHasMore] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loading, setLoading] = useState(true);
  // Morning deep check 2026-11-28: a failed wallet read used to
  // look exactly like an empty wallet — ₦0 held, ₦0 available, no
  // error — so a funded seller could think they had nothing. The
  // checked reads below tell a failure apart from an empty wallet.
  // Morning deep check 2026-12-01 (m25): the balances and the
  // ledger are two separate reads — a failed ledger read used to
  // paint the banner as if the balances were wrong too ("the wallet
  // is showing ₦0 instead of your real balance") when the balances
  // were real. Track the failures separately and word the banner
  // per case.
  const [balanceFailed, setBalanceFailed] = useState(false);
  const [ledgerFailed, setLedgerFailed] = useState(false);
  const loadFailed = balanceFailed || ledgerFailed;
  // Bumped by the retry button so the load effect runs again.
  const [reloadKey, setReloadKey] = useState(0);
  const [showWithdraw, setShowWithdraw] = useState(false);
  const [copied, setCopied] = useState("");
  const loadGenRef = useRef(0); // stale load-more guard (user switch)

  useEffect(() => {
    loadGenRef.current += 1;
    let cancelled = false;
    if (!user) {
      // Night deep check 2026-12-25: clear the previous account's
      // money on sign-out/switch — it used to stay on screen.
      setBalances({ byCurrency: {} }); setLedger([]); setShowWithdraw(false);
      setBalanceFailed(false); setLedgerFailed(false);
      setLoading(false);
      return;
    }
    setLoading(true);
    setBalanceFailed(false);
    setLedgerFailed(false);
    // Night deep check 2026-12-04: ~15s ceiling (ChatThread's
    // pattern) — a hung fetch used to sit on "Loading wallet…" for
    // ever with no retry. Cleared when the reads settle; a late
    // fetch still heals the page (the .then below sets the flags
    // from the results).
    const loadTimer = setTimeout(() => {
      if (!cancelled) {
        setBalanceFailed(true);
        setLedgerFailed(true);
        setLoading(false);
      }
    }, 15000);
    Promise.all([getBalancesChecked(user.id), fetchLedgerChecked(user.id)])
      .then(([b, l]) => {
        if (cancelled) return;
        clearTimeout(loadTimer);
        setBalances(b.balances);
        setLedger(l.rows);
        setLedgerHasMore(l.rows.hasMore === true);
        // Either read failing means the numbers on screen cannot be
        // trusted — say so instead of showing ₦0.
        setBalanceFailed(b.failed);
        setLedgerFailed(l.failed);
        setLoading(false);
      })
      .catch(() => {
        if (!cancelled) {
          clearTimeout(loadTimer);
          setBalanceFailed(true);
          setLedgerFailed(true);
          setLoading(false);
        }
      });
    return () => {
      cancelled = true;
      clearTimeout(loadTimer);
    };
  }, [user, reloadKey]);

  const byCurrency = balances.byCurrency || {};
  // NGN first, then the rest alphabetically.
  const currencies = Object.keys(byCurrency).sort((a, b) =>
    a === "NGN" ? -1 : b === "NGN" ? 1 : a.localeCompare(b)
  );
  const hasAnyAvailable = currencies.some((c) => (byCurrency[c]?.available || 0) > 0);

  // Next page of the ledger, from the last row's created_at.
  async function loadMoreLedger() {
    if (!user || loadingMore || !ledgerHasMore || ledger.length === 0) return;
    const uid = user.id; const gen = loadGenRef.current;
    const stale = () => gen !== loadGenRef.current;
    setLoadingMore(true);
    try {
      const { rows, failed } = await withTimeout(fetchLedgerChecked(uid, {
        before: { created_at: ledger[ledger.length - 1].createdAt, id: ledger[ledger.length - 1].id },
      }));
      if (stale()) return;
      if (failed) {
        setLedgerFailed(true);
        return;
      }
      // The cursor is `<=` (see lib/wallet.js), so the last row of
      // the previous page comes back again — dedupe by id.
      const seen = new Set(ledger.map((r) => r.id));
      const fresh = (rows || []).filter((r) => !seen.has(r.id));
      setLedger((prev) => {
        const s = new Set(prev.map((r) => r.id));
        return [...prev, ...(rows || []).filter((r) => !s.has(r.id))];
      });
      // Morning deep check 2026-12-22: timestamp-only cursor —
      // a page adding 0 new rows would loop Load More forever.
      setLedgerHasMore(rows.hasMore === true && fresh.length > 0);
    } catch {
      // Night deep check 2026-11-30: a failed page read used to
      // throw an unhandled rejection from this button handler.
      if (!stale()) setLedgerFailed(true);
    } finally {
      // Always clear for the current mount (stale rows discarded
      // above) — a stale page must not leave Load More stuck.
      setLoadingMore(false);
    }
  }

  function copyEmail() {
    if (navigator.clipboard?.writeText) {
      navigator.clipboard
        .writeText(OWNER_EMAIL)
        .then(() => setCopied("Email copied."))
        .catch(() => setCopied("Copy failed — the email is " + OWNER_EMAIL));
    } else {
      setCopied("Copy failed — the email is " + OWNER_EMAIL);
    }
  }

  // No movements yet still shows the bank-style ₦0 screen.
  const shownCurrencies = currencies.length ? currencies : ["NGN"];

  return (
    <div className="space-y-8 pb-24">
      <h1 className="text-2xl font-bold">Wallet</h1>

      {loadFailed && (
        <div className="rounded-2xl border border-red-300 bg-red-50 p-4 dark:border-red-900 dark:bg-red-950">
          <p className="text-sm font-semibold">
            {ledgerFailed && !balanceFailed
              ? "Could not load your money history — the balances below are fine."
              : "Could not load your wallet — the numbers below may be wrong."}
          </p>
          <p className="mt-1 text-sm text-neutral-600 dark:text-neutral-300">
            {ledgerFailed && !balanceFailed
              ? "Your money is safe — only the list of money in / out failed to load, so it may be missing entries. "
              : "Your money is safe — the read itself failed, so the wallet is showing ₦0 instead of your real balance. "}
            <button type="button" className="font-semibold text-brown underline" onClick={() => setReloadKey((k) => k + 1)}>
              Try again
            </button>
          </p>
        </div>
      )}

      {/* While loading, never flash ₦0 — it reads as "money gone". */}
      {loading ? (
        <p className="py-10 text-center text-sm text-neutral-500">Loading wallet…</p>
      ) : (
        shownCurrencies.map((cur) => {
          const b = byCurrency[cur] || { held: 0, available: 0 };
          const available = b.available || 0;
          const held = b.held || 0;
          return (
            <section key={cur} className="space-y-6">
              {currencies.length > 1 && (
                <h2 className="text-sm font-semibold uppercase tracking-wide text-neutral-500">
                  {cur}
                </h2>
              )}
              <div className="fx-float pt-2 text-center">
                <p className="text-sm text-neutral-500">Available money</p>
                <p className="mt-1 text-5xl font-extrabold tracking-tight">
                  {formatMoney(available, cur)}
                </p>
                <button
                  type="button"
                  disabled={available <= 0 || balanceFailed}
                  onClick={() => setShowWithdraw(true)}
                  className="pressable mt-5 inline-flex min-h-12 items-center justify-center rounded-full bg-brown px-10 text-[15px] font-bold text-white shadow-[0_2px_10px_rgb(11_60_109/0.25)] disabled:cursor-not-allowed disabled:bg-neutral-200 disabled:text-neutral-500 disabled:shadow-none dark:disabled:bg-neutral-800"
                >
                  Withdraw
                </button>
                {available <= 0 && !balanceFailed && (
                  <p className="mt-3 text-xs text-neutral-500">
                    Withdraw opens once you have available money.
                  </p>
                )}
              </div>

              <div className={cardCls}>
                <BalanceRow icon="lock" label="On hold"
                  sub="Buyer money held, including fees — not all of it comes to you"
                  amount={formatMoney(held, cur)} />
                <BalanceRow icon="coming" label="Held + released"
                  sub="The held part includes buyer fees, so this is not your full payout"
                  amount={formatMoney(held + available, cur)} />
                <BalanceRow icon="check" label="Released to you"
                  sub="Ready to withdraw"
                  amount={formatMoney(available, cur)} last />
              </div>
            </section>
          );
        })
      )}

      {showWithdraw && hasAnyAvailable && (
        <div className="rounded-[18px] border border-brown bg-brown-soft p-5 dark:bg-[#13263F]">
          <h2 className="text-lg font-bold">Request a withdrawal</h2>
          {currencies
            .filter((c) => (byCurrency[c]?.available || 0) > 0)
            .map((cur) => (
              <p key={cur} className="mt-1 text-sm">
                Available in {cur}: <strong>{formatMoney(byCurrency[cur].available, cur)}</strong>
              </p>
            ))}
          <p className="mt-2 text-sm leading-relaxed">
            Withdrawals are paid manually by the PulseMarket team. Email{" "}
            <span className="font-semibold underline">{OWNER_EMAIL}</span> with the
            amount(s) above and your bank details (bank, account number, account
            name). Asking for a withdrawal does not move any money — it only
            leaves your wallet when the team actually pays you.
          </p>
          <div className="mt-4 flex flex-wrap gap-2">
            <GhostButton onClick={copyEmail}>Copy support email</GhostButton>
            <GhostButton onClick={() => setShowWithdraw(false)}>Close</GhostButton>
          </div>
          {copied && <p className="mt-2 text-sm text-neutral-500">{copied}</p>}
        </div>
      )}


      <section>
        <h2 className="mb-3 text-lg font-bold">Money in / out</h2>
        {loading ? (
          <p className="text-sm text-neutral-500">Loading wallet…</p>
        ) : ledger.length === 0 ? (
          <div className={`${cardCls} px-5 py-8 text-center`}>
            <p className="text-base font-semibold">No money movement yet</p>
            <p className="mt-1 text-sm text-neutral-500">
              When you buy or sell, every payment, release and refund will
              show here.
            </p>
          </div>
        ) : (
          <>
            <div className={cardCls}>
              {ledger.map((entry, i) => (
                <div
                  key={entry.id}
                  className={`flex min-h-14 items-center gap-3 px-[18px] py-3 ${i === ledger.length - 1 ? "" : "border-b border-neutral-200 dark:border-neutral-800"}`}
                >
                  <span className="min-w-0 flex-1">
                    <span className="block truncate text-[15px] font-semibold">
                      {KIND_LABELS[entry.kind] || entry.kind}
                    </span>
                    <span className="block text-xs text-neutral-500">
                      {new Date(entry.createdAt).toLocaleDateString("en-NG", {
                        day: "numeric", month: "short", year: "numeric",
                      })}
                      {entry.orderCode ? (
                        <>
                          {" · "}
                          <Link to={`/order/${entry.orderId}`} className="font-semibold text-brown">
                            {entry.orderCode}
                          </Link>
                        </>
                      ) : null}
                      {" · "}
                      {entry.bucket === "held" ? "On hold" : entry.bucket === "settled" ? "Settled (debt repaid)" : "Available"} // 2026-12-31 settled repayment is not spendable
                      {entry.note ? ` · ${entry.note}` : ""}
                    </span>
                  </span>
                  <span className={`shrink-0 text-[15px] font-bold ${entry.amount < 0 ? "text-neutral-500" : "text-brown-dark dark:text-[#FFB59F]"}`}>
                    {entry.amount < 0 ? "−" : "+"}
                    {formatMoney(Math.abs(entry.amount), entry.currency || "NGN")}
                  </span>
                </div>
              ))}
            </div>
            <p className="mt-3 text-center text-xs text-neutral-500">
              Showing {ledger.length} {ledger.length === 1 ? "entry" : "entries"}
              {ledgerHasMore ? " — older ones are below." : "."}
            </p>
            {ledgerHasMore && (
              <GhostButton className="mt-3 w-full py-3" disabled={loadingMore} onClick={loadMoreLedger}>
                {loadingMore ? "Loading…" : "Load more"}
              </GhostButton>
            )}
          </>
        )}
      </section>
    </div>
  );
}
