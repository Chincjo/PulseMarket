// Milestone 6 — Payments in MANUAL-ESCROW MODE.
import { ngnRateFor } from "./data";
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
// Shipping zones (estimates). Same state ₦1,500, neighbouring state
// ₦2,500, far state ₦3,500 (the low end of the "₦3,500–4,500" range in
// SHIPPING_ZONES, labelled an estimate at checkout). The exact shipping
// fee is confirmed by the team when the parcel is booked.
// ---------------------------------------------------------------------------

// Neighbouring states, for the states the app's universities sit in.
// (Real Nigerian geography; states outside this list are treated as far.)
const NEIGHBOURING_STATES = {
  Rivers: ["Delta", "Imo"],
  Lagos: ["Ogun"],
  Oyo: ["Osun", "Ogun", "Kwara", "Ondo"],
  Osun: ["Oyo", "Ondo", "Kwara", "Edo"],
  Enugu: ["Anambra"],
  Kaduna: ["Niger", "Plateau", "Kano"],
  Edo: ["Delta", "Ondo"],
  Kwara: ["Oyo", "Osun", "Niger"],
  Ondo: ["Oyo", "Osun", "Edo", "Delta", "Ogun"],
  Imo: ["Rivers", "Anambra"],
  Niger: ["Kaduna", "Kwara", "Plateau"],
  Anambra: ["Enugu", "Imo", "Delta"],
  "Cross River": [],
  Plateau: ["Kaduna", "Niger"],
  Kano: ["Kaduna"],
  Delta: ["Edo", "Rivers", "Anambra", "Ondo"],
  Ogun: ["Lagos", "Oyo", "Ondo"],
};

// Milestone 26 (H3) — shipping is priced in the ORDER's currency,
// exactly matching the database's 5-arg pm_shipping_fee
// (milestone-26 §3a). International (ship-to country differs from
// the seller's) is 0: the team confirms the real price. Domestic
// shipping in ANY country is the NGN zone fee converted into the
// order currency — greatest(1, round(ngnFee / rate)). The old code
// returned 0 for every non-Nigeria domestic shipment (so the
// database refused the order) and charged the raw NGN number as
// foreign currency on Nigeria shipments (a $3,500 shipping fee on a
// USD order). The zone itself still comes from the Nigeria state
// map: outside Nigeria there is no neighbour data, so a
// different-state domestic shipment prices as "far".
export function shippingZone(buyerState, sellerState, buyerCountry = "Nigeria", sellerCountry = "Nigeria", currency = "NGN") {
  // Night deep check 2026-11-29: an UNKNOWN buyer country (an
  // explicit "" — e.g. the verification read failed at checkout)
  // used to fall through to "Nigeria" and price a domestic zone.
  // Unknown is treated like international: the team confirms the
  // fee, instead of charging a Nigerian fee to a buyer who may be
  // anywhere. Callers that pass nothing still get "Nigeria" via
  // the default above.
  if (buyerCountry === "") {
    return {
      key: "international",
      label: "International",
      fee: 0,
      isEstimate: true,
      teamConfirmed: true,
    };
  }
  const buyerC = buyerCountry || "Nigeria";
  const sellerC = sellerCountry || "Nigeria";
  if (buyerC !== sellerC) {
    return {
      key: "international",
      label: "International",
      fee: 0,
      isEstimate: true,
      teamConfirmed: true,
    };
  }
  let ngnFee;
  let key;
  let label;
  let isEstimate;
  if (!buyerState || !sellerState || buyerState === sellerState) {
    ngnFee = 1500;
    key = "same";
    label = "Same state";
    isEstimate = false;
  } else {
    const neighbours = NEIGHBOURING_STATES[sellerState] || [];
    if (neighbours.includes(buyerState)) {
      ngnFee = 2500;
      key = "neighbouring";
      label = "Neighbouring state";
      isEstimate = false;
    } else {
      ngnFee = 3500;
      key = "far";
      label = "Far state";
      isEstimate = true;
    }
  }
  // Convert the NGN zone fee into the order currency. NGN orders are
  // unchanged (rate 1). The fee charged is this converted number —
  // the database enforces exactly it — so the estimate flag stays
  // the zone's own (only "far" is an estimate, as before).
  const fee = Math.max(1, Math.round(ngnFee / ngnRateFor(currency || "NGN")));
  return { key, label, fee, isEstimate, teamConfirmed: false };
}

export function shippingFeeForStates(buyerState, sellerState) {
  return shippingZone(buyerState, sellerState).fee;
}
