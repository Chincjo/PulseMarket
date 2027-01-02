// GIG direct-pay drop-off (M88 draft): Richard/PulseMarket pays GIG,
// seller only drops parcel at assigned park. Safe-fails before SQL88.
import { supabase } from "./supabase";
import { notifyUser } from "./notifications";

const timed = (p) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error("Network timed out — check your connection and try again.")), 15000))]);
const missing = (e) => e?.code === "42P01" || e?.code === "PGRST202" || /gig_dropoffs|gig_deliveries|request_gig|assign_gig|mark_gig|save_gig_delivery/i.test(e?.message || "");

export async function fetchGigDropoff(orderId) {
  if (!supabase || !orderId) return null;
  const { data, error } = await timed(supabase.from("gig_dropoffs").select("*").eq("order_id", orderId).maybeSingle());
  if (error) { if (missing(error)) return null; throw new Error("Could not check the GIG drop-off — try again."); }
  return data;
}
export async function clearGigDirectPay(orderId) {
  if (!supabase) throw new Error("Supabase is not configured.");
  // 2027-01-02: undo is unpaid-only — re-read the row here, not
  // just the admin button's stale copy. Once Richard paid GIG (or
  // the parcel dropped), clearing would hand the carrier money to
  // the seller as well.
  const row = await fetchGigDropoff(orderId).catch(() => { throw new Error("Could not check whether GIG was paid — try again before undoing."); });
  if (row?.paid_at || row?.dropped_at) throw new Error("GIG is already paid or the parcel already dropped — GIG direct-pay cannot be undone now.");
  const { data, error } = await timed(supabase.rpc("clear_gig_direct_pay", { p_order_id: orderId }));
  if (error) throw new Error(/clear_gig|PGRST202/i.test(error.message||"")||error.code==="PGRST202" ? "Undo GIG needs milestone-90 first — Richard approves it before it runs." : error.message);
  return Array.isArray(data) ? data[0] : data;
}
// Page through queue rows and drop ended orders BEFORE counting
// toward the 200 — dead rows used to fill the limit and hide live
// ones behind them. Stops at 200 live rows or 25 pages.
async function liveQueue(table, statuses, orderSelect, isLive) {
  const out = [];
  for (let from = 0; from < 5000 && out.length < 200; from += 200) {
    const { data, error } = await timed(supabase.from(table).select("*")
      .in("status", statuses).order("created_at").range(from, from + 199));
    if (error) { if (!missing(error)) throw error; return []; }
    const page = data || [];
    if (!page.length) break;
    const { data: orders, error: ordersError } = await timed(supabase.from("orders").select(orderSelect)
      .in("id", page.map((r) => r.order_id)));
    if (ordersError) throw ordersError; // never a silent empty queue
    const byId = Object.fromEntries((orders || []).map((o) => [o.id, o]));
    out.push(...page.map((r) => ({ ...r, order: byId[r.order_id] || null }))
      .filter((r) => r.order && isLive(r.order)));
    if (page.length < 200) break;
  }
  return out.slice(0, 200);
}
export async function fetchGigQueue() {
  if (!supabase) return [];
  return liveQueue("gig_dropoffs", ["requested", "assigned", "paid"],
    "id,code,buyer_id,seller_id,item_price,shipping_fee,handling_fee,currency,ship_to_state,status,frozen",
    (o) => !["cancelled", "refunded", "released"].includes(o.status));
}
export async function requestGigDropoff(order, { area, city, state }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await timed(supabase.rpc("request_gig_dropoff", { p_order_id: order.id, p_area: area.trim(), p_city: city.trim(), p_state: state.trim() }));
  if (error) throw new Error(missing(error) ? "GIG drop-off is not switched on yet — SQL88 still needs approval." : error.message);
  return Array.isArray(data) ? data[0] : data;
}
export async function assignGigDropoff(row, f) {
  if (!f.parkName.trim() || !f.parkAddress.trim() || !f.parkCity.trim()) throw new Error("Add the park name, address and city.");
  // 2027-01-02: re-read the order — the queue row can be stale.
  // Never assign/pay GIG on a frozen (dispute) or ended order.
  const { data: freshOrder, error: orderErr } = await timed(supabase.from("orders")
    .select("id,status,frozen").eq("id", row.order_id).maybeSingle());
  if (orderErr || !freshOrder) throw new Error("Could not check this order — refresh the queue and try again.");
  if (freshOrder.frozen) throw new Error("This order is frozen — a dispute is open. Do not assign a GIG park or pay GIG until the team resolves it.");
  if (["cancelled", "refunded", "released"].includes(freshOrder.status)) throw new Error("This order has ended — do not assign a GIG park or pay GIG for it.");
  const cost = f.actualCost === "" ? null : Number(f.actualCost);
  if (cost !== null && (!Number.isInteger(cost) || cost < 0 || cost > 10000000)) throw new Error("Actual GIG cost must be a whole naira amount.");
  if (f.paid && (cost === null || cost <= 0)) throw new Error("Enter the actual GIG cost Richard paid (over ₦0).");
  // Night check 2026-12-26: never pay GIG with no buyer delivery
  // address/phone on file — the parcel would ship blind.
  if (f.paid) {
    const { data: del, error: delErr } = await timed(supabase.from("gig_deliveries")
      .select("order_id,buyer_city,buyer_area,buyer_address,buyer_phone,preference").eq("order_id", row.order_id).maybeSingle());
    if (delErr) throw new Error("Could not check the buyer delivery address — try again.");
    if (!del) throw new Error("No buyer delivery address on file for this order — ask the buyer to add it before paying GIG.");
    if (!validBuyerDelivery({ city: del.buyer_city, area: del.buyer_area, address: del.buyer_address, phone: del.buyer_phone, preference: del.preference }))
      throw new Error("The buyer delivery address/phone on file is not usable — ask the buyer to fix it before paying GIG.");
  }
  const { data, error } = await timed(supabase.rpc("assign_gig_dropoff", {
    p_order_id: row.order_id, p_park_name: f.parkName.trim(), p_park_address: f.parkAddress.trim(),
    p_park_city: f.parkCity.trim(), p_booking_ref: f.bookingRef.trim() || null,
    p_actual_cost: f.actualCost === "" ? null : Number(f.actualCost), p_paid: Boolean(f.paid),
  }));
  if (error) throw new Error(missing(error) ? "GIG drop-off is not switched on yet — SQL88 still needs approval." : error.message);
  const saved = Array.isArray(data) ? data[0] : data;
  if (!saved) throw new Error("GIG park saved but the reply was empty — refresh the queue before tapping again.");
  notifyUser(row.seller_id, { kind: "checkpoint", title: "Your GIG drop-off park is ready",
    body: saved.paid_at
      ? `Drop your parcel at ${saved.park_name}, ${saved.park_city}. PulseMarket paid GIG — do not pay at the park. Show code ${saved.drop_code}${saved.booking_ref ? ` and booking ${saved.booking_ref}` : ""}.`
      : `Your GIG park is ${saved.park_name}, ${saved.park_city}. Wait — PulseMarket has not paid GIG yet. Do not drop or pay until we tell you GIG is paid. Show code ${saved.drop_code}.`,
    link: `/tracking/${row.order_id}`, orderId: row.order_id });
  return saved;
}
export async function markGigDropped(orderId) {
  // 2027-01-02: no drop before PulseMarket paid GIG — the panel
  // hides the button until paid_at, but the lib never checked.
  const row = await fetchGigDropoff(orderId).catch(() => { throw new Error("Could not check your GIG drop-off — try again."); });
  if (!row) throw new Error("No GIG drop-off park is assigned for this order yet.");
  if (!row.paid_at) throw new Error("Wait — PulseMarket has not paid GIG yet. Do not drop the parcel until we tell you GIG is paid.");
  const { data, error } = await timed(supabase.rpc("mark_gig_dropped", { p_order_id: orderId }));
  if (error) throw new Error(missing(error) ? "GIG drop-off is not switched on yet." : error.message);
  return Array.isArray(data) ? data[0] : data;
}
export const gigSearchUrl = (row) =>
  `https://www.google.com/maps/search/${encodeURIComponent(`GIG Logistics ${row?.seller_area || ""} ${row?.seller_city || ""} ${row?.seller_state || ""}`)}`;

// Buyer delivery location: separate private table. Exact address/phone
// are buyer + PulseMarket team only — never on orders (seller reads orders).
export function validBuyerDelivery(d) {
  if (!d) return false;
  const phone = String(d.phone || "").replace(/[\s-]/g, "");
  return ["city","area","address"].every((k) => String(d[k] || "").trim().length >= 2)
    && /^\+?[0-9]{7,15}$/.test(phone)
    && ["pickup","home"].includes(d.preference);
}
export async function fetchGigDelivery(orderId) {
  if (!supabase || !orderId) return null;
  const { data, error } = await timed(supabase.from("gig_deliveries").select("*").eq("order_id", orderId).maybeSingle());
  if (error) { if (missing(error)) return null; throw new Error("Could not check your delivery place — try again."); }
  return data;
}
export async function saveGigDelivery(orderId, d) {
  if (!validBuyerDelivery(d)) throw new Error("Add your city, area, full delivery address and a valid phone number.");
  const { data, error } = await timed(supabase.rpc("save_gig_delivery", {
    p_order_id: orderId, p_city: d.city.trim(), p_area: d.area.trim(),
    p_address: d.address.trim(), p_phone: d.phone.trim(), p_preference: d.preference,
  }));
  if (error) throw new Error(missing(error) ? "Buyer delivery saving is not switched on yet — SQL88 still needs approval. Add it again on tracking after it is on." : error.message);
  return Array.isArray(data) ? data[0] : data;
}
export async function fetchGigDeliveryQueue() {
  if (!supabase) return [];
  // Night deep check 2026-12-29: only GIG direct-pay orders belong
  // in this queue — a stale delivery row on an order that left GIG
  // (undone / other courier) must not show the team a private buyer
  // address to act on.
  return liveQueue("gig_deliveries", ["requested", "assigned", "home_confirmed"],
    "id,code,buyer_id,seller_id,ship_to_state,ship_to_country,status,frozen,gig_direct_pay",
    (o) => ["held", "shipped"].includes(o.status) && o.gig_direct_pay);
}
export async function assignGigDelivery(row, f) {
  const { data, error } = await timed(supabase.rpc("assign_gig_delivery", {
    p_order_id: row.order_id, p_mode: f.mode,
    p_park_name: f.parkName.trim() || null, p_park_address: f.parkAddress.trim() || null,
    p_park_city: f.parkCity.trim() || null, p_instructions: f.instructions.trim() || null,
    p_ready: Boolean(f.ready),
  }));
  if (error) throw new Error(missing(error) ? "Buyer delivery is not switched on yet — SQL88 still needs approval." : error.message);
  const saved = Array.isArray(data) ? data[0] : data;
  if (!saved) throw new Error("Buyer place saved but the reply was empty — refresh the queue before tapping again.");
  notifyUser(row.buyer_id, { kind: "checkpoint",
    title: saved.status === "ready" ? "Your parcel is ready at GIG" : "Your GIG delivery place is set",
    body: saved.mode === "home"
      ? "PulseMarket confirmed home delivery with GIG. Keep your phone close."
      : `Collect at ${saved.park_name}, ${saved.park_address}, ${saved.park_city}. Pickup code ${saved.pickup_code}.`,
    link: `/tracking/${row.order_id}`, orderId: row.order_id });
  return saved;
}
export const gigBuyerSearchUrl = (row) =>
  `https://www.google.com/maps/search/${encodeURIComponent(`GIG Logistics ${row?.buyer_area || ""} ${row?.buyer_city || ""} ${row?.order?.ship_to_state || ""}`)}`;
