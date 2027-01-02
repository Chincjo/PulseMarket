// Swap (Richard, 2026-12-13) — its own page beside Sell, laid out
// almost like Sell. Post an item with photos + a condition video
// showing dents and scratches; the app estimates its value; your
// own price goes in the bottom box, which turns red and says
// "Overpriced" when it is way above the estimate. Others can then
// offer their own item or money — or just Buy it outright.
// How swap shipping works is not designed yet: no money moves on
// an offer, and the page says so plainly.
import { useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { CATEGORIES, CONDITIONS, GENERIC_MEETUP_SPOTS, SAFE_MEETUP_SPOTS, currencySymbol, universityState } from "../lib/data";
import { formatMoney } from "../lib/fees";
import { createListingRow, maxPriceFor, removeUploadedListingMedia, sellerLabelFor, uploadListingPhotos, visibleTo } from "../lib/listings";
import { DAMAGE_LEVELS, estimateSwapValue, fetchSwapListingsChecked, isOverpriced, officialSwapEstimate, uploadSwapVideo } from "../lib/swap";
import { assertSellerClearOfDebt } from "../lib/shipping";
import { isSupabaseConfigured } from "../lib/supabase";
import { GhostButton, PrimaryButton, SellSwapTabs, inputCls } from "../components/ui";
import { useAuth } from "../lib/auth";
import ParcelWeightField from "../components/ParcelWeightField";
import { validParcelWeightKg, weightFields } from "../lib/gigRates";

function downscale(file) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    const reader = new FileReader();
    reader.onerror = () => reject(new Error("Could not read that photo. Try a different one."));
    reader.onload = () => {
      img.onerror = () => reject(new Error("That file is not a photo — choose an image file."));
      img.onload = () => {
        try {
          const scale = Math.min(1, 600 / Math.max(img.width, img.height));
          const canvas = document.createElement("canvas");
          canvas.width = Math.max(1, Math.round(img.width * scale));
          canvas.height = Math.max(1, Math.round(img.height * scale));
          canvas.getContext("2d").drawImage(img, 0, 0, canvas.width, canvas.height);
          resolve(canvas.toDataURL("image/jpeg", 0.75));
        } catch {
          reject(new Error("Could not read that photo. Try a different one."));
        }
      };
      img.src = reader.result;
    };
    reader.readAsDataURL(file);
  });
}

export default function Swap({ verification }) {
  const { user } = useAuth();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [condition, setCondition] = useState("");
  const [category, setCategory] = useState("");
  const [damage, setDamage] = useState("");
  const [newPrice, setNewPrice] = useState("");
  const [wants, setWants] = useState("");
  const [description, setDescription] = useState("");
  const [photos, setPhotos] = useState([]);
  const [video, setVideo] = useState(null);
  const [delivery, setDelivery] = useState("");
  const [courier, setCourier] = useState("");
  const [parcelWeight, setParcelWeight] = useState({normal:"",packaging:"",total:"",totalOnly:false});
  const [shipsTo, setShipsTo] = useState("");
  const [spot, setSpot] = useState("");
  const [region, setRegion] = useState("");
  const [price, setPrice] = useState("");
  const [error, setError] = useState("");
  const [posting, setPosting] = useState(false);
  const [published, setPublished] = useState(null);
  const [swaps, setSwaps] = useState([]);
  const [swapsState, setSwapsState] = useState("loading"); // loading | ok | failed | notOn
  const postingRef = useRef(false);

  const isOrdinary = verification?.accountType === "ordinary";
  const university = verification?.university || "";
  const country = verification?.country || "Nigeria";
  const currency = verification?.currency || "NGN";
  const state = isOrdinary ? region.trim() : universityState(university);
  const meetupSpots = isOrdinary ? GENERIC_MEETUP_SPOTS : SAFE_MEETUP_SPOTS;

  const estimate = estimateSwapValue({ newPrice, condition, category, damage, currency });
  const over = isOverpriced(price, estimate);

  useEffect(() => {
    let live = true;
    fetchSwapListingsChecked().then(({ rows, failed, notOn }) => {
      if (!live) return;
      setSwaps(rows);
      setSwapsState(failed ? (notOn ? "notOn" : "failed") : "ok");
    }).catch(() => { if (live) setSwapsState("failed"); });
    return () => { live = false; };
  }, [published]);

  const photosBusyRef = useRef(false);
  async function onPhotos(e) {
    if (photosBusyRef.current) return;
    photosBusyRef.current = true;
    try {
    const files = [...e.target.files].slice(0, 4 - photos.length);
    e.target.value = "";
    for (const f of files) {
      if (f.size > 10 * 1024 * 1024) { setError("That photo is too big — keep photos under 10MB."); continue; }
      try {
        const url = await downscale(f);
        setPhotos((prev) => [...prev, url].slice(0, 4));
        setError("");
      } catch (err) { setError(err.message); }
    }
    } finally { photosBusyRef.current = false; }
  }

  function missing() {
    const m = [];
    if (!name.trim()) m.push("Item name");
    if (!condition) m.push("Condition");
    if (!category) m.push("Category");
    if (!damage) m.push("Dents / scratches level");
    if (description.trim().length < 20) m.push("Description (at least 20 characters — say every fault)");
    if (photos.length === 0) m.push("At least 1 photo");
    if (!delivery) m.push("Delivery choice");
    if (delivery === "shipping" && (!courier.trim() || !shipsTo)) m.push("Transport and who can swap");
    if (delivery === "shipping" && !validParcelWeightKg(weightFields(parcelWeight).parcel_weight_kg)) m.push("Parcel weight in kg (weigh it with packaging)");
    if (delivery === "meetup" && !spot) m.push("Safe meetup spot");
    if (isOrdinary && !region.trim()) m.push("State / region");
    if (!/^\d+$/.test(String(price).trim()) || Number(price) <= 0) m.push("Your price (whole numbers only)");
    if (Number(price) > maxPriceFor(currency)) m.push(`Your price (under ${formatMoney(maxPriceFor(currency), currency)})`);
    return m;
  }

  async function post() {
    if (posting || postingRef.current) return;
    if (photosBusyRef.current) { setError("Your photos are still processing — wait a moment, then post."); return; }
    const m = missing();
    if (m.length) { setError(`Still needed: ${m.join(", ")}.`); return; }
    if (!isSupabaseConfigured() || !user) {
      setError("Swap is not switched on yet — try again soon.");
      return;
    }
    if (verification?.status !== "approved" || (!isOrdinary && !university) || !country) {
      setError("Finish verification first — swap listings need your verified university/country."); return;
    }
    if (video && (!/^video\//.test(video.type || "") || video.size > 50 * 1024 * 1024)) {
      setError("Keep the condition video a video file under 50MB."); return;
    }
    postingRef.current = true;
    setPosting(true);
    setError("");
    let uploaded = [];
    let insert = null; let keepLocked = false; // 2026-12-30 lock-until-settle
    // 2026-12-19: ceiling so a hung upload cannot stick the form.
    const timed = (p, ms = 120000) => Promise.race([p, new Promise((_, rej) =>
      setTimeout(() => rej(new Error("Network timed out — check your connection and try again.")), ms))]);
    try {
      await timed(assertSellerClearOfDebt(user.id), 30000);
      const photoUpload = uploadListingPhotos(user.id, photos);
      let photoUrls;
      try { photoUrls = await timed(photoUpload); }
      catch (err) { photoUpload.then((urls) => removeUploadedListingMedia(urls)).catch(() => {}); throw err; }
      uploaded = [...photoUrls];
      let videoUrl = null;
      if (video) {
        const videoUpload = uploadSwapVideo(user.id, video);
        try { videoUrl = await timed(videoUpload, 180000); }
        catch (err) { videoUpload.then((url) => removeUploadedListingMedia([url])).catch(() => {}); throw err; }
        if (videoUrl) uploaded.push(videoUrl);
      }
      const label = sellerLabelFor(verification);
      insert = createListingRow({
        seller_id: user.id,
        seller_label: label,
        title: name.trim(),
        description: description.trim(),
        price: Math.round(Number(price)),
        condition, category,
        university: isOrdinary ? null : university,
        state, country, currency,
        ships_to: delivery === "shipping" ? shipsTo : "same_state",
        delivery_methods: delivery === "shipping" ? ["shipping"] : ["meetup"],
        courier: delivery === "shipping" ? courier.trim() : null,
        ...(delivery==="shipping"?weightFields(parcelWeight):{parcel_weight_kg:null,item_weight_kg:null,packaging_weight_kg:null}),
        meetup_spot: delivery === "meetup" ? spot : null,
        photos: photoUrls,
        status: "active",
        listing_type: "swap",
        swap_estimate: estimate || null,
        swap_estimate_status: "pending",
        swap_video_url: videoUrl,
        swap_wants: wants.trim() || null,
      });
      const row = await timed(insert, 30000).catch((err) => {
        if (/timed out/i.test(err?.message || ""))
          throw new Error("Posting timed out — it may still go live. Post stays locked until it settles; check My listings, or reload this page before trying again.");
        throw err;
      });
      setPublished(row);
    } catch (err) {
      if (/check My listings/i.test(err?.message || "") && insert) {
        keepLocked = true;
        insert.then((row) => { setPublished(row); postingRef.current = false; setPosting(false); }, async () => {
          await removeUploadedListingMedia(uploaded);
          setError("That post did not go live — check My listings, then you can try again.");
          postingRef.current = false; setPosting(false);
        });
      } else await removeUploadedListingMedia(uploaded);
      const msg = err?.message || "";
      setError(/listing_type|swap_|schema cache|column/i.test(msg)
        ? "Swap is not switched on yet — the owner is setting it up. Try again soon."
        : msg || "Could not post your swap item. Check your connection and try again.");
    } finally {
      if (!keepLocked) { postingRef.current = false; setPosting(false); }
    }
  }

  if (published) {
    return (
      <div className="space-y-4 pt-6 text-center">
        <p className="text-2xl font-bold">Your swap item is live</p>
        <p className="text-neutral-500">
          People can offer their own item or money for it — or buy it outright
          for {formatMoney(published.price, currency)}. The team is checking
          market prices and will set the official estimate soon.
        </p>
        <div className="flex flex-wrap justify-center gap-2">
          <PrimaryButton onClick={() => navigate(`/listing/${published.id}`)}>View your swap item</PrimaryButton>
          <GhostButton onClick={() => { setPublished(null); setName(""); setCondition(""); setCategory(""); setDamage(""); setNewPrice(""); setWants(""); setDescription(""); setPhotos([]); setVideo(null); setDelivery(""); setCourier(""); setShipsTo(""); setSpot(""); setPrice(""); setError(""); setParcelWeight({normal:"",packaging:"",total:"",totalOnly:false}); setRegion(""); postingRef.current = false; setPosting(false); }}>Post another</GhostButton>
        </div>
      </div>
    );
  }

  const sel = (v, set, opts, ph) => (
    <select value={v} onChange={(e) => set(e.target.value)} className={`${inputCls} mt-1`}>
      <option value="">{ph}</option>
      {opts.map((o) => <option key={o.value ?? o} value={o.value ?? o}>{o.label ?? o}</option>)}
    </select>
  );

  return (
    <div className="space-y-8 pb-24">
      <SellSwapTabs active="swap" />
      <Link to="/plans" className="block rounded-2xl border border-brown bg-brown-soft p-4 text-sm text-brown-dark">
        <span className="font-bold">Plans &amp; Boost →</span>{" "}
        Swap items live 30 days free. Plans from ₦1,500 cover items you sell (swap items cannot be boosted).
      </Link>
      <div>
        <h1 className="text-2xl font-bold">Swap an item</h1>
        <p className="mt-1 text-sm text-neutral-500">
          Show the item honestly — photos and a video of every dent and scratch.
          We estimate its value, you set your price, and people offer their own
          item or money. Anyone can also buy it outright.
        </p>
      </div>

      <div className="space-y-3">
        <label className="block text-sm font-semibold">Item name
          <input value={name} onChange={(e) => setName(e.target.value)} maxLength={120} placeholder="e.g. iPhone 11, 64GB" className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">Condition{sel(condition, setCondition, CONDITIONS, "Choose a condition…")}</label>
        <label className="block text-sm font-semibold">Category{sel(category, setCategory, CATEGORIES, "Choose a category…")}</label>
        <label className="block text-sm font-semibold">Dents and scratches{sel(damage, setDamage, DAMAGE_LEVELS, "How is the body?")}</label>
        <label className="block text-sm font-semibold">What does it cost new? (optional — helps the estimate)
          <input value={newPrice} onChange={(e) => setNewPrice(e.target.value)} type="number" placeholder="e.g. 250000" className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">What do you want in exchange? (optional)
          <input value={wants} onChange={(e) => setWants(e.target.value)} maxLength={200} placeholder="e.g. A laptop, or a phone + small money" className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">Description — every fault, honestly
          <textarea value={description} onChange={(e) => setDescription(e.target.value)} rows={4} maxLength={2000} placeholder="Battery health, dents, scratches, what is included…" className={`${inputCls} mt-1`} />
        </label>
      </div>

      <div className="space-y-3">
        <label className="block rounded-2xl border border-dashed border-neutral-300 p-6 text-center text-sm dark:border-neutral-700">
          Add photos of the item and its faults (1–4)
          <input type="file" accept="image/*" multiple onChange={onPhotos} className="mt-2 block w-full text-sm" />
        </label>
        <div className="grid grid-cols-2 gap-2">
          {photos.map((p, i) => (
            <div key={i} className="relative">
              <img src={p} alt={`Photo ${i + 1}`} className="h-32 w-full rounded-xl object-cover" />
              <button type="button" aria-label={`Remove photo ${i + 1}`}
                onClick={() => setPhotos((prev) => prev.filter((_, j) => j !== i))}
                className="absolute right-1 top-1 rounded-full bg-black/60 px-2 py-0.5 text-xs font-bold text-white">✕</button>
            </div>
          ))}
        </div>
        <label className="block rounded-2xl border border-dashed border-neutral-300 p-6 text-center text-sm dark:border-neutral-700">
          Add a condition video (optional, under 50MB) — turn the item slowly, show every side
          <input type="file" accept="video/*" onChange={(e) => { const f = e.target.files[0] || null; if (f && (!/^video\//.test(f.type || "") || f.size > 50 * 1024 * 1024)) { setError("Keep the condition video a video file under 50MB."); e.target.value = ""; setVideo(null); return; } setError(""); setVideo(f); }} className="mt-2 block w-full text-sm" />
        </label>
        {video ? <p className="text-sm text-neutral-500">Video ready: {video.name}</p> : null}
      </div>

      <div className="space-y-3">
        <p className="text-sm font-semibold">How will you exchange it?</p>
        <div className="flex gap-2">
          {[["meetup", "Meet in person"], ["shipping", "Ship it"]].map(([v, l]) => (
            <button key={v} onClick={() => setDelivery(v)}
              className={`flex-1 rounded-xl border px-3 py-3 text-sm font-semibold ${delivery === v ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>{l}</button>
          ))}
        </div>
        {delivery === "meetup" && (
          <label className="block text-sm font-semibold">Safe meetup spot{sel(spot, setSpot, meetupSpots, "Choose a safe meetup spot…")}</label>
        )}
        {delivery === "shipping" && (
          <>
            <label className="block text-sm font-semibold">Transport you will send it with
              <input value={courier} onChange={(e) => setCourier(e.target.value)} maxLength={120} placeholder="e.g. GIG Logistics" className={`${inputCls} mt-1`} />
            </label>
            <ParcelWeightField value={parcelWeight} onChange={setParcelWeight} />
            <div className="flex gap-2">
              {[["same_state", "Same state only"], ["nationwide", "Anywhere"]].map(([v, l]) => (
                <button key={v} onClick={() => setShipsTo(v)}
                  className={`flex-1 rounded-xl border px-3 py-3 text-sm font-semibold ${shipsTo === v ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>{l}</button>
              ))}
            </div>
            <p className="text-sm text-neutral-500">How swap shipping is paid for is being arranged — the team will confirm with both sides before anything is sent.</p>
          </>
        )}
        {isOrdinary && (
          <label className="block text-sm font-semibold">State / region
            <input value={region} onChange={(e) => setRegion(e.target.value)} maxLength={120} className={`${inputCls} mt-1`} />
          </label>
        )}
      </div>

      {estimate > 0 && (
        <p className="rounded-xl bg-brown-soft px-3 py-2 text-sm text-brown-dark">
          Rough guide for this item: <b>{formatMoney(estimate, currency)}</b>
          {newPrice ? " (from the new price, condition and damage)" : " (rough category guide — add the new price for a better one)"}.
          After you post, the team checks real store prices against your photos
          and video and sets the official estimate.
        </p>
      )}

      <div>
        <label className="block text-sm font-semibold">Put your own price ({currencySymbol(currency)})
          <input value={price} onChange={(e) => setPrice(e.target.value)} type="number" placeholder="e.g. 120000"
            className={`${inputCls} mt-1 ${over ? "border-red-500 bg-red-50 text-red-700 dark:bg-red-950 dark:text-red-200" : ""}`} />
        </label>
        {over && (
          <p className="mt-1 text-sm font-bold text-red-600">
            Overpriced — that is way above the {formatMoney(estimate, currency)} rough guide. People may not offer for it.
          </p>
        )}
        <p className="mt-1 text-sm text-neutral-500">
          This is also the Buy price if someone wants to buy it outright instead of swapping.
        </p>
      </div>

      {error ? <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p> : null}

      <div className="fixed inset-x-0 bottom-16 z-30 border-t border-neutral-200 bg-white/95 px-4 py-3 backdrop-blur dark:border-neutral-800 dark:bg-[#0F172A]/95">
        <div className="mx-auto max-w-2xl">
          <button onClick={post} disabled={posting}
            className="w-full rounded-full bg-brown px-5 py-2.5 text-sm font-semibold text-white disabled:opacity-50">
            {posting ? <><span className="fx-spinner" /> Please wait — posting…</> : "Post swap item"}
          </button>
        </div>
      </div>

      <div className="space-y-3 pt-2">
        <h2 className="text-lg font-bold">Items up for swap</h2>
        {swapsState === "loading" && <p className="text-sm text-neutral-500">Loading swap items…</p>}
        {swapsState === "notOn" && <p className="text-sm text-neutral-500">Swap is not switched on yet — check back soon.</p>}
        {swapsState === "failed" && <p className="text-sm text-neutral-500">Could not load swap items — check your connection.</p>}
        {swapsState === "ok" && swaps.length === 0 && (
          <p className="text-sm text-neutral-500">No swap items yet — post the first one above.</p>
        )}
        {swapsState === "ok" && swaps.length >= 100 && <p className="text-sm text-neutral-500">Showing the newest 100 swap items — older ones may not appear here yet.</p>}
        {swaps.filter((l) => l.seller_id === user?.id || visibleTo(l, state, country)).map((l) => (
          <Link key={l.id} to={`/listing/${l.id}`} className="flex gap-3 rounded-2xl border border-neutral-200 p-3 dark:border-neutral-800">
            {l.photos?.[0]
              ? <img src={l.photos[0]} alt="" className="h-20 w-20 rounded-xl object-cover" />
              : <div className="flex h-20 w-20 items-center justify-center rounded-xl bg-neutral-100 text-xs text-neutral-400 dark:bg-neutral-900">No photo</div>}
            <div className="min-w-0">
              <p className="truncate font-bold">{l.title}{l.swap_condition_checked ? <span className="ml-2 rounded-full bg-brown px-2 py-0.5 text-xs font-bold text-white">✓ Condition checked</span> : null}</p>
              <p className="text-sm text-neutral-500">{l.condition} · {l.state}</p>
              <p className="text-sm font-semibold">
                {formatMoney(l.price, l.currency || "NGN")}
                {officialSwapEstimate(l)
                  ? <span className="font-normal text-neutral-500"> · team estimate {formatMoney(l.swap_official_estimate, l.currency || "NGN")}</span>
                  : <span className="font-normal text-neutral-500"> · team is checking market prices…</span>}
              </p>
              {l.swap_wants ? <p className="truncate text-sm text-neutral-500">Wants: {l.swap_wants}</p> : null}
            </div>
          </Link>
        ))}
      </div>
    </div>
  );
}
