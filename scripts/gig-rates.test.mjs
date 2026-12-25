// Node test: real GIG Basic rates (run: node scripts/gig-rates.test.mjs)
import assert from "node:assert";
import { gigQuote, gigCarrierRateNgn } from "../src/lib/gigRates.js";

const q = (sellerState, buyerState, weightKg, extra = {}) =>
  gigQuote({ sellerState, buyerState, weightKg, ...extra });

// 0–2kg zones 1–4: carrier 4959/5803/6436/7596,
// +5% handling totals 5207/6093/6758/7976.
for (const [to, zone, carrier, total] of [
  ["Rivers", 1, 4959, 5207],   // PHC -> PHC same station
  ["Bayelsa", 2, 5803, 6093],  // PHC -> Yenagoa
  ["Lagos", 3, 6436, 6758],    // PHC -> Lagos
  ["Kano", 4, 7596, 7976],     // PHC -> Kano
]) {
  const r = q("Rivers", to, 2);
  assert.equal(r.zone, zone, to);
  assert.equal(r.carrierFee, carrier, to);
  assert.equal(r.handlingFee, total - carrier, to);
  assert.equal(r.shippingTotal, total, to);
  assert.equal(r.teamConfirmed, false, to);
}
// Light parcel prices as 0–2kg flat.
assert.equal(q("Rivers", "Lagos", 0.5).carrierFee, 6436);
// Heavier: PH -> Lagos 5kg zone 3 = 14045 + 702 handling = 14747.
const heavy = q("Rivers", "Lagos", 5);
assert.equal(heavy.carrierFee, 14045);
assert.equal(heavy.shippingTotal, 14747);
// Between sparse steps rounds UP (6kg -> 7kg step, zone 3 15545).
assert.equal(q("Rivers", "Lagos", 6).carrierFee, 15545);
// Reverse pair prices the same (matrix pair).
assert.equal(q("Lagos", "Rivers", 2).carrierFee, 6436);
// Unknown pair / unmapped / ambiguous: team confirms, fee 0, never guessed.
for (const [from, to, w] of [
  ["Rivers", "Kogi", 2], ["Delta", "Lagos", 2], ["Rivers", "Ogun", 2],
  ["Enugu", "Lagos", 2], ["Rivers", "Lagos", 60],
]) {
  const r = q(from, to, w);
  assert.equal(r.teamConfirmed, true, `${from}->${to} ${w}kg`);
  assert.equal(r.fee, 0); assert.equal(r.shippingTotal, 0);
}
// Old listing, no weight: shipping blocked, never guessed.
for (const w of [null, undefined, 0, -1, ""]) {
  const r = q("Rivers", "Lagos", w);
  assert.equal(r.blocked, true); assert.equal(r.reason, "missing_weight");
  assert.equal(r.fee, 0);
}
// International: manual/team-confirmed even with weight.
const intl = q("Rivers", "Accra", 2, { buyerCountry: "Ghana" });
assert.equal(intl.teamConfirmed, true); assert.equal(intl.fee, 0);
// Table sanity: every zone rises with weight.
for (let z = 1; z <= 4; z++) {
  let prev = 0;
  for (const w of [2, 2.5, 3, 4, 5, 7, 10, 20, 50]) {
    const r = gigCarrierRateNgn(z, w);
    assert.ok(r > prev, `zone ${z} ${w}kg`); prev = r;
  }
}
console.log("gig-rates: all assertions passed");
