// Milestone 6 — Wallet (rewrite). Balances come only from the ledger:
// getBalancesChecked() sums wallet_ledger by bucket, so nothing here is a stored
// or demo number. Withdrawals are paid manually by the PulseMarket team —
// asking for one changes nothing in the ledger; money leaves only when
// the team actually pays.
import { useEffect, useState } from "react";
import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { fetchLedgerChecked, getBalancesChecked } from "../lib/wallet";
import { OWNER_EMAIL } from "../lib/payments";
import { useAuth } from "../lib/auth";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";

const KIND_LABELS = {
  hold: "Held",
  release: "Released",
  refund: "Refund",
  shipping_advance: "Shipping advance",
  partial_release: "Partial release",
  withdrawal: "Withdrawal",
  debt: "Debt",
  repayment: "Repayment",
};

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

  useEffect(() => {
    let cancelled = false;
    if (!user) {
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
    setLoadingMore(true);
    try {
      const { rows, failed } = await fetchLedgerChecked(user.id, {
        before: ledger[ledger.length - 1].createdAt,
      });
      if (failed) {
        setLedgerFailed(true);
        return;
      }
      // The cursor is `<=` (see lib/wallet.js), so the last row of
      // the previous page comes back again — dedupe by id.
      setLedger((prev) => {
        const seen = new Set(prev.map((r) => r.id));
        return [...prev, ...(rows || []).filter((r) => !seen.has(r.id))];
      });
      setLedgerHasMore(rows.hasMore === true);
    } catch {
      // Night deep check 2026-11-30: a failed page read used to
      // throw an unhandled rejection from this button handler.
      setLedgerFailed(true);
    } finally {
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

  return (
    <div className="space-y-5">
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

      {/* Morning deep check 2026-11-30: while the wallet is still
          loading, show a loading line — the old code flashed a big
          ₦0 total first, which reads as "your money is gone". The
          ₦0 empty state below only shows once the read has settled. */}
      {loading ? (
        <p className="text-sm text-neutral-500">Loading wallet…</p>
      ) : currencies.length === 0 ? (
        <div className="rounded-2xl border border-neutral-200 p-4 text-center dark:border-neutral-800">
          <p className="text-3xl font-bold">{formatMoney(0, "NGN")}</p>
          <p className="text-xs text-neutral-500">Total balance</p>
        </div>
      ) : (
        currencies.map((cur) => {
          const b = byCurrency[cur] || { held: 0, available: 0 };
          const total = (b.held || 0) + (b.available || 0);
          return (
            <div key={cur} className="space-y-2">
              <div className="rounded-2xl border border-neutral-200 p-4 text-center dark:border-neutral-800">
                <p className="text-3xl font-bold">{formatMoney(total, cur)}</p>
                <p className="text-xs text-neutral-500">
                  Total balance{currencies.length > 1 ? ` (${cur})` : ""}
                </p>
              </div>
              <div className="grid grid-cols-2 gap-2 text-center">
                <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
                  <p className="text-xl font-bold">{formatMoney(b.available, cur)}</p>
                  <p className="text-xs text-neutral-500">Available</p>
                </div>
                <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
                  <p className="text-xl font-bold">{formatMoney(b.held, cur)}</p>
                  <p className="text-xs text-neutral-500">In hold</p>
                </div>
              </div>
            </div>
          );
        })
      )}
      <p className="text-xs text-neutral-500">
        “In hold” is money from orders waiting for the buyer to confirm delivery.
        “Available” is money released to you. Balances are added up from the
        ledger below — never stored — and each currency is kept separate.
      </p>

      <PrimaryButton
        className="w-full py-3"
        disabled={!hasAnyAvailable}
        onClick={() => setShowWithdraw(true)}
      >
        Withdraw
      </PrimaryButton>
      {/* Night deep check 2026-12-03: when the wallet read itself
          failed, the seller may well have available money — the
          note claimed they had none. Hide it until the wallet loads. */}
      {!hasAnyAvailable && !balanceFailed && (
        <p className="text-center text-xs text-neutral-500">
          Withdraw opens once you have available money.
        </p>
      )}

      {showWithdraw && (
        <div className="rounded-2xl border border-brown bg-brown-soft p-4">
          <h2 className="text-lg font-bold">Request a withdrawal</h2>
          {currencies
            .filter((c) => (byCurrency[c]?.available || 0) > 0)
            .map((cur) => (
              <p key={cur} className="mt-1 text-sm">
                Available in {cur}: <strong>{formatMoney(byCurrency[cur].available, cur)}</strong>
              </p>
            ))}
          <p className="mt-1 text-sm">
            Withdrawals are paid manually by the PulseMarket team. Email{" "}
            <span className="font-semibold underline">{OWNER_EMAIL}</span> with the
            amount(s) above and your bank details (bank,
            account number, account name). Asking for a withdrawal does not move any
            money — it only leaves your wallet when the team actually pays you.
          </p>
          <div className="mt-3 flex gap-2">
            <GhostButton onClick={copyEmail}>Copy support email</GhostButton>
            <GhostButton onClick={() => setShowWithdraw(false)}>Close</GhostButton>
          </div>
          {copied && <p className="mt-2 text-sm text-neutral-500">{copied}</p>}
        </div>
      )}

      <h2 className="text-lg font-bold">Money in / out</h2>
      {loading ? (
        <p className="text-sm text-neutral-500">Loading wallet…</p>
      ) : ledger.length === 0 ? (
        <EmptyState
          title="No money movement yet"
          body="Held payments, releases and refunds will show here, computed from the ledger — never from a stored balance."
        />
      ) : (
        <>
          <p className="text-sm text-neutral-500">
            Showing the first {ledger.length} {ledger.length === 1 ? "entry" : "entries"}
            {ledgerHasMore ? " — older entries are below." : "."}
          </p>
          <ul className="space-y-2">
            {ledger.map((entry) => (
            <li
              key={entry.id}
              className="rounded-2xl border border-neutral-200 p-3 dark:border-neutral-800"
            >
              <div className="flex items-center justify-between gap-2">
                <p className="text-sm font-semibold">
                  {KIND_LABELS[entry.kind] || entry.kind}
                  <span className="ml-2 font-normal text-neutral-500">
                    · {entry.bucket === "held" ? "In hold" : "Available"}
                  </span>
                </p>
                <p className={`text-sm font-bold ${entry.amount < 0 ? "text-neutral-500" : ""}`}>
                  {entry.amount < 0 ? "−" : "+"}
                  {formatMoney(Math.abs(entry.amount), entry.currency || "NGN")}
                </p>
              </div>
              <p className="mt-1 text-xs text-neutral-500">
                {entry.orderCode ? (
                  <Link to={`/order/${entry.orderId}`} className="font-semibold text-brown">
                    {entry.orderCode}
                  </Link>
                ) : (
                  "No order"
                )}
                {" · "}
                {new Date(entry.createdAt).toLocaleString("en-NG")}
              </p>
              {entry.note && <p className="mt-1 text-xs text-neutral-500">{entry.note}</p>}
            </li>
          ))}
          </ul>
          {ledgerHasMore && (
            <GhostButton className="w-full py-3" disabled={loadingMore} onClick={loadMoreLedger}>
              {loadingMore ? "Loading…" : "Load more"}
            </GhostButton>
          )}
        </>
      )}
    </div>
  );
}
