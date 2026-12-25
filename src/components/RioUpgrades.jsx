import { useEffect, useMemo, useState } from "react";
import { Link } from "react-router-dom";
import QRCode from "qrcode";
import { formatMoney } from "../lib/fees";
import { fetchActiveListingsChecked } from "../lib/listings";
import { listingUrl } from "../lib/ideas";
import { getSettings } from "../lib/store";
import { GhostButton, PrimaryButton } from "./ui";

const card = "rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800";

export function ListingCoach({ name, category, condition, price, newPrice, photos, description, delivery }) {
  const checks = [
    [photos.length >= 2, photos.length ? "Add one more clear photo, including any damage." : "Add a clear photo first."],
    [name.trim().length >= 8, "Make the title clearer: brand, model, size or course code."],
    [!!category && !!condition, "Choose category and honest condition."],
    [Number(price) > 0, "Add your selling price."],
    [!newPrice || Number(price) < Number(newPrice), "Used price should normally be below new price."],
    [description.trim().length >= 60, "Add details: what is included, faults, size, battery or edition."],
    [!!delivery, "Choose meetup or shipping."],
  ];
  const score = Math.round((checks.filter(([ok]) => ok).length / checks.length) * 100);
  const tips = checks.filter(([ok]) => !ok).map(([, tip]) => tip).slice(0, 3);
  return (
    <section className={card}>
      <div className="flex items-center justify-between gap-3">
        <h2 className="font-bold">Listing Coach</h2>
        <span className="rounded-full bg-brown-soft px-3 py-1 font-bold text-brown-dark">{score}% ready</span>
      </div>
      <div className="mt-3 h-2 overflow-hidden rounded-full bg-neutral-200 dark:bg-neutral-800">
        <div className="h-full bg-brown transition-all" style={{ width: `${score}%` }} />
      </div>
      {tips.length ? <ul className="mt-3 list-disc space-y-1 pl-5 text-neutral-600 dark:text-neutral-300">{tips.map((t) => <li key={t}>{t}</li>)}</ul>
        : <p className="mt-3 text-neutral-600 dark:text-neutral-300">Strong listing. Clear photos and honest details build trust.</p>}
    </section>
  );
}

export function PriceTruthMeter({ listing }) {
  const lowData = getSettings().lowData === true;
  const [asked, setAsked] = useState(false);
  const [state, setState] = useState({ loading: true, rows: [], failed: false });
  useEffect(() => {
    if (lowData && !asked) return;
    let alive = true;
    Promise.race([fetchActiveListingsChecked(200),
      new Promise((res) => setTimeout(() => res({ rows: [], failed: true }), 15000))]).then((res) => {
      if (!alive) return;
      const same = (res.rows || []).filter((l) =>
        l.id !== listing.id && l.seller_id !== listing.seller_id &&
        l.category === listing.category &&
        (l.currency || "NGN") === (listing.currency || "NGN") && Number(l.price) > 0);
      const sameCond = same.filter((l) => l.condition === listing.condition);
      setState({ loading: false, rows: sameCond.length >= 3 ? sameCond : same, failed: res.failed });
    }).catch(() => alive && setState({ loading: false, rows: [], failed: true }));
    return () => { alive = false; };
  }, [listing.id, listing.category, listing.currency, listing.condition, listing.seller_id, lowData, asked]);

  const result = useMemo(() => {
    if (state.rows.length < 3 || !(Number(listing.price) > 0)) return null;
    const prices = state.rows.map((l) => Number(l.price)).sort((a, b) => a - b);
    const mid = Math.floor(prices.length / 2);
    const median = prices.length % 2 ? prices[mid] : (prices[mid - 1] + prices[mid]) / 2;
    const ratio = Number(listing.price) / median;
    return { median, ratio, label: ratio < 0.6 ? "Well below typical for this category — inspect carefully" : ratio > 1.4 ? "Higher than similar listings in this category" : "Near the category median" };
  }, [state.rows, listing.price]);

  return (
    <section className={card}>
      <h2 className="font-bold">Price Truth Meter</h2>
      {lowData && !asked ? <button onClick={() => { setState((s) => ({ ...s, loading: true })); setAsked(true); }} className="mt-1 min-h-11 font-semibold text-brown underline">Tap to check similar prices (low-data mode)</button>
        : state.loading ? <p className="mt-1 text-neutral-500">Checking similar active listings…</p>
        : state.failed ? <p className="mt-1 text-neutral-500">Could not check similar listings — weak network. Reload to try again.</p>
        : result ? <p className="mt-1 text-neutral-600 dark:text-neutral-300"><b>{result.label}.</b> Category-wide guide, not a price for this exact item: similar {listing.category} listings have a median of {formatMoney(result.median, listing.currency)} from {state.rows.length} active items.</p>
        : <p className="mt-1 text-neutral-500">Not enough similar active listings yet to judge this price honestly.</p>}
    </section>
  );
}

export function ShopPoster({ listing }) {
  const [qr, setQr] = useState("");
  const [note, setNote] = useState("");
  const url = listingUrl(listing);
  useEffect(() => { QRCode.toDataURL(url, { width: 220, margin: 1 }).then(setQr).catch(() => setQr("")); }, [url]);
  async function copy() {
    try { await navigator.clipboard.writeText(url); setNote("Shop link copied."); }
    catch { setNote(url); }
  }
  return (
    <section className={`${card} text-center`}>
      <h2 className="font-bold">QR Shop Poster</h2>
      <p className="mt-1 text-neutral-500">Put this on WhatsApp Status or print it. Scanning opens this item.</p>
      {qr ? <img src={qr} alt="QR code for this listing" className="mx-auto mt-3 h-44 w-44 rounded-xl bg-white p-2" /> : null}
      <p className="mt-2 break-all text-xs text-neutral-500">{url}</p>
      <GhostButton className="mt-3 w-full" onClick={copy}>Copy shop link</GhostButton>
      {note ? <p className="mt-2 break-all text-xs text-neutral-500">{note}</p> : null}
    </section>
  );
}

export function SellerRadar({ listings, orders, saveCounts, userId }) {
  const active = listings.filter((l) => l.status === "active");
  const views = active.reduce((n, l) => n + (Number(l.views) || 0), 0);
  const saves = active.reduce((n, l) => n + (Number(saveCounts[l.id]) || 0), 0);
  const selling = orders.filter((o) => o.seller_id === userId);
  const completed = selling.filter((o) => o.status === "released").length;
  const hot = [...active].sort((a, b) => (saveCounts[b.id] || 0) - (saveCounts[a.id] || 0))[0];
  const action = !active.length ? "Post your first item with clear photos."
    : saves >= 8 ? "People are saving your items — offer watchers 5–10% off or drop price a little."
    : views > 0 && saves === 0 ? "People view but do not save — improve first photo or price."
    : "Share your best item on WhatsApp Status today.";
  const kit = [
    [listings.length >= 5, "Post 5 real items"],
    [active.length > 0, "Keep at least one item active"],
    [views > 0, "Get first views"],
    [saves > 0, "Get first save"],
    [completed > 0, "Complete first sale"],
  ];
  return (
    <section className={card}>
      <h2 className="text-lg font-bold">Buyer Intent Radar</h2>
      <div className="mt-3 grid grid-cols-3 gap-2 text-center">
        {[["Views", views], ["Saves", saves], ["Sales done", completed]].map(([label, value]) => (
          <div key={label} className="rounded-xl bg-neutral-100 p-3 dark:bg-neutral-900"><p className="text-xl font-extrabold">{value}</p><p className="text-xs text-neutral-500">{label}</p></div>
        ))}
      </div>
      <p className="mt-3 rounded-xl bg-brown-soft p-3 font-semibold text-brown-dark">Next action: {action}</p>
      {hot && (saveCounts[hot.id] || 0) > 0 ? <p className="mt-2 text-neutral-500">Most saved: <Link className="font-semibold text-brown underline" to={`/listing/${hot.id}`}>{hot.title}</Link> · {saveCounts[hot.id]} saves</p> : null}
      <h3 className="mt-4 font-bold">First Sale Kit</h3>
      <ul className="mt-2 space-y-1">{kit.map(([done, label]) => <li key={label}>{done ? "✓" : "○"} {label}</li>)}</ul>
    </section>
  );
}

const SCAM_PATTERNS = [
  [/\b(otp|one[- ]time code|verification code|pin code)\b/i, "Never share OTP, PIN or verification codes."],
  // No lookbehind (old Safari): "do not pay outside" may warn too — harmless.
  [/(pay|transfer|send money).{0,40}(outside|direct|my account|whatsapp)/i, "Keep payment inside PulseMarket or cash face to face."],
  [/(account number|bank account).{0,30}\d{10}|\d{10}.{0,30}(transfer|send|pay)/i, "Keep payment inside PulseMarket or cash face to face — do not transfer to a personal account."],
  [/(receipt|alert|screenshot).{0,40}(sent|paid|proof)/i, "A receipt screenshot is not proof. Wait for PulseMarket confirmation."],
  [/(https?:\/\/|www\.|wa\.me|t\.me|\b[\w-]+\s*\.\s*(com|net|org|me|ly|io|ng|co)\b)/i, "Be careful with links in chat. Do not enter password or bank details."],
  [/(\+?234|0)[\s.\-()]*[789][01](?:[\s.\-()]*\d){8}/, "Moving to phone/WhatsApp removes PulseMarket protection."],
];
export function ScamShield({ text }) {
  const warning = SCAM_PATTERNS.find(([re]) => re.test(text || ""))?.[1];
  if (!warning) return null;
  return <p className="rounded-xl border border-brown bg-brown-soft p-3 text-sm font-semibold text-brown-dark">Chat Scam Shield: {warning}</p>;
}

export function SafeMeetupTimer({ orderId }) {
  const key = `pm-meetup-timer:${orderId || "general"}`;
  const read = (k) => { try { const v = Number(localStorage.getItem(k)); return v && Date.now() - v < 12 * 3600e3 ? v : null; } catch { return null; } };
  const [box, setBox] = useState(() => ({ key, started: read(key), checked: false }));
  // Order A -> B without remount must not show A's timer.
  const started = box.key === key ? box.started : read(key);
  const checked = box.key === key ? box.checked : false;
  const setStarted = (v) => setBox((b) => ({ key, started: v, checked: b.key === key ? b.checked : false }));
  const setChecked = (v) => setBox((b) => ({ key, started: b.key === key ? b.started : read(key), checked: v }));
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!started || checked) return;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [started, checked]);
  const mins = started ? Math.floor((now - started) / 60000) : 0;
  const secs = started ? Math.floor(((now - started) % 60000) / 1000) : 0;
  return (
    <section className={card}>
      <h2 className="font-bold">Safe Meetup Timer</h2>
      <p className="mt-1 text-neutral-500">Meet in a public place. Start when you arrive, check in when safe. This timer stays on this phone — it does not send alerts yet.</p>
      {started ? <p className="mt-3 text-2xl font-extrabold">{mins}:{String(secs).padStart(2, "0")}</p> : null}
      {checked ? (<>
        <p className="mt-2 font-semibold">Checked in safe.</p>
        <GhostButton className="mt-3 w-full" onClick={() => { setChecked(false); setStarted(null); try { localStorage.removeItem(key); } catch {} }}>Reset timer</GhostButton>
      </>) : started ? (
        <PrimaryButton className="mt-3 w-full" onClick={() => { setChecked(true); try { localStorage.removeItem(key); } catch {} }}>I am safe — check in</PrimaryButton>
      ) : (
        <PrimaryButton className="mt-3 w-full" onClick={() => { const t = Date.now(); setStarted(t); setNow(t); try { localStorage.setItem(key, String(t)); } catch {} }}>Start meetup timer</PrimaryButton>
      )}
    </section>
  );
}

export function EvidencePack({ order, listing }) {
  const [note, setNote] = useState("");
  const text = [
    "PulseMarket Evidence Pack",
    `Order: ${order.code}`,
    `Item: ${listing?.title || order.listing_id}`,
    `Status: ${order.status}`,
    `Payment: ${order.payment_method}`,
    `Delivery: ${order.delivery_method}`,
    `Total: ${formatMoney(order.total, order.currency)}`,
    `Meetup/shipping: ${order.meetup_spot || order.ship_to_state || "—"}`,
    `Created: ${order.created_at || "—"}`,
    "Keep chat, photos, handoff/tracking proof inside PulseMarket.",
    "Share this pack only with the PulseMarket team — it can show your meetup spot.",
  ].join("\n");
  function download() {
    const a = document.createElement("a");
    a.href = URL.createObjectURL(new Blob([text], { type: "text/plain" }));
    a.download = `pulsemarket-evidence-${order.code}.txt`;
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 4000);
    setNote("Evidence pack downloaded.");
  }
  async function copy() {
    try { await navigator.clipboard.writeText(text); setNote("Evidence pack copied."); }
    catch { setNote("Copy failed — download instead."); }
  }
  return (
    <section className={card}>
      <h2 className="font-bold">Evidence Pack</h2>
      <p className="mt-1 text-neutral-500">One summary for team review if there is a problem.</p>
      <div className="mt-3 grid grid-cols-2 gap-2">
        <GhostButton onClick={download}>Download pack</GhostButton>
        <GhostButton onClick={copy}>Copy pack</GhostButton>
      </div>
      {note ? <p className="mt-2 text-xs text-neutral-500">{note}</p> : null}
    </section>
  );
}
