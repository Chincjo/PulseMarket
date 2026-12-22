// GIG direct-pay drop-off (M88 draft): Richard/PulseMarket pays GIG,
// seller only drops parcel at assigned park. Safe-fails before SQL88.
import { supabase } from "./supabase";
import { notifyUser } from "./notifications";

const missing = (e) => e?.code === "42P01" || e?.code === "PGRST202" || /gig_dropoffs|gig_deliveries|request_gig|assign_gig|mark_gig|save_gig_delivery/i.test(e?.message || "");

export async function fetchGigDropoff(orderId) {
  if (!supabase || !orderId) return null;
  const { data, error } = await supabase.from("gig_dropoffs").select("*").eq("order_id", orderId).maybeSingle();
  if (error) { if (!missing(error)) console.error("[PulseMarket] gig dropoff:", error.message); return null; }
  return data;
}
export async function fetchGigQueue() {
  if (!supabase) return [];
  const { data, error } = await supabase.from("gig_dropoffs").select("*").in("status", ["requested", "assigned", "paid"]).order("created_at");
  if (error) { if (!missing(error)) throw error; return []; }
  const ids = (data || []).map((r) => r.order_id);
  if (!ids.length) return [];
  const { data: orders } = await supabase.from("orders").select("id,code,buyer_id,seller_id,item_price,shipping_fee,handling_fee,currency,ship_to_state,status").in("id", ids);
  const byId = Object.fromEntries((orders || []).map((o) => [o.id, o]));
  return (data || []).map((r) => ({ ...r, order: byId[r.order_id] || null }));
}
export async function requestGigDropoff(order, { area, city, state }) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await supabase.rpc("request_gig_dropoff", { p_order_id: order.id, p_area: area.trim(), p_city: city.trim(), p_state: state.trim() });
  if (error) throw new Error(missing(error) ? "GIG drop-off is not switched on yet — SQL88 still needs approval." : error.message);
  return Array.isArray(data) ? data[0] : data;
}
export async function assignGigDropoff(row, f) {
  const { data, error } = await supabase.rpc("assign_gig_dropoff", {
    p_order_id: row.order_id, p_park_name: f.parkName.trim(), p_park_address: f.parkAddress.trim(),
    p_park_city: f.parkCity.trim(), p_booking_ref: f.bookingRef.trim() || null,
    p_actual_cost: f.actualCost === "" ? null : Number(f.actualCost), p_paid: Boolean(f.paid),
  });
  if (error) throw new Error(missing(error) ? "GIG drop-off is not switched on yet — SQL88 still needs approval." : error.message);
  const saved = Array.isArray(data) ? data[0] : data;
  notifyUser(row.seller_id, { kind: "checkpoint", title: "Your GIG drop-off park is ready",
    body: `Drop your parcel at ${saved.park_name}, ${saved.park_city}. PulseMarket paid GIG — do not pay at the park. Show code ${saved.drop_code}${saved.booking_ref ? ` and booking ${saved.booking_ref}` : ""}.`,
    link: `/tracking/${row.order_id}`, orderId: row.order_id });
  return saved;
}
export async function markGigDropped(orderId) {
  const { data, error } = await supabase.rpc("mark_gig_dropped", { p_order_id: orderId });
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
  const { data, error } = await supabase.from("gig_deliveries").select("*").eq("order_id", orderId).maybeSingle();
  if (error) { if (!missing(error)) console.error("[PulseMarket] gig delivery:", error.message); return null; }
  return data;
}
export async function saveGigDelivery(orderId, d) {
  const { data, error } = await supabase.rpc("save_gig_delivery", {
    p_order_id: orderId, p_city: d.city.trim(), p_area: d.area.trim(),
    p_address: d.address.trim(), p_phone: d.phone.trim(), p_preference: d.preference,
  });
  if (error) throw new Error(missing(error) ? "Buyer delivery saving is not switched on yet — SQL88 still needs approval. Add it again on tracking after it is on." : error.message);
  return Array.isArray(data) ? data[0] : data;
}
export async function fetchGigDeliveryQueue() {
  if (!supabase) return [];
  const { data, error } = await supabase.from("gig_deliveries").select("*")
    .in("status", ["requested","assigned","home_confirmed"]).order("created_at");
  if (error) { if (!missing(error)) throw error; return []; }
  const ids = (data || []).map((r) => r.order_id);
  if (!ids.length) return [];
  const { data: orders } = await supabase.from("orders")
    .select("id,code,buyer_id,seller_id,ship_to_state,ship_to_country,status").in("id", ids);
  const byId = Object.fromEntries((orders || []).map((o) => [o.id, o]));
  return (data || []).map((r) => ({ ...r, order: byId[r.order_id] || null }));
}
export async function assignGigDelivery(row, f) {
  const { data, error } = await supabase.rpc("assign_gig_delivery", {
    p_order_id: row.order_id, p_mode: f.mode,
    p_park_name: f.parkName.trim() || null, p_park_address: f.parkAddress.trim() || null,
    p_park_city: f.parkCity.trim() || null, p_instructions: f.instructions.trim() || null,
    p_ready: Boolean(f.ready),
  });
  if (error) throw new Error(missing(error) ? "Buyer delivery is not switched on yet — SQL88 still needs approval." : error.message);
  const saved = Array.isArray(data) ? data[0] : data;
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
