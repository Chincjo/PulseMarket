// Milestone 6 — Wallet ledger. Balances are NEVER stored anywhere.
// They are computed only by SUM(amount) over the wallet_ledger rows,
// grouped by bucket, so the ledger is the single source of truth and a
// balance can never drift from the money movements behind it.
import { supabase } from "./supabase";

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

// Morning deep check 2026-11-28: the same reads as getBalances /
// fetchLedger, but the caller can tell a FAILED read apart from an
// empty wallet. The old functions returned 0 / [] on ANY error, so
// a network blip or a missing table made a funded wallet look
// empty — and a seller could think they had nothing to withdraw.
// Wallet.jsx uses these; other callers keep the lenient versions.
//
// Night deep check 2026-11-29: balances are PER CURRENCY. The old
// code summed every ledger row into one ₦ number — a $100 held
// order and a ₦50,000 held order showed as "₦50,100". Both
// functions now return { byCurrency: { NGN: { held, available },
// USD: { held, available }, ... } }. The server sums come from the
// get_wallet_balances_by_currency RPC (supabase/milestone-27.sql);
// until that SQL runs, the client-side fallback below sums the
// rows grouped by their own currency, so the split is right either
// way. A row with no currency on it (written before Milestone 25)
// counts as NGN.
function emptyByCurrency() {
  return {};
}

function addToByCurrency(byCurrency, currency, bucket, amount) {
  const cur = currency || "NGN";
  if (!byCurrency[cur]) byCurrency[cur] = { held: 0, available: 0 };
  if (bucket === "held" || bucket === "available") {
    byCurrency[cur][bucket] += Number(amount) || 0;
  }
}

export async function getBalancesChecked(userId) {
  if (!supabase || !userId) return { balances: { byCurrency: emptyByCurrency() }, failed: true };
  try {
    const { data, error } = await supabase.rpc("get_wallet_balances_by_currency", {
      p_user_id: userId,
    });
    if (error) throw error;
    const byCurrency = emptyByCurrency();
    for (const row of data || []) {
      addToByCurrency(byCurrency, row.currency, row.bucket, row.balance);
    }
    return { balances: { byCurrency }, failed: false };
  } catch (err) {
    // The new RPC does not exist until milestone-27.sql runs — fall
    // through to the grouped client-side sum below (same shape).
    console.warn(
      "[PulseMarket] get_wallet_balances_by_currency RPC failed — using client-side sum:",
      err?.message || err
    );
  }
  const byCurrency = emptyByCurrency();
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from("wallet_ledger")
      .select("bucket, amount, currency")
      .eq("user_id", userId)
      .range(from, from + PAGE - 1);
    if (error) {
      dbError(error, "fetch wallet balances");
      return { balances: { byCurrency: emptyByCurrency() }, failed: true };
    }
    for (const row of data || []) {
      addToByCurrency(byCurrency, row.currency, row.bucket, row.amount);
    }
    if (!data || data.length < PAGE) break;
  }
  return { balances: { byCurrency }, failed: false };
}

export async function getBalances(userId) {
  // Same per-currency shape as getBalancesChecked; Wallet.jsx uses
  // the checked version. Kept for any other caller — the old flat
  // { held, available } shape mixed currencies into one ₦ number.
  const { balances } = await getBalancesChecked(userId);
  return balances;
}

// Newest first, at most 200 rows per page. Pass `before` (a
// created_at value from the last row) to fetch the next page —
// without it a student with more than 200 ledger rows silently
// sees only the newest 200. The returned array carries `hasMore`
// (true when a full page came back, so another page may exist).
// Night deep check 2026-11-29: the cursor is `created_at <= before`
// (not `<`), because paired ledger legs are written in one insert
// and share a timestamp — a strict `<` skipped the second leg of a
// move when it landed on the page boundary. Callers dedupe by id,
// so the overlap row is never shown twice.
export async function fetchLedger(userId, { before } = {}) {
  if (!supabase || !userId) return [];
  let query = supabase
    .from("wallet_ledger")
    .select("*, orders(code)")
    .eq("user_id", userId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  if (before) query = query.lte("created_at", before);
  const { data, error } = await query.limit(200);
  if (error) {
    dbError(error, "fetch wallet ledger");
    return [];
  }
  const rows = (data || []).map((row) => ({
    id: row.id,
    orderId: row.order_id,
    orderCode: row.orders?.code || null,
    userId: row.user_id,
    bucket: row.bucket,
    kind: row.kind,
    amount: row.amount,
    // Night deep check 2026-11-29: the currency used to be dropped
    // here, so every ledger row rendered as ₦ even on a USD order.
    currency: row.currency || "NGN",
    note: row.note,
    createdAt: row.created_at,
  }));
  rows.hasMore = (data || []).length === 200;
  return rows;
}

// Morning deep check 2026-11-28: checked version of fetchLedger —
// the caller can tell a failed read apart from an empty ledger
// (the plain version returns [] on error).
export async function fetchLedgerChecked(userId, { before } = {}) {
  if (!supabase || !userId) return { rows: [], failed: true };
  let query = supabase
    .from("wallet_ledger")
    .select("*, orders(code)")
    .eq("user_id", userId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  if (before) query = query.lte("created_at", before);
  const { data, error } = await query.limit(200);
  if (error) {
    dbError(error, "fetch wallet ledger");
    return { rows: [], failed: true };
  }
  const rows = (data || []).map((row) => ({
    id: row.id,
    orderId: row.order_id,
    orderCode: row.orders?.code || null,
    userId: row.user_id,
    bucket: row.bucket,
    kind: row.kind,
    amount: row.amount,
    // Night deep check 2026-11-29: the currency used to be dropped
    // here, so every ledger row rendered as ₦ even on a USD order.
    currency: row.currency || "NGN",
    note: row.note,
    createdAt: row.created_at,
  }));
  rows.hasMore = (data || []).length === 200;
  return { rows, failed: false };
}
