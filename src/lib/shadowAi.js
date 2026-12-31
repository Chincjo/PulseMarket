// Shadow AI helper scaffold (Richard, 2026-12-22). OFF by default:
// no API key in the app, no paid calls. A future provider runs
// SERVER-side only (key never in browser), behind rate limit +
// cache + monthly cost cap below. Until then every function is a
// deterministic local fallback, labelled "AI suggestion".
// HARD WALL: never touch/settle money, refunds, disputes or final
// verification. Summary/suggestion only; human approves. Support
// answers are drafts for Rio's check queue, never auto-sent.
import { hasContactDetails } from "./contactGuard.js";
import { gigQuote, weightFields, fmtKg } from "./gigRates.js";

export const SHADOW_AI = {
  enabled: false, // flip only with a server provider + Richard's word
  provider: null, // { suggest(task, input) } injected server-side later
  limits: { perUserPerHour: 20, perUserPerDay: 60, cacheTtlHours: 24,
    monthlyCostCapNgn: 5000, maxInputChars: 4000, maxPhotos: 4 },
  forbidden: ["release_money", "refund", "settle_dispute",
    "approve_verification", "send_support_answer", "set_final_price"],
};
export const aiLabel = "AI suggestion — check it, you decide";
const clean = (s, n = 200) => String(s || "").replace(/\s+/g, " ").trim().slice(0, n);
const titleCase = (s) => clean(s, 80).replace(/\b\w/g, (c) => c.toUpperCase());

const CATS = [
  [/iphone|samsung|tecno|infinix|redmi|xiaomi|phone/i, "Phones & gadgets", ["phone", "smartphone"]],
  [/laptop|macbook|notebook/i, "Electronics", ["laptop", "computer"]],
  [/shoe|sneaker|heel|sandal/i, "Fashion", ["shoes", "footwear"]],
  [/shirt|dress|jean|trouser|hoodie|jacket|gown|cloth/i, "Fashion", ["clothing", "fashion"]],
  [/bag|backpack|purse/i, "Fashion", ["bag"]],
  [/watch/i, "Beauty & care", ["watch"]],
  [/book|textbook|novel/i, "Books & study", ["book", "study"]],
  [/tv|fridge|fan|generator|speaker|headphone|earbud/i, "Electronics", ["electronics"]],
  [/bed|mattress|chair|table|wardrobe|sofa/i, "Home & hostel", ["home"]],
  [/ball|bicycle|bike|dumbbell|jersey/i, "Sports & fitness", ["sports"]],
];
export function suggestListing({ title = "", description = "", condition = "" } = {}) {
  const text = `${title} ${description}`;
  const hit = CATS.find(([re]) => re.test(text));
  const base = titleCase(title) || "Item for sale";
  return { label: aiLabel, humanApprove: true,
    title: condition && !base.toLowerCase().includes(condition.toLowerCase())
      ? `${base} — ${titleCase(condition)}` : base,
    category: hit?.[1] || "Other",
    tags: [...new Set([...(hit?.[2] || []),
      ...clean(text, 120).toLowerCase().split(/[^a-z0-9]+/)
        .filter((w) => w.length > 3).slice(0, 5)])].slice(0, 8),
    conditionWords: condition
      ? `Condition: ${condition}. Show every mark in photos and write every fault.`
      : "Pick the true condition and write every fault." };
}

// Honest price guidance: NO invented market price. A range appears
// only from dated comparable listings the caller supplies.
export function priceGuidance({ sellerPrice, comparables = [] } = {}) {
  const dated = comparables.filter((c) => Number(c?.price) > 0 && c?.source && c?.date);
  if (dated.length < 3) return { label: aiLabel, range: null,
    note: "No dated price range yet — compare live listings on PulseMarket. Do not treat one seller price as fair by itself.",
    questions: ["Any replaced parts?", "What is missing from the box?", "Can you show it working?"] };
  const prices = dated.map((c) => Number(c.price)).sort((a, b) => a - b);
  const low = prices[0], high = prices[prices.length - 1];
  const p = Number(sellerPrice) || null;
  return { label: aiLabel, range: { low, high },
    source: `${dated.length} dated comparables, latest ${dated.map((c) => c.date).sort().pop()}`,
    verdict: !p ? "Enter seller price to compare."
      : p < low ? "Below range — inspect carefully before paying."
      : p > high ? "Above range — ask what makes it higher."
      : "Inside the dated range.",
    questions: ["Any replaced parts?", "What is missing from the box?"] };
}

export function photoChecklist({ photoCount = 0, hasVideo = false } = {}) {
  const items = [
    [photoCount >= 1, "At least 1 real photo of the item"],
    [photoCount >= 3, "Front, back and close-up photos (3+)"],
    [hasVideo, "Short video showing it works (optional, helps trust)"],
  ];
  return { label: aiLabel, items: items.map(([ok, text]) => ({ ok, text })),
    tips: ["Bright light, clean lens", "Show scratches, stains and missing parts",
      "No screenshot or downloaded photo — real item only"] };
}

export function scamGuard(text = "") {
  const t = String(text || "");
  const flags = [];
  if (hasContactDetails(t)) flags.push("Contact/bank details in public text — keep chat and payment on PulseMarket.");
  if (/\b(pay|transfer|send money)\b[^.]{0,30}\b(outside|direct|my account|first)\b/i.test(t))
    flags.push("Asks for payment outside PulseMarket hold.");
  if (/\b(code|otp|pin|password)\b[^.]{0,20}\b(send|share|tell|give)\b/i.test(t)
    || /\b(send|share|tell|give)\b[^.]{0,20}\b(code|otp|pin|password)\b/i.test(t))
    flags.push("Asks for a code/PIN/password — never share.");
  if (/\b(urgent|now now|last chance)\b/i.test(t) && /\b(pay|transfer)\b/i.test(t))
    flags.push("Pressure to pay fast.");
  return { label: aiLabel, flags, safe: flags.length === 0,
    note: flags.length ? "Human checks before anything moves." : "No scam words found. Still pay only through PulseMarket hold or cash face to face." };
}

export function shippingSuggestion({ sellerState, buyerState, weight } = {}) {
  const w = weightFields(weight || {});
  const quote = gigQuote({ sellerState, buyerState, weightKg: w.parcel_weight_kg });
  return { label: aiLabel, humanApprove: true,
    weightLine: w.parcel_weight_kg
      ? `Normal ${fmtKg(w.item_weight_kg)} + packaging ${fmtKg(w.packaging_weight_kg)} = total ${fmtKg(w.parcel_weight_kg)} (buyer and seller see this; GIG uses total)`
      : "Add normal + packaging weight first.",
    quote, parkNote: "Nearest GIG park is assigned by the team from seller/buyer area — AI only suggests, team confirms." };
}
// Optional guess hook: provider off => no guess invented.
export function weightGuess() {
  return { label: aiLabel, guessKg: null, optional: true,
    ask: "Use this as final weight?",
    note: "AI weight guess is not switched on — enter the real weight." };
}

const SYNONYMS = { phone: ["smartphone", "iphone", "android"], shoes: ["sneakers", "footwear"],
  laptop: ["notebook", "macbook", "computer"], bag: ["backpack", "purse"],
  clothes: ["shirt", "dress", "hoodie"], tv: ["television"], bike: ["bicycle"] };
export function expandSearch(q = "") {
  const words = clean(q, 120).toLowerCase().split(/[^a-z0-9@_]+/).filter(Boolean);
  const extra = words.flatMap((w) => SYNONYMS[w] || []);
  return [...new Set([...words, ...extra])];
}
export const matchesSearch = (listing, q) => {
  const hay = `${listing?.title || ""} ${listing?.description || ""} ${listing?.category || ""}`.toLowerCase();
  // Night 2026-12-31: AND across the buyer's words (each word may
  // match itself or a synonym) — OR matched "iphone 12" to anything
  // containing "12".
  const words = clean(q, 120).toLowerCase().split(/[^a-z0-9@_]+/).filter(Boolean);
  return !words.length || words.every((w) =>
    [w, ...(SYNONYMS[w] || [])].some((t) => hay.includes(t)));
};

// Facts-only summary. Never a decision, never money movement.
export function summarizeAdmin({ order, dispute, evidenceCount = 0 } = {}) {
  const o = order || {}, d = dispute || {};
  const lines = [
    o.code ? `Order ${o.code}: status ${o.status || "unknown"}, method ${o.payment_method || "unknown"}.` : null,
    o.total != null ? `Total on record: ${o.total} ${o.currency || "NGN"} (item ${o.item_price ?? "?"}, shipping ${o.shipping_fee ?? "?"}).` : null,
    d.id ? `Dispute ${d.status === "resolved" ? "resolved" : "open"}: ${clean(d.reason || d.category || "reason on file", 160)}.` : "No dispute on this record.",
    `Evidence items on file: ${evidenceCount}.`,
    "Summary only — Richard + Rio decide. AI does not touch money or settle disputes.",
  ].filter(Boolean);
  return { label: aiLabel, summary: lines.join(" "), decision: null };
}

// Support: draft only, queued for Rio's proper check before sending.
export function supportDraft(question = "") {
  const q = clean(question, 500).toLowerCase();
  const draft = /fee|charge/.test(q)
    ? "Listing is free. Online buyer pays 6% service fee plus shipping (includes handling), shown at checkout. Cash face to face has no fee."
    : /held|hold|confirm/.test(q)
      ? "Online money is held until the buyer checks the item and confirms, or 48 hours pass after delivery."
      : /ship|gig|park|deliver/.test(q)
        ? "Richard/the team pays GIG; the seller drops the parcel at the assigned GIG park and the buyer collects at their assigned park."
        : "Thank you for asking. The team will check and reply properly.";
  return { label: aiLabel, draft, status: "pending_rio_check", autoSend: false };
}

export function pulseClipText({ title = "", condition = "", priceText = "", sellerId = "" } = {}) {
  const t = titleCase(title) || "This item";
  return { label: aiLabel, humanApprove: true,
    hook: `${t} — check the condition before you pay`,
    caption: `${t}${condition ? ` · ${condition}` : ""}${priceText ? ` · ${priceText}` : ""}. Money held on PulseMarket until buyer confirms.${sellerId ? ` Seller ${sellerId}` : ""}`,
    hashtags: ["#PulseMarket", "#BuySafe", "#PulseMarket"] };
}

export function translatePlaceholder(text = "", target = "simple English") {
  return { label: aiLabel, text: clean(text, 1000), target,
    note: "Translation provider not switched on — showing original text." };
}

// Provider gate: forbidden tasks refused even if a provider is added.
export async function runShadowAi(task, input = {}) {
  if (SHADOW_AI.forbidden.includes(task))
    return { refused: true, note: "AI never does this. Human decides." };
  if (!SHADOW_AI.enabled || !SHADOW_AI.provider)
    return { refused: false, provider: "local-fallback", task, input: undefined };
  return SHADOW_AI.provider.suggest(task, input); // server-side only
}
