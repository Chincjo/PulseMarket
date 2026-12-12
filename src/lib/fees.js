// PulseMarket fee rules. Cash face-to-face deals have NO fee.
// Held / in-app payments: service fee + secure payment fee, both buyer-paid.
// Seller always keeps the full item price.
//
// Milestone 25 — currency-aware, SAME formula as the database
// (pm_fee_breakdown). NGN constants: flat 150, threshold 5000, cap 2000,
// secure flat 100. For currency C with rate R = NGN per 1 unit of C:
//   flat = max(2, round(150 / R)); threshold = max(1, round(5000 / R));
//   cap = max(1, ceil(2000 / R)); secureFlat = max(1, round(100 / R)).
// Cash or price 0 → 0 / 0. Else service = price < threshold ? flat
// : max(flat, min(round(price * 0.05), cap)) — Milestone 42 (B2):
// the percent branch never drops below the flat fee, so $3–$9
// foreign items pay the flat fee instead of $0. Milestone 43:
// the flat fee minimum is 2, not 1 (Richard, 2026-12-06 — $2 is
// the reasonable amount buyers will pay; $3 would cost more than
// the item on the cheapest listings). NGN is unchanged: its flat
// is ₦150, above the minimum. Secure =
// round(price * 0.015) + secureFlat. A new user's grace period
// waives the service fee only (see grace.js).
// Check: USD @1450 → 2 / 3 / 2 / 1, so $3 held → service 2, secure 1;
// $100 held → service 2, secure 3. NGN @1 → 150 / 5000 / 2000 / 100.
import { currencySymbol, ngnRateFor } from "./data";
import { graceFeeWaived } from "./grace";

export function feeBreakdown(price, method, currency = "NGN", opts = {}) {
  const raw = Number(price); const p = Number.isFinite(raw) ? Math.max(0, Math.round(raw)) : 0;
  if (method === "cash" || p === 0) {
    return { price: p, serviceFee: 0, secureFee: 0, total: p, method, currency };
  }
  const R = ngnRateFor(currency);
  const cap = Math.max(1, Math.ceil(2000 / R));
  const flat = Math.min(cap, Math.max(2, Math.round(150 / R))); // Night 2026-12-12: label must match clamped charge (KWD-class)
  const threshold = Math.max(1, Math.round(5000 / R));
  const secureFlat = Math.max(1, Math.round(100 / R));
  // Milestone 42 (B2): the percent branch never drops below the
  // flat fee — before this, $3–$9 foreign items paid a $0 service
  // fee (round(price × 0.05) is 0 there) while the label promised
  // 5%. NGN is unchanged: above its ₦5,000 threshold 5% is always
  // ≥ ₦250, above the ₦150 flat. The SQL twin (pm_fee_breakdown)
  // changes in the same way, so the two sides still agree exactly.
  let serviceFee = p < threshold ? flat : Math.max(flat, Math.min(Math.round(p * 0.05), cap));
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
  serviceFee = Math.min(serviceFee, cap);
  if (waived) serviceFee = 0;
  const secureFee = Math.round(p * 0.015) + secureFlat;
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
export function feeLabels(currency = "NGN") {
  const R = ngnRateFor(currency);
  const cap = Math.max(1, Math.ceil(2000 / R));
  const flat = Math.min(cap, Math.max(2, Math.round(150 / R))); // Night 2026-12-12: label must match clamped charge (KWD-class)
  const threshold = Math.max(1, Math.round(5000 / R));
  const secureFlat = Math.max(1, Math.round(100 / R));
  const sym = currencySymbol(currency);
  return {
    serviceFlat: `(flat ${sym}${flat.toLocaleString("en-NG")} under ${sym}${threshold.toLocaleString("en-NG")})`,
    servicePercent: `(5%, capped at ${sym}${cap.toLocaleString("en-NG")})`,
    secure: `(1.5% + ${sym}${secureFlat.toLocaleString("en-NG")})`,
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
  const R = ngnRateFor(currency);
  const flat = Math.max(2, Math.round(150 / R));
  const threshold = Math.max(1, Math.round(5000 / R));
  const p = Number(price) || 0;
  if (p < threshold || Math.round(p * 0.05) < flat) return labels.serviceFlat;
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
