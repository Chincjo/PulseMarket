// Inline edit form for a listing — used on the listing detail page and in
// the Dashboard. Only the listing owner ever sees it.
import { useRef, useState } from "react";
import { CONDITIONS, currencySymbol } from "../lib/data";
import { maxPriceFor } from "../lib/listings";
import { GhostButton, PrimaryButton, inputCls } from "./ui";
import ParcelWeightField from "./ParcelWeightField";
import { validParcelWeightKg, weightFields } from "../lib/gigRates";

export default function ListingEditForm({ listing, onSave, onCancel }) {
  const [title, setTitle] = useState(listing.title);
  const [price, setPrice] = useState(String(listing.price));
  const [condition, setCondition] = useState(listing.condition);
  const [description, setDescription] = useState(listing.description || "");
  const ships = (listing.delivery_methods || []).includes("shipping");
  const [parcelWeight, setParcelWeight] = useState({normal:listing.item_weight_kg??"",packaging:listing.packaging_weight_kg??"",total:listing.parcel_weight_kg??"",totalOnly:listing.item_weight_kg==null});
  const [busy, setBusy] = useState(false);
  // Night deep check 2026-12-01: synchronous ref guard — the `busy`
  // state only disables the button after a re-render, so two taps in
  // the same tick both saved. Same pattern as sendRef in ChatThread.
  const saveRef = useRef(false);
  const [error, setError] = useState("");
  // Night deep check 2026-11-29: the price is in the listing's own
  // currency — the label and the cap used to say ₦ for every
  // listing. The cap is ₦50,000,000 converted into that currency.
  const currency = listing.currency || "NGN";
  const priceSymbol = currencySymbol(currency).trim() || currency;
  const priceCap = maxPriceFor(currency);

  async function save() {
    // Morning deep check 2026-12-01 (m19): entry guard, like
    // RatingForm.jsx — the button only disables after a re-render,
    // so two fast taps both saved.
    // Night deep check 2026-12-01: the state-only guard above was
    // still racy in the same tick — check the ref instead (it flips
    // synchronously, below, before the first await).
    if (saveRef.current) return;
    setError("");
    const cleanTitle = title.trim();
    if (!cleanTitle) {
      setError("Give the item a name.");
      return;
    }
    if (cleanTitle.length > 120) {
      setError("Keep the item name under 120 characters.");
      return;
    }
    // Price must be a whole number above 0 (the database refuses 0
    // too) and below the cap for this listing's currency — before
    // this fix a negative price silently became ₦0 and ₦999,999,999
    // sailed through.
    // Morning deep check 2026-12-01 (m20): the typed price used to
    // be silently rounded (8500.6 became 8501) and scientific
    // notation (1e3) was accepted as 1000 — the seller never saw
    // the change. Only plain whole digits are accepted now; anything
    // else is refused in plain words before saving.
    if (!/^\d+$/.test(price.trim())) {
      setError("Enter a whole-number price — no decimals, commas or symbols.");
      return;
    }
    const n = Number(price.trim());
    if (!price || price.toString().trim() === "" || !Number.isFinite(n) || n < 1) {
      setError(`Enter a price above ${priceSymbol}0.`);
      return;
    }
    if (n > priceCap) {
      setError(`Price is too high — keep it under ${priceSymbol}${priceCap.toLocaleString("en-NG")}.`);
      return;
    }
    if (!CONDITIONS.includes(condition)) {
      setError("Choose a condition from the list.");
      return;
    }
    if (ships && !validParcelWeightKg(weightFields(parcelWeight).parcel_weight_kg)) {
      setError("Enter the parcel weight in kg — GIG shipping is priced by weight. Weigh the item with its packaging.");
      return;
    }
    const cleanDescription = description.trim();
    if (cleanDescription.length < 20) {
      setError("Describe the item in at least 20 characters.");
      return;
    }
    if (cleanDescription.length > 2000) {
      setError("Keep the description under 2,000 characters.");
      return;
    }
    setBusy(true);
    saveRef.current = true;
    try {
      // 2026-12-19: changed fields only — sending every deal key
      // blocked even a description-only edit during a live order.
      const patch = {};
      if (cleanTitle !== listing.title) patch.title = cleanTitle;
      if (n !== listing.price) patch.price = n;
      if (condition !== listing.condition) patch.condition = condition;
      if (cleanDescription !== listing.description) patch.description = cleanDescription;
      if (ships) { const wf=weightFields(parcelWeight); if (JSON.stringify(wf)!==JSON.stringify({item_weight_kg:listing.item_weight_kg??null,packaging_weight_kg:listing.packaging_weight_kg??null,parcel_weight_kg:listing.parcel_weight_kg??null})) Object.assign(patch,wf); }
      if (Object.keys(patch).length === 0) { setError("Nothing changed."); return; }
      await onSave(patch);
    } catch (err) {
      setError(err?.message || "Could not save the changes. Try again.");
    } finally {
      saveRef.current = false;
      setBusy(false);
    }
  }

  return (
    <div className="space-y-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
      <p className="font-bold">Edit listing</p>
      {listing.listing_type === "swap" && (
        <p className="text-sm text-neutral-500">Note: saving changes to a swap listing declines any pending swap offers on it, so offerers are not left waiting on old terms.</p>
      )}
      <label className="block text-sm font-semibold">
        Item name
        <input value={title} disabled={busy} onChange={(e) => setTitle(e.target.value)} maxLength={120} className={`${inputCls} mt-1`} />
      </label>
      <div className="grid grid-cols-2 gap-2">
        <label className="block text-sm font-semibold">
          Price ({priceSymbol})
          <input value={price} disabled={busy} onChange={(e) => setPrice(e.target.value)} type="number" className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">
          Condition
          <select value={condition} disabled={busy} onChange={(e) => setCondition(e.target.value)} className={`${inputCls} mt-1`}>
            {CONDITIONS.map((c) => (
              <option key={c}>{c}</option>
            ))}
          </select>
        </label>
      </div>
      {ships ? <ParcelWeightField value={parcelWeight} onChange={setParcelWeight} disabled={busy} /> : null}
      <label className="block text-sm font-semibold">
        Description
        <textarea value={description} disabled={busy} onChange={(e) => setDescription(e.target.value)} rows={4} maxLength={2000} className={`${inputCls} mt-1`} />
        <span className="mt-1 block text-right text-xs font-normal text-neutral-400">
          {description.trim().length} / 20 characters minimum
        </span>
      </label>
      {error ? (
        <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
          {error}
        </p>
      ) : null}
      <div className="flex gap-2">
        <PrimaryButton onClick={save} disabled={busy}>
          {busy ? "Saving…" : "Save changes"}
        </PrimaryButton>
        <GhostButton onClick={onCancel} disabled={busy}>Cancel</GhostButton>
      </div>
    </div>
  );
}
