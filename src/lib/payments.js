// Milestone 6 — Payments in MANUAL-ESCROW MODE.
import { gigQuote } from "./gigRates";
//
// There is no payment provider wired into the app. PulseMarket holds the
// buyer's money itself: the buyer transfers to PulseMarket's bank account,
// the PulseMarket team confirms the transfer arrived, the money sits in
// "hold" until the buyer confirms delivery, and only then is it released
// to the seller. That is the whole payment flow for now.
//
// PAYMENTS_MODE = 'manual' is the live mode. 'paystack' is a reserved
// future slot only — Paystack activation was refused (it needs a CAC
// registered business plus escrow authorisation), so there is deliberately
// NO Paystack code, key, SDK or test-mode checkout anywhere in this file
// or in the Milestone 6 code. When that changes, add the provider behind
// this flag; do not bolt it onto the manual flow.
export const PAYMENTS_MODE = "manual";

// The PulseMarket team's support inbox. The owner is identified by this
// email in the database rules and in the order actions (only this account
// can confirm a bank transfer arrived or release held money).
export const OWNER_EMAIL = "pulsemarketsupport@gmail.com";

// Night deep check 2026-12-06: is this email the owner's? Gmail
// treats dots in the local part as invisible, so
// pulsemarket.support@gmail.com is the SAME mailbox as
// pulsemarketsupport@gmail.com — but Supabase stores the literal
// spelling the student signed up with, so an exact === comparison
// locks the owner out of /admin (and every owner-only action) if
// they signed up with the dotted spelling. Compare the normalised
// form instead: lowercase, trimmed, dots stripped from the local
// part for Gmail/Googlemail addresses. Only the owner's own mailbox
// ever matches — any other address still fails, dots or not. The
// database side (pm_is_owner) is normalised the same way in
// supabase/milestone-44.sql.
export function isOwnerEmail(email) {
  if (typeof email !== "string") return false;
  const clean = email.trim().toLowerCase();
  if (clean === OWNER_EMAIL) return true;
  const at = clean.lastIndexOf("@");
  if (at <= 0) return false;
  let domain = clean.slice(at + 1);
  if (domain === "googlemail.com") domain = "gmail.com";
  if (domain !== "gmail.com") return false;
  const local = clean.slice(0, at).replace(/\./g, "");
  return `${local}@${domain}` === OWNER_EMAIL;
}

// PulseMarket's bank account for held payments. All fields are blank on
// purpose: NEVER invent a bank account number. The owner fills these in
// once the real account is ready. Until then the checkout and order pages
// say transfer details are shared by the PulseMarket team by email.
export const PULSEMARKET_BANK = {
  bank: "",
  accountNumber: "",
  accountName: "PulseMarket",
};

export function bankDetailsReady() {
  return Boolean(PULSEMARKET_BANK.bank && PULSEMARKET_BANK.accountNumber);
}

// Milestone 25 — bank details for a currency. The PulseMarket bank
// account is NGN (Moniepoint) only and its fields stay blank on
// purpose (never invent an account number). For any non-NGN order
// there are no bank details in the app — the team shares payment
// details by email instead.
export function bankDetailsFor(currency) {
  if (currency && currency !== "NGN") {
    return {
      ready: false,
      note: "The PulseMarket team will share payment details by email.",
    };
  }
  return {
    ready: bankDetailsReady(),
    bank: PULSEMARKET_BANK.bank,
    accountNumber: PULSEMARKET_BANK.accountNumber,
    accountName: PULSEMARKET_BANK.accountName,
    note: bankDetailsReady()
      ? null
      : "The PulseMarket team will share payment details by email.",
  };
}

// ---------------------------------------------------------------------------
// Shipping: real GIG Basic tariff by parcel weight + station zone
// (src/lib/gigRates.js, server twin SQL88 pm_gig_rate). Unknown
// zone pair / unmapped state / >50kg / international = fee 0,
// teamConfirmed: the team sets the exact carrier fee before money
// is held. Missing parcel weight (old listing) = blocked: shipping
// checkout cannot proceed until the seller adds the weight — the
// fee is never guessed.
// ---------------------------------------------------------------------------
export function shippingZone(buyerState, sellerState, buyerCountry = "Nigeria", sellerCountry = "Nigeria", currency = "NGN", weightKg = null) {
  return gigQuote({ sellerState, buyerState, weightKg, sellerCountry, buyerCountry, currency });
}

export function shippingFeeForStates(buyerState, sellerState, weightKg = null) {
  return shippingZone(buyerState, sellerState, "Nigeria", "Nigeria", "NGN", weightKg).fee;
}
