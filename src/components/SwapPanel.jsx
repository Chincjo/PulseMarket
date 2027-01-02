// Swap panel on a swap listing (Richard, 2026-12-13): estimate +
// "Condition checked" badge + what the owner wants + condition
// video; others offer their own item (with optional top-up money
// to balance unequal values) or money only. Fairness meter shows
// both estimates side by side. Offers expire in 48 hours; the
// owner is notified of a new offer by a database trigger.
// Accepting moves NO money automatically: top-up is paid through
// the PulseMarket hold (manual Moniepoint bridge) and released
// only when both sides confirm receipt. Buy stays the normal
// button below this panel.
import { useEffect, useRef, useState } from "react";
import { CATEGORIES, CONDITIONS } from "../lib/data";
import { formatMoney } from "../lib/fees";
import { removeUploadedListingMedia, uploadListingPhotos } from "../lib/listings";
import {
  DAMAGE_LEVELS, createSwapOffer, estimateSwapValue, expireOverdueSwapOffers,
  fetchSwapOffers, isOverpriced, officialSwapEstimate, setSwapOfferStatus,
  swapEstimateFor, swapFairness, swapOfferExpired, updateSwapExchange,
} from "../lib/swap";
import { GhostButton, PrimaryButton, inputCls } from "./ui";
// Morning 2026-12-31: photo upload had no ceiling — a hung upload
// locked "Sending…" until reload.
function withTimeout(promise, ms = 30000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out — check your connection and try again.")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function Fairness({ listing, offerEstimate, topUp, currency, offerLabel }) {
  const f = swapFairness(swapEstimateFor(listing), offerEstimate, topUp);
  if (!f) return null;
  const official = !!officialSwapEstimate(listing);
  return (
    <div className="rounded-xl bg-neutral-100 p-3 dark:bg-neutral-900">
      <p className="font-bold">Fairness meter</p>
      <p className="text-xs text-neutral-500">Estimates are self-reported / rough guides, not team-checked values — inspect the item yourself.</p>
      <div className="mt-1 grid grid-cols-2 gap-2">
        <p>This item<br /><b>{formatMoney(f.listing, currency)}</b>
          <span className="text-neutral-500"> ({official ? "team estimate" : "rough guide"})</span></p>
        <p>{offerLabel}<br /><b>{formatMoney(f.offer, currency)}</b>
          <span className="text-neutral-500"> (rough guide{topUp > 0 ? ` incl. ${formatMoney(topUp, currency)} top-up` : ""})</span></p>
      </div>
      <p className="mt-1">
        {f.fair
          ? "Estimates look about equal — check both items yourself before agreeing."
          : f.diff > 0
            ? `Offer side is short by ${formatMoney(f.diff, currency)} — adding that as top-up money would balance it.`
            : `Offer side is worth ${formatMoney(-f.diff, currency)} more — the owner could add top-up money to balance it.`}
      </p>
    </div>
  );
}

// Accepted swap: protected exchange steps. Both ship via GIG
// (team gives the shipping estimate first), checkpoint tracking,
// each confirms receipt; top-up releases after both confirm.
function ExchangeSteps({ offer, isOwner, currency, deliveryMethods, onChange, onError }) {
  const meetupOnly = Array.isArray(deliveryMethods) && deliveryMethods.includes("meetup") && !deliveryMethods.includes("shipping");
  const mine = isOwner
    ? { shipped: offer.owner_shipped_at, otherShipped: offer.offerer_shipped_at, shipKey: "owner_shipped_at", recvKey: "owner_received_at", received: offer.owner_received_at, otherReceived: offer.offerer_received_at }
    : { shipped: offer.offerer_shipped_at, otherShipped: offer.owner_shipped_at, shipKey: "offerer_shipped_at", recvKey: "offerer_received_at", received: offer.offerer_received_at, otherReceived: offer.owner_received_at };
  const bothReceived = offer.owner_received_at && offer.offerer_received_at;
  const stepRef = useRef(false);
  const [stepBusy, setStepBusy] = useState(false);
  async function step(patch, msg, confirmMsg) {
    if (stepRef.current) return;
    if (confirmMsg && !window.confirm(confirmMsg)) return;
    stepRef.current = true; setStepBusy(true);
    try { await updateSwapExchange(offer.id, patch); onChange(msg); }
    catch (err) { onError(err?.message || "Could not update the swap."); }
    finally { stepRef.current = false; setStepBusy(false); }
  }
  const mark = (done) => done ? "✓ " : "• ";
  return (
    <div className="mt-2 space-y-2 rounded-xl border border-brown p-3">
      <p className="font-bold">Protected swap — next steps</p>
      <ol className="space-y-1 text-neutral-600 dark:text-neutral-300">
        <li>{mark(true)}1. {meetupOnly ? "Team confirms the exchange with both sides and agrees a safe public meetup spot." : "Team confirms the exchange with both sides and gives the GIG shipping estimate for both parcels."}</li>
        {offer.top_up_amount && offer.offer_type !== "money" ? (
          <li>{mark(offer.top_up_status === "held" || offer.top_up_status === "released")}
            2. Top-up {formatMoney(offer.top_up_amount, currency)} is paid into the PulseMarket hold
            (transfer to PulseMarket, never straight to the other person).
            Status: <b>{offer.top_up_status || "due"}</b>. It is released only when both sides confirm receipt.</li>
        ) : null}
        {offer.offer_type === "money" && offer.money_amount ? (
          <li>{mark(offer.top_up_status === "held" || offer.top_up_status === "released")}
            2. Money offer {formatMoney(offer.money_amount, currency)} must be paid into the PulseMarket hold and confirmed by the team BEFORE the owner ships. Do not ship against a promise or a screenshot. Status: <b>{offer.top_up_status || "due"}</b>.</li>
        ) : null}
        <li>{mark(offer.owner_shipped_at && offer.offerer_shipped_at)}
          {offer.top_up_amount || offer.money_amount ? "3" : "2"}. {meetupOnly ? "Meet at the agreed safe public spot, check both items face to face, then confirm receipt below. Do not hand over anything before checking." : offer.offer_type === "money" ? "Owner drops the parcel at GIG only after the team confirms the money is held, and shares the receipt." : "Both sides drop their parcel at GIG and share the receipt."} {meetupOnly ? "" : "Follow the checkpoints \u2014 interstate is checkpoint stops, not live tracking."}</li>
        <li>{mark(bothReceived)}{offer.top_up_amount || offer.money_amount ? "4" : "3"}. Each side checks the item and confirms receipt below. When both confirm, the swap is complete{offer.top_up_amount || offer.money_amount ? " and PulseMarket then releases the held money" : ""}.</li>
      </ol>
      {offer.exchange_status === "disputed" ? (
        <p className="font-semibold text-red-600">Dispute opened — the PulseMarket team will resolve this with both sides. Do not send anything more until the team says so.</p>
      ) : bothReceived ? (
        <p className="font-semibold">Both sides confirmed receipt — swap complete. 🎉{(offer.top_up_amount || offer.money_amount) && offer.top_up_status === "held" ? " PulseMarket will release the held money next — it is not released yet." : ""}</p>
      ) : (
        <div className="flex flex-wrap gap-2">
          {!mine.shipped && !(offer.offer_type === "money" && !isOwner) && (
            (offer.top_up_amount || offer.money_amount) && offer.top_up_status !== "held" ? (
              // Deep check 2026-12-21: no "ship anyway" override —
              // shipping before the team confirms the money is held
              // puts the item outside PulseMarket protection.
              <p className="font-semibold text-red-600">Do not ship yet — the money for this swap is not confirmed held. Wait until the team confirms it is held (status above), then ship.</p>
            ) : (
            <PrimaryButton disabled={stepBusy} onClick={() => step({ [mine.shipKey]: new Date().toISOString() }, "Marked as shipped. Share your GIG receipt in chat.",
              "Mark your item as shipped? This cannot be undone.")}>
              I have shipped my item
            </PrimaryButton>
            )
          )}
          {offer.offer_type === "money" && !isOwner && offer.owner_shipped_at && !offer.offerer_received_at && (
            <PrimaryButton disabled={stepBusy} onClick={() => step({ offerer_received_at: new Date().toISOString() }, "Receipt confirmed. Thank you.", "Confirm you received the item and checked it? The held money is then released to the owner. This cannot be undone.")}>
              I received the item
            </PrimaryButton>
          )}
          {offer.offer_type === "money" && isOwner && offer.offerer_received_at && !offer.owner_received_at && (
            <PrimaryButton disabled={stepBusy} onClick={() => step({ owner_received_at: new Date().toISOString() }, "Swap complete. Thank you.", "The buyer confirmed receipt. Mark this swap complete so the held money is released to you?")}>
              Buyer received it — complete swap
            </PrimaryButton>
          )}
          {offer.offer_type !== "money" && mine.shipped && mine.otherShipped && !mine.received && (
            <PrimaryButton disabled={stepBusy} onClick={() => step({ [mine.recvKey]: new Date().toISOString() }, "Receipt confirmed. Thank you.", "Confirm you received the other item and checked it? When both sides confirm, any held top-up is released. This cannot be undone.")}>
              I received the other item
            </PrimaryButton>
          )}
          <GhostButton disabled={stepBusy} onClick={() => step({ exchange_status: "disputed" }, "Dispute opened. The team will step in.", "Open a dispute on this swap? The team will step in and any held top-up stays held until it is resolved.")}>
            Something is wrong
          </GhostButton>
        </div>
      )}
      <p className="text-neutral-500">If one side goes quiet or an item never arrives, tap "Something is wrong" — the team holds any top-up money until it is resolved. Never pay outside PulseMarket.</p>
    </div>
  );
}

export default function SwapPanel({ listing, user, isOwner, hiddenByState }) {
  const [nowMs, setNowMs] = useState(() => Date.now());
  const currency = listing.currency || "NGN";
  const [offersState, setOffersState] = useState({ key: "", rows: [] });
  const offersKey = `${listing.id}|${user?.id || ""}`; // 2026-12-30 no previous-user offers
  const offers = offersState.key === offersKey ? offersState.rows : [];
  const [type, setType] = useState("item");
  const [title, setTitle] = useState("");
  const [desc, setDesc] = useState("");
  const [money, setMoney] = useState("");
  const [topUp, setTopUp] = useState("");
  const [category, setCategory] = useState("");
  const [condition, setCondition] = useState("");
  const [damage, setDamage] = useState("");
  const [newPrice, setNewPrice] = useState("");
  const [photoFiles, setPhotoFiles] = useState([]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [done, setDone] = useState("");
  const busyRef = useRef(false);

  const myEstimate = estimateSwapValue({ newPrice, condition, category, damage, currency });
  // 2027-01-01: poll + focus refresh so the other side's answer
  // shows without a manual reload; generation guard stops a stale
  // load overwriting a newer one.
  const loadGenRef = useRef(0);
  const load = async (retried = false, { silent = false, gen = null } = {}) => {
    const myGen = gen ?? ++loadGenRef.current;
    const loadedAt = new Date().getTime();
    try {
      const rows = await fetchSwapOffers(listing.id);
      if (myGen !== loadGenRef.current) return;
      // One reload after a real expiry flip, never a loop.
      if (!retried && await expireOverdueSwapOffers(rows)) return load(true, { silent, gen: myGen });
      if (myGen !== loadGenRef.current) return;
      setOffersState({ key: offersKey, rows }); setError(""); setNowMs(loadedAt);
    } catch {
      if (!silent && myGen === loadGenRef.current) {
        setError("Could not load swap offers — check your connection and reload.");
      }
    }
  };
  useEffect(() => {
    if (!user) return;
    load();
    const timer = setInterval(() => load(false, { silent: true }), 20000);
    const onFocus = () => load(false, { silent: true });
    window.addEventListener("focus", onFocus);
    return () => { clearInterval(timer); window.removeEventListener("focus", onFocus); };
  }, [listing.id, user?.id]); // eslint-disable-line

  async function send() {
    if (busy || busyRef.current) return;
    if (type === "item" && !title.trim()) { setError("Name the item you are offering."); return; }
    if (type === "money" && (!/^\d+$/.test(money.trim()) || Number(money) <= 0)) {
      setError("Put the money you are offering (whole numbers only)."); return;
    }
    if (type === "item" && topUp && (!/^\d+$/.test(topUp.trim()) || Number(topUp) <= 0)) {
      setError("Top-up must be whole numbers, or leave it empty."); return;
    }
    // 2026-12-29: a typed top-up is dropped when the estimate is 0
    // (category/condition cleared after typing) — block instead of
    // silently sending the offer without the money.
    if (type === "item" && Number(topUp) > 0 && !(myEstimate > 0)) {
      setError("Your top-up would not be sent: pick category, condition and dents/scratches so we can value your item first — or clear the top-up."); return;
    }
    busyRef.current = true; setBusy(true); setError("");
    let photos = [];
    try {
      if (type === "item" && photoFiles.length) {
        const urls = await Promise.all(photoFiles.slice(0, 4).map((f) => new Promise((res, rej) => {
          const r = new FileReader();
          r.onload = () => res(r.result); r.onerror = rej; r.readAsDataURL(f);
        })));
        photos = await withTimeout(uploadListingPhotos(user.id, urls)); // 2026-12-31 ceiling; late photos cleaned in catch via removeUploadedListingMedia only if assigned
      }
      await createSwapOffer({
        listingId: listing.id, offererId: user.id, offerType: type,
        title: type === "item" ? title.trim() : null,
        description: desc.trim() || null, photos,
        moneyAmount: type === "money" ? Number(money) : null,
        topUpAmount: type === "item" && myEstimate > 0 ? Number(topUp) || 0 : 0, // night check: hidden top-up must not send
        offerEstimate: type === "item" ? myEstimate : 0, currency,
      });
      setDone("Your offer was sent — the owner has been notified. It expires in 48 hours if they do not respond.");
      setTitle(""); setDesc(""); setMoney(""); setTopUp(""); setPhotoFiles([]);
      load();
    } catch (err) {
      await removeUploadedListingMedia(photos);
      setError(err?.message || "Could not send your offer. Try again.");
    } finally { busyRef.current = false; setBusy(false); }
  }

  async function act(offer, status) {
    if (busyRef.current) return;
    if (status === "accepted" && !window.confirm(
      `Accept this swap offer${offer.offer_type === "money" ? ` with ${formatMoney(offer.money_amount || 0, currency)} held by PulseMarket` : offer.top_up_amount ? ` with ${formatMoney(offer.top_up_amount, currency)} top-up held by PulseMarket` : ""}? Your item is reserved for this swap.`)) return;
    busyRef.current = true; setBusy(true); setError("");
    try {
      await setSwapOfferStatus(offer.id, status);
      setDone(status === "accepted"
        ? "Offer accepted. Follow the protected swap steps below — the team confirms with both sides before anything is sent."
        : "Offer updated.");
      load();
    } catch (err) { setError(err?.message || "Could not update that offer."); }
    finally { busyRef.current = false; setBusy(false); }
  }

  const selectCls = inputCls;
  return (
    <div className="space-y-3 rounded-2xl border border-brown p-4 text-sm">
      <p className="font-bold">Up for swap
        {listing.swap_condition_checked ? (
          <span className="ml-2 rounded-full bg-brown px-2 py-0.5 text-xs font-bold text-white">✓ Condition checked</span>
        ) : null}
      </p>
      {officialSwapEstimate(listing) ? (
        <div>
          <p>Team estimate: <b>{formatMoney(listing.swap_official_estimate, currency)}</b>
            {isOverpriced(listing.price, listing.swap_official_estimate)
              ? <span className="font-bold text-red-600"> · Overpriced</span> : null}
          </p>
          {listing.swap_estimate_note
            ? <p className="text-neutral-500">{listing.swap_estimate_note}</p> : null}
        </div>
      ) : (
        <p className="text-neutral-500">
          Team is checking market prices for the official estimate…
          {listing.swap_estimate
            ? <> Rough guide meanwhile: <b>{formatMoney(listing.swap_estimate, currency)}</b>
              {isOverpriced(listing.price, swapEstimateFor(listing))
                ? <span className="font-bold text-red-600"> · Overpriced</span> : null}</>
            : null}
        </p>
      )}
      {listing.swap_wants ? <p className="text-neutral-500">Owner wants: {listing.swap_wants}</p> : null}
      {listing.swap_video_url ? (
        <video src={listing.swap_video_url} controls playsInline className="w-full rounded-xl" />
      ) : null}
      <p className="text-neutral-500">
        Offer your own item — add top-up money if your item is worth less, so the swap balances —
        or offer money only. Or buy it outright with the Buy button. No money moves automatically:
        any top-up is held by PulseMarket and released only when both sides confirm receipt.
      </p>

      {error ? <p className="rounded-xl bg-red-50 p-3 text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p> : null}
      {done ? <p className="rounded-xl bg-brown-soft p-3 text-brown-dark">{done}</p> : null}

      {!isOwner && listing.status === "active" && !user ? <p className="font-semibold">Sign in and verify to offer a swap.</p> : !isOwner && hiddenByState ? <p className="font-semibold">This swap is only open to people in the owner&apos;s state.</p> : !isOwner && listing.status === "active" && user && !hiddenByState && !(listing.expires_at && new Date(listing.expires_at).getTime() <= nowMs) ? (
        <div className="space-y-2">
          <div className="flex gap-2">
            {[["item", "Offer my item"], ["money", "Offer money"]].map(([v, l]) => (
              <button key={v} onClick={() => setType(v)}
                className={`flex-1 rounded-xl border px-3 py-2 font-semibold ${type === v ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}>{l}</button>
            ))}
          </div>
          {type === "item" ? (
            <>
              <input value={title} onChange={(e) => setTitle(e.target.value)} maxLength={120}
                placeholder="Your item, e.g. Tecno Spark 10" className={inputCls} />
              <div className="grid grid-cols-2 gap-2">
                <select value={category} onChange={(e) => setCategory(e.target.value)} className={selectCls}>
                  <option value="">Category…</option>
                  {CATEGORIES.map((c) => <option key={c} value={c}>{c}</option>)}
                </select>
                <select value={condition} onChange={(e) => setCondition(e.target.value)} className={selectCls}>
                  <option value="">Condition…</option>
                  {CONDITIONS.map((c) => <option key={c} value={c}>{c}</option>)}
                </select>
                <select value={damage} onChange={(e) => setDamage(e.target.value)} className={selectCls}>
                  <option value="">Dents / scratches…</option>
                  {DAMAGE_LEVELS.map((d) => <option key={d.value} value={d.value}>{d.label}</option>)}
                </select>
                <input value={newPrice} onChange={(e) => setNewPrice(e.target.value)} type="number"
                  placeholder="Price when new (optional)" className={inputCls} />
              </div>
              {myEstimate > 0 ? (
                <>
                  <Fairness listing={listing} offerEstimate={myEstimate}
                    topUp={Number(topUp) || 0} currency={currency} offerLabel="Your item" />
                  <input value={topUp} onChange={(e) => setTopUp(e.target.value)} type="number"
                    placeholder="Top-up money you add to balance it (optional)" className={inputCls} />
                </>
              ) : (
                <p className="text-neutral-500">Pick category, condition and dents/scratches to see the fairness meter.</p>
              )}
              <label className="block rounded-xl border border-dashed border-neutral-300 p-3 text-center dark:border-neutral-700">
                Photos of your item and its faults (optional, up to 4)
                <input type="file" accept="image/*" multiple
                  onChange={(e) => {
                    const files = [...e.target.files].slice(0, 4);
                    const bad = files.find((f) => !/^image\/(jpeg|png|webp|heic|heif)$/i.test(f.type) || f.size > 10 * 1024 * 1024);
                    if (bad) { setError("Keep swap photos as JPG/PNG/WebP under 10MB each."); e.target.value = ""; return; }
                    setError(""); setPhotoFiles(files);
                  }}
                  className="mt-1 block w-full" />
              </label>
            </>
          ) : (
            <input value={money} onChange={(e) => setMoney(e.target.value)} type="number"
              placeholder="Money you offer" className={inputCls} />
          )}
          <textarea value={desc} onChange={(e) => setDesc(e.target.value)} rows={2} maxLength={1000}
            placeholder="Condition, faults, anything the owner should know" className={inputCls} />
          <PrimaryButton onClick={send} disabled={busy} className="w-full py-2.5">
            {busy ? "Sending…" : "Send swap offer"}
          </PrimaryButton>
          <p className="text-neutral-500">Your offer expires in 48 hours if the owner does not respond.</p>
        </div>
      ) : null}

      {offers.length > 0 && (
        <div className="space-y-2">
          <p className="font-bold">{isOwner ? "Swap offers" : "Your offer"}</p>
          {offers.map((o) => {
            const expired = o.status === "expired" || swapOfferExpired(o);
            const hoursLeft = o.expires_at
              ? Math.max(0, Math.ceil((new Date(o.expires_at) - Date.now()) / 3600000)) : null;
            return (
              <div key={o.id} className="rounded-xl border border-neutral-200 p-3 dark:border-neutral-800">
                <p className="font-semibold">
                  {o.offer_type === "money"
                    ? `Money offer: ${formatMoney(o.money_amount || 0, currency)}`
                    : o.offer_title}
                  {o.top_up_amount && o.offer_type !== "money" ? ` + ${formatMoney(o.top_up_amount, currency)} top-up` : ""}
                  <span className="ml-2 rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-bold text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
                    {expired && o.status === "pending" ? "expired" : o.status}
                  </span>
                </p>
                {o.status === "pending" && !expired && hoursLeft !== null
                  ? <p className="text-neutral-500">Expires in about {hoursLeft} hour{hoursLeft === 1 ? "" : "s"}.</p> : null}
                {o.offer_description ? <p className="mt-1 text-neutral-500">{o.offer_description}</p> : null}
                {o.offer_photos?.length ? (
                  <div className="mt-2 flex gap-2">
                    {o.offer_photos.map((p, i) => <img key={i} src={p} alt="" className="h-16 w-16 rounded-lg object-cover" />)}
                  </div>
                ) : null}
                {o.offer_type === "item" && o.offer_estimate ? (
                  <div className="mt-2">
                    <Fairness listing={listing} offerEstimate={o.offer_estimate}
                      topUp={o.top_up_amount || 0} currency={currency} offerLabel="Offered item" />
                  </div>
                ) : null}
                {/* 2027-01-02: Decline stays visible for a pending
                    unexpired offer whatever the listing status —
                    only Accept is gated on active/no-accepted. */}
                {isOwner && o.status === "pending" && !expired && (
                  <div className="mt-2 flex gap-2">
                    {listing.status === "active"
                      && !offers.some((x) => x.status === "accepted") && (
                      <PrimaryButton disabled={busy} onClick={() => act(o, "accepted")}>Accept</PrimaryButton>
                    )}
                    <GhostButton disabled={busy} onClick={() => act(o, "declined")}>Decline</GhostButton>
                  </div>
                )}
                {!isOwner && o.offerer_id === user?.id && o.status === "pending" && !expired && (
                  <div className="mt-2"><GhostButton disabled={busy} onClick={() => act(o, "withdrawn")}>Withdraw offer</GhostButton></div>
                )}
                {o.status === "accepted" && (
                  <ExchangeSteps offer={o} isOwner={isOwner} currency={currency} deliveryMethods={listing.delivery_methods}
                    onChange={(msg) => { setDone(msg); load(); }} onError={setError} />
                )}
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
