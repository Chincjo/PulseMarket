import assert from "node:assert";
// wallet.js imports supabase client; test the pure maths via a tiny
// local copy of the formula inputs is avoided — import the real fn
// only if env-free import works in this repo setup.
const { sellerPendingForOrder } = await import("../src/lib/walletMath.js");
const { moneyJourney } = await import("../src/lib/moneyJourney.js");
const order = { id:"o1", payment_method:"held", status:"held", item_price:5000,
  service_fee:300, secure_fee:0, shipping_fee:1050, handling_fee:50, total:6350, currency:"NGN" };
const hold = [{ order_id:"o1", bucket:"held", kind:"hold", amount:6350 }];
// ₦5,000 item + ₦1,000 net shipping; ₦300 fee + ₦50 handling separated.
assert.equal(sellerPendingForOrder(order, hold), 6000);
assert.equal(sellerPendingForOrder({ ...order, gig_direct_pay:true }, hold), 5000);
assert.equal(sellerPendingForOrder({ ...order, payment_method:"cash" }, hold), 0);
assert.equal(sellerPendingForOrder(order, [...hold,
  { order_id:"o1", bucket:"available", kind:"shipping_advance", amount:525 }]), 5475);
assert.equal(sellerPendingForOrder(order, [...hold,
  { order_id:"o1", bucket:"held", kind:"refund", amount:-6350 }]), 0);
const j = moneyJourney({ ...order, delivery_method:"shipping" }, "seller");
assert.equal(j.money.buyerPaid, 6350);
assert.equal(j.money.serviceFee, 300);
assert.equal(j.money.sellerPending, 6000);
// Buyer-fault return: item refunded, shipping remainder still pending.
assert.equal(sellerPendingForOrder(order, [...hold,
  { order_id:"o1", bucket:"held", kind:"refund", amount:-5000 }]), 1000);
console.log("wallet-updates tests pass");
