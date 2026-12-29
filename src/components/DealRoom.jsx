import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { GhostButton } from "./ui";
import { EvidencePack, SafeMeetupTimer } from "./RioUpgrades";

function nextStep(order, isBuyer) {
  if (order.frozen) return "Dispute open — money is frozen while the team reviews.";
  if (order.status === "reserved" && order.payment_method === "held")
    return isBuyer ? "Pay through PulseMarket, then tap I have transferred." : "Wait for buyer payment to be held.";
  if (order.status === "reserved") return "Agree pickup time and inspect the item face to face.";
  if (order.status === "paid") return "Team is confirming the transfer before money is held.";
  if (order.status === "held") return order.delivery_method === "shipping" ? "Seller ships with proof; buyer waits for delivery PIN." : "Meet at the safe spot and complete handoff.";
  if (order.status === "shipped") return "Track checkpoints. Buyer confirms only after receiving and inspecting.";
  if (order.status === "delivered" && order.payment_method === "cash")
    return "Deal done — cash paid face to face, no fee. Buyer can rate the seller.";
  if (order.status === "delivered") return isBuyer ? "Confirm if everything is good, or report a problem." : "Waiting for buyer confirmation or auto-release.";
  if (order.status === "released") return "Deal complete. Money released to seller.";
  return `Order is ${order.status}.`;
}

export default function DealRoom({ order, listing, isBuyer }) {
  return (
    <section className="rounded-2xl border border-brown bg-brown-soft p-4">
      <div className="flex items-start justify-between gap-3">
        <div>
          <h2 className="text-lg font-bold">Deal Room</h2>
          <p className="text-sm text-neutral-600 dark:text-neutral-300">
            One place for this deal: price, fees, pickup or shipping, evidence and help.
          </p>
        </div>
        <span className="rounded-full bg-white px-3 py-1 text-xs font-bold capitalize dark:bg-neutral-900">
          {order.status}
        </span>
      </div>

      <dl className="mt-4 space-y-2 text-sm">
        <div className="flex justify-between gap-3"><dt>Item</dt><dd className="text-right font-semibold">{listing?.title || "Item"}</dd></div>
        <div className="flex justify-between gap-3"><dt>Total</dt><dd className="font-bold">{formatMoney(order.total, order.currency)}</dd></div>
        <div className="flex justify-between gap-3"><dt>Payment</dt><dd className="font-semibold">{order.payment_method === "cash" ? "Cash face to face · no fee" : "Held by PulseMarket"}</dd></div>
        <div className="flex justify-between gap-3"><dt>Delivery</dt><dd className="text-right font-semibold">{order.delivery_method === "meetup" ? order.meetup_spot || "Meetup spot to agree" : `Shipping to ${order.ship_to_state || "—"}`}</dd></div>
      </dl>

      <p className="mt-4 rounded-xl bg-white p-3 text-sm font-semibold dark:bg-neutral-900">
        Next step: {nextStep(order, isBuyer)}
      </p>

      <div className="mt-3 grid grid-cols-2 gap-2">
        <Link to="/chat"><GhostButton className="w-full">Chat</GhostButton></Link>
        <Link to="/evidence"><GhostButton className="w-full">Evidence</GhostButton></Link>
        {order.delivery_method === "meetup" ? (
          <Link to={`/handoff/${order.id}`}><GhostButton className="w-full">Handoff</GhostButton></Link>
        ) : (
          <Link to={`/tracking/${order.id}`}><GhostButton className="w-full">Tracking</GhostButton></Link>
        )}
        {/* Mirror OrderDetail's dispute gate: buyer only, held
            money (not cash), held/shipped/delivered, no open
            return — otherwise the link is a dead end. Props carry
            payment_method/status/return_status on order. */}
        {isBuyer && order.payment_method !== "cash" &&
          ["held", "shipped", "delivered"].includes(order.status) &&
          order.return_status !== "opened" ? (
          <Link to={`/dispute/${order.id}`}><GhostButton className="w-full">Report problem</GhostButton></Link>
        ) : null}
      </div>
      <div className="mt-4 space-y-3">
        {order.delivery_method === "meetup" ? <SafeMeetupTimer orderId={order.id} /> : null}
        <EvidencePack order={order} listing={listing} />
      </div>
    </section>
  );
}
