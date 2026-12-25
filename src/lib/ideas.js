// Massive ideas (Richard, 2026-12-13): WhatsApp share, Smart fill,
// trust ladder, price-drop hints. Honest helpers only — no fake AI,
// no fake rewards. Live auctions are LATER (roadmap note only).
import { formatMoney } from "./fees";
import { estimateSwapValue } from "./swap";
import { supabase } from "./supabase";
import { displaySellerLabel } from "./listings";

export function trustTier(sales) {
  if (sales >= 20) return { label: "Top Seller", icon: "🏆" };
  if (sales >= 10) return { label: "Trusted", icon: "🛡" };
  return null; // Verified ✓ is the base badge, shown separately.
}

// Completed sales (M70): server-counted released orders per
// distinct buyer (seller_trust RPC) — RLS no longer hides them,
// and wash sales to one alt account count once. Null = unknown,
// no tier claimed.
export async function fetchSellerTrust(sellerId) {
  if (!supabase || !sellerId) return null;
  const { data, error } = await supabase.rpc("seller_trust", { p_seller_id: sellerId });
  return error ? null : data;
}
export async function fetchSellerSales(sellerId) {
  const t = await fetchSellerTrust(sellerId);
  return t ? t.sales ?? 0 : null;
}

export function shareText(listing) {
  const url = `${window.location.origin}/listing/${listing.id}`;
  return `${listing.title} — ${formatMoney(listing.price, listing.currency || "NGN")}\n${url}`;
}
export const whatsappShareUrl = (listing) =>
  `https://wa.me/?text=${encodeURIComponent(shareText(listing))}`;
export const listingUrl = (listing) => `${window.location.origin}/listing/${listing.id}`;

// One Share button: native share sheet (list of apps), Status card
// file included when the phone supports file sharing. Returns
// "menu" when there is no native sheet — caller shows the small
// fallback menu (WhatsApp / Status card / Copy link).
export async function shareListing(listing, tier = null) {
  if (!navigator.share) return "menu";
  const url = listingUrl(listing);
  const base = { title: listing.title, text: shareText(listing), url };
  const probe = new File(["x"], "pulsemarket-status.png", { type: "image/png" });
  if (navigator.canShare?.({ files: [probe] })) {
    try {
      const blob = await makeStatusCard(listing, tier);
      const file = new File([blob], "pulsemarket-status.png", { type: "image/png" });
      await navigator.share({ ...base, files: [file] });
      return "shared";
    } catch (e) {
      if (e?.name === "AbortError") throw e; // user closed the sheet
      // Card/share failed (e.g. tap activation expired): plain share.
    }
  }
  await navigator.share(base);
  return "shared";
}

// WhatsApp Status ad card (Richard, 2026-12-13): 1080x1920 image
// with the REAL photo the seller snapped (photos[0]). Posted on
// Status; the link text + shared link open the item in PulseMarket.
const CATEGORY_EMOJI = [
  [/phone|gadget/i, "📱"], [/fashion|cloth|shoe/i, "👟"],
  [/book|study/i, "📚"], [/electronic/i, "🎧"],
  [/home|hostel/i, "🛋"], [/beauty/i, "💄"], [/sport/i, "⚽"],
];
function loadPhoto(url) {
  return new Promise((resolve) => {
    if (!url) return resolve(null);
    const img = new Image();
    img.crossOrigin = "anonymous"; // CORS-safe: never taint canvas
    const timer = setTimeout(() => resolve(null), 8000);
    img.onload = () => { clearTimeout(timer); resolve(img); };
    img.onerror = () => { clearTimeout(timer); resolve(null); };
    img.src = url;
  });
}
function roundRect(ctx, x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.arcTo(x + w, y, x + w, y + h, r);
  ctx.arcTo(x + w, y + h, x, y + h, r);
  ctx.arcTo(x, y + h, x, y, r);
  ctx.arcTo(x, y, x + w, y, r);
  ctx.closePath();
}
function wrapText(ctx, text, x, y, maxWidth, lineHeight, maxLines = 2) {
  const words = String(text || "").split(/\s+/);
  let line = "", lines = 0;
  for (const word of words) {
    const test = line ? `${line} ${word}` : word;
    if (ctx.measureText(test).width > maxWidth && line) {
      ctx.fillText(line, x, y + lines * lineHeight);
      line = word; lines++;
      if (lines >= maxLines) return y + lines * lineHeight;
    } else line = test;
  }
  if (line) ctx.fillText(line, x, y + lines * lineHeight);
  return y + (lines + 1) * lineHeight;
}

export async function makeStatusCard(listing, tier = null) {
  // M70: never assert Verified / money-held unconditionally.
  // Real seller trust from the server; a sold/expired listing
  // gets a plain card with no safety claims.
  const trust = await fetchSellerTrust(listing.seller_id).catch(() => null);
  const live = listing.status === "active" &&
    !(listing.expires_at && new Date(listing.expires_at).getTime() <= Date.now());
  const verified = live && trust?.verified === true;
  tier = trust ? trustTier(trust.sales || 0) : null; // caller tier never trusted (2026-12-15)
  if (!live) tier = null;
  const W = 1080, H = 1920;
  const canvas = document.createElement("canvas");
  canvas.width = W; canvas.height = H;
  const ctx = canvas.getContext("2d");
  const grad = ctx.createLinearGradient(0, 0, 0, H);
  grad.addColorStop(0, "#13263F"); grad.addColorStop(0.55, "#0F172A");
  grad.addColorStop(1, "#000000");
  ctx.fillStyle = grad; ctx.fillRect(0, 0, W, H);

  // Status progress bars + header
  ctx.fillStyle = "#ffffff"; roundRect(ctx, 64, 56, 300, 8, 4); ctx.fill();
  ctx.fillStyle = "rgba(255,255,255,.35)";
  roundRect(ctx, 388, 56, 300, 8, 4); ctx.fill();
  roundRect(ctx, 712, 56, 304, 8, 4); ctx.fill();
  ctx.fillStyle = "#ffffff";
  ctx.font = "800 52px system-ui, sans-serif";
  ctx.textAlign = "left"; ctx.fillText("PulseMarket", 64, 160);
  const badge = tier && verified ? `${tier.icon} ${tier.label}`
    : verified ? "✓ Verified" : "PulseMarket";
  ctx.font = "700 36px system-ui, sans-serif";
  const bw = ctx.measureText(badge).width + 56;
  ctx.fillStyle = "rgba(255,255,255,.14)";
  roundRect(ctx, W - 64 - bw, 108, bw, 68, 34); ctx.fill();
  ctx.fillStyle = "#FFB59F"; ctx.textAlign = "center";
  ctx.fillText(badge, W - 64 - bw / 2, 154);

  // Real listing photo, cover-cropped in a rounded frame.
  const px = 64, py = 230, pw = W - 128, ph = 880;
  const img = await loadPhoto(listing.photos?.[0]);
  ctx.save(); roundRect(ctx, px, py, pw, ph, 48); ctx.clip();
  if (img) {
    const scale = Math.max(pw / img.width, ph / img.height);
    const dw = img.width * scale, dh = img.height * scale;
    ctx.drawImage(img, px + (pw - dw) / 2, py + (ph - dh) / 2, dw, dh);
  } else {
    // CORS-blocked or no photo: gradient + category emoji fallback.
    const g2 = ctx.createLinearGradient(px, py, px + pw, py + ph);
    g2.addColorStop(0, "#FF6B4A"); g2.addColorStop(1, "#13263F");
    ctx.fillStyle = g2; ctx.fillRect(px, py, pw, ph);
    const emoji = CATEGORY_EMOJI.find(([re]) => re.test(listing.category || ""))?.[1] || "🛍";
    ctx.font = "340px system-ui, sans-serif"; ctx.textAlign = "center";
    ctx.fillText(emoji, W / 2, py + ph / 2 + 120);
  }
  ctx.restore();

  // Item details
  let y = py + ph + 96;
  ctx.textAlign = "left";
  ctx.fillStyle = "#FFB59F";
  ctx.font = "800 38px system-ui, sans-serif";
  ctx.fillText(listing.listing_type === "swap" ? "F O R   S W A P" : "F O R   S A L E", 64, y); y += 92;
  ctx.fillStyle = "#ffffff";
  ctx.font = "800 76px system-ui, sans-serif";
  y = wrapText(ctx, listing.title, 64, y, W - 128, 88, 2) + 18;
  ctx.fillStyle = "#cccccc";
  ctx.font = "400 44px system-ui, sans-serif";
  const meta = [listing.condition, listing.state,
    listing.seller_label ? `${displaySellerLabel(listing.seller_label)}${verified ? " ✓" : ""}` : verified ? "Verified seller ✓" : "Seller"]
    .filter(Boolean).join(" · ");
  ctx.fillText(meta.slice(0, 44), 64, y); y += 104;
  ctx.fillStyle = "#FFB59F";
  ctx.font = "800 96px system-ui, sans-serif";
  ctx.fillText(formatMoney(listing.price, listing.currency || "NGN"), 64, y); y += 72;
  ctx.fillStyle = "#bbbbbb";
  ctx.font = "400 42px system-ui, sans-serif";
  // Money-held only for shipping/held listings; a meetup-only card
  // must not promise a hold on a cash meetup (2026-12-24).
  const ships = Array.isArray(listing.delivery_methods) && listing.delivery_methods.includes("shipping");
  ctx.fillText(!live ? "See this item on PulseMarket"
    : listing.listing_type === "swap" ? (verified ? "Swap safely with verified people" : "Swap on PulseMarket — check the person first")
    : ships ? "🔒 Money held until you confirm" : "Meet safely — inspect before you pay", 64, y);

  // Tap pill + link text (Status viewers tap the shared link).
  const url = `${window.location.origin}/listing/${listing.id}`;
  ctx.fillStyle = "#ffffff";
  roundRect(ctx, 64, H - 236, W - 128, 112, 56); ctx.fill();
  ctx.fillStyle = "#111111"; ctx.textAlign = "center";
  ctx.font = "800 48px system-ui, sans-serif";
  ctx.fillText(listing.listing_type === "swap" ? "Tap to swap safe ↑" : "Tap to buy safe ↑", W / 2, H - 162);
  ctx.fillStyle = "#999999";
  ctx.font = "400 34px system-ui, sans-serif";
  ctx.fillText(url.replace(/^https?:\/\//, ""), W / 2, H - 64);

  return new Promise((resolve, reject) =>
    canvas.toBlob((b) => (b ? resolve(b) : reject(new Error("card failed"))), "image/png"));
}

// Share the Status card: native file share when supported, else
// download the PNG + copy the link + open WhatsApp with the text.
export async function shareStatusCard(listing, tier = null) {
  const blob = await makeStatusCard(listing, tier);
  const file = new File([blob], "pulsemarket-status.png", { type: "image/png" });
  const url = `${window.location.origin}/listing/${listing.id}`;
  if (navigator.canShare?.({ files: [file] })) {
    await navigator.share({ files: [file], title: listing.title, text: shareText(listing), url });
    return "shared";
  }
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = "pulsemarket-status.png";
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 4000);
  try { await navigator.clipboard.writeText(url); } catch { /* link is in the card */ }
  window.open(whatsappShareUrl(listing), "_blank", "noreferrer");
  return "downloaded";
}

const KEYWORDS = [
  [/iphone|samsung|phone|tecno|infinix|redmi|xiaomi|oppo|vivo/i, "Phones & gadgets", "Phone"],
  [/shoe|sneaker|nike|adidas|heel|sandal/i, "Fashion", "Shoes"],
  [/shirt|dress|jean|trouser|cloth|hoodie|jacket|skirt|gown/i, "Fashion", "Clothing"],
  [/book|textbook|novel|handout/i, "Books & study", "Book"],
  [/laptop|macbook|hp |dell|lenovo/i, "Electronics", "Laptop"],
  [/tv|television|fridge|fan|generator|speaker|headphone|earbud|airpod/i, "Electronics", "Electronics item"],
  [/bed|mattress|chair|table|wardrobe|sofa/i, "Home & hostel", "Home item"],
  [/watch|bag|perfume|cream|makeup/i, "Beauty & care", "Beauty item"],
  [/ball|bicycle|bike|dumbbell|jersey/i, "Sports & fitness", "Sports item"],
];
// Smart fill: filename keywords -> suggestion seller edits. Not AI.
export function smartFill(fileName = "", currency = "NGN") {
  const clean = fileName.replace(/\.[^.]+$/, "").replace(/[-_]+/g, " ")
    .replace(/\b(img|image|photo|dsc|pxl|whatsapp)\b/gi, "").replace(/\d{4,}/g, "").trim();
  const hit = KEYWORDS.find(([re]) => re.test(clean));
  const category = hit?.[1] || "Other";
  const title = clean.length >= 4
    ? clean.replace(/\b\w/g, (c) => c.toUpperCase()).slice(0, 60)
    : hit?.[2] || "Item for sale";
  return {
    title, category, condition: "Good",
    price: estimateSwapValue({ condition: "Good", category, currency }),
    description: `${title} in good condition. Works well, selling because I no longer need it. Check the photos — what you see is what you get. Chat me with any question.`,
  };
}

// Saves count (M70): server aggregate RPC — watchlist RLS only
// ever showed the seller their own saves, so the hint was dead.
export async function fetchSaveCount(listingId) {
  if (!supabase || !listingId) return null;
  const { data, error } = await supabase.rpc("listing_save_count", { p_listing_id: listingId });
  return error ? null : data ?? 0;
}
export async function fetchSaveCounts(ids) {
  const out = {};
  if (!supabase || !ids?.length) return out;
  const { data, error } = await supabase.rpc("listing_save_counts", { p_ids: ids.slice(0, 100) });
  if (!error) for (const r of data || []) out[r.listing_id] = r.saves;
  return out;
}

// Price dropped (M70): savers are notified by the server trigger
// (pm_notify_price_drop) — the seller cannot read their watchlist
// rows, so the old client path never fired. Kept as a no-op so
// call sites stay unchanged.
export async function notifyPriceDrop() {
  return 0;
}
