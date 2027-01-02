// Milestone 6 — Wallet ledger. Balances are NEVER stored anywhere.
// They are computed only by SUM(amount) over the wallet_ledger rows,
// grouped by bucket, so the ledger is the single source of truth and a
// balance can never drift from the money movements behind it.
import { supabase } from "./supabase";
import { isOwnerEmail } from "./payments";
import { formatMoney } from "./fees";
import { isKnownCurrency } from "./data";
import { sellerPendingForOrder } from "./walletMath";
export { sellerPendingForOrder };

function isOwner(user) {
  return isOwnerEmail(user?.email);
}

function dbError(err, where) {
  console.error(`[PulseMarket] ${where}:`, err?.message || err);
  return null;
}

// Morning deep check 2026-11-28: these reads let the caller tell a
// FAILED read apart from an empty wallet. The old lenient versions
// returned 0 / [] on ANY error, so a network blip or a missing table
// made a funded wallet look empty — and a seller could think they
// had nothing to withdraw. Wallet.jsx uses these; the lenient
// versions were deleted in the morning deep check 2026-12-01
// (no live callers left) so no future caller can silently show ₦0
// for a funded wallet.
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
    // (2026-12-12 morning check) Only a missing-function error
    // may fall through to the client sum. Any other failure
    // (permission, network) used to become a fake empty balance
    // — "money gone" on screen, legit payouts refused.
    const missing =
      err?.code === "PGRST202" ||
      err?.code === "42883" ||
      /could not find the function|does not exist/i.test(err?.message || "");
    if (!missing) {
      dbError(err, "fetch wallet balances");
      return { balances: { byCurrency: emptyByCurrency() }, failed: true };
    }
    console.warn(
      "[PulseMarket] get_wallet_balances_by_currency RPC missing — using client-side sum:",
      err?.message || err
    );
  }
  const byCurrency = emptyByCurrency();
  const PAGE = 1000;
  for (let from = 0; ; from += PAGE) {
    // Night deep check 2026-12-01: the paged sum had no .order(),
    // so pages came back in no guaranteed order and rows could be
    // missed or double-counted under concurrent writes. Order by
    // created_at + id (the same deterministic order the ledger list
    // uses) so paging is stable.
    const { data, error } = await supabase
      .from("wallet_ledger")
      .select("bucket, amount, currency")
      .eq("user_id", userId)
      .order("created_at", { ascending: true })
      .order("id", { ascending: true })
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

// Newest first, at most 200 rows per page. Pass `before` (a
// created_at value from the last row) to fetch the next page —
// without it a student with more than 200 ledger rows silently
// sees only the newest 200. The returned object carries `rows` and
// `failed`, and `rows.hasMore` is true when a full page came back,
// so another page may exist. Night deep check 2026-11-29: the
// cursor is `created_at <= before` (not `<`), because paired ledger
// legs are written in one insert and share a timestamp — a strict
// `<` skipped the second leg of a move when it landed on the page
// boundary. Callers dedupe by id, so the overlap row is never
// shown twice.

// Morning deep check 2026-12-28: composite (created_at,id) cursor.
// A timestamp-only <= cursor repeats the same full page forever when
// more than one page shares an instant, hiding every older row.
function beforeCursor(query, before) {
  if (!before) return query;
  const ts = typeof before === "object" ? before.created_at : before;
  const id = typeof before === "object" ? before.id : null;
  if (id && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id)
      && /^[0-9T:.+Z-]+$/.test(ts || "")) {
    return query.or(`created_at.lt.${ts},and(created_at.eq.${ts},id.lt.${id})`);
  }
  return query.lte("created_at", ts);
}

export async function fetchLedgerChecked(userId, { before } = {}) {
  if (!supabase || !userId) return { rows: [], failed: true };
  let query = supabase
    .from("wallet_ledger")
    .select("*, orders(code)")
    .eq("user_id", userId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  query = beforeCursor(query, before);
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

// Night deep check 2026-12-02: withdrawals were NEVER recorded.
// Wallet.jsx promises money "only leaves your wallet when the team
// actually pays you" — but a hand payout left no ledger row, so the
// seller's available balance never dropped and the same money could
// be paid out twice. Record the payout here: one negative
// "withdrawal" leg in the seller's available bucket, so the balance
// drops the moment the team records the hand payment. Owner-only;
// the M28 ledger trigger is the backstop (per-user lock + balance
// check) and refuses a withdrawal that would drive the balance
// negative — until supabase/milestone-33.sql runs, its owner
// bypass is not live yet and the trigger refuses an owner insert
// outright (see the re-throw below).
export async function recordWithdrawalPayout(sellerId, amount, currency, note, user) {
  if (!isOwner(user)) {
    throw new Error("Only the PulseMarket team can record a payout.");
  }
  if (!sellerId || typeof sellerId !== "string") {
    throw new Error("Enter the seller's user ID first.");
  }
  if (!Number.isInteger(amount) || amount <= 0) {
    throw new Error("Enter a payout amount above zero, with no kobo or cents.");
  }
  if (!currency || typeof currency !== "string" || !currency.trim()) {
    throw new Error("Enter the payout currency (for example NGN).");
  }
  const cur = currency.trim().toUpperCase();
  // Night deep check 2026-12-06: a typo'd currency used to write a
  // withdrawal leg matching no balance — the seller's real balance
  // never dropped and the same money could be paid twice. Only a
  // currency PulseMarket knows (the country table) passes.
  // Night check 2027-01-01: manual payout mirrors the queue gates
  // that matter — NGN only (no conversion rule), and never beside
  // an open withdrawal request for the same seller (double-pay).
  if (cur !== "NGN") {
    throw new Error("Manual payout is NGN only for now — other currencies have no conversion rule yet. Contact the seller first.");
  }
  if (!supabase) throw new Error("Supabase is not configured.");
  {
    const { data: openReq, error: openErr } = await supabase
      .from("withdrawal_requests").select("id")
      .eq("seller_id", sellerId).eq("currency", cur)
      .in("status", ["pending", "approved"]).limit(1);
    // Fail closed: a failed check must not read as "no open request"
    // (that is how a seller gets paid twice). Only a missing table
    // means the queue is genuinely not switched on yet, when this
    // manual form is the one payout path.
    const queueNotOn = openErr && (openErr.code === "42P01" || openErr.code === "PGRST205" ||
      /relation .* does not exist|Could not find the table/i.test(openErr.message || ""));
    if (openErr && !queueNotOn) {
      throw new Error("Could not check for an open withdrawal request — check your connection and try again. The payout was not recorded.");
    }
    if (openReq?.length) {
      throw new Error("This seller already has an open withdrawal request — pay it through the withdrawal queue (mark it paid) instead, so they are not paid twice.");
    }
  }
  if (!isKnownCurrency(cur)) {
    throw new Error(`Unknown currency "${cur}" — pick one PulseMarket knows (for example NGN, USD, GHS).`);
  }
  // Balance pre-check, fail closed: refuse plainly when the seller
  // does not have enough available, and refuse when the balance
  // cannot be read at all — a failed read is not proof of funds.
  {
    const { balances, failed } = await getBalancesChecked(sellerId);
    if (failed) {
      throw new Error("Could not check this seller's balance — check your connection and try again. The payout was not recorded.");
    }
    const available = balances?.byCurrency?.[cur]?.available ?? 0;
    if (available < amount) {
      throw new Error(
        `This seller only has ${formatMoney(available, cur)} available — cannot record a payout of ${formatMoney(amount, cur)}.`
      );
    }
  }
  // Morning deep check 2026-12-03: a lost response + retry recorded
  // the same hand payout twice — the single insert has no
  // idempotency, and the Admin actionRef only guards one tab. Before
  // inserting, refuse when an identical withdrawal leg (same seller,
  // amount and currency, same note when one was given) was recorded
  // in the last 10 minutes. Fail closed: if the check read itself
  // fails, refuse — a lost-response retry is exactly when this
  // check matters.
  // Night deep check 2026-12-03: the morning check compared the
  // note exactly as typed, so a retry with a different note (or a
  // first payout with no note, retried with one) missed the stored
  // row and paid twice; and the 10-minute window came from the
  // admin device's clock, which can be minutes fast. Notes are now
  // compared trimmed (no note and a blank note count as the same)
  // and the window comes from the server clock, falling back to the
  // device clock only when the server clock cannot be read. Two
  // tabs racing this read can still both pass — the milestone-35
  // database check is the backstop for that.
  const cleanNote = String(note || "").trim();
  try {
    let windowStartMs = Date.now() - 10 * 60 * 1000;
    try {
      const { data: serverNow, error: clockError } = await supabase.rpc("pm_server_now");
      if (!clockError && serverNow) {
        const ms = new Date(serverNow).getTime();
        if (!Number.isNaN(ms)) windowStartMs = ms - 10 * 60 * 1000;
      }
    } catch {
      // Device clock fallback — the check below still catches the
      // normal retry; only a skewed clock weakens it.
    }
    const { data: recent, error: dupError } = await supabase
      .from("wallet_ledger")
      .select("id, note")
      .eq("user_id", sellerId)
      .eq("kind", "withdrawal")
      .eq("amount", -amount)
      .eq("currency", cur)
      .gte("created_at", new Date(windowStartMs).toISOString())
      // Night deep check 2026-12-04: newest first with a wider
      // bound — the unordered 10-row page could miss the row
      // carrying the matching note once a seller had more than 10
      // same-amount withdrawals in 10 minutes, and a double payout
      // slipped past the app check (the M35/M36 trigger is still
      // the backstop).
      .order("created_at", { ascending: false })
      .limit(50);
    if (dupError) throw dupError;
    const sameNote = (a, b) => String(a || "").trim() === String(b || "").trim();
    if ((recent || []).some((r) => sameNote(r.note, cleanNote))) {
      throw new Error(
        "A payout of the same amount was just recorded for this seller — check the ledger before recording it again. If this is a second, separate payout, add a note that tells it apart (or wait 10 minutes)."
      );
    }
  } catch (err) {
    if (err?.message?.startsWith("A payout of the same amount was just recorded")) throw err;
    throw new Error("Could not check for a duplicate payout — check your connection and try again. The payout was not recorded.");
  }
  try {
    const { error } = await supabase.from("wallet_ledger").insert({
      order_id: null,
      user_id: sellerId,
      bucket: "available",
      kind: "withdrawal",
      amount: -amount,
      currency: cur,
      note: cleanNote || null,
      created_by: user.id,
    });
    if (error) throw error;
  } catch (err) {
    // The M28 trigger refuses an owner insert until the
    // milestone-33 owner bypass is live — say so plainly instead of
    // surfacing the raw trigger text.
    if (String(err?.message || "").includes("A withdrawal takes money out of your own available balance.")) {
      throw new Error("The payout record needs the Milestone 33 database update first — run supabase/milestone-33.sql, then try again.");
    }
    // Night deep check 2026-12-03: the milestone-35 duplicate
    // backstop refuses a second identical payout — say so plainly
    // instead of surfacing the raw trigger text.
    if (String(err?.message || "").includes("A payout of the same amount was just recorded")) {
      throw new Error("A payout of the same amount was just recorded for this seller — check the ledger before recording it again. If this is a second, separate payout, add a note that tells it apart (or wait 10 minutes).");
    }
    throw err;
  }
}


export async function fetchSellerPendingChecked(userId) {
  if (!supabase || !userId) return { byCurrency: {}, orders: [], failed: true };
  // Night 2026-12-31: page through ALL pending orders and their
  // ledger rows — the old newest-200 cap silently dropped older
  // pending money from the total, and an unpaged ledger read can
  // truncate at the server row cap.
  const orders = [];
  for (let from = 0; ; from += 200) {
    const { data, error } = await supabase.from("orders")
      .select("id,code,item_price,service_fee,secure_fee,shipping_fee,handling_fee,total,currency,payment_method,delivery_method,status,gig_direct_pay,frozen,return_status,held_at,delivered_at")
      .eq("seller_id", userId).eq("payment_method", "held")
      .in("status", ["held", "shipped", "delivered"])
      .order("created_at", { ascending: false }).order("id", { ascending: false })
      .range(from, from + 199);
    if (error) { dbError(error, "fetch seller pending orders"); return { byCurrency: {}, orders: [], failed: true }; }
    orders.push(...(data || []));
    if (!data || data.length < 200) break;
  }
  const ids = orders.map((o) => o.id);
  let rows = [];
  for (let i = 0; i < ids.length; i += 100) {
    const chunk = ids.slice(i, i + 100);
    for (let from = 0; ; from += 1000) {
      const r = await supabase.from("wallet_ledger")
        .select("order_id,bucket,kind,amount,currency").eq("user_id", userId).in("order_id", chunk)
        .order("id", { ascending: true }).range(from, from + 999);
      if (r.error) { dbError(r.error, "fetch seller pending ledger"); return { byCurrency: {}, orders: [], failed: true }; }
      rows.push(...(r.data || []));
      if (!r.data || r.data.length < 1000) break;
    }
  }
  const byCurrency = {}, detailed = [];
  for (const o of orders || []) {
    const pending = sellerPendingForOrder(o, rows);
    if (pending <= 0) continue;
    const cur = o.currency || "NGN";
    byCurrency[cur] = (byCurrency[cur] || 0) + pending;
    detailed.push({ ...o, pending });
  }
  return { byCurrency, orders: detailed, failed: false };
}

const missingRpc = (e) => e?.code === "PGRST202" || e?.code === "42883" ||
  /could not find the function|function .* does not exist/i.test(e?.message || "");
async function walletRpc(name, args) {
  if (!supabase) return { notOn: true, data: null };
  const { data, error } = await supabase.rpc(name, args);
  if (error) {
    if (missingRpc(error)) return { notOn: true, data: null };
    throw new Error(error.message || "Wallet request failed. Please try again.");
  }
  return { notOn: false, data };
}
export const fetchWithdrawalRequests = () => walletRpc("my_withdrawal_requests");
export const requestWithdrawal = (amount, currency) =>
  walletRpc("request_withdrawal", { p_amount: amount, p_currency: currency });
export const fetchAdminWalletQueue = () => walletRpc("admin_wallet_queue");
export const reviewWithdrawalRequest = (id, action, note = "") =>
  walletRpc("admin_review_withdrawal", { p_request_id: id, p_action: action, p_note: note || null });
// Night 2026-12-31: pass the account number the team actually saw,
// so an approval cannot land on a bank swapped in after the queue
// loaded (SQL101 checks it). 2027-01-01: SQL101 is live, so the
// old 3-arg fallback is gone — fail closed instead of approving
// a bank the team may not have seen.
export async function reviewPayoutBank(sellerId, action, note = "", expectedAccount = null) {
  return walletRpc("admin_review_payout_bank",
    { p_seller_id: sellerId, p_action: action, p_note: note || null, p_expected_account_number: expectedAccount });
}
export const cancelWithdrawalRequest = (id) =>
  walletRpc("cancel_my_withdrawal", { p_request_id: id });
