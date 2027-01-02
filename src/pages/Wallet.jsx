// Wallet — bank-style design (Richard, 2026-12-13, design 2).
// Balances come only from real money movements, per currency.
// Withdrawals are paid manually by the PulseMarket team — asking
// for one moves nothing; money leaves only when the team pays.
import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { cancelWithdrawalRequest, fetchLedgerChecked, fetchSellerPendingChecked, fetchWithdrawalRequests, getBalancesChecked, requestWithdrawal } from "../lib/wallet";
import { PayoutBankCard } from "../components/SecurityFinish";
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
  const [pending, setPending] = useState({ byCurrency: {}, orders: [] });
  const [pendingFailed, setPendingFailed] = useState(false);
  const [withdrawals, setWithdrawals] = useState([]);
  const [withdrawalsNotOn, setWithdrawalsNotOn] = useState(false);
  const [withdrawalsFailed, setWithdrawalsFailed] = useState(false);
  const [withdrawAmount, setWithdrawAmount] = useState("");
  const [withdrawMsg, setWithdrawMsg] = useState("");
  const [withdrawBusy, setWithdrawBusy] = useState(false);
  const [copied, setCopied] = useState("");
  const loadGenRef = useRef(0); // stale load-more guard (user switch)
  const withdrawBusyRef = useRef(false); // 2027-01-01 synchronous submit guard

  useEffect(() => {
    loadGenRef.current += 1;
    let cancelled = false;
    if (!user) {
      // Night deep check 2026-12-25: clear the previous account's
      // money on sign-out/switch — it used to stay on screen.
      setBalances({ byCurrency: {} }); setLedger([]); setShowWithdraw(false);
      setPending({ byCurrency: {}, orders: [] }); setWithdrawals([]);
      setBalanceFailed(false); setLedgerFailed(false); setPendingFailed(false); setWithdrawalsFailed(false);
      setLoading(false);
      return;
    }
    setLoading(true);
    setBalanceFailed(false);
    setLedgerFailed(false);
    setPendingFailed(false);
    setWithdrawalsFailed(false);
    // Night deep check 2026-12-04: ~15s ceiling (ChatThread's
    // pattern) — a hung fetch used to sit on "Loading wallet…" for
    // ever with no retry. Cleared when the reads settle; a late
    // fetch still heals the page (the .then below sets the flags
    // from the results).
    const loadTimer = setTimeout(() => {
      if (!cancelled) {
        setBalanceFailed(true);
        setLedgerFailed(true);
        setPendingFailed(true); // 2027-01-01 timeout must not leave pending looking like ₦0 truth
        setWithdrawalsFailed(true);
        setLoading(false);
      }
    }, 15000);
    Promise.all([getBalancesChecked(user.id), fetchLedgerChecked(user.id), fetchSellerPendingChecked(user.id), fetchWithdrawalRequests().catch(() => ({ notOn: false, data: [], failed: true }))])
      .then(([b, l, pend, req]) => {
        if (cancelled) return;
        clearTimeout(loadTimer);
        setBalances(b.balances);
        setLedger(l.rows);
        setLedgerHasMore(l.rows.hasMore === true);
        // Either read failing means the numbers on screen cannot be
        // trusted — say so instead of showing ₦0.
        setBalanceFailed(b.failed);
        setLedgerFailed(l.failed);
        setPending(pend); setPendingFailed(pend.failed);
        setWithdrawals(req.data || []); setWithdrawalsNotOn(req.notOn === true);
        setWithdrawalsFailed(req.failed === true); // 2027-01-01 failed read is not "no requests"
        setLoading(false);
      })
      .catch(() => {
        if (!cancelled) {
          clearTimeout(loadTimer);
          setBalanceFailed(true);
          setLedgerFailed(true);
          setPendingFailed(true);
          setWithdrawalsFailed(true);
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
  const currencies = [...new Set([...Object.keys(byCurrency), ...Object.keys(pending.byCurrency || {})])].sort((a, b) =>
    a === "NGN" ? -1 : b === "NGN" ? 1 : a.localeCompare(b)
  );
  const hasAnyAvailable = currencies.some((c) => (byCurrency[c]?.available || 0) > 0);
  // Night 2026-12-31: the withdrawal currency must be one that
  // actually has available money (USD-only sellers were stuck
  // submitting NGN and failing server-side). Derived, not state.
  const availCurrencies = currencies.filter((c) => (byCurrency[c]?.available || 0) > 0);
  // 2027-01-01: payout bank is Nigerian and no conversion rule is
  // set, so only NGN can be requested; other currencies stay put.
  const effectiveWithdrawCurrency = "NGN";
  const otherCurrencies = availCurrencies.filter((c) => c !== "NGN");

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
                <BalanceRow icon="lock" label="Pending balance"
                  sub="Your held sale money after fees/shipping are separated — locked, not withdrawable yet"
                  amount={formatMoney(pending.byCurrency?.[cur] || 0, cur)} />
                <BalanceRow icon="coming" label="Buyer money on hold"
                  sub="Full held total including buyer fee and shipping — for checking only"
                  amount={formatMoney(held, cur)} />
                <BalanceRow icon="check" label="Available balance"
                  sub="Released to you — ready to request withdrawal"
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
            Only available balance can be withdrawn. Pending balance stays locked until buyer confirmation or 48 hours with no dispute. The team must approve your payout bank and this request before paying by hand.
          </p>
          {otherCurrencies.length > 0 && (
            <p className="mt-2 text-sm">Withdrawals pay into a Nigerian bank account, so only NGN can be requested for now. Your {otherCurrencies.join(", ")} balance stays in your wallet until a conversion rule is set — contact the team about it.</p>
          )}
          <form className="mt-4 flex flex-wrap gap-2" onSubmit={async (e) => {
            e.preventDefault(); if (withdrawBusy || withdrawBusyRef.current) return;
            if (!/^\d+$/.test(withdrawAmount.trim())) { setWithdrawMsg("Enter a whole naira amount — no decimals or commas."); return; }
            const amount = Number(withdrawAmount);
            if (!availCurrencies.includes("NGN")) { setWithdrawMsg("Only NGN can be withdrawn into a Nigerian bank account for now — contact the team about your other-currency balance."); return; }
            if (!Number.isInteger(amount) || amount <= 0) { setWithdrawMsg("Enter a whole amount above zero."); return; }
            withdrawBusyRef.current = true;
            setWithdrawBusy(true); setWithdrawMsg("");
            try {
              const r = await requestWithdrawal(amount, effectiveWithdrawCurrency);
              if (r.notOn) setWithdrawMsg("Withdrawal requests are built but not switched on yet — email the team for now.");
              else { setWithdrawMsg("Withdrawal requested. The team will check and approve before paying."); setWithdrawAmount("");
                try { const req = await fetchWithdrawalRequests(); setWithdrawals(req.data || []); setWithdrawalsFailed(req.failed === true); }
                catch { setWithdrawalsFailed(true); } }
            } catch (err) { setWithdrawMsg(err.message); }
            finally { withdrawBusyRef.current = false; setWithdrawBusy(false); }
          }}>
            <input aria-label="Withdrawal amount" inputMode="numeric" value={withdrawAmount}
              onChange={(e) => setWithdrawAmount(e.target.value)}
              placeholder="Amount" className="min-h-11 rounded-full border border-neutral-300 px-4 dark:border-neutral-700 dark:bg-neutral-900" />
            <select aria-label="Withdrawal currency" value={effectiveWithdrawCurrency} onChange={() => {}}
              className="min-h-11 rounded-full border border-neutral-300 px-4 dark:border-neutral-700 dark:bg-neutral-900">
              {availCurrencies.includes("NGN") ? <option value="NGN">NGN</option> : <option value="NGN">NGN only</option>}
            </select>
            <button type="submit" disabled={withdrawBusy} className="pressable min-h-11 rounded-full bg-brown px-6 font-bold text-white disabled:opacity-50">
              {withdrawBusy ? "Requesting…" : "Request withdrawal"}
            </button>
          </form>
          {withdrawMsg && <p className="mt-2 text-sm font-semibold">{withdrawMsg}</p>}
          {withdrawalsNotOn && <p className="mt-2 text-sm text-neutral-500">In-app requests switch on after the wallet database update. Until then, email {OWNER_EMAIL}.</p>}
          <div className="mt-4 flex flex-wrap gap-2">
            <GhostButton onClick={copyEmail}>Copy support email</GhostButton>
            <GhostButton onClick={() => setShowWithdraw(false)}>Close</GhostButton>
          </div>
          {copied && <p className="mt-2 text-sm text-neutral-500">{copied}</p>}
        </div>
      )}


      {pendingFailed && <p className="mt-2 text-sm font-semibold text-red-600">Could not load your pending balance — the pending figure above may be incomplete. Pull to retry or reload.</p>}
      <PayoutBankCard />
      {(pending.orders?.length > 0 || withdrawals.length > 0 || withdrawalsFailed) && (
        <section className={cardCls}>
          <div className="px-[18px] py-4">
            <h2 className="text-lg font-bold">Pending orders & withdrawals</h2>
            {pendingFailed && <p className="mt-1 text-sm text-red-600">Could not load pending orders — try again.</p>}
            {withdrawalsFailed && <p className="mt-1 text-sm text-red-600">Could not load your withdrawal requests — the list below may be missing requests. <button type="button" className="font-semibold underline" onClick={() => setReloadKey((k) => k + 1)}>Try again</button></p>}
            {(pending.orders || []).map((o) => (
              <p key={o.id} className="mt-2 text-sm">
                <Link to={`/order/${o.id}`} className="font-semibold text-brown">{o.code}</Link>
                {" — pending "}<strong>{formatMoney(o.pending, o.currency || "NGN")}</strong>
                {o.frozen || o.return_status === "opened" ? " · frozen by dispute/return" : " · locked until completion"}
              </p>
            ))}
            {withdrawals.map((w) => (
              <p key={w.id} className="mt-2 text-sm">Withdrawal {formatMoney(w.amount, w.currency)} — <strong>{w.status}</strong>{w.admin_note ? ` · ${w.admin_note}` : ""}
                {w.status === "pending" && (
                  <button type="button" className="ml-2 font-semibold text-brown underline" disabled={withdrawBusy}
                    onClick={async () => {
                      if (withdrawBusyRef.current) return;
                      if (!window.confirm("Cancel this withdrawal request? The money stays in your available balance.")) return;
                      withdrawBusyRef.current = true;
                      setWithdrawBusy(true);
                      try {
                        const r = await cancelWithdrawalRequest(w.id);
                        if (r.notOn) setWithdrawMsg("Cancelling switches on after the next wallet database update — email the team to cancel for now.");
                        else { setWithdrawMsg("Withdrawal request cancelled.");
                          try { const req = await fetchWithdrawalRequests(); setWithdrawals(req.data || []); setWithdrawalsFailed(req.failed === true); }
                          catch { setWithdrawalsFailed(true); } }
                      } catch (err) { setWithdrawMsg(err.message); }
                      finally { withdrawBusyRef.current = false; setWithdrawBusy(false); }
                    }}>Cancel request</button>
                )}
                {w.status === "approved" && (
                  <span className="ml-2 text-neutral-500">The team is paying this — contact the team if you need to cancel it.</span>
                )}
              </p>
            ))}
            <p className="mt-3 text-xs text-neutral-500">Money alerts: you get an in-app notice when pending money arrives, when it becomes available, and when a withdrawal is approved, rejected or paid.</p>
          </div>
        </section>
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
