// Sell — publish a REAL listing to Supabase (Milestone 4).
// The listing's university and state come from the seller's verified
// university (locked), never from a free choice. Photos are uploaded to the
// listing-photos bucket first; the listing stores their public URLs.
// No sample or fake listings are ever created here — only what the student
// publishes themselves.
//
// EVERYTHING the form asks for is compulsory: the seller must pick a
// condition, a category, a delivery method (and transport + ships-to for
// shipping, or a safe meetup spot for meetups), add at least 1 photo and
// write a description of at least 20 characters. Only "What does it cost
// new?" is optional — it only feeds the suggested price. Each step refuses
// to advance until its own fields are filled, and Publish stays blocked
// until the whole form is valid. Milestone 13 adds the same rules as
// database CHECK constraints, so a listing cannot be slipped in by
// bypassing this form.
import { useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { CATEGORIES, CONDITIONS, GENERIC_MEETUP_SPOTS, NIGERIAN_STATES, SAFE_MEETUP_SPOTS, currencySymbol, universityState } from "../lib/data";
import { feeBreakdown, formatMoney, serviceFeeLabel, suggestPrice } from "../lib/fees";
import { createListingRow, LISTING_PHOTOS_BUCKET, maxPriceFor, sellerLabelFor, uploadListingPhotos } from "../lib/listings";
import { assertSellerClearOfDebt } from "../lib/shipping";
import { isSupabaseConfigured, supabase } from "../lib/supabase";
import { GhostButton, PrimaryButton, SellSwapTabs, inputCls } from "../components/ui";
import { useAuth } from "../lib/auth";
import { smartFill } from "../lib/ideas";
import { ListingCoach } from "../components/RioUpgrades";
import ParcelWeightField from "../components/ParcelWeightField";
import { ListingAiPanel } from "../components/ShadowAiPanel";
import { validParcelWeightKg, weightFields } from "../lib/gigRates";

const STEPS = ["Item", "Price", "Delivery", "Campus", "Photos", "Description", "Meet-up & safety"];

// Night deep check 2026-12-06: publish() had no timeout anywhere —
// a hung debt check or photo upload left the seller on
// "Publishing…" for ever, with the button disabled until a reload.
// Race the two calls that can safely be retried against a clock.
// Morning 2026-12-28: the listing-row insert is timed too, but a
// timeout there says check My listings before retrying (the row may
// have landed). A timed-out photo upload is cleaned up when it
// eventually lands, so retries do not orphan copies.
function withTimeout(promise, ms = 15000) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(
      () => reject(new Error("Network timed out — check your connection and try again.")),
      ms
    );
  });
  return Promise.race([
    promise.finally(() => {
      if (timer) clearTimeout(timer);
    }),
    timeout,
  ]);
}

function downscale(file) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    const reader = new FileReader();
    reader.onerror = () => reject(new Error("Could not read that photo. Try a different one."));
    reader.onload = () => {
      // A non-image file never fires onload — without onerror the
      // promise never settles and adding a photo hangs for ever.
      img.onerror = () => reject(new Error("That file is not a photo — choose an image file."));
      img.onload = () => {
        try {
          // Night 2026-12-31: a tiny file can decode to a huge
          // bitmap and crash a low-end phone tab. Real phone
          // photos pass; decompression bombs are refused plainly.
          if (img.width > 16000 || img.height > 16000 || img.width * img.height > 100000000)
            return reject(new Error("That photo is too large — choose a smaller one."));
          const max = 600;
          const scale = Math.min(1, max / Math.max(img.width, img.height));
          const canvas = document.createElement("canvas");
          canvas.width = Math.max(1, Math.round(img.width * scale));
          canvas.height = Math.max(1, Math.round(img.height * scale));
          canvas.getContext("2d").drawImage(img, 0, 0, canvas.width, canvas.height);
          resolve(canvas.toDataURL("image/jpeg", 0.75));
        } catch {
          // A tainted canvas (or any draw failure) throws here —
          // without this the promise never settles and adding the
          // photo hangs for ever.
          reject(new Error("Could not read that photo. Try a different one."));
        }
      };
      img.src = reader.result;
    };
    reader.readAsDataURL(file);
  });
}

export default function Sell({ verification }) {
  const { user } = useAuth();
  const navigate = useNavigate();
  const [step, setStep] = useState(0);
  const [name, setName] = useState("");
  // No defaults on the choice fields: the seller must pick each one.
  const [condition, setCondition] = useState("");
  const [category, setCategory] = useState("");
  const [newPrice, setNewPrice] = useState("");
  const [price, setPrice] = useState("");
  const [delivery, setDelivery] = useState("");
  const [courier, setCourier] = useState("");
  const [parcelWeight, setParcelWeight] = useState({normal:"",packaging:"",total:"",totalOnly:false});
  const [shipsTo, setShipsTo] = useState("");
  const [photos, setPhotos] = useState([]);
  const [description, setDescription] = useState("");
  const [spot, setSpot] = useState("");
  const [published, setPublished] = useState(null);
  const [publishing, setPublishing] = useState(false);
  // Morning deep check 2026-11-30 (H1): synchronous double-tap
  // guard for publish() — the `publishing` state only disables the
  // button after React re-renders, so two fast taps could both run
  // the debt gate, photo upload and createListingRow. A ref flips
  // in the same tick (same pattern as Checkout's reservingRef).
  const publishingRef = useRef(false);
  // Night deep check 2026-12-01: in-flight guard for photo picks —
  // the 4-photo cap below reads the `photos` state from this render,
  // so two rapid picks both passed it while the first batch was still
  // downscaling, and up to 8 photos landed. Same ref pattern as
  // publishingRef above.
  const photosBusyRef = useRef(false);
  const [error, setError] = useState("");
  const [smartNote, setSmartNote] = useState("");

  // Milestone 25: the listing belongs to the seller's verified
  // identity — a student's university (locked) or an ordinary
  // seller's country (locked). Prices are in the seller's locked
  // currency.
  const isOrdinary = verification?.accountType === "ordinary";
  const university = verification?.university || "";
  const country = verification?.country || "Nigeria";
  const currency = verification?.currency || "NGN";
  const curSymbol = currencySymbol(currency);
  const meetupSpots = isOrdinary ? GENERIC_MEETUP_SPOTS : SAFE_MEETUP_SPOTS;
  // Night deep check 2026-11-28: this used to start as the country
  // name ("Nigeria"), so the compulsory "State / region" check on
  // step 3 passed without the seller ever typing a region — and the
  // listing was published with state = "Nigeria". Start empty so
  // the check bites. (Students never use this field: their state
  // comes from the locked university above.)
  const [region, setRegion] = useState("");
  const state = isOrdinary ? region.trim() : universityState(university);

  const suggested = newPrice && condition ? suggestPrice(newPrice, condition, currency) : null;
  // Milestone 42 (B2): the preview shows what the eventual BUYER
  // pays, and the buyer is unknown here — so the seller's own
  // grace period must never leak into it (a seller in their own
  // free days would otherwise see "$0 service fee" for a listing
  // whose buyer pays the standard fee). Pass false explicitly.
  const fees = feeBreakdown(price, "held", currency, { serviceFeeWaived: false });

  // -------------------------------------------------------------------------
  // Compulsory-field rules. missingFor(step) names exactly what is still
  // missing on one step; missingAll() covers the whole form for Publish.
  // -------------------------------------------------------------------------
  function missingFor(i) {
    switch (i) {
      case 0: {
        const missing = [];
        if (!name.trim()) missing.push("Item name");
        if (name.trim().length > 120) missing.push("Item name (under 120 characters)");
        if (!condition) missing.push("Condition");
        if (!category) missing.push("Category");
        return missing;
      }
      case 1: {
        // Morning deep check 2026-12-05: the price used to be
        // silently rounded (8500.6 became 8501, "1e3" became 1000)
        // — the seller never saw the change. Only plain whole
        // digits are accepted now, same rule as the edit form.
        if (!/^\d+$/.test(String(price).trim())) {
          return ["Your price (whole numbers only — no decimals)"];
        }
        const n = Math.round(Number(price) || 0);
        if (!price || n <= 0) return ["Your price (above 0)"];
        // Night deep check 2026-11-30: the cap is currency-aware
        // (maxPriceFor) — the old flat ₦50,000,000 let a USD seller
        // pass the form at e.g. $40,000 and only fail at publish.
        const cap = maxPriceFor(currency);
        if (n > cap) return [`Your price (under ${formatMoney(cap, currency)})`];
        return [];
      }
      case 2: {
        const missing = [];
        if (!delivery) {
          missing.push("Delivery choice (Meet in person or Ship it)");
        } else if (delivery === "shipping") {
          if (!courier.trim()) missing.push("Transport");
          if (!validParcelWeightKg(weightFields(parcelWeight).parcel_weight_kg)) missing.push("Parcel weight in kg (weigh it with packaging)");
          if (!shipsTo) missing.push("Who can buy this (same state or anywhere)");
        }
        return missing;
      }
      case 3:
        // Student: campus is locked from verification — nothing to
        // fill in here. Ordinary: the state / region is free text.
        return isOrdinary && !region.trim() ? ["State / region"] : [];
      case 4:
        return photos.length === 0 ? ["At least 1 photo"] : [];
      case 5:
        if (description.trim().length < 20)
          return ["Description (at least 20 characters)"];
        if (description.trim().length > 2000)
          return ["Description (under 2,000 characters)"];
        return [];
      case 6:
        return delivery === "meetup" && !spot ? ["Safe meetup spot"] : [];
      default:
        return [];
    }
  }

  function missingAll() {
    return [0, 1, 2, 3, 4, 5, 6].flatMap((i) => missingFor(i));
  }

  function missingMessage(missing) {
    return `Still needed: ${missing.join(", ")}.`;
  }

  // Advance one step only when this step is complete.
  function nextStep() {
    const missing = missingFor(step);
    if (missing.length > 0) {
      setError(missingMessage(missing));
      return;
    }
    setError("");
    setStep(step + 1);
  }

  // Step pills: free to go back, forward only through completed steps.
  function goToStep(i) {
    if (i <= step) {
      setError("");
      setStep(i);
      return;
    }
    for (let s = step; s < i; s++) {
      const missing = missingFor(s);
      if (missing.length > 0) {
        setError(missingMessage(missing));
        return;
      }
    }
    setError("");
    setStep(i);
  }

  async function onPhotos(e) {
    // Night deep check 2026-12-01: a second pick while the first
    // batch is still downscaling is refused — the cap below reads
    // the stale render-closure `photos`, so two rapid picks both
    // passed it and appended up to 8 photos. The input is cleared
    // in finally either way, so the same files can be picked again.
    if (photosBusyRef.current) {
      setError("Still adding your photos — wait a moment, then pick again.");
      e.target.value = "";
      return;
    }
    photosBusyRef.current = true;
    try {
      // Morning deep check 2026-12-01 (m16): at 4 photos the pick
      // used to do nothing at all — no photo, no message. Say so.
      if (photos.length >= 4) {
        setError("You already have 4 photos — remove one to add another.");
        return;
      }
      const files = [...e.target.files].slice(0, 4 - photos.length);
      // Deep check 2026-12-21: smart fill must never satisfy the
      // compulsory fields with invented condition/price/description
      // ("works well" the seller never wrote). Title + category
      // suggestion only; the seller writes the rest themselves.
      if (files[0] && files[0].size <= 10 * 1024 * 1024) { const f = smartFill(files[0].name, currency);
        if (!name) setName(f.title); if (!category) setCategory(f.category);
        setSmartNote(`Smart fill suggestion: ${f.title} · ${f.category} — check it, then add your own condition, price and description.`); }
      const urls = [];
      for (const f of files) {
        // Milestone 20 (APP-16): reject an oversized photo BEFORE
        // reading it — a 30MB photo used to be read into memory and
        // downscaled before anything complained.
        if (f.size > 10 * 1024 * 1024) {
          setError("That photo is too big — keep listing photos under 10MB.");
          continue;
        }
        try {
          urls.push(await downscale(f));
        } catch (err) {
          setError(err?.message || "Could not read that photo. Try a different one.");
        }
      }
      // Morning deep check 2026-12-01 (m16): a failed photo used to
      // leave its error standing even after a later photo saved
      // fine — a success clears it.
      if (urls.length > 0) {
        // Belt and braces: the guard above stops a second pick, but
        // the list never grows past 4 photos whatever happens.
        setPhotos((prev) => [...prev, ...urls].slice(0, 4));
        setError("");
      }
    } finally {
      photosBusyRef.current = false;
      e.target.value = "";
    }
  }

  async function publish() {
    // Busy guard first: the button only disables after re-render,
    // so two fast taps used to run publish twice — photos uploaded
    // twice and two identical listings created. The ref flips in the
    // same tick, so the second tap sees it immediately. It is set
    // below, after validation and before the first await — a tap
    // that fails validation never sets it, so it can be retried.
    if (publishing || publishingRef.current) return;
    setError("");
    // Defence in depth: never publish an incomplete listing, even if the
    // button state and this check ever disagree.
    const missing = missingAll();
    if (missing.length > 0) {
      setError(missingMessage(missing));
      return;
    }
    if (!isSupabaseConfigured() || !user) {
      setError("Publishing is not switched on yet — the owner is setting up the listings database. Try again soon.");
      return;
    }
    if (!isOrdinary && !university) {
      setError("Your university is not set. Please finish verification first.");
      return;
    }
    if (isOrdinary && !country) {
      setError("Your country is not set. Please finish verification first.");
      return;
    }
    publishingRef.current = true;
    setPublishing(true);
    // Night deep check 2026-12-02: photoUrls lives outside the
    // try so a createListingRow failure can clean up the photos
    // already uploaded (see the catch below).
    let photoUrls = [];
    let insert = null; let keepLocked = false; // 2026-12-30 lock-until-settle
    const removeUrls = async (urls) => {
      if (!urls?.length || !supabase?.supabaseUrl) return;
      try {
        const prefix = `${supabase.supabaseUrl}/storage/v1/object/public/${LISTING_PHOTOS_BUCKET}/`;
        const paths = urls.filter((u) => typeof u === "string" && u.startsWith(prefix)).map((u) => u.slice(prefix.length));
        if (paths.length) await withTimeout(supabase.storage.from(LISTING_PHOTOS_BUCKET).remove(paths), 15000); // 2026-12-30 hung remove trapped Publishing
      } catch { /* best effort */ }
    };
    try {
      // Debt gate (Milestone 19): a seller who still owes money
      // from an earlier order must settle it with the team before
      // listing again. This throws a plain message naming the amount
      // owed, which publish's catch shows as the error. It runs
      // before any photo upload, so a blocked seller uploads nothing.
      await withTimeout(assertSellerClearOfDebt(user.id));
      if (photos.length) {
        const upload = uploadListingPhotos(user.id, photos);
        try {
          photoUrls = await withTimeout(upload, 60000);
        } catch (err) {
          upload.then(removeUrls).catch(() => {});
          throw err;
        }
      }
      // Night check 2026-12-14: seller_label is public on every card —
      // never derive it from the email (publishes the address prefix /
      // phone-number emails). Verified first name, else neutral.
      const sellerLabel = sellerLabelFor(verification);
      insert = createListingRow({
        seller_id: user.id,
        seller_label: sellerLabel,
        title: name.trim(),
        description: description.trim(),
        price: Math.max(0, Math.round(Number(price) || 0)),
        condition,
        category,
        university: isOrdinary ? null : university,
        state,
        country,
        currency,
        ships_to: delivery === "shipping" ? shipsTo : "same_state",
        delivery_methods: delivery === "shipping" ? ["shipping"] : ["meetup"],
        courier: delivery === "shipping" ? courier.trim() : null,
        ...(delivery==="shipping"?weightFields(parcelWeight):{parcel_weight_kg:null,item_weight_kg:null,packaging_weight_kg:null}),
        meetup_spot: delivery === "meetup" ? spot : null,
        photos: photoUrls,
        status: "active",
      });
      const row = await withTimeout(insert, 30000).catch((err) => {
        if (/timed out/i.test(err?.message || ""))
          throw new Error("Publishing timed out — it may still go live. Publish stays locked until it settles; check My listings, or reload this page before trying again.");
        throw err;
      });
      setPublished(row);
    } catch (err) {
      // Night deep check 2026-12-02: photos are uploaded before
      // the listing row is created, so a create failure used to
      // leave them orphaned in the bucket (uploadListingPhotos
      // only cleans up its own failures). Best-effort remove them
      // — a failed cleanup must never mask the original publish
      // error, so it is guarded and the error below is unchanged.
      if (/check My listings/i.test(err?.message || "") && insert) {
        // The first insert may still land — keep Publish disabled
        // until it settles, then show it live or free the button.
        keepLocked = true;
        insert.then((row) => setPublished(row), async () => {
          await removeUrls(photoUrls);
          setError("That publish did not go live — check My listings, then you can try again.");
          publishingRef.current = false; setPublishing(false);
        });
      } else await removeUrls(photoUrls);
      const msg = err?.message || "";
      if (/relation .* does not exist|Could not find the table/i.test(msg)) {
        setError("Publishing is not switched on yet — the owner is setting up the listings database. Try again soon.");
      } else {
        setError(msg || "Could not publish your listing. Check your connection and try again.");
      }
    } finally {
      if (!keepLocked) { publishingRef.current = false; setPublishing(false); }
    }
  }

  if (published) {
    return (
      <div className="space-y-4 pt-6 text-center">
        <p className="text-2xl font-bold">Your listing is live</p>
        <p className="text-neutral-500">
          {isOrdinary ? "Buyers" : "Students"} in {state} can see it now
          {published.ships_to === "nationwide" ? " — and buyers anywhere too, because you ship nationwide" : ""}.
          You keep the full price; the buyer pays any fees.
        </p>
        <div className="flex flex-wrap justify-center gap-2">
          <PrimaryButton onClick={() => navigate(`/listing/${published.id}`)}>View your listing</PrimaryButton>
          <GhostButton onClick={() => navigate("/dashboard")}>My listings</GhostButton>
        </div>
      </div>
    );
  }

  return (
    <div className="space-y-8 pb-24">
      <SellSwapTabs active="sell" />
      <Link to="/plans" className="block rounded-2xl border border-brown bg-brown-soft p-4 text-sm text-brown-dark">
        <span className="font-bold">Plans &amp; Boost →</span>{" "}
        Free listings live 30 days. Boost an item for ₦500 (7 days), or get a
        plan from ₦1,500 with boosts included.
      </Link>
      <h1 className="text-2xl font-bold">Sell an item</h1>
      <ListingCoach name={name} category={category} condition={condition} price={price} newPrice={newPrice} photos={photos} description={description} delivery={delivery} />
      <div className="flex flex-wrap gap-1.5">
        {STEPS.map((s, i) => {
          // Milestone 25: step 3 is "Location", not "Campus", for
          // ordinary sellers.
          const label = isOrdinary && s === "Campus" ? "Location" : s;
          return (
            <button
              key={s}
              onClick={() => goToStep(i)}
              className={`rounded-full px-2.5 py-1 text-xs font-semibold ${i === step ? "bg-brown text-white" : "bg-neutral-100 dark:bg-neutral-900"}`}
            >
              {i + 1}. {label}
            </button>
          );
        })}
      </div>

      {step === 0 && (
        <div className="space-y-3">
          <ListingAiPanel title={name} description={description} condition={condition} photos={photos}
            onApply={({ title, category: c }) => { setName(title); if (CATEGORIES.includes(c)) setCategory(c); }} />
          <div className="rounded-2xl border border-brown bg-brown-soft p-4 text-sm text-brown-dark">
            <p className="font-bold">📸 Snap-to-list — Smart fill</p>
            <p className="mt-1">Add a photo first and we suggest a title and category. You edit everything — it is a suggestion, not AI.</p>
            <label className="pressable mt-3 inline-block cursor-pointer rounded-full bg-brown px-4 py-2 font-bold text-white">
              Add photo
              <input type="file" accept="image/*" className="hidden" onChange={onPhotos} />
            </label>
            {photos[0] ? <img src={photos[0]} alt="" className="mt-3 h-28 w-full rounded-xl object-cover" /> : null}
            {smartNote ? <p className="mt-2 font-semibold">{smartNote}</p> : null}
          </div>
          <label className="block text-sm font-semibold">Item name
            <input value={name} onChange={(e) => setName(e.target.value)} maxLength={120} placeholder="e.g. Scientific calculator" className={`${inputCls} mt-1`} />
          </label>
          <label className="block text-sm font-semibold">Condition
            <select value={condition} onChange={(e) => setCondition(e.target.value)} className={`${inputCls} mt-1`}>
              <option value="">Choose a condition…</option>
              {CONDITIONS.map((c) => <option key={c} value={c}>{c}</option>)}
            </select>
          </label>
          <label className="block text-sm font-semibold">Category
            <select value={category} onChange={(e) => setCategory(e.target.value)} className={`${inputCls} mt-1`}>
              <option value="">Choose a category…</option>
              {CATEGORIES.map((c) => <option key={c} value={c}>{c}</option>)}
            </select>
          </label>
        </div>
      )}

      {step === 1 && (
        <div className="space-y-3">
          <label className="block text-sm font-semibold">What does it cost new? (optional)
            <input value={newPrice} onChange={(e) => setNewPrice(e.target.value)} type="number" max={maxPriceFor(currency)} placeholder="e.g. 12000" className={`${inputCls} mt-1`} />
          </label>
          {suggested !== null && suggested > 0 && (
            <p className="rounded-xl bg-brown-soft px-3 py-2 text-sm text-brown-dark">
              Suggested price for {condition}: <b>{formatMoney(suggested, currency)}</b> — you can change it below.
            </p>
          )}
          <label className="block text-sm font-semibold">Your price ({curSymbol})
            <input value={price} onChange={(e) => setPrice(e.target.value)} type="number" placeholder="e.g. 8500" className={`${inputCls} mt-1`} />
          </label>
          {/* Morning deep check 2026-12-01 (m15): the fee box used
              to render for any price above 0 — including above the
              cap missingFor enforces, so the box showed fees for a
              price the form then refused. Hide it over the cap and
              say so inline instead. Night deep check 2026-12-07:
              a decimal price (8500.6) passed this gate too — the box
              showed a total for a price the form refuses (whole
              digits only, same rule as missingFor). Whole digits
              only, here as well. */}
          {price && /^\d+$/.test(String(price).trim()) && Number(price) > 0 && Math.round(Number(price) || 0) <= maxPriceFor(currency) ? (
            <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
              <p className="font-bold">What the buyer pays</p>
              <p className="mt-1 flex justify-between"><span>Item price</span><span>{formatMoney(fees.price, currency)}</span></p>
              <p className="flex justify-between text-neutral-500"><span>Service fee {serviceFeeLabel(fees.price, currency, { serviceFeeWaived: false })}</span><span>{formatMoney(fees.serviceFee, currency)}</span></p>
              <p className="mt-1 flex justify-between font-bold"><span>Buyer pays (held)</span><span>{formatMoney(fees.total, currency)}</span></p>
              <p className="mt-1 text-neutral-500">Shipping is charged on top at checkout when shipping is chosen — it is not part of this total.</p>
              <p className="mt-1 text-neutral-500">Cash face-to-face: no fees — buyer pays {formatMoney(fees.price, currency)}. You keep the full price either way.</p>
            </div>
          ) : null}
          {price && Math.round(Number(price) || 0) > maxPriceFor(currency) ? (
            <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">
              That price is over the {formatMoney(maxPriceFor(currency), currency)} limit — lower it to continue.
            </p>
          ) : null}
        </div>
      )}

      {step === 2 && (
        <div className="space-y-3">
          <p className="text-sm font-semibold">How will the buyer get it?</p>
          <div className="flex gap-2">
            <button onClick={() => setDelivery("meetup")} className={`flex-1 rounded-xl border px-3 py-3 text-sm font-semibold ${delivery === "meetup" ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>Meet in person</button>
            <button onClick={() => setDelivery("shipping")} className={`flex-1 rounded-xl border px-3 py-3 text-sm font-semibold ${delivery === "shipping" ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>Ship it</button>
          </div>
          {delivery === "shipping" && (
            <>
              <label className="block text-sm font-semibold">Transport — the company or transport you will send it with (e.g. GIG Logistics, GUO Transport, Air Peace, God is Good Motors, DHL)
                <input
                  value={courier}
                  onChange={(e) => setCourier(e.target.value)}
                  maxLength={120}
                  placeholder="e.g. GIG Logistics"
                  className={`${inputCls} mt-1`}
                />
              </label>
              <ParcelWeightField value={parcelWeight} onChange={setParcelWeight} />
              <div>
                <p className="text-sm font-semibold">Who can buy this?</p>
                <div className="mt-1 flex gap-2">
                  <button onClick={() => setShipsTo("same_state")} className={`flex-1 rounded-xl border px-3 py-3 text-sm font-semibold ${shipsTo === "same_state" ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>{isOrdinary ? "Same region only" : "Same state only"} ({state || "your state"})</button>
                  <button onClick={() => setShipsTo("nationwide")} className={`flex-1 rounded-xl border px-3 py-3 text-sm font-semibold ${shipsTo === "nationwide" ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>{isOrdinary ? "Anywhere in the world" : "Anywhere in Nigeria"}</button>
                </div>
                <p className="mt-1 text-sm text-neutral-500">
                  {shipsTo === "same_state"
                    ? isOrdinary
                      ? "Only buyers in your region will see this listing."
                      : "Only students in your state will see this listing."
                    : shipsTo === "nationwide"
                      ? isOrdinary
                        ? "Buyers anywhere in the world will see this listing, because you ship anywhere."
                        : "Students in every state will see this listing, because you ship anywhere."
                      : "Pick one so buyers know where this item can go."}
                </p>
              </div>
            </>
          )}
          <p className="text-sm text-neutral-500">
            {delivery === "meetup"
              ? "Face-to-face: the buyer scans your seller code at handoff before any money moves."
              : delivery === "shipping"
                ? (/gig/i.test(courier) || !courier.trim()
                    ? "Shipping: buyer sees one shipping amount at checkout (includes handling). For GIG, PulseMarket pays GIG — you only drop the parcel at the nearest GIG park, you do not pay at the park."
                    : `Shipping with ${courier.trim()}: buyer sees one shipping amount at checkout (includes handling). The team confirms the exact transport cost with you before you send it.`)
                : "Choose one to continue."}
          </p>
        </div>
      )}

      {step === 3 && (
        <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
          {isOrdinary ? (
            <>
              <p className="font-bold">Your country (locked)</p>
              <p className="mt-1">{country || "Not set — finish verification first."}</p>
              <p className="mt-1 text-neutral-500">Currency: {currency} — your listings are priced in {currency}.</p>
              <p className="mt-1 text-neutral-500">Your country is locked from your verification — it cannot be changed here.</p>
              <label className="mt-3 block text-sm font-semibold">
                State / region
                {country === "Nigeria" ? (
                  <select value={region} onChange={(e) => setRegion(e.target.value)} className={`${inputCls} mt-1`}>
                    <option value="">Choose your state</option>
                    {NIGERIAN_STATES.map((st) => <option key={st} value={st}>{st}</option>)}
                  </select>
                ) : (
                  <input
                    value={region}
                    onChange={(e) => setRegion(e.target.value)}
                    maxLength={120}
                    placeholder="Your state or region"
                    className={`${inputCls} mt-1`}
                  />
                )}
              </label>
              <p className="mt-1 text-neutral-500">Where in {country} is the item? Buyers nearby see it first.</p>
            </>
          ) : (
            <>
              <p className="font-bold">Your university (locked)</p>
              <p className="mt-1">{university || "Not set — finish verification first."}</p>
              {state ? <p className="mt-1 text-neutral-500">Your listings show first to students in {state}.</p> : null}
              <p className="mt-1 text-neutral-500">Your university is locked from your verification — it cannot be changed here.</p>
            </>
          )}
        </div>
      )}

      {step === 4 && (
        <div className="space-y-3">
          <label className="block rounded-2xl border border-dashed border-neutral-300 p-6 text-center text-sm dark:border-neutral-700">
            Add at least 1 photo (up to 4)
            <input type="file" accept="image/*" multiple onChange={onPhotos} className="mt-2 block w-full text-sm" />
          </label>
          <div className="grid grid-cols-2 gap-2">
            {photos.map((p, i) => (
              <div key={i} className="relative">
                <img src={p} alt={`Photo ${i + 1}`} className="h-32 w-full rounded-xl object-cover" />
                {/* A photo picked by mistake used to be stuck — the
                    only way out was starting the listing over. */}
                <button
                  type="button"
                  aria-label={`Remove photo ${i + 1}`}
                  // Functional update: the stale `photos` closure
                  // removed the wrong photo when two taps landed
                  // before a re-render.
                  onClick={() => setPhotos((prev) => prev.filter((_, j) => j !== i))}
                  className="absolute right-1 top-1 rounded-full bg-black/60 px-2 py-0.5 text-xs font-bold text-white"
                >
                  ✕
                </button>
              </div>
            ))}
          </div>
          <p className="text-sm text-neutral-500">
            {photos.length === 0
              ? "Buyers need to see the item — add at least 1 photo to continue."
              : "Clear photos sell faster. Photos are uploaded with your listing."}
          </p>
        </div>
      )}

      {step === 5 && (
        <div className="space-y-3">
          <label className="block text-sm font-semibold">Description
            <textarea value={description} onChange={(e) => setDescription(e.target.value)} rows={5} maxLength={2000} placeholder="Condition, what's included, any faults — be honest, it builds trust." className={`${inputCls} mt-1`} />
          </label>
          <p className="text-sm text-neutral-500">
            {description.trim().length} / 20 characters minimum
            {description.trim().length < 20 ? " — say a little more about the item." : ""}
          </p>
        </div>
      )}

      {step === 6 && (
        <div className="space-y-3">
          {delivery === "meetup" ? (
            <label className="block text-sm font-semibold">Safe meetup spot
              <select value={spot} onChange={(e) => setSpot(e.target.value)} className={`${inputCls} mt-1`}>
                <option value="">Choose a safe meetup spot…</option>
                {meetupSpots.map((s) => <option key={s} value={s}>{s}</option>)}
              </select>
            </label>
          ) : (
            <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
              <p className="font-bold">Shipping chosen</p>
              <p className="mt-1 text-neutral-500">Shipping is added at checkout{weightFields(parcelWeight).parcel_weight_kg ? ` for your ${weightFields(parcelWeight).parcel_weight_kg}kg total parcel` : " once you add the parcel weight"} (includes handling). {/gig/i.test(courier) ? "PulseMarket pays GIG; you only drop the parcel at the nearest GIG park." : "The team confirms the exact transport cost with you before you send it."}</p>
            </div>
          )}
          {missingAll().length > 0 && (
            <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">
              {missingMessage(missingAll())}
            </p>
          )}
        </div>
      )}

      {error ? (
        <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
          {error}
        </p>
      ) : null}

      {/* Action bar sits ABOVE the bottom nav (bottom-16) at every width.
          The nav is fixed bottom-0 z-20 on desktop too, so dropping this bar
          to bottom-0 on desktop (sm:bottom-0) put it underneath the nav and
          the Publish button could not be seen or clicked. */}
      <div className="fixed inset-x-0 bottom-16 z-30 border-t border-neutral-200 bg-white/95 px-4 py-3 backdrop-blur dark:border-neutral-800 dark:bg-[#0F172A]/95">
        <div className="mx-auto flex max-w-2xl gap-2">
          {step > 0 && <GhostButton onClick={() => { setError(""); setStep(step - 1); }}>Back</GhostButton>}
          {step < STEPS.length - 1 ? (
            <PrimaryButton className="flex-1" onClick={nextStep}>Continue</PrimaryButton>
          ) : (
            <button onClick={publish} disabled={missingAll().length > 0 || publishing} className="flex-1 rounded-full bg-brown px-5 py-2.5 text-sm font-semibold text-white disabled:opacity-50">
              {publishing ? <><span className="fx-spinner" /> Please wait — publishing…</> : "Publish listing"}
            </button>
          )}
        </div>
      </div>
    </div>
  );
}
