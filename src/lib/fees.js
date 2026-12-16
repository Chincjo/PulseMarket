// PulseMarket fee rules (Richard locked 2026-12-13, milestone-62).
// Cash face-to-face = NO fee. Held / in-app: buyer pays flat 6% of
// item price (secureFee stays 0, folded in); seller keeps full price.
// Grace period may waive the service fee (grace.js). The old flat/
// 5%-capped formula is DEAD — do not restore it. Server twin:
// pm_fee_breakdown. Check: ₦5,000 held -> ₦300 fee, ₦5,300 total
// before shipping; shipping = carrier estimate + 5% handling.
import { currencySymbol, ngnRateFor } from "./data";
import { graceFeeWaived } from "./grace";

export function feeBreakdown(price, method, currency = "NGN", opts = {}) {
  const raw = Number(price); const p = Number.isFinite(raw) ? Math.max(0, Math.round(raw)) : 0;
  if (method === "cash" || p === 0) {
    return { price: p, serviceFee: 0, secureFee: 0, total: p, method, currency };
  }
  // Milestone 42 (B2): the percent branch never drops below the
  // flat fee — before this, $3–$9 foreign items paid a $0 service
  // fee (round(price × 0.05) is 0 there) while the label promised
  // 5%. NGN is unchanged: above its ₦5,000 threshold 5% is always
  // ≥ ₦250, above the ₦150 flat. The SQL twin (pm_fee_breakdown)
  // changes in the same way, so the two sides still agree exactly.
  let serviceFee = Math.round(p * 0.06);
  // Milestone 42 (B2): a new user's grace period waives the
  // SERVICE fee only — the secure fee (the payment cost) still
  // applies. opts.serviceFeeWaived wins when given (the Sell
  // preview passes false: the seller is not the fee payer, the
  // eventual buyer is unknown); otherwise the grace cache
  // decides (Checkout / createOrder call without opts, and the
  // buyer there is the signed-in user). The server trigger
  // enforces the same waiver from the same grace row, so the two
  // sides agree; a stale cache can only ever refuse an order,
  // never charge the wrong fee (see grace.js).
  const waived =
    opts.serviceFeeWaived === true ||
    (opts.serviceFeeWaived === undefined && graceFeeWaived());
  // (2026-12-12 morning check) High-value currencies (KWD/BHD/
  // OMR/JOD): the flat minimum 2 sits above the cap 1, so the
  // fee broke its own cap while the label promised it. Clamp to
  // the cap — pm_fee_breakdown (M56 §17) clamps the same way.
  if (waived) serviceFee = 0;
  const secureFee = 0; // folded into the 6% (2026-12-13)
  return { price: p, serviceFee, secureFee, total: p + serviceFee + secureFee, method, currency };
}

export function formatMoney(amount, currency = "NGN") {
  const symbol = currencySymbol(currency);
  return symbol + Math.round(Number(amount) || 0).toLocaleString("en-NG");
}

export function formatNaira(n) {
  return formatMoney(n, "NGN");
}

// Milestone 20 (APP-16): the fee label strings live here, not as
// hardcoded literals in Sell / ListingDetail / Checkout, so the
// three pages can never drift apart (one used to say "5%" while
// another said something else). The amounts themselves still come
// from feeBreakdown() above.
//
// Milestone 25: the labels are currency-aware — same strings with
// the right symbol, built from the currency's own flat / threshold /
// cap / secure-flat amounts.
export function feeLabels() {
  return {
    serviceFlat: "(6%)", // flat/threshold retired 2026-12-13; kept for label shape
    servicePercent: `(6%)`,
    secure: `(included in the 6%)`,
    cashNoFee: "(cash — no fee)",
  };
}

// NGN labels, kept for existing callers that pass no currency.
export const FEE_LABELS = feeLabels("NGN");

// Which service-fee label goes with this price: flat under the
// threshold, otherwise 5% capped (same rule as feeBreakdown).
// Milestone 42 (B2): the flat label whenever the charged fee IS
// the flat — under the threshold, or where 5% rounds below the
// flat ($3–$29 at the USD rate, flat 2 since Milestone 43). Before
// this the percent label showed next to a flat fee on those prices. During a grace
// window the fee is $0, so the label says so instead of showing
// a 5% / flat label next to a zero amount. opts.serviceFeeWaived
// works as in feeBreakdown (the Sell preview passes false).
export function serviceFeeLabel(price, currency = "NGN", opts = {}) {
  const labels = feeLabels(currency);
  const waived =
    opts.serviceFeeWaived === true ||
    (opts.serviceFeeWaived === undefined && graceFeeWaived());
  if (waived) return "(no service fee — your free days)";
  return labels.servicePercent;
}

// Silent Suggest Price: percentage of the new price by condition.
export const SUGGEST_PRICE = {
  New: 1.0,
  "Like New": 0.85,
  Good: 0.7,
  Fair: 0.5,
  Spoilt: 0.2,
};

export function suggestPrice(newPrice, condition, currency = "NGN") {
  const pct = SUGGEST_PRICE[condition] ?? 0.7;
  const np = Number(newPrice) || 0;
  if (np <= 0) return 0;
  // Night deep check 2026-12-01: the suggestion used to run past
  // the listing price cap — a new price above the cap suggested a
  // price the form then refused. Cap it at the cap for the listing's
  // currency (same ₦50,000,000 conversion as maxPriceFor in
  // listings.js — the formula lives here because listings.js imports
  // from this file, so importing it back would cycle).
  const cap = Math.max(1, Math.round(50000000 / ngnRateFor(currency || "NGN")));
  return Math.min(Math.round(np * pct), cap);
}
