// Swap panel on a swap listing (Richard, 2026-12-13): shows the
// estimate + what the owner wants + condition video, lets others
// offer their own item or money, and lets the owner accept or
// decline. Buy stays the normal button below this panel.
// Accepting an offer moves NO money and ships nothing — how swap
// shipping works is still to be designed, and the panel says so.
import { useEffect, useRef, useState } from "react";
import { formatMoney } from "../lib/fees";
import { uploadListingPhotos } from "../lib/listings";
import { createSwapOffer, fetchSwapOffers, isOverpriced, setSwapOfferStatus } from "../lib/swap";
import { GhostButton, PrimaryButton, inputCls } from "./ui";

export default function SwapPanel({ listing, user, isOwner }) {
  const currency = listing.currency || "NGN";
  const [offers, setOffers] = useState([]);
  const [type, setType] = useState("item");
  const [title, setTitle] = useState("");
  const [desc, setDesc] = useState("");
  const [money, setMoney] = useState("");
  const [photoFiles, setPhotoFiles] = useState([]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [done, setDone] = useState("");
  const busyRef = useRef(false);

  const load = () => fetchSwapOffers(listing.id).then(setOffers).catch(() => {});
  useEffect(() => { if (user) load(); }, [listing.id, user?.id]); // eslint-disable-line

  async function send() {
    if (busy || busyRef.current) return;
    if (type === "item" && !title.trim()) { setError("Name the item you are offering."); return; }
    if (type === "money" && (!/^\d+$/.test(money.trim()) || Number(money) <= 0)) {
      setError("Put the money you are offering (whole numbers only)."); return;
    }
    busyRef.current = true; setBusy(true); setError("");
    try {
      let photos = [];
      if (type === "item" && photoFiles.length) {
        // Reuse the listing photo upload: data URLs in, public URLs out.
        const urls = await Promise.all(photoFiles.slice(0, 4).map((f) => new Promise((res, rej) => {
          const r = new FileReader();
          r.onload = () => res(r.result); r.onerror = rej; r.readAsDataURL(f);
        })));
        photos = await uploadListingPhotos(user.id, urls);
      }
      await createSwapOffer({
        listingId: listing.id, offererId: user.id, offerType: type,
        title: type === "item" ? title.trim() : null,
        description: desc.trim() || null, photos,
        moneyAmount: type === "money" ? Number(money) : null,
      });
      setDone("Your offer was sent. The owner can accept or decline it here.");
      setTitle(""); setDesc(""); setMoney(""); setPhotoFiles([]);
      load();
    } catch (err) {
      setError(err?.message || "Could not send your offer. Try again.");
    } finally { busyRef.current = false; setBusy(false); }
  }

  async function act(offer, status) {
    try {
      await setSwapOfferStatus(offer.id, status);
      setDone(status === "accepted"
        ? "Offer accepted. The team will confirm with both sides how the exchange happens before anything is sent."
        : "Offer updated.");
      load();
    } catch (err) { setError(err?.message || "Could not update that offer."); }
  }

  return (
    <div className="space-y-3 rounded-2xl border border-brown p-4 text-sm">
      <p className="font-bold">Up for swap</p>
      {listing.swap_estimate ? (
        <p>Our estimate: <b>{formatMoney(listing.swap_estimate, currency)}</b>
          {isOverpriced(listing.price, listing.swap_estimate)
            ? <span className="font-bold text-red-600"> · Overpriced</span> : null}
        </p>
      ) : null}
      {listing.swap_wants ? <p className="text-neutral-500">Owner wants: {listing.swap_wants}</p> : null}
      {listing.swap_video_url ? (
        <video src={listing.swap_video_url} controls playsInline className="w-full rounded-xl" />
      ) : null}
      <p className="text-neutral-500">
        Offer your own item or money below — or buy it outright with the Buy button.
        No money moves on a swap offer; the team confirms the exchange with both sides first.
      </p>

      {error ? <p className="rounded-xl bg-red-50 p-3 text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p> : null}
      {done ? <p className="rounded-xl bg-brown-soft p-3 text-brown-dark">{done}</p> : null}

      {!isOwner && listing.status === "active" && user ? (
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
              <label className="block rounded-xl border border-dashed border-neutral-300 p-3 text-center dark:border-neutral-700">
                Photos of your item and its faults (optional, up to 4)
                <input type="file" accept="image/*" multiple
                  onChange={(e) => setPhotoFiles([...e.target.files].slice(0, 4))}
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
        </div>
      ) : null}

      {offers.length > 0 && (
        <div className="space-y-2">
          <p className="font-bold">{isOwner ? "Swap offers" : "Your offer"}</p>
          {offers.map((o) => (
            <div key={o.id} className="rounded-xl border border-neutral-200 p-3 dark:border-neutral-800">
              <p className="font-semibold">
                {o.offer_type === "money"
                  ? `Money offer: ${formatMoney(o.money_amount || 0, currency)}`
                  : o.offer_title}
                <span className="ml-2 rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-bold text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">{o.status}</span>
              </p>
              {o.offer_description ? <p className="mt-1 text-neutral-500">{o.offer_description}</p> : null}
              {o.offer_photos?.length ? (
                <div className="mt-2 flex gap-2">
                  {o.offer_photos.map((p, i) => <img key={i} src={p} alt="" className="h-16 w-16 rounded-lg object-cover" />)}
                </div>
              ) : null}
              {isOwner && o.status === "pending" && (
                <div className="mt-2 flex gap-2">
                  <PrimaryButton onClick={() => act(o, "accepted")}>Accept</PrimaryButton>
                  <GhostButton onClick={() => act(o, "declined")}>Decline</GhostButton>
                </div>
              )}
              {!isOwner && o.offerer_id === user?.id && o.status === "pending" && (
                <div className="mt-2"><GhostButton onClick={() => act(o, "withdrawn")}>Withdraw offer</GhostButton></div>
              )}
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
