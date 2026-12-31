import { useCallback, useEffect, useState } from "react";
import { formatMoney } from "../lib/fees";
import { fetchAdminWalletQueue, reviewPayoutBank, reviewWithdrawalRequest } from "../lib/wallet";
import { GhostButton, PrimaryButton } from "./ui";

// 2026-12-31: withdrawal requests + payout-bank name checks.
// Safe-fails until SQL100 is approved/run. Marking paid is the only
// action that writes the withdrawal ledger leg (server-side, atomic).
export default function WalletAdminQueue({ onCounts } = {}) {
  const [queue, setQueue] = useState(null);
  const [msg, setMsg] = useState("");
  const [busy, setBusy] = useState("");
  const load = useCallback(async () => {
    try {
      const r = await fetchAdminWalletQueue();
      setQueue(r.notOn ? { notOn: true, requests: [], banks: [] } : r.data || { requests: [], banks: [] });
    } catch (e) { setMsg(e.message); setQueue({ requests: [], banks: [], failed: true }); }
  }, []);
  useEffect(() => { load(); }, [load]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    if (!queue || !onCounts) return;
    const requests = queue.requests || [];
    // Night 2026-12-31: a failed load must read "unknown", never a
    // false all-clear 0; server totals (SQL101) beat the 100 cap.
    onCounts({
      pending: queue.totals?.pending ?? requests.filter((w) => w.status === "pending").length,
      approved: queue.totals?.approved ?? requests.filter((w) => w.status === "approved").length,
      banks: queue.totals?.banks ?? (queue.banks || []).length,
      notOn: !!queue.notOn,
      failed: !!queue.failed,
    });
  }, [queue, onCounts]);
  async function act(key, fn, done) {
    if (busy) return;
    if (!window.confirm(done + " Continue?")) return;
    setBusy(key); setMsg("");
    try { const r = await fn(); setMsg(r.notOn ? "Wallet queue is built but not switched on yet." : done); await load(); }
    catch (e) { setMsg(e.message); }
    finally { setBusy(""); }
  }
  if (!queue) return <section className="mt-8 rounded-3xl border border-neutral-200 bg-white p-4 shadow-sm dark:border-neutral-800 dark:bg-neutral-950"><h2 className="text-lg font-black text-navy dark:text-white">Wallet queue</h2><p className="text-sm text-neutral-500">Loading…</p></section>;
  return (
    <section className="mt-8 rounded-3xl border border-neutral-200 bg-white p-4 shadow-sm dark:border-neutral-800 dark:bg-neutral-950">
      <h2 className="text-lg font-black text-navy dark:text-white">Wallet queue — payout banks & withdrawals</h2>
      <p className="mt-1 text-xs text-neutral-500">
        Check the account name matches the verified seller before approving. Approve a withdrawal only from available balance; pay by hand, then mark paid so the ledger drops once.
      </p>
      {queue.notOn && <p className="mt-2 text-sm">Built, not switched on yet — needs the wallet database update.</p>}
      {msg && <p className="mt-2 text-sm font-semibold">{msg}</p>}
      {(queue.banks || []).map((b) => (
        <div key={b.seller_id} className="mt-3 rounded-xl border border-neutral-200 p-3 text-sm dark:border-neutral-800">
          <p><strong>Payout bank:</strong> {b.bank_name} · {b.account_number} · {b.account_name}</p>
          {b.verified_name ? <p className="text-neutral-500">Verified name on file: <strong>{b.verified_name}</strong> — account name must match it.</p>
            : <p className="text-neutral-500">Verified name not shown yet — check it in People before approving.</p>}
          <p className="text-neutral-500">Seller {b.seller_id} · {b.status} · cooling until {b.cooling_until ? new Date(b.cooling_until).toLocaleString("en-NG") : "—"}</p>
          <div className="mt-2 flex gap-2">
            <PrimaryButton disabled={!!busy} onClick={() => act("bank"+b.seller_id, () => reviewPayoutBank(b.seller_id, "approve", "", b.account_number), "Payout bank approved.")}>Approve bank</PrimaryButton>
            <GhostButton disabled={!!busy} onClick={() => act("bankr"+b.seller_id, () => reviewPayoutBank(b.seller_id, "reject", "", b.account_number), "Payout bank rejected.")}>Reject</GhostButton>
          </div>
        </div>
      ))}
      {(queue.requests || []).map((w) => (
        <div key={w.id} className="mt-3 rounded-xl border border-neutral-200 p-3 text-sm dark:border-neutral-800">
          <p><strong>Withdrawal:</strong> {formatMoney(w.amount, w.currency)} · {w.status}</p>
          <p className="text-neutral-500">Seller {w.seller_id} · {w.bank_name} · {w.account_number} · {w.account_name}</p>
          <div className="mt-2 flex flex-wrap gap-2">
            {w.status === "pending" && <PrimaryButton disabled={!!busy} onClick={() => act(w.id+"a", () => reviewWithdrawalRequest(w.id, "approve"), "Withdrawal approved.")}>Approve</PrimaryButton>}
            {w.status === "approved" && <PrimaryButton disabled={!!busy} onClick={() => act(w.id+"p", () => reviewWithdrawalRequest(w.id, "paid"), "Withdrawal marked paid and recorded.")}>I paid by hand — mark paid</PrimaryButton>}
            {["pending", "approved"].includes(w.status) && <GhostButton disabled={!!busy} onClick={() => act(w.id+"r", () => reviewWithdrawalRequest(w.id, "reject"), "Withdrawal rejected.")}>Reject</GhostButton>}
          </div>
        </div>
      ))}
      {!queue.notOn && !(queue.banks || []).length && !(queue.requests || []).length &&
        <p className="mt-2 text-sm text-neutral-500">No payout banks or withdrawals waiting.</p>}
    </section>
  );
}
