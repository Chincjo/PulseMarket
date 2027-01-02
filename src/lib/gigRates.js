// Real GIG e-commerce Basic tariff (Dec 2026 rate card, extracted
// 2026-12-22): 2% rank discount + 7.5% VAT already included.
// Buyer pays carrier rate + 5% PulseMarket handling, shown openly.
// Only weight steps and station zone pairs actually extracted from
// GIG's PDFs are priced here. Anything else (unknown station pair,
// unmapped/ambiguous state, >50kg, missing weight) is NEVER guessed:
// it goes to the team to confirm the exact fee before money is held
// (setConfirmedShippingFee), or shipping checkout is blocked until
// the seller adds the parcel weight. Server twin: SQL88
// pm_gig_rate() — keep both sides identical.
import { isKnownCurrency, ngnRateFor } from "./data.js";

export const MAX_PARCEL_WEIGHT_KG = 200;
export const GIG_WEIGHT_CHOICES = [0.5, 1, 2, 3, 5, 10];

// [upToKg, zone1, zone2, zone3, zone4] NGN carrier, VAT included.
// Sparse steps above 3kg are deliberate: a weight between steps
// rounds UP to the next extracted step (conservative, never low).
export const GIG_BASIC_RATES = [
  [2, 4959, 5803, 6436, 7596],
  [2.5, 6457, 8168, 8641, 11090],
  [3, 7102, 8813, 10769, 12446],
  [4, 8286, 9997, 12440, 14168],
  [5, 9900, 11181, 14045, 15631],
  [7, 12590, 13333, 15545, 17353],
  [10, 16034, 16561, 19249, 19936],
  [20, 26257, 26784, 29472, 30159],
  [50, 40775, 44790, 46452, 49672],
];

export function validParcelWeightKg(v) {
  const n = Number(v);
  return Number.isFinite(n) && n > 0 && n <= MAX_PARCEL_WEIGHT_KG ? n : null;
}
export const roundKg=(v)=>Math.round(Number(v)*100)/100;
export function weightBreakdown(l={}) {
  const total=validParcelWeightKg(l.parcel_weight_kg);
  const normal=validParcelWeightKg(l.item_weight_kg);
  const packaging=l.packaging_weight_kg==null?null:Number(l.packaging_weight_kg);
  const split=normal&&Number.isFinite(packaging)&&packaging>=0;
  return {normal:split?roundKg(normal):null,packaging:split?roundKg(packaging):null,
    total:split?roundKg(roundKg(normal)+roundKg(packaging)):(total?roundKg(total):null),splitKnown:!!split};
}
export const fmtKg=(v)=>v==null?"—":`${roundKg(v)}kg`;
export function weightLine(l) {
  const w=weightBreakdown(l); if(!w.total) return "Parcel weight not added yet";
  return w.splitKnown?`Normal ${fmtKg(w.normal)} + packaging ${fmtKg(w.packaging)} = total ${fmtKg(w.total)}`
    :`Total parcel weight ${fmtKg(w.total)} (normal/packaging split not added)`;
}
export function weightFields(v={}) {
  if(v.totalOnly) { const t=validParcelWeightKg(v.total); return {item_weight_kg:null,packaging_weight_kg:null,parcel_weight_kg:t?roundKg(t):null}; }
  const n=validParcelWeightKg(v.normal), pk=(v.packaging===""||v.packaging==null)?NaN:Number(v.packaging); // 2026-12-24 blank packaging is missing, not 0kg (type 0 if truly none)
  if(!n||!Number.isFinite(pk)||pk<0) return {item_weight_kg:null,packaging_weight_kg:null,parcel_weight_kg:null};
  // Parcel from the ROUNDED parts, so displayed total = charged step.
  return {item_weight_kg:roundKg(n),packaging_weight_kg:roundKg(pk),parcel_weight_kg:validParcelWeightKg(roundKg(roundKg(n)+roundKg(pk)))};
}

// State -> GIG station, only where the mapping is clear. Capitals
// win where a state has several stations (Edo=Benin, Anambra=Awka,
// Abia=Umuahia, Osun=Osogbo, Kaduna=Kaduna city). Delta (Warri vs
// Asaba) and states with no listed station (Kogi, Ogun, Ekiti,
// Nasarawa, Niger, Benue, Ebonyi, Adamawa, Bauchi, Borno, Gombe,
// Jigawa, Katsina, Kebbi, Sokoto, Taraba, Yobe, Zamfara) are left
// unmapped on purpose: team confirms the exact fee, never a guess.
export const STATE_TO_GIG_STATION = {
  abia: "UHA", "akwa ibom": "UYO", anambra: "AWK", bayelsa: "YEN",
  "cross river": "CAL", edo: "BNI", enugu: "ENU", "fct - abuja": "ABV",
  imo: "ORI", kaduna: "KAD", kano: "KAN", kwara: "ILR", lagos: "LOS",
  ondo: "AKE", osun: "OSO", oyo: "IBA", plateau: "JOS", rivers: "PHC",
};
// A free-text region that IS a station city maps exactly (ordinary
// sellers / ship-to regions), including Delta's two stations.
const CITY_TO_GIG_STATION = {
  aba: "ABA", abuja: "ABV", akure: "AKE", asaba: "ASA", auchi: "AUC",
  awka: "AWK", benin: "BNI", "benin city": "BNI", calabar: "CAL",
  ekpoma: "EKP", enugu: "ENU", ibadan: "IBA", ife: "IFE", "ile-ife": "IFE",
  ilorin: "ILR", jos: "JOS", kaduna: "KAD", kano: "KAN", lagos: "LOS",
  nnewi: "NNI", onitsha: "ONA", owerri: "ORI", osogbo: "OSO",
  "port harcourt": "PHC", warri: "QRW", umuahia: "UHA", uyo: "UYO",
  yenagoa: "YEN", zaria: "ZRI",
};
export const GIG_STATION_NAMES = {
  ABA: "Aba", ABV: "Abuja", AKE: "Akure", ASA: "Asaba", AUC: "Auchi",
  AWK: "Awka", BNI: "Benin", CAL: "Calabar", EKP: "Ekpoma", ENU: "Enugu",
  IBA: "Ibadan", IFE: "Ife", ILR: "Ilorin", JOS: "Jos", KAD: "Kaduna",
  KAN: "Kano", LOS: "Lagos", NNI: "Nnewi", ONA: "Onitsha", ORI: "Owerri",
  OSO: "Osogbo", PHC: "Port Harcourt", QRW: "Warri", UHA: "Umuahia",
  UYO: "Uyo", YEN: "Yenagoa", ZRI: "Zaria",
};

const norm = (s) => String(s || "").trim().toLowerCase().replace(/\s+/g, " ");
export function gigStationFor(stateOrCity) {
  const k = norm(stateOrCity);
  return STATE_TO_GIG_STATION[k] || CITY_TO_GIG_STATION[k] || null;
}

// Zone pairs extracted from the tariff matrix examples only
// (symmetric: a matrix pair prices both directions). Same station
// is Zone 1. Every other pair is unknown -> team confirms.
const ZONE_PAIRS = {};
for (const [a, b, z] of [
  ["PHC", "LOS", 3], ["PHC", "ABV", 3],
  ["PHC", "QRW", 2], ["PHC", "YEN", 2], ["PHC", "UYO", 2],
  ["PHC", "ORI", 2], ["PHC", "ASA", 2], ["PHC", "ABA", 2],
  ["PHC", "KAN", 4], ["PHC", "KAD", 4], ["PHC", "JOS", 4],
  ["PHC", "ZRI", 4], ["PHC", "ILR", 4],
  ["LOS", "IBA", 2], ["LOS", "AKE", 2], ["LOS", "BNI", 2], ["LOS", "QRW", 2],
  ["LOS", "ABV", 3],
  ["LOS", "KAN", 4], ["LOS", "KAD", 4], ["LOS", "JOS", 4],
  ["ABV", "JOS", 2], ["ABV", "KAD", 2], ["ABV", "KAN", 2], ["ABV", "ZRI", 2],
]) { ZONE_PAIRS[`${a}>${b}`] = z; ZONE_PAIRS[`${b}>${a}`] = z; }

export function gigZone(fromStation, toStation) {
  if (!fromStation || !toStation) return null;
  if (fromStation === toStation) return 1;
  return ZONE_PAIRS[`${fromStation}>${toStation}`] || null;
}

// NGN carrier rate for a zone + weight, or null when the extracted
// table cannot price it (>50kg). Weight rounds up to the next step.
export function gigCarrierRateNgn(zone, weightKg) {
  const w = validParcelWeightKg(weightKg);
  if (!zone || !w || w > 50) return null;
  const row = GIG_BASIC_RATES.find(([upTo]) => w <= upTo);
  return row ? row[zone] : null;
}

const team = (reason, extra = {}) => ({
  key: "team", label: "Shipping to be confirmed", fee: 0, carrierFee: 0,
  handlingFee: 0, shippingTotal: 0, isEstimate: true, teamConfirmed: true,
  reason, ...extra,
});

// Quote for checkout / createOrder. `fee` stays the carrier part
// (existing callers add 5% handling); carrierFee/handlingFee/
// shippingTotal carry the open breakdown. teamConfirmed quotes have
// fee 0: the order reserves, the team sets the exact carrier fee
// with setConfirmedShippingFee, and money cannot be held before
// that (confirmReceipt + SQL88 hold guard).
export function gigQuote({ sellerState, buyerState, weightKg,
  sellerCountry = "Nigeria", buyerCountry = "Nigeria", currency = "NGN" } = {}) {
  // Night deep check 2026-12-29: an explicitly blank/null buyer
  // country is unknown, not Nigeria — team confirms the fee. (The
  // "Nigeria" default above only covers callers that omit it.)
  if (buyerCountry == null || !String(buyerCountry).trim())
    return team("unknown_country", { key: "international", label: "International" });
  // Night 2026-12-30: same for a blank/null seller country — unknown
  // is not Nigeria; the team confirms the fee instead of a guess.
  if (sellerCountry == null || !String(sellerCountry).trim())
    return team("unknown_country", { key: "international", label: "International" });
  const sellerC = norm(sellerCountry);
  const buyerC = norm(buyerCountry);
  if (sellerC !== buyerC) return team("international", { key: "international", label: "International" });
  if (sellerC !== "nigeria") return team("non_nigeria_domestic");
  const w = validParcelWeightKg(weightKg);
  if (!w) return { ...team("missing_weight"), blocked: true,
    label: "Parcel weight needed" };
  const from = gigStationFor(sellerState);
  const to = gigStationFor(buyerState);
  const zone = gigZone(from, to);
  if (!zone) return team(!from || !to ? "unmapped_state" : "unknown_pair",
    { fromStation: from, toStation: to, weightKg: w });
  const ngn = gigCarrierRateNgn(zone, w);
  if (!ngn) return team("over_50kg", { zone, fromStation: from, toStation: to, weightKg: w });
  const cur = String(currency || "NGN").trim().toUpperCase();
  if (!isKnownCurrency(cur)) return team("unknown_currency", { zone, weightKg: w });
  const carrierFee = Math.max(1, Math.round(ngn / ngnRateFor(cur)));
  const handlingFee = Math.round(carrierFee * 0.05);
  return {
    key: "gig", label: "Shipping", zone,
    fromStation: from, toStation: to, weightKg: w,
    fee: carrierFee, carrierFee, handlingFee,
    shippingTotal: carrierFee + handlingFee,
    isEstimate: true, teamConfirmed: false, blocked: false,
  };
}
