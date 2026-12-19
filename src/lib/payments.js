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
// Shipping zones (estimates). Same state ₦1,500, neighbouring state
// ₦2,500, far state ₦3,500 (the low end of the "₦3,500–4,500" range in
// SHIPPING_ZONES, labelled an estimate at checkout). The exact shipping
// fee is confirmed by the team when the parcel is booked.
// ---------------------------------------------------------------------------

// Neighbouring states — the full Nigerian map: all 36 states plus
// the FCT ("FCT - Abuja", the exact string in NIGERIAN_STATES).
// Morning deep check 2026-12-04: only the 17 university states were
// mapped, so any lane touching an unlisted state (Benue, Ebonyi,
// Akwa Ibom, Taraba, Cross River's real neighbours and the rest)
// priced as "far" ₦3,500 instead of neighbouring ₦2,500 — up to
// ₦1,000 overcharged, and checkout to all 36 states + FCT has been
// possible since the night of 2026-12-03, so real buyers hit it.
// The list is symmetric (every pair appears in both states' lists)
// and matches the database copy in pm_shipping_fee (milestone-36
// carries the same list) — the app and the server must agree on the
// fee. Two old entries were wrong and are removed: Oyo–Ondo and
// Osun–Edo share no border; Cross River was listed with no
// neighbours at all. States outside this list are treated as far.
// (Real Nigerian geography; the FCT key is "FCT - Abuja".)
const NEIGHBOURING_STATES = {
  Abia: ["Anambra", "Imo", "Rivers", "Akwa Ibom", "Ebonyi", "Cross River", "Enugu"],
  Adamawa: ["Taraba", "Gombe", "Borno"],
  "Akwa Ibom": ["Abia", "Cross River", "Rivers"],
  Anambra: ["Enugu", "Imo", "Abia", "Delta", "Kogi", "Edo"],
  Bauchi: ["Kano", "Jigawa", "Yobe", "Gombe", "Taraba", "Plateau", "Kaduna"],
  Bayelsa: ["Rivers", "Delta"],
  Benue: ["Nasarawa", "Taraba", "Cross River", "Ebonyi", "Enugu", "Kogi"],
  Borno: ["Yobe", "Gombe", "Adamawa"],
  "Cross River": ["Benue", "Ebonyi", "Abia", "Akwa Ibom"],
  Delta: ["Edo", "Ondo", "Anambra", "Imo", "Rivers", "Bayelsa"],
  Ebonyi: ["Enugu", "Abia", "Cross River", "Benue"],
  Edo: ["Delta", "Ondo", "Kogi", "Anambra"],
  Ekiti: ["Ondo", "Osun", "Kwara", "Kogi"],
  Enugu: ["Anambra", "Ebonyi", "Benue", "Kogi", "Abia"],
  "FCT - Abuja": ["Niger", "Kaduna", "Nasarawa", "Kogi"],
  Gombe: ["Bauchi", "Yobe", "Borno", "Adamawa", "Taraba"],
  Imo: ["Anambra", "Rivers", "Abia", "Delta"],
  Jigawa: ["Kano", "Bauchi", "Yobe", "Katsina"],
  Kaduna: ["Niger", "Katsina", "Kano", "Plateau", "Nasarawa", "FCT - Abuja", "Zamfara", "Bauchi"],
  Kano: ["Kaduna", "Katsina", "Jigawa", "Bauchi", "Plateau"],
  Katsina: ["Kaduna", "Kano", "Jigawa", "Zamfara"],
  Kebbi: ["Sokoto", "Zamfara", "Niger"],
  Kogi: ["Niger", "Kwara", "Ekiti", "Ondo", "Edo", "Anambra", "Enugu", "Benue", "Nasarawa", "FCT - Abuja"],
  Kwara: ["Niger", "Kogi", "Ekiti", "Osun", "Oyo"],
  Lagos: ["Ogun"],
  Nasarawa: ["Kaduna", "Plateau", "Taraba", "Benue", "Kogi", "FCT - Abuja", "Niger"],
  Niger: ["Kwara", "Kogi", "FCT - Abuja", "Kaduna", "Zamfara", "Kebbi", "Nasarawa", "Plateau"],
  Ogun: ["Lagos", "Oyo", "Osun", "Ondo"],
  Ondo: ["Edo", "Delta", "Ogun", "Osun", "Ekiti", "Kogi"],
  Osun: ["Oyo", "Kwara", "Ekiti", "Ondo", "Ogun"],
  Oyo: ["Kwara", "Osun", "Ogun"],
  Plateau: ["Kaduna", "Kano", "Bauchi", "Taraba", "Nasarawa", "Niger"],
  Rivers: ["Imo", "Abia", "Akwa Ibom", "Delta", "Bayelsa"],
  Sokoto: ["Zamfara", "Kebbi"],
  Taraba: ["Adamawa", "Gombe", "Bauchi", "Plateau", "Nasarawa", "Benue"],
  Yobe: ["Bauchi", "Gombe", "Borno", "Jigawa"],
  Zamfara: ["Sokoto", "Katsina", "Kaduna", "Niger", "Kebbi"],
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
  // Morning deep check 2026-12-14: normalise like the server
  // (M71) — "nigeria" vs "Nigeria" priced international ₦0 in the
  // app while the server derived the domestic fee and refused.
  const normCountry = (s) => String(s || "").trim().toLowerCase().replace(/\s+/g, " ");
  const buyerC = normCountry(buyerCountry) || "nigeria";
  const sellerC = normCountry(sellerCountry) || "nigeria";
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
  // Night deep check 2026-12-04: states are free text outside the
  // Nigerian list — the seller's region is typed at Sell time and
  // the buyer types the ship-to state at checkout — so "Greater
  // Accra" vs "greater accra" (or a trailing space) used to price
  // as "far" instead of same-state, and "ogun" vs "Ogun" missed
  // the neighbour list entirely. Compare trimmed and lowercased on
  // both sides, and find the seller's map key the same way (the
  // map keys are exact-case Nigerian names). The database copy in
  // pm_shipping_fee (milestone-37 §2) normalises the same way, so
  // the app and the server still agree on the fee.
  const normState = (s) => String(s || "").trim().toLowerCase();
  if (!normState(buyerState) || !normState(sellerState) || normState(buyerState) === normState(sellerState)) {
    ngnFee = 1500;
    key = "same";
    label = "Same state";
    isEstimate = false;
  } else {
    const sellerKey = Object.keys(NEIGHBOURING_STATES).find(
      (k) => k.toLowerCase() === normState(sellerState)
    );
    const neighbours = (sellerKey ? NEIGHBOURING_STATES[sellerKey] : []).map((n) => n.toLowerCase());
    if (neighbours.includes(normState(buyerState))) {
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
