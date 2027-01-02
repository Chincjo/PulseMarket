// Money Journey: display-only mapping from real order status.
// Never moves money, never settles a dispute. Richard + Rio handle
// disputes outside the app; this only summarises where things stand.
const at = (order, ...keys) => keys.map((k) => order?.[k]).find(Boolean) || null;

export function moneyJourney(order, role = "buyer", disputeOutcome = null) {
  if (!order) return { mode: "empty", steps: [], current: -1, action: null };
  const cash = order.payment_method === "cash";
  const meetup = order.delivery_method === "meetup";
  const ended = ["cancelled", "refunded"].includes(order.status);
  // 2027-01-02: an ended/released order is not "paused" — a stale
  // frozen flag on it must not show a dispute pause or block the
  // ended/released wording.
  const paused = !ended && order.status !== "released"
    && Boolean(order.frozen || order.return_status === "opened");
  // 2026-12-27: these resolved outcomes stop auto-release in the DB
  // (team finishes by hand) — never promise the 48h release for them.
  const manualFinish = ["refund_return", "release_part", "other"].includes(disputeOutcome);

  let steps, current;
  if (cash) {
    steps = [
      { key: "meet", label: "Meet the seller", note: "Agree a safe public place.", time: at(order, "created_at") },
      { key: "inspect", label: "Inspect the item", note: "Check it well before you pay.", time: null },
      { key: "pay", label: "Pay cash face to face", note: "No fee. PulseMarket holds no money.", time: at(order, "delivered_at") },
    ];
    current = order.status === "delivered" ? 3 : 0;
  } else if (meetup) {
    steps = [
      { key: "held", label: "Money held", note: "PulseMarket holds it until you confirm.", time: at(order, "held_at", "paid_at") },
      { key: "meet", label: "Meet and inspect", note: "Scan the seller code, check the item.", time: null },
      { key: "confirm", label: "Buyer confirms", note: "Only confirm when the item is right.", time: at(order, "delivered_at") },
      { key: "paid", label: "Seller paid", note: "Held money is released to the seller.", time: at(order, "released_at") },
    ];
    current = { reserved: 0, paid: 0, held: 1, shipped: 1, delivered: 3, released: 4 }[order.status] ?? 0;
  } else {
    steps = [
      { key: "held", label: "Money held", note: "PulseMarket holds it until you confirm.", time: at(order, "held_at", "paid_at") },
      { key: "drop", label: "Seller drops parcel", note: "Seller drops it at the assigned park.", time: at(order, "shipping_proof_at") },
      { key: "moving", label: "Parcel moving", note: "Follow checkpoint stops on Tracking.", time: at(order, "shipped_at", "shipping_proof_at") },
      { key: "confirm", label: "Buyer checks & confirms", note: "Inspect first. Do not confirm early.", time: at(order, "delivered_at") },
      { key: "paid", label: "Seller paid", note: "Held money is released to the seller.", time: at(order, "released_at") },
    ];
    current = { reserved: 0, paid: 0, held: 1, shipped: 2, delivered: 4, released: 5 }[order.status] ?? 0;
  }
  if (!cash && ["reserved","paid"].includes(order.status)) {
    steps[0] = { ...steps[0], label: order.status === "paid" ? "Awaiting confirmation" : "Pay through the app",
      note: order.status === "paid" ? "Buyer says they paid — money is held only after the team confirms it arrived." : "Money is not held yet." };
  }
  if (order.gig_direct_pay) steps = steps.map((s) => s.key === "paid" ? { ...s, note: "Seller receives the item price. PulseMarket pays GIG directly — no shipping advance." } : s);
  if (ended) current = -1;

  const who = {
    reserved: cash ? "Buyer and seller: agree where to meet." : role === "buyer" ? "Next: you pay through the app." : "Next: buyer pays through the app.",
    paid: "Next: PulseMarket team confirms the transfer arrived.",
    held: meetup ? "Next: buyer and seller meet and inspect." : role === "seller" ? "Next: you drop the parcel at the assigned park." : "Next: seller drops the parcel at the assigned park.",
    shipped: "Next: parcel moves. Buyer checks it on arrival.",
    delivered: cash ? "Done. Cash was settled face to face." : manualFinish ? "Next: the PulseMarket team finishes this by hand — no automatic release." : "Next: seller is paid. If the buyer does nothing, held money auto-releases 48 hours after delivery.",
    released: "Done. Seller has been paid.",
    cancelled: "This order was cancelled.",
    refunded: "This order was refunded.",
  }[order.status] || "Next step will show here.";

  // 2026-12-31: order money timeline amounts. Display only; the
  // ledger remains truth. Seller pending excludes buyer fees and,
  // on GIG direct-pay, carrier money (Richard pays GIG himself).
  // 2027-01-02: callers pass the order row only (no ledger), so
  // pending cannot normally subtract advance/partial/refund. If a
  // caller does supply those amounts (fields or ledgerRows),
  // subtract them; otherwise pending is the full entitlement.
  const ledgerRows = Array.isArray(order.ledgerRows) ? order.ledgerRows : [];
  const alreadyOut = ledgerRows.reduce((sum, r) => {
    const amt = Number(r?.amount || 0);
    if (r?.bucket === "available" && ["shipping_advance", "partial_release"].includes(r?.kind)) return sum + Math.max(0, amt);
    if (r?.kind === "refund" && r?.bucket === "held" && amt < 0) return sum - amt;
    return sum;
  }, 0)
    + Math.max(0, Number(order.shipping_advance_amount || 0))
    + Math.max(0, Number(order.partial_release_amount || 0))
    + Math.max(0, Number(order.refund_amount || 0));
  const money = cash ? null : {
    buyerPaid: Number(order.total || 0),
    serviceFee: Number(order.service_fee || 0) + Number(order.secure_fee || 0),
    shipping: Number(order.shipping_fee || 0),
    handling: Number(order.handling_fee || 0),
    sellerPending: ["held","shipped","delivered"].includes(order.status)
      ? Math.max(0, Number(order.item_price || 0) + (order.gig_direct_pay ? 0 : Math.max(0, Number(order.shipping_fee || 0) - Number(order.handling_fee || 0))) - alreadyOut) : 0,
    currency: order.currency || "NGN",
    state: ended ? "ended" : order.status === "released" ? "released"
      : ["held","shipped","delivered"].includes(order.status) ? "held"
      : order.status === "paid" ? "awaiting_confirmation" : "not_paid",
  };
  return {
    money,
    mode: cash ? "Cash · face to face" : meetup ? "Held money · meetup" : "Held money · shipping",
    steps: steps.map((s, i) => ({ ...s, state: ended ? "todo" : i < current ? "done" : i === current ? "current" : "todo" })),
    current, ended, paused,
    pauseNote: manualFinish && !ended && order.status !== "released"
      ? "The team finishes this dispute outcome by hand — held money does not auto-release."
      : paused && order.frozen
      ? "Paused: a dispute is open, so the money stays frozen. Richard and the team review it — summary only here, nothing is settled automatically."
      : paused && order.return_status === "opened"
        ? "Paused: a return is open, so release waits until the PulseMarket team resolves it."
        : null,
    action: paused ? "Wait for the PulseMarket team. Do not confirm or release anything." : manualFinish && !ended && order.status !== "released" ? "Wait for the PulseMarket team to finish this by hand." : who,
    autoReleaseNote: !cash && order.status === "delivered" && !paused && !manualFinish
      ? "48-hour auto-release: if the buyer does not report a problem, held money releases to the seller 48 hours after delivery."
      : null,
  };
}
