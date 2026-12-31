// 2026-12-31 wallet updates (Richard): seller pending is the seller's
// real entitlement inside held money, after PulseMarket fees and the
// carrier/handling split are separated. It is visible but locked:
// only release moves it to available, and only available can be
// withdrawn. Cash orders never enter pending (no fee, no hold).
export function sellerPendingForOrder(order, ledgerRows = []) {
  if (!order || order.payment_method !== "held" ||
      !["held", "shipped", "delivered"].includes(order.status)) return 0;
  const shippingNet = order.gig_direct_pay ? 0 :
    Math.max(0, Number(order.shipping_fee || 0) - Number(order.handling_fee || 0));
  const entitlement = Math.max(0, Number(order.item_price || 0)) + shippingNet;
  let alreadyAvailable = 0, heldNet = 0, refunded = 0;
  for (const r of ledgerRows || []) {
    if (r.order_id !== order.id && r.orderId !== order.id) continue;
    const amt = Number(r.amount || 0);
    if (r.bucket === "held") heldNet += amt;
    if (r.bucket === "available" && ["shipping_advance", "partial_release", "release"].includes(r.kind)) alreadyAvailable += Math.max(0, amt);
    if (r.kind === "refund" && r.bucket === "held" && amt < 0) refunded += -amt;
  }
  if (heldNet <= 0) return 0;
  // Night 2026-12-31: a buyer-fault return refunds the item price
  // but the seller is still owed the shipping remainder — zeroing
  // pending on any refund hid that. Subtract what was refunded:
  // full/seller-fault refunds still land on 0.
  return Math.max(0, entitlement - alreadyAvailable - refunded);
}

