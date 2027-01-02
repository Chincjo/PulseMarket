import { useEffect, useRef, useState } from "react";
import { GhostButton, PrimaryButton, inputCls } from "./ui";
import { formatMoney } from "../lib/fees";
import { assignGigDelivery, assignGigDropoff, clearGigDirectPay, fetchGigDelivery, fetchGigDeliveryQueue, fetchGigDropoff, fetchGigQueue, gigBuyerSearchUrl, gigSearchUrl, markGigDropped, requestGigDropoff, saveGigDelivery } from "../lib/gigDropoff";

// 2026-12-24: GIG is Nigeria/NGN only — never show GIG wording on a
// non-NGN, non-Nigeria, or non-GIG-courier order. Fail safe: NGN only.
// 2027-01-02: gig_direct_pay is set BY request_gig_dropoff, so a
// flag-only gate would hide the seller's first request form and
// kill the flow. Entry stays for an explicit GIG courier (a blank
// courier no longer counts as GIG); once requested, the flag — or
// the live drop-off row, while the order prop is still stale —
// keeps the panel working. NGN/Nigeria now apply even with the flag.
const gigOrder = (o, row) => (o.currency || "NGN") === "NGN"
  && (!o.ship_to_country || o.ship_to_country === "Nigeria")
  && (!o.country || o.country === "Nigeria")
  && (Boolean(o.gig_direct_pay) || /\bgig\b/i.test(o.courier || "")
    || (row && row.status !== "cancelled"));

// Seller panel: request nearest park, then drop parcel. No exact home address.
export function GigSellerPanel({ order }) {
  const [row, setRow] = useState(null);
  const [f, setF] = useState({ area: "", city: "", state: "" });
  const [msg, setMsg] = useState(""); const [busy, setBusy] = useState(false);
  const busyRef = useRef(false); // synchronous double-tap guard (busy state lags a render)
  const [loadedFor, setLoadedFor] = useState(null); const [failedFor, setFailedFor] = useState(null);
  const [editingFor, setEditingFor] = useState(null); // 2026-12-31 correct details while requested
  const loaded = loadedFor === order.id; const loadFailed = failedFor === order.id;
  useEffect(() => { let live = true;
    fetchGigDropoff(order.id).then((r) => { if (live) { setRow(r); setLoadedFor(order.id); } })
      .catch((e) => { if (live) { setMsg(e.message); setFailedFor(order.id); setLoadedFor(order.id); } });
    return () => { live = false; }; }, [order.id]);
  if (!gigOrder(order, row) || order.delivery_method !== "shipping" || !["held", "shipped"].includes(order.status)) return null;
  const showForm = (!row || row.status === "cancelled") && order.status === "held";
  const run = async (fn, ok) => { if (busyRef.current) return; busyRef.current = true; setBusy(true); setMsg(""); try { setRow(await fn()); setMsg(ok); } catch (e) { setMsg(e.message); } finally { busyRef.current = false; setBusy(false); } };
  return <section className="space-y-3 rounded-2xl border border-brown p-4">
    <h2 className="text-lg font-bold">GIG drop-off — PulseMarket pays GIG</h2>
    <p className="text-sm text-neutral-500">You only drop the parcel at the park we give you. Do not pay GIG at the park.</p>
    {!loaded ? <p className="text-sm text-neutral-500">Loading…</p>
    : loadFailed ? <p className="text-sm">Could not load your GIG drop-off — refresh before requesting a park.</p>
    : showForm ? <>
      {["area", "city", "state"].map((k) => <label key={k} className="block text-sm font-semibold capitalize">{k === "area" ? "Your area (not exact home address)" : k}
        <input className={`${inputCls} mt-1`} value={f[k]} maxLength={80} onChange={(e) => setF({ ...f, [k]: e.target.value })} /></label>)}
      <PrimaryButton className="w-full py-3" disabled={busy || !f.area.trim() || !f.city.trim() || !f.state.trim()}
        onClick={() => run(() => requestGigDropoff(order, f), "Request sent. We will find your nearest GIG park and pay GIG.")}>Request my GIG park</PrimaryButton>
    </> : !row ? <p className="text-sm">This order already shipped without a GIG park request.</p>
    : row.status === "cancelled" ? <p className="text-sm">GIG direct-pay was cancelled for this order — ship it yourself and add proof below.</p>
    : row.status === "requested" ? <div className="space-y-3">
        <p className="text-sm font-semibold">Finding your nearest GIG park… We will notify you here.</p>
        {editingFor === order.id ? <>
          {["area", "city", "state"].map((k) => <label key={k} className="block text-sm font-semibold capitalize">{k === "area" ? "Your area (not exact home address)" : k}
            <input className={`${inputCls} mt-1`} value={f[k]} maxLength={80} onChange={(e) => setF({ ...f, [k]: e.target.value })} /></label>)}
          <PrimaryButton className="w-full py-3" disabled={busy || !f.area.trim() || !f.city.trim() || !f.state.trim()}
            onClick={() => run(async () => { const r = await requestGigDropoff(order, f); setEditingFor(null); return r; }, "Details corrected. We will find your nearest GIG park.")}>Save corrected details</PrimaryButton>
        </> : <GhostButton disabled={busy} onClick={() => { setF({ area: row.seller_area || "", city: row.seller_city || "", state: row.seller_state || "" }); setEditingFor(order.id); }}>Correct my area / city / state</GhostButton>}
      </div>
    : <div className="space-y-2 text-sm">
        <p><b>Park:</b> {row.park_name} — {row.park_address}, {row.park_city}</p>
        <p><b>Show this code:</b> <span className="text-xl font-bold tracking-widest">{row.drop_code}</span>{row.booking_ref ? <> · Booking <b>{row.booking_ref}</b></> : null}</p>
        <p>{row.paid_at ? "✅ PulseMarket has paid GIG. Do not pay at the park." : "⏳ Wait — PulseMarket is paying GIG. Do not drop or pay yet."}</p>
        {row.paid_at && row.status !== "dropped" && <PrimaryButton className="w-full py-3" disabled={busy}
          onClick={() => run(() => markGigDropped(order.id), "Marked dropped. Now add waybill/receipt proof below.")}>I dropped the parcel</PrimaryButton>}
        {row.status === "dropped" && <p className="font-semibold">Dropped ✓ Add waybill + receipt photo proof below for checkpoint tracking.</p>}
      </div>}
    {msg && <p className="text-sm">{msg}</p>}
  </section>;
}

// Admin/Rio queue: assign nearest park manually, record Richard's GIG payment.
export function GigAdminQueue() {
  const [rows, setRows] = useState([]); const [buyers, setBuyers] = useState([]); const [forms, setForms] = useState({}); const [msg, setMsg] = useState(""); const [busyId, setBusyId] = useState(""); const [loading, setLoading] = useState(true);
  const busyRef = useRef(false); // synchronous double-tap guard (busyId state lags a render)
  const load = () => Promise.allSettled([fetchGigQueue().then(setRows), fetchGigDeliveryQueue().then(setBuyers)]).then((r) => { const bad = r.find((x) => x.status === "rejected"); if (bad) setMsg(bad.reason?.message || "Could not load the GIG queue — refresh."); setLoading(false); }); // 2026-12-30 returns promise so actions await it
  useEffect(() => { load(); }, []);
  // Night deep check 2026-12-25: first keystroke used to rebuild the
  // form from blanks with paid:true, wiping the row's saved park/cost
  // and silently claiming Richard paid GIG. Seed from the row instead;
  // paid only defaults on when the row already records a payment.
  const defaultsFor = (r, buyer) => buyer
    ? { mode: r.mode || r.preference || "pickup", parkName: r.park_name || "", parkAddress: r.park_address || "", parkCity: r.park_city || r.buyer_city || "", instructions: r.instructions || "", ready: r.status === "ready" }
    : { parkName: r.park_name || "", parkAddress: r.park_address || "", parkCity: r.park_city || "", bookingRef: r.booking_ref || "", actualCost: r.actual_carrier_cost ?? "", paid: !!r.paid_at };
  const set = (id, r, buyer, k, v) => setForms((s) => ({ ...s, [id]: { ...defaultsFor(r, buyer), ...s[id], [k]: v } }));
  const runRow = async (id, fn) => { if (busyRef.current) return; busyRef.current = true; setBusyId(id); try { await fn(); } finally { busyRef.current = false; setBusyId(""); } };
  return <section className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
    <h2 className="font-semibold">GIG drop-off queue ({rows.length})</h2>
    <p className="text-sm text-neutral-500">Richard pays GIG himself. Assign nearest park manually — no invented park list. Difference vs estimate is recorded for buyer top-up/refund.</p>
    {msg && <p className="text-sm">{msg}</p>}
    {loading && rows.length === 0 ? <p className="text-sm text-neutral-500">Loading GIG queue…</p> : rows.length === 0 ? <p className="text-sm text-neutral-500">No GIG drop-off requests waiting.</p> : rows.map((r) => {
      const f = forms[r.order_id] || defaultsFor(r, false);
      const est = (r.order?.shipping_fee || 0) - (r.order?.handling_fee || 0);
      return <div key={r.order_id} className="space-y-2 rounded-xl border p-3 text-sm">
        <p><b>Order {r.order?.code || r.order_id}</b> · Seller area: {r.seller_area}, {r.seller_city}, {r.seller_state} · Ship to {r.order?.ship_to_state || "—"}</p>
        <p>Buyer shipping estimate (carrier part): <b>{formatMoney(est, r.order?.currency)}</b> + handling {formatMoney(r.order?.handling_fee || 0, r.order?.currency)} stays PulseMarket.</p>
        <a className="font-semibold text-brown underline" href={gigSearchUrl(r)} target="_blank" rel="noopener noreferrer">Search nearest GIG park on Maps ↗</a>
        {[["parkName", "Park name"], ["parkAddress", "Park address"], ["parkCity", "Park city"], ["bookingRef", "GIG booking reference"], ["actualCost", "Actual GIG cost Richard paid (₦)"]].map(([k, label]) =>
          <label key={k} className="block font-semibold">{label}<input className={`${inputCls} mt-1`} inputMode={k === "actualCost" ? "numeric" : undefined}
            value={f[k]} onChange={(e) => set(r.order_id, r, false, k, e.target.value)} /></label>)}
        <label className="flex gap-2"><input type="checkbox" checked={f.paid} onChange={(e) => set(r.order_id, r, false, "paid", e.target.checked)} /> Richard has paid GIG</label>
        {r.order?.frozen && <p className="font-semibold text-red-600">Frozen — a dispute is open. Do not pay GIG or assign until the team resolves it.</p>}
        <PrimaryButton className="w-full py-3" disabled={!!busyId || r.order?.frozen || !f.parkName.trim() || !f.parkAddress.trim() || !f.parkCity.trim()}
          onClick={() => runRow(r.order_id, async () => {
            // Morning 2026-12-31: actual above estimate = buyer top-up
            // they never approved. Hard-confirm before recording paid.
            if (f.paid && Number(f.actualCost) > est && !window.confirm(`Actual GIG cost ${formatMoney(Number(f.actualCost), r.order?.currency)} is above the buyer estimate ${formatMoney(est, r.order?.currency)}. The buyer has not approved the ${formatMoney(Number(f.actualCost) - est, r.order?.currency)} top-up. Only continue if the buyer agreed first.`)) return;
            try { const s = await assignGigDropoff(r, f); setMsg(`Seller notified. Difference ${formatMoney(s.difference || 0, r.order?.currency)} (${s.payment_status}).`); await load(); } catch (e) { setMsg(e.message); } })}>
          Assign park + notify seller</PrimaryButton>
        {!r.paid_at && <GhostButton disabled={!!busyId} onClick={() => runRow(r.order_id, async () => { if (!window.confirm("Undo GIG direct-pay for this order? The seller ships it themselves and gets the carrier money at release. Only while GIG is unpaid.")) return; try { await clearGigDirectPay(r.order_id); setMsg("GIG direct-pay undone — seller can request again or ship themselves."); await load(); } catch (e) { setMsg(e.message); } })}>Undo GIG direct-pay (unpaid only)</GhostButton>}
      </div>;
    })}
    <h3 className="pt-2 font-semibold">Buyer delivery places ({buyers.length})</h3>
    <p className="text-sm text-neutral-500">Private buyer address/phone — team only, never share with seller. Assign nearest park, or confirm home delivery only if GIG agrees.</p>
    {buyers.length === 0 ? <p className="text-sm text-neutral-500">No buyer delivery places waiting.</p> : buyers.map((r) => {
      const key = `b-${r.order_id}`;
      const f = forms[key] || defaultsFor(r, true);
      return <div key={key} className="space-y-2 rounded-xl border p-3 text-sm">
        <p><b>Order {r.order?.code || r.order_id}</b> · Buyer: {r.buyer_area}, {r.buyer_city}, {r.order?.ship_to_state} · wants {r.preference}</p>
        <p>Address: {r.buyer_address} · Phone: {r.buyer_phone}</p>
        <a className="font-semibold text-brown underline" href={gigBuyerSearchUrl(r)} target="_blank" rel="noopener noreferrer">Search nearest GIG park for buyer ↗</a>
        <label className="block font-semibold">Delivery mode
          <select className={`${inputCls} mt-1`} value={f.mode} onChange={(e) => set(key, r, true, "mode", e.target.value)}>
            <option value="pickup">GIG park pickup</option>
            <option value="home">Home delivery (only if GIG confirmed)</option>
          </select></label>
        {f.mode === "pickup" && [["parkName","Buyer park name"],["parkAddress","Buyer park address"],["parkCity","Buyer park city"]].map(([k,label]) =>
          <label key={k} className="block font-semibold">{label}<input className={`${inputCls} mt-1`} value={f[k]} onChange={(e) => set(key, r, true, k, e.target.value)} /></label>)}
        <label className="block font-semibold">Instructions for buyer<input className={`${inputCls} mt-1`} value={f.instructions} onChange={(e) => set(key, r, true, "instructions", e.target.value)} /></label>
        <label className="flex gap-2"><input type="checkbox" checked={f.ready} disabled={r.order?.frozen} onChange={(e) => set(key, r, true, "ready", e.target.checked)} /> Parcel ready for pickup</label>
        {r.order?.frozen && <p className="font-semibold text-red-600">Frozen — a dispute is open. Do not assign a buyer place or mark ready until the team resolves it.</p>}
        <PrimaryButton className="w-full py-3" disabled={!!busyId || r.order?.frozen || (f.mode === "pickup" && (!f.parkName.trim() || !f.parkAddress.trim() || !f.parkCity.trim()))}
          onClick={() => runRow(key, async () => { try { await assignGigDelivery(r, f); setMsg("Buyer notified with delivery place."); await load(); } catch (e) { setMsg(e.message); } })}>
          Save buyer place + notify buyer</PrimaryButton>
      </div>;
    })}
    <GhostButton onClick={load}>Refresh GIG queue</GhostButton>
  </section>;
}

// Buyer panel: private location + assigned nearest park / pickup code.
export function GigBuyerPanel({ order }) {
  const [row, setRow] = useState(null); const [loadedFor, setLoadedFor] = useState(null);
  const blank = { city: "", area: "", address: "", phone: "", preference: "pickup" };
  const [fState, setFState] = useState({ for: null, ...blank });
  const f = fState.for === order.id ? fState : blank;
  const setF = (next) => setFState({ ...next, for: order.id });
  const [msgState, setMsgState] = useState({ for: null, text: "" });
  const msg = msgState.for === order.id ? msgState.text : "";
  const setMsg = (text) => setMsgState({ for: order.id, text });
  const [busy, setBusy] = useState(false);
  const [editingFor, setEditingFor] = useState(null); // 2026-12-31 correct details while requested
  const busyRef = useRef(false); // synchronous double-tap guard (busy state lags a render)
  // Night 2026-12-27: keyed by order — order A's park/pickup code and
  // typed address/phone must never show on order B.
  const loaded = loadedFor === order.id;
  useEffect(() => { let live = true;
    fetchGigDelivery(order.id).then((r) => { if (live) { setRow(r); setLoadedFor(order.id); } })
      .catch((e) => { if (live) { setRow(null); setMsgState({ for: order.id, text: e.message }); setLoadedFor(order.id); } });
    return () => { live = false; }; }, [order.id]);
  if (!gigOrder(order) || order.delivery_method !== "shipping") return null;
  // Night deep check 2026-12-29: an ended order takes no new delivery
  // address — hide the editable form (a saved place still shows).
  const ended = ["cancelled", "refunded", "released"].includes(order.status);
  const save = async () => { if (busyRef.current) return; busyRef.current = true; setBusy(true); setMsg("");
    try { setRow(await saveGigDelivery(order.id, f)); setMsg("Saved privately. We will find your nearest GIG park."); }
    catch (e) { setMsg(e.message); } finally { busyRef.current = false; setBusy(false); } };
  return <section className="space-y-3 rounded-2xl border border-brown p-4">
    <h2 className="text-lg font-bold">Your GIG delivery place</h2>
    {!loaded ? <p className="text-sm text-neutral-500">Loading…</p>
    : !row && ended ? <p className="text-sm text-neutral-500">This order has ended — no delivery place is needed.</p>
    : !row ? <>
      <p className="text-sm text-neutral-500">Add your city, area, address and phone. Only you and the PulseMarket team see them — never the seller. We find your nearest GIG park.</p>
      {[["city","City"],["area","Area"],["address","Delivery address"],["phone","Phone for GIG"]].map(([k,label]) =>
        <label key={k} className="block text-sm font-semibold">{label}
          <input className={`${inputCls} mt-1`} value={f[k]} maxLength={k === "address" ? 240 : 80}
            inputMode={k === "phone" ? "tel" : undefined}
            onChange={(e) => setF({ ...f, [k]: e.target.value })} /></label>)}
      <div className="grid grid-cols-2 gap-2">
        {[["pickup","GIG park pickup"],["home","Home delivery (team confirms)"]].map(([v,t]) =>
          <button key={v} type="button" onClick={() => setF({ ...f, preference: v })}
            className={`rounded-xl border px-3 py-3 text-sm font-semibold ${f.preference === v ? "border-brown bg-brown-soft" : "border-neutral-300"}`}>{t}</button>)}
      </div>
      <PrimaryButton className="w-full py-3" disabled={busy || !f.city.trim() || !f.area.trim() || !f.address.trim() || !f.phone.trim()} onClick={save}>Save my delivery place</PrimaryButton>
    </> : <div className="space-y-2 text-sm">
      <p><b>You chose:</b> {row.preference === "home" ? "Home delivery — team confirms with GIG first" : "GIG park pickup"} · {row.buyer_area}, {row.buyer_city}, {order.ship_to_state}</p>
      {row.status === "requested" && <p className="font-semibold">Finding your nearest GIG park… We will show it here.</p>}
      {row.status === "requested" && !ended && (editingFor === order.id ? <>
        {[["city","City"],["area","Area"],["address","Delivery address"],["phone","Phone for GIG"]].map(([k,label]) =>
          <label key={k} className="block text-sm font-semibold">{label}
            <input className={`${inputCls} mt-1`} value={f[k]} maxLength={k === "address" ? 240 : 80}
              inputMode={k === "phone" ? "tel" : undefined}
              onChange={(e) => setF({ ...f, [k]: e.target.value })} /></label>)}
        <PrimaryButton className="w-full py-3" disabled={busy || !f.city.trim() || !f.area.trim() || !f.address.trim() || !f.phone.trim()}
          onClick={async () => { await save(); setEditingFor(null); }}>Save corrected details</PrimaryButton>
      </> : <GhostButton disabled={busy} onClick={() => { setF({ city: row.buyer_city || "", area: row.buyer_area || "", address: row.buyer_address || "", phone: row.buyer_phone || "", preference: row.preference || "pickup" }); setEditingFor(order.id); }}>Correct my delivery details</GhostButton>)}
      {row.mode === "home" && row.status !== "requested" && <p>🏠 Home delivery confirmed by the team. Keep your phone close — GIG will call you.</p>}
      {row.mode === "pickup" && row.park_name && <>
        <p><b>Your GIG park:</b> {row.park_name} — {row.park_address}, {row.park_city}</p>
        <p><b>Pickup code:</b> <span className="text-xl font-bold tracking-widest">{row.pickup_code}</span></p>
        <p>{row.status === "ready" ? "✅ Ready — go to the park with your ID and pickup code." : "⏳ Park assigned. Wait for the ready message before you go."}</p>
        {row.instructions && <p>{row.instructions}</p>}
        <a className="font-semibold text-brown underline" target="_blank" rel="noopener noreferrer"
          href={`https://www.google.com/maps/search/${encodeURIComponent(`GIG Logistics ${row.park_name} ${row.park_address} ${row.park_city}`)}`}>Show park on Maps ↗</a>
      </>}
    </div>}
    {msg && <p className="text-sm">{msg}</p>}
  </section>;
}
