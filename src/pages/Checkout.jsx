// Milestone 6 — Checkout (route /checkout/:listingId, added by the
// coordinator). Manual escrow: cash is paid face to face with no fees;
// "pay through the app" is a bank transfer to PulseMarket, held until
// the buyer confirms delivery. No payment provider is wired in.
import { useEffect, useMemo, useRef, useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import { GENERIC_MEETUP_SPOTS, NIGERIAN_STATES, SAFE_MEETUP_SPOTS, convertApprox, countryByName, currencyForCountry } from "../lib/data";
import { feeBreakdown, feeLabels, formatMoney, serviceFeeLabel } from "../lib/fees";
import { graceFeeWaived } from "../lib/grace";
import { displaySellerLabel, fetchListingChecked, fetchVerificationRowChecked, agreedPriceLive, liveAgreedTerms, visibleTo } from "../lib/listings";
import { isListingExpired } from "../lib/plans";
import { fetchConversationForListingOrThrow, fetchParticipantsVerified } from "../lib/chat";
import { universityState } from "../lib/data";
import { createOrder } from "../lib/orders";
import { OWNER_EMAIL, shippingZone } from "../lib/payments";
import { useAuth } from "../lib/auth";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";
import { WeightBreakdown } from "../components/ParcelWeightField";

// Night deep check 2026-12-01: a read with a ~15s ceiling — a hung
// read rejects instead of leaving the page waiting for ever (same
// ceiling as the listing fetch's loadTimer in this file). The timer
// is cleared once the read settles either way.
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

export default function Checkout() {
  const { listingId } = useParams();
  const { user } = useAuth();
  const navigate = useNavigate();
  const [listing, setListing] = useState(null);
  const [sellerVerified, setSellerVerified] = useState(false);
  const [loading, setLoading] = useState(true);
  const [buyerState, setBuyerState] = useState("");
  // Milestone 25: the buyer's country (and region for ordinary
  // users) — students keep the university state as today.
  // Night deep check 2026-11-29: starts UNKNOWN (""), not
  // "Nigeria" — a failed verification read used to leave the
  // Nigerian default in place and price a domestic shipping zone
  // for a buyer who may be anywhere. shippingZone() treats "" as
  // international (team-confirmed) until the read settles.
  const [buyerCountry, setBuyerCountry] = useState("");
  const [paymentMethod, setPaymentMethod] = useState("cash");
  const [deliveryMethod, setDeliveryMethod] = useState("meetup");
  const [meetupSpot, setMeetupSpot] = useState("");
  const [shipToState, setShipToState] = useState("");
  const [buyerDelivery, setBuyerDelivery] = useState({ city: "", area: "", address: "", phone: "", preference: "pickup" });
  const [reserving, setReserving] = useState(false);
  const [step, setStep] = useState(1); // 2-step checkout (Richard approved 2026-12-13)
  // 2026-12-18: the tick used to render unconditionally at the
  // money step. Positive confirmation only, like ListingDetail.
  useEffect(() => {
    if (!listing?.seller_id) return;
    let cancelled = false;
    fetchParticipantsVerified([listing.seller_id])
      .then((map) => { if (!cancelled) setSellerVerified(map[listing.seller_id] === true); })
      .catch(() => {});
    return () => { cancelled = true; };
  }, [listing?.seller_id]);
  const [error, setError] = useState("");
  // Morning deep check 2026-12-01 (m4): the listing fetch had no
  // timeout — on a dead connection the spinner hung for ever. A
  // ~15s ceiling (same pattern as App.jsx) gives way to a retry
  // screen instead.
  const [loadTimedOut, setLoadTimedOut] = useState(false);
  // Night deep check 2026-12-01: whether the listing read itself
  // failed (as opposed to "no such listing"). fetchListing returns
  // null on ANY error, so a network blip used to render "Item not
  // found" — the checked read below tells the two apart.
  const [loadFailed, setLoadFailed] = useState(false);
  // The price the buyer and seller agreed in chat (an accepted
  // offer), when there is one — the buyer pays the agreed price,
  // not the original asking price. It only counts when it is a
  // real number below the listed price.
  const [agreedPrice, setAgreedPrice] = useState(null);
  // Milestone 40 (D-M3): the agreed-terms snapshot — the deal as
  // agreed in chat. When present, the delivery details below come
  // from the snapshot, not the live listing. The ref mirrors the
  // state for the two parallel reads in the load effect (either
  // may settle first).
  const [agreedTerms, setAgreedTerms] = useState(null);
  const agreedTermsRef = useRef(null);
  // Whether the buyer has already chosen a delivery method /
  // payment / meetup spot themselves: the snapshot defaults must
  // never overwrite a choice already made.
  const deliveryTouchedRef = useRef(false);
  const spotTouchedRef = useRef(false);
  // The conversation the agreed price came from, so createOrder can
  // re-read the price from the server instead of trusting this
  // page's copy (Milestone 22: a failed read here used to mean the
  // buyer silently paid full price).
  const [conversationId, setConversationId] = useState(null);
  // Night deep check 2026-11-27: whether the agreed-price read
  // failed (as opposed to "no conversation"). While this is true
  // Reserve stays disabled — a failed read used to look exactly
  // like no agreed price, so the buyer silently paid full price.
  const [convFailed, setConvFailed] = useState(false);
  // Night deep check 2026-11-30: the verification read used to have
  // no .catch() — a failed read was an unhandled rejection AND
  // hiddenByState failed open (it needs buyerCountry), so a meetup
  // order could reserve with an unknown buyer state/country.
  const [verifFailed, setVerifFailed] = useState(false);
  // Morning deep check 2026-11-28: whether the agreed-price read
  // is still in flight. `loading` clears when the *listing* fetch
  // resolves, but the conversation read runs in parallel — without
  // this flag Reserve was live the moment the page rendered, and a
  // fast tap reserved at full price before the agreed price had
  // arrived (conversationId still null, so createOrder charged the
  // listing price). Reserve stays disabled until the read settles.
  const [convPending, setConvPending] = useState(false);
  // Synchronous double-tap guard for reserve(): the `reserving`
  // state only disables the button after React re-renders, so two
  // fast taps could both fire createOrder (the second then hit the
  // one-open-order index and wrongly reported "reserved by someone
  // else"). A ref flips in the same tick.
  const reservingRef = useRef(false);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setLoadTimedOut(false);
    setLoadFailed(false);
    // Morning deep check 2026-12-01 (m4): ~15s ceiling on the
    // listing fetch — if it fires, the loading screen below gives
    // way to a retry screen.
    const loadTimer = setTimeout(() => {
      if (!cancelled) setLoadTimedOut(true);
    }, 15000);
    // The agreed price belongs to THIS listing's conversation. Reset
    // it on every load: without this, opening checkout for a second
    // listing kept the first listing's agreed price, and the buyer
    // was charged the other deal's price whenever it was below this
    // listing's price.
    setAgreedPrice(null);
    setAgreedTerms(null);
    agreedTermsRef.current = null;
    deliveryTouchedRef.current = false;
    spotTouchedRef.current = false;
    setConversationId(null);
    setConvFailed(false);
    // Morning deep check 2026-11-30 (M8): the ship-to state and the
    // payment method belong to THIS listing too — without this, a
    // buyer who picked "Lagos" and "held" for item A got item B
    // priced and shipped to Lagos, and "held" stuck on a later
    // meetup listing. (The fetch below re-sets "held" for
    // shipping-only listings, and the verification read re-fills
    // the buyer's own state, so this reset cannot strand one.)
    setShipToState("");
    setBuyerDelivery({ city: "", area: "", address: "", phone: "", preference: "pickup" });
    setPaymentMethod("cash");
    setStep(1);
    // Night deep check 2026-12-12: a failed verification read
    // latched Reserve off for the life of the page, and the
    // previous buyer's state/country priced the next checkout.
    setVerifFailed(false);
    setBuyerState("");
    setBuyerCountry("");
    // Night deep check 2026-12-01: the checked listing read tells a
    // failed read apart from a missing listing — the unchecked
    // fetchListing returned null for both, so a network blip
    // rendered "Item not found" with no retry.
    fetchListingChecked(listingId)
      .then(({ row, failed }) => {
        if (cancelled) return;
        clearTimeout(loadTimer);
        if (failed) {
          setLoadFailed(true);
          setListing(null);
          setLoading(false);
          return;
        }
        setListing(row);
        setLoading(false);
        if (row) {
          // Night deep check 2026-11-28: the default must come from
          // the same list the select below shows — campus spots for
          // a university listing, generic spots otherwise. It used
          // to always default to the first campus spot, so a
          // non-campus listing could record a campus meetup spot.
          // (Milestone 40) The defaults come from the snapshot
          // when it is already known (the conversation read may
          // have settled first); otherwise the live listing. The
          // conversation read below corrects them when it settles
          // second, unless the buyer has already chosen.
          const snap = agreedTermsRef.current;
          setMeetupSpot(
            snap?.meetupSpot || row.meetup_spot || (row.university ? SAFE_MEETUP_SPOTS[0] : GENERIC_MEETUP_SPOTS[0])
          );
          const methods = snap?.deliveryMethods || row.delivery_methods || [];
          if (!methods.includes("meetup") && methods.includes("shipping")) {
            setDeliveryMethod("shipping");
            // Shipping-only listing: cash is paid face to face, so
            // there is no cash path for this item — default to held.
            setPaymentMethod("held");
          } else {
            // The delivery choice also belongs to this listing: a
            // previous checkout that left it on "shipping" used to
            // carry over onto a meetup-only listing, showing a
            // shipping fee in the total for a trip that cannot be
            // booked (reserve then failed server-side).
            setDeliveryMethod("meetup");
          }
        }
      })
      .catch(() => {
        if (!cancelled) {
          clearTimeout(loadTimer);
          setLoadFailed(true);
          setListing(null);
          setLoading(false);
        }
      });
    if (user) {
      // Night deep check 2026-12-01: this read had no timeout while
      // the listing fetch has a 15s one — a hang left the page
      // waiting with no error and no retry. Same ceiling here.
      withTimeout(fetchVerificationRowChecked(user.id)).then(({ row, failed }) => {
        if (cancelled) return;
        // Morning deep check 2026-12-04: a failed read used to look
        // exactly like "no row" — buyerCountry/buyerState stayed ""
        // and Reserve stayed enabled with unknown buyer state and
        // country. The checked read tells the two apart.
        if (failed) {
          setVerifFailed(true);
          return;
        }
        if (!row) return;
        // Milestone 25: ordinary buyers have a country (and no
        // university state); students keep the university state.
        const country = row.country || (row.university ? "Nigeria" : "Nigeria");
        setBuyerCountry(country);
        if (row.university) {
          const state = universityState(row.university);
          setBuyerState(state);
          // Ship-to defaults to the buyer's university state, so the
          // shipping fee shown is for the state the parcel actually
          // goes to — the select used to sit blank on "Choose a
          // state…" while the summary already charged a fee.
          setShipToState((prev) => prev || state);
        }
      }).catch(() => {
        if (!cancelled) setVerifFailed(true);
      });
    }
    if (user) {
      // An accepted offer on this listing sets the price the buyer
      // actually pays. Without this the chat banner promises an
      // agreed price that checkout never charged. The throwing read
      // tells a failed read apart from "no conversation": a failed
      // read sets convFailed and blocks Reserve below, instead of
      // silently charging the full listing price.
      setConvPending(true);
      // Night deep check 2026-12-01: this read had no timeout while
      // the listing fetch has a 15s one — a hang left Reserve
      // disabled on "Checking your agreed price…" for ever, with no
      // retry. Same ceiling here.
      withTimeout(fetchConversationForListingOrThrow(listingId, user.id))
        .then((conv) => {
          if (cancelled) return;
          setConversationId(conv?.id || null);
          // (Milestone 40) The snapshot rides with the agreed price.
          // Its delivery defaults apply only while the buyer has
          // not chosen yet — the two reads race, so this may
          // settle second and correct the listing's defaults.
          // (Milestone 40b) A snapshot older than 48 hours is
          // treated as absent — the deal has lapsed, so the
          // defaults come from the live listing.
          const terms = liveAgreedTerms(conv?.agreed_terms);
          setAgreedTerms(terms);
          agreedTermsRef.current = terms;
          if (terms && !deliveryTouchedRef.current) {
            const methods = terms.deliveryMethods || [];
            if (!methods.includes("meetup") && methods.includes("shipping")) {
              setDeliveryMethod("shipping");
              setPaymentMethod("held");
            } else if (methods.includes("meetup")) {
              setDeliveryMethod("meetup");
            }
          }
          if (terms?.meetupSpot && !spotTouchedRef.current) setMeetupSpot(terms.meetupSpot);
          // (Milestone 40b) The agreed price is charged only
          // while the deal is live: 48 hours after acceptance it
          // lapses and the buyer pays the listing price.
          if (!agreedPriceLive(conv?.agreed_price, conv?.agreed_terms)) return;
          const agreed = Number(conv.agreed_price);
          setAgreedPrice(agreed);
        })
        .catch(() => {
          if (cancelled) return;
          setConvFailed(true);
        })
        .finally(() => {
          if (!cancelled) setConvPending(false);
        });
    }
    return () => {
      cancelled = true;
      clearTimeout(loadTimer);
    };
  }, [listingId, user]);

  // The price that is actually charged: the agreed price when there
  // is one below the asking price, otherwise the listed price.
  const effectivePrice =
    agreedPrice !== null &&
    Number.isFinite(agreedPrice) &&
    agreedPrice > 0 &&
    listing &&
    agreedPrice < listing.price
      ? agreedPrice
      : listing?.price ?? null;

  // Milestone 25: fees in the listing's (seller's) currency.
  const listingCurrency = listing?.currency || "NGN";
  const listingCountry = listing?.country || "Nigeria";
  const labels = feeLabels(listingCurrency);
  const graceWaived = graceFeeWaived();
  const fees = useMemo(
    () => (effectivePrice !== null ? feeBreakdown(effectivePrice, paymentMethod, listingCurrency, { serviceFeeWaived: graceWaived }) : null),
    [effectivePrice, paymentMethod, listingCurrency, graceWaived]
  );
  // Approximate conversion into the buyer's own currency, always
  // labelled an estimate (static reference rates, never live).
  // Unknown buyer country: no conversion is shown until the
  // verification read settles (night deep check 2026-11-29 — the
  // old code defaulted an unknown buyer to USD).
  // Morning deep check 2026-12-01 (m1): the estimate below used to
  // convert fees.total (price + fees, no shipping) and then render
  // it twice — under the item price (overstating it) and under the
  // summary total (understating it by the shipping fee). Convert
  // the item price for the item line and the full total (fees +
  // shipping) for the summary line instead.
  const buyerCurrency = buyerCountry
    ? currencyForCountry(countryByName(buyerCountry)?.code)
    : listingCurrency;
  const approxItemPrice =
    effectivePrice !== null && buyerCurrency !== listingCurrency
      ? convertApprox(effectivePrice, listingCurrency, buyerCurrency)
      : null;
  // No destination, no shipping fee: pricing the fee from an empty
  // state used to charge the same-state ₦1,500 before the buyer had
  // picked anywhere — the total shown was for a trip that was never
  // chosen.
  const zone = useMemo(
    () =>
      // Morning deep check 2026-12-01 (m2): a whitespace-only
      // ship-to state is no destination — trim it here so the
      // shipping zone is priced from a real state or none at all.
      // Night deep check 2026-12-06: the buyer's own state is no
      // longer a fallback — the fee must come from the state the
      // parcel actually goes to, which the buyer picks below. Until
      // they pick, there is no zone and no shipping fee.
      deliveryMethod === "shipping" && listing && shipToState.trim()
        ? shippingZone(shipToState.trim(), listing.state, buyerCountry, listingCountry, listingCurrency, listing.parcel_weight_kg)
        : null,
    [deliveryMethod, shipToState, buyerCountry, listing, listingCountry, listingCurrency]
  );
  // Shipping shown = zone/carrier fee + 5% handling (locked
  // 2026-12-13), matching createOrder's stored shipping_fee.
  const shippingFee = zone ? zone.shippingTotal : 0;
  const shippingBlocked = deliveryMethod === "shipping" && !!zone?.blocked;
  const total = fees ? fees.total + shippingFee : 0;
  // Morning deep check 2026-12-01 (m1): the summary estimate is
  // the FULL total (fees + shipping), not fees.total alone.
  const approxTotalInBuyerCurrency =
    fees && buyerCurrency !== listingCurrency
      ? convertApprox(total, listingCurrency, buyerCurrency)
      : null;
  // Night deep check 2026-12-01: the total above reads "To be
  // confirmed" while shipping has no destination (or the team has
  // not priced it yet) — but this converted line still showed a
  // firm number computed with 0 shipping. Hide it until shipping
  // is priced; a meetup order has no shipping, so it still shows.
  const showApproxTotal =
    approxTotalInBuyerCurrency !== null &&
    !(deliveryMethod === "shipping" && (!zone || zone.teamConfirmed));

  // (Milestone 40) The deal's delivery details come from the
  // snapshot when one exists — the live listing's fields are only
  // the fallback for a snapshot field that is missing. A seller
  // changing the delivery after the agreement cannot move the deal.
  // A listing with no delivery_methods on file (older rows) can be
  // bought either way — treating a missing field as "offers neither"
  // disabled both delivery buttons and left the buyer with no way
  // to check out at all. A snapshot with no methods falls back to
  // the live listing the same way.
  const rawDeliveryMethods = agreedTerms?.deliveryMethods ?? listing?.delivery_methods;
  const deliveryMethods = Array.isArray(rawDeliveryMethods) && rawDeliveryMethods.length === 0 ? null : rawDeliveryMethods; // legacy [] = not set, like null
  const canMeet = !listing || !deliveryMethods ? true : deliveryMethods.includes("meetup");
  // Shipping only when the seller actually offers it. The old check
  // also allowed shipping for any nationwide listing, so a meetup-only
  // listing could be ordered for shipping.
  const canShip = !listing || !deliveryMethods ? true : deliveryMethods.includes("shipping");
  // The transport comes from the agreed deal when there is one —
  // the seller's stated transport otherwise. The buyer cannot
  // change it at checkout, and there is no courier list or tier:
  // the seller types the transport name when they list the item,
  // and confirms or corrects it (plus the plate / flight number)
  // when they submit shipping proof.
  const listingTransport = agreedTerms?.courier ?? listing?.courier ?? null;
  const shippingUnavailable = canShip && !String(listingTransport || "").trim();

  // Night deep check 2026-11-29: the listing's own meetup spot may
  // not be in either spot list — without it as an option the select
  // showed the first list option while the order recorded the custom
  // spot. Prepend it when it is missing. (Milestone 40) The agreed
  // spot is the snapshot's when a deal was agreed.
  const spotList = listing?.university ? SAFE_MEETUP_SPOTS : GENERIC_MEETUP_SPOTS;
  const dealMeetupSpot = agreedTerms?.meetupSpot ?? listing?.meetup_spot;
  const meetupOptions =
    dealMeetupSpot && !spotList.includes(dealMeetupSpot)
      ? [dealMeetupSpot, ...spotList]
      : spotList;

  // Night deep check 2026-11-29: ListingDetail hides the Buy button
  // for a known out-of-state buyer, but a direct link here let them
  // fill the whole form and only fail at Reserve. Warn early and
  // disable Reserve — the server still refuses it (createOrder),
  // this just stops the wasted effort. Unknown country/state fails
  // open (no warning until the verification read settles).
  // (Milestone 40) The ships-to rule is the snapshot's when a deal
  // was agreed — the state itself is still the live listing's.
  const hiddenByState =
    !!listing &&
    !!user &&
    !!buyerCountry &&
    !visibleTo(
      { ...listing, ships_to: agreedTerms?.shipsTo ?? listing.ships_to },
      buyerState || null,
      buyerCountry || null
    );

  async function retryConversation() {
    if (!user) return;
    setConvFailed(false);
    setConvPending(true);
    try {
      // Night deep check 2026-12-01: same 15s ceiling as the first
      // read above — a hang here used to leave Reserve disabled
      // with no way out.
      const conv = await withTimeout(fetchConversationForListingOrThrow(listingId, user.id));
      setConversationId(conv?.id || null);
      // (Milestone 40) Same snapshot read as the load effect above
      // (the retry re-runs it) — the delivery defaults apply only
      // while the buyer has not chosen yet. A snapshot older than
      // 48 hours is treated as absent (Milestone 40b) — the deal
      // has lapsed, so the defaults come from the live listing.
      const terms = liveAgreedTerms(conv?.agreed_terms);
      setAgreedTerms(terms);
      agreedTermsRef.current = terms;
      if (terms && !deliveryTouchedRef.current) {
        const methods = terms.deliveryMethods || [];
        if (!methods.includes("meetup") && methods.includes("shipping")) {
          setDeliveryMethod("shipping");
          setPaymentMethod("held");
        } else if (methods.includes("meetup")) {
          setDeliveryMethod("meetup");
        }
      }
      if (terms?.meetupSpot && !spotTouchedRef.current) setMeetupSpot(terms.meetupSpot);
      // (Milestone 40b) The agreed price is charged only while
      // the deal is live: 48 hours after acceptance it lapses.
      if (agreedPriceLive(conv?.agreed_price, conv?.agreed_terms)) setAgreedPrice(Number(conv.agreed_price));
    } catch {
      setConvFailed(true);
    } finally {
      setConvPending(false);
    }
  }

  async function reserve() {
    if (!listing || !user) return;
    // A failed agreed-price read must never reserve at full price
    // (belt and braces with the disabled button below).
    if (convFailed) {
      setError("Could not check your agreed price — check your connection and try again.");
      return;
    }
    // Night deep check 2026-11-30: a failed verification read must
    // never reserve either — the same-state rule cannot be checked
    // without the buyer's state/country (the server refuses it too,
    // but the buyer deserves the plain error up front).
    if (verifFailed) {
      setError("Could not check your verification — check your connection and try again.");
      return;
    }
    // Still waiting on the agreed-price read: reserving now would
    // charge the full listing price (see convPending above).
    if (convPending) {
      setError("Still checking your agreed price — wait a moment and try again.");
      return;
    }
    // Morning 2026-12-31: grace expiry while checkout sat open
    // silently raised the charged total above the shown total.
    if (graceFeeWaived() !== graceWaived) {
      setError("Your free-fee days just changed, so the total updated — check the new total, then tap Reserve again.");
      return;
    }
    // Validation runs BEFORE the reserve guard below (night deep
    // check 2026-11-28): these checks used to sit after
    // reservingRef.current = true, so a validation error left the
    // guard set and the Reserve button dead until a page reload.
    setError("");
    // Night deep check 2026-11-29: this item is not for this buyer
    // (same-state-only listing, buyer in another state/country).
    // Refuse here in plain words — the server refuses it too.
    if (hiddenByState) {
      setError(
        `This item is only for buyers in ${listing.state || listing.country || "the seller's area"} — you are in ${buyerState || buyerCountry}.`
      );
      return;
    }
    // Shipping with no destination state used to sail through and
    // silently fall back to the buyer's state (or none at all) — the
    // order then had nowhere to ship to. Morning deep check
    // 2026-12-01 (m2): a whitespace-only state is no state at all.
    // Night deep check 2026-12-06: the buyer's own state is no
    // longer a fallback at all — the ship-to select must hold a
    // state of its own. (It is pre-filled from the buyer's state,
    // so the untouched flow is unaffected; only a select the buyer
    // actively cleared is refused.)
    if (deliveryMethod === "shipping" && !shipToState.trim()) {
      setError("Choose the state to ship to.");
      return;
    }
    if (deliveryMethod === "shipping" && (buyerDelivery.city.trim().length < 2 || buyerDelivery.area.trim().length < 2 || buyerDelivery.address.trim().length < 2 || !/^\+?[0-9]{7,15}$/.test(buyerDelivery.phone.replace(/[\s-]/g, "")))) {
      setError("Add your delivery city, area, address and phone so we can find your nearest GIG park.");
      return;
    }
    if (shippingBlocked) {
      setError("The seller has not added this item's parcel weight yet, so GIG shipping cannot be priced. Ask the seller to edit the listing and add the weight, or meet in person.");
      return;
    }
    // Night deep check 2026-11-29: an unknown buyer country ("")
    // means the verification read never settled — do not reserve a
    // shipping order with nowhere to ship to.
    if (deliveryMethod === "shipping" && !buyerCountry) {
      setError("Could not confirm your country — check your connection and try again.");
      return;
    }
    // Cash is paid face to face, so it needs a meetup — on a
    // shipping-only listing there is no cash path at all. Say so
    // before reserving instead of letting the server refuse it.
    if (paymentMethod === "cash" && !canMeet) {
      setError("This seller only ships — cash is paid face to face, so choose “Pay through the app” for this item.");
      return;
    }
    if (deliveryMethod === "meetup" && !meetupSpot) {
      setError("Choose a safe meetup spot.");
      return;
    }
    // Belt and braces with the disabled button below: a double-tap
    // must never fire createOrder twice (the second call would hit
    // the one-open-order-per-listing index and report — wrongly —
    // that "someone else" just reserved the item).
    if (reserving || reservingRef.current) return;
    reservingRef.current = true;
    setReserving(true);
    try {
      // Night deep check 2026-12-06: the price on screen was read
      // when this page loaded — the seller could have raised it
      // since. Re-read it now; if it moved, refuse and show the new
      // price instead of charging the stale one. (Agreed deals are
      // safe: the M40 snapshot locks the agreed price, and
      // effectivePrice is min(agreed, listing).)
      // Morning deep check 2026-12-07: that refusal also fired
      // when a LIVE agreed deal protected the buyer — the seller
      // raising the price after the bargain did not change what
      // the buyer pays (createOrder re-reads the listing and the
      // conversation and charges min(agreed, listing)), so the
      // buyer was stopped and made to tap Reserve again for the
      // same charge. Skip the refusal while a live deal exists,
      // and still refresh the listing on screen so the total
      // shown is the true one. Without a live deal, a moved price
      // still refuses so the buyer sees the new total first.
      // Morning deep check 2026-12-08: the conversation re-read
      // only ran when the LISTING price had moved — a deal lapsing
      // (or being re-agreed) while the page was open left the
      // stale agreed total on screen while createOrder charged
      // the full listing price, with no warning. Re-read the
      // conversation on EVERY reserve now, and refuse the tap
      // whenever the deal or its terms moved, after refreshing
      // the screen so the buyer sees the true total first.
      // (M56) pages M2: the re-read and the order itself used to
      // await with no ceiling — a hung connection left the buyer on
      // "Reserving…" for ever, with no way to tell whether the money
      // moved. Same 15s ceiling as the rest of this page; on a
      // timeout the buyer retries, and the one-open-order index
      // keeps a retry from double-reserving the item.
      const freshRes = await withTimeout(fetchListingChecked(listingId));
      if (freshRes.failed) {
        throw new Error("Could not check the price — check your connection and try again.");
      }
      // Morning deep check 2026-12-26: a deleted listing re-reads
      // as no row — falling back to the stale copy compared it to
      // itself and marched on to a confusing downstream refusal.
      if (!freshRes.row) throw new Error("This item is no longer available.");
      const freshListing = freshRes.row;
      // Night deep check 2026-12-07: the morning fix read `conv`
      // here — but `conv` is not in scope in reserve() (it only
      // exists in the load effect and retryConversation), so any
      // price change threw ReferenceError and blocked checkout
      // until reload. Re-read the conversation fresh instead: the
      // deal may also have lapsed (or been agreed) while this
      // page was open, and the fresh row is the truth. A failed
      // re-read refuses with a connection message rather than
      // guessing — the buyer retries instead of being charged the
      // wrong price.
      let freshConv = null;
      try {
        freshConv = await withTimeout(
          fetchConversationForListingOrThrow(listingId, user.id)
        );
      } catch {
        throw new Error("Could not check your agreed price — check your connection and try again.");
      }
      // (2026-12-12 morning check) Adopt the fresh conversation
      // id: a deal created after page load left conversationId
      // null, and the retry took createOrder's unverified-price
      // branch instead of re-reading the deal.
      if (freshConv?.id && freshConv.id !== conversationId) setConversationId(freshConv.id);
      const freshTerms = liveAgreedTerms(freshConv?.agreed_terms);
      const freshLive = agreedPriceLive(freshConv?.agreed_price, freshConv?.agreed_terms);
      const freshAgreed = freshLive ? Number(freshConv.agreed_price) : null;
      // The deal moved since this page loaded: refresh the screen
      // and refuse this tap so the buyer sees the true total
      // before paying. createOrder would charge the fresh price
      // anyway — the refusal is about the shown total, not the
      // charge. A lapsed deal also drops the snapshot's delivery
      // defaults (the snapshot no longer applies), unless the
      // buyer already chose for themselves.
      if (freshAgreed !== agreedPrice) {
        setAgreedPrice(freshAgreed);
        setAgreedTerms(freshTerms);
        agreedTermsRef.current = freshTerms;
        if (freshListing.price !== listing.price) setListing(freshListing);
        if (freshAgreed === null || freshTerms) {
          // A lapsed deal drops the snapshot's delivery defaults
          // (the snapshot no longer applies); a fresh deal brings
          // its own. Either way the buyer keeps a choice they
          // already made themselves.
          if (!deliveryTouchedRef.current) {
            const methods = freshTerms?.deliveryMethods || freshListing.delivery_methods || [];
            if (!methods.includes("meetup") && methods.includes("shipping")) {
              setDeliveryMethod("shipping");
              setPaymentMethod("held");
            } else if (methods.includes("meetup")) {
              setDeliveryMethod("meetup");
            }
          }
        }
        if (!spotTouchedRef.current) {
          setMeetupSpot(
            freshTerms?.meetupSpot ||
              freshListing.meetup_spot ||
              (freshListing.university ? SAFE_MEETUP_SPOTS[0] : GENERIC_MEETUP_SPOTS[0])
          );
        }
        if (agreedPrice !== null && freshAgreed === null) {
          throw new Error(
            `The agreed price expired — the item is now ${formatMoney(freshListing.price, listingCurrency)} before fees. Check the new total and try again.`
          );
        }
        throw new Error(
          `The agreed price changed to ${formatMoney(freshAgreed, listingCurrency)} — check the new total and try again.`
        );
      }
      // Same price, different terms (re-agreed with other delivery
      // details): the stale snapshot could wrongly disable a
      // delivery method the live deal now offers. Refresh and
      // refuse the same way.
      if (JSON.stringify(freshTerms) !== JSON.stringify(agreedTermsRef.current)) {
        setAgreedTerms(freshTerms);
        agreedTermsRef.current = freshTerms;
        if (freshListing.price !== listing.price) setListing(freshListing);
        throw new Error("The agreed deal changed — check the delivery options and total, then try again.");
      }
      // Morning deep check 2026-12-22: price was re-checked but
      // state/country/currency/courier/methods were not — a seller
      // edit while checkout sat open could reserve at a higher
      // total than shown. Any terms change refreshes + refuses.
      const termsOf = (l) => JSON.stringify([l.title, l.condition, l.photos, l.seller_id, l.state, l.country, l.currency, l.courier, l.parcel_weight_kg, l.item_weight_kg, l.packaging_weight_kg, l.delivery_methods, l.ships_to, l.status, l.meetup_spot, l.university]);
      if (termsOf(freshListing) !== termsOf(listing)) {
        setListing(freshListing);
        throw new Error("The listing details changed — check the delivery options and total, then try again.");
      }
      if (freshListing.price !== listing.price) {
        setListing(freshListing);
        if (!freshLive) {
          throw new Error(
            `The price changed to ${formatMoney(freshListing.price, listingCurrency)} — check the new total and try again.`
          );
        }
      }
      const createPromise = createOrder({
        listing,
        buyerId: user.id,
        paymentMethod,
        deliveryMethod,
        meetupSpot: deliveryMethod === "meetup" ? meetupSpot : null,
        shipToState: deliveryMethod === "shipping" ? shipToState.trim() : null,
        // The transport is the agreed transport from the snapshot
        // when a deal was agreed, else the seller's stated
        // transport from the listing; the buyer cannot change it
        // here. transport_ref stays null — the seller adds the
        // plate / flight number when they submit shipping proof.
        courier: deliveryMethod === "shipping" ? listingTransport : null,
        transportRef: null,
        buyerState,
        buyerCountry,
        shipToCountry: deliveryMethod === "shipping" ? buyerCountry : null,
        agreedPrice: effectivePrice !== null && effectivePrice < listing.price ? effectivePrice : null,
        conversationId: freshConv?.id || conversationId,
        buyerDelivery: deliveryMethod === "shipping" ? buyerDelivery : null,
      });
      let order;
      try {
        order = await withTimeout(createPromise);
      } catch (err) {
        if (err?.message === "Timed out") {
          // (2026-12-12 morning check) The insert may still land
          // server-side. Keep Reserve locked until it settles —
          // freeing it let a retry race the orphan and tell the
          // buyer someone else took their own reservation.
          setError("This is taking longer than usual — your reservation may still go through. Wait a moment; if it lands you will be taken to your order. Do not tap Reserve again.");
          createPromise
            .then((landed) => navigate(`/order/${landed.id}`))
            .catch(() => {
              reservingRef.current = false;
              setReserving(false);
              setError("The reservation did not go through — check your connection and try again.");
            });
          return;
        }
        throw err;
      }
      // Night 2026-12-27: if the private delivery-place save failed,
      // send the buyer to Tracking where the form re-asks — never
      // silently leave GIG without their address.
      navigate(order.buyerDeliveryPending ? `/tracking/${order.id}` : `/order/${order.id}`);
    } catch (err) {
      setError(err?.message || "Could not reserve this item. Please try again.");
      reservingRef.current = false;
      setReserving(false);
    }
  }

  if (loading) {
    // Morning deep check 2026-12-01 (m4): the fetch took longer
    // than ~15s — offer a retry instead of a spinner for ever.
    if (loadTimedOut) {
      return (
        <div className="space-y-3 py-10 text-center">
          <p className="text-sm font-semibold">Checkout is taking too long to load</p>
          <p className="text-sm text-neutral-500">Check your connection and try again.</p>
          <GhostButton onClick={() => window.location.reload()}>Try again</GhostButton>
        </div>
      );
    }
    return <p className="py-10 text-center text-sm text-neutral-500">Loading checkout…</p>;
  }
  if (!listing) {
    // Night deep check 2026-12-01: a failed read is not "Item not
    // found" — it gets a retry; only a genuinely missing listing
    // keeps the not-found screen.
    if (loadFailed) {
      return (
        <div className="space-y-3 py-10 text-center">
          <p className="text-sm font-semibold">Could not load this item</p>
          <p className="text-sm text-neutral-500">Check your connection and try again — the listing is still there.</p>
          <GhostButton onClick={() => window.location.reload()}>Try again</GhostButton>
        </div>
      );
    }
    return (
      <EmptyState
        title="Item not found"
        body="This listing may have been removed."
        action={
          <Link to="/search">
            <GhostButton>Back to search</GhostButton>
          </Link>
        }
      />
    );
  }
  if (listing.status !== "active" || isListingExpired(listing)) {
    return (
      <EmptyState
        title="This item is no longer available"
        body={isListingExpired(listing) ? "This listing has expired." : `It is currently ${listing.status}.`}
        action={
          <Link to="/search">
            <GhostButton>Back to search</GhostButton>
          </Link>
        }
      />
    );
  }
  if (user && listing.seller_id === user.id) {
    return (
      <EmptyState
        title="This is your listing"
        body="You cannot buy your own item."
        action={
          <Link to={`/listing/${listing.id}`}>
            <GhostButton>View listing</GhostButton>
          </Link>
        }
      />
    );
  }

  const normPlace = (s) => String(s || "").trim().toLowerCase().replace(/\s+/g, " ");
  const shipLabel =
    buyerCountry && listingCountry && normPlace(buyerCountry) !== normPlace(listingCountry)
      ? "Shipping outside your country"
      : !shipToState.trim()
        ? "Shipping"
        : listing.state && normPlace(shipToState) === normPlace(listing.state)
          ? "Shipping within your state"
          : "Shipping outside your state";
  const totalLabel =
    shippingBlocked ? "Weight needed"
    : deliveryMethod === "shipping" && !zone ? "To be confirmed" : formatMoney(total, listingCurrency);
  const optionCls = (on) =>
    `pressable fx-tile w-full rounded-2xl border px-4 py-4 text-left text-sm font-semibold disabled:opacity-40 ${
      on ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"
    }`;
  const progress = (
    <div>
      <div className="flex items-center justify-between">
        <h1 className="text-2xl font-bold">{step === 1 ? "Checkout" : "Delivery & pay"}</h1>
        <span className="text-sm text-neutral-500">Step {step} of 2</span>
      </div>
      <div className="mt-3 h-1.5 overflow-hidden rounded-full bg-neutral-200 dark:bg-neutral-800">
        <div className="h-full rounded-full bg-brown transition-all duration-300" style={{ width: step === 1 ? "50%" : "100%" }} />
      </div>
    </div>
  );
  const breakdown = (
    <dl className="space-y-1 text-sm">
      <div className="flex justify-between"><dt>Item</dt><dd className="font-semibold">{formatMoney(fees.price, listingCurrency)}</dd></div>
      <div className="flex justify-between">
        <dt>Service fee {paymentMethod === "cash" ? labels.cashNoFee : serviceFeeLabel(fees.price, listingCurrency, { serviceFeeWaived: graceWaived })}</dt>
        <dd className="font-semibold">{formatMoney(fees.serviceFee, listingCurrency)}</dd>
      </div>
      {deliveryMethod === "shipping" ? (
        <>
          <div className="flex justify-between">
            <dt>Shipping (includes handling){zone?.weightKg ? ` · ${zone.weightKg}kg total` : ""}</dt>
            <dd className="font-semibold">{!zone ? "—" : zone.blocked ? "Weight needed" : zone.teamConfirmed ? "To be confirmed" : formatMoney(shippingFee, listingCurrency)}</dd>
          </div>
        </>
      ) : null}
      <div className="flex justify-between border-t border-neutral-200 pt-2 text-base font-bold dark:border-neutral-800">
        <dt>Total{zone?.teamConfirmed ? " before shipping" : ""}</dt><dd>{totalLabel}</dd>
      </div>
      {showApproxTotal ? (
        <div className="flex justify-between text-xs text-neutral-500">
          <dt>About that in {buyerCurrency} (estimate)</dt>
          <dd>{formatMoney(approxTotalInBuyerCurrency, buyerCurrency)}</dd>
        </div>
      ) : null}
    </dl>
  );

  if (step === 1) {
    return (
      <div className="fx-page space-y-6">
        <Link to={`/listing/${listing.id}`} className="text-sm font-semibold text-brown">← Back to item</Link>
        {progress}
        <div
          className="fx-card overflow-hidden rounded-3xl border border-neutral-200 bg-neutral-50 p-5 text-center shadow-sm dark:border-neutral-800 dark:bg-neutral-950"
          onPointerMove={(e) => {
            const r = e.currentTarget.getBoundingClientRect();
            const x = (e.clientX - r.left) / r.width - 0.5;
            const y = (e.clientY - r.top) / r.height - 0.5;
            e.currentTarget.style.transform = `perspective(700px) rotateY(${x * 8}deg) rotateX(${-y * 8}deg)`;
          }}
          onPointerLeave={(e) => { e.currentTarget.style.transform = ""; }}
        >
          {listing.photos?.[0] ? (
            <img src={listing.photos[0]} alt={listing.title} className="fx-photo mx-auto h-28 w-28 rounded-3xl object-cover" />
          ) : (
            <div className="mx-auto flex h-28 w-28 items-center justify-center rounded-3xl bg-neutral-200 text-5xl dark:bg-neutral-800">🛍</div>
          )}
          <p className="mt-4 text-lg font-bold">{listing.title}</p>
          <p className="text-sm text-neutral-500">{displaySellerLabel(listing.seller_label)}{sellerVerified ? " ✓" : ""} · {listing.state} · {listing.condition}</p>
          {effectivePrice !== null && effectivePrice < listing.price ? (
            <p className="mt-1 text-sm text-neutral-500">Agreed price — listed at {formatMoney(listing.price, listingCurrency)}.</p>
          ) : null}
          <p className="fx-pop mt-3 text-3xl font-extrabold text-brown">{totalLabel}</p>
          <p className="text-sm text-neutral-500">total, fees shown openly — no hidden charges</p>
          {approxItemPrice !== null ? (
            <p className="mt-1 text-sm text-neutral-500">Item about {formatMoney(approxItemPrice, buyerCurrency)} in your currency (estimate).</p>
          ) : null}
        </div>
        <section className="rounded-3xl border border-neutral-200 p-5 dark:border-neutral-800">
          {breakdown}
          <p className="mt-3 text-xs text-neutral-500">
            {paymentMethod === "cash"
              ? "Cash face-to-face deals have no fees — you pay the seller the item price when you meet."
              : fees.serviceFee === 0 ? "The seller keeps the full item price. Your free days waive the service fee on this order." : "The seller keeps the full item price. The 6% service fee is yours as the buyer."}
            {" "}Delivery and payment choice on the next step can change the total.
          </p>
        </section>
        <PrimaryButton onClick={() => setStep(2)} className="w-full py-3 text-base">Continue</PrimaryButton>
        <p className="text-center text-xs text-neutral-500">🔒 Money paid through the app is held until you confirm delivery.</p>
      </div>
    );
  }

  return (
    <div className="fx-page space-y-6">
      <button type="button" onClick={() => setStep(1)} className="text-sm font-semibold text-brown">← Back</button>
      {progress}

      <section className="space-y-3">
        <h2 className="text-lg font-bold">Delivery</h2>
        <button
          type="button" disabled={!canMeet}
          onClick={() => { deliveryTouchedRef.current = true; setPaymentMethod("cash"); setDeliveryMethod("meetup"); }}
          className={optionCls(paymentMethod === "cash" && deliveryMethod === "meetup")}
        >
          🤝 Cash in hand
          <span className="float-right font-bold text-brown">No fee</span>
          <span className="block text-xs font-normal text-neutral-500">Meet the seller, inspect, pay cash.</span>
        </button>
        <button
          type="button" disabled={!canMeet}
          onClick={() => { deliveryTouchedRef.current = true; setPaymentMethod("held"); setDeliveryMethod("meetup"); }}
          className={optionCls(paymentMethod === "held" && deliveryMethod === "meetup")}
        >
          🤝 Meet in person, pay through the app
          <span className="block text-xs font-normal text-neutral-500">Money held until you confirm at the meetup.</span>
        </button>
        <button
          type="button" disabled={!canShip || shippingUnavailable}
          onClick={() => { deliveryTouchedRef.current = true; setPaymentMethod("held"); setDeliveryMethod("shipping"); }}
          className={optionCls(deliveryMethod === "shipping")}
        >
          📦 {shipLabel}
          <span className="float-right font-bold">{zone && !zone.teamConfirmed ? formatMoney(shippingFee, listingCurrency) : ""}</span>
          <span className="block text-xs font-normal text-neutral-500">{shippingUnavailable ? "Seller has not named the transport yet — shipping cannot be reserved until they fix the listing." : `Sent with ${listingTransport}. Money held until you confirm.`}</span>
        </button>
        {/* Morning deep check 2026-12-14: no dead "outside your
            country — Soon" tile; buyer sees only the option that
            fits their distance (Richard's rule). */}
        {paymentMethod === "cash" && !canMeet && (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
            Cash is paid face to face, but this seller only ships — choose shipping above to buy this item.
          </p>
        )}
        {deliveryMethod === "meetup" && (
          <label className="block text-sm font-semibold">
            Safe meetup spot
            <select value={meetupSpot} onChange={(e) => { spotTouchedRef.current = true; setMeetupSpot(e.target.value); }} className={`${inputCls} mt-1`}>
              {meetupOptions.map((s) => <option key={s} value={s}>{s}</option>)}
            </select>
          </label>
        )}
        {deliveryMethod === "shipping" && (
          <div className="space-y-2">
            {buyerCountry !== "Nigeria" ? (
              <label className="block text-sm font-semibold">
                Ship to (state / region{buyerCountry ? ` in ${buyerCountry}` : ""})
                <input value={shipToState} onChange={(e) => setShipToState(e.target.value)} maxLength={120} placeholder="e.g. Greater Accra" className={`${inputCls} mt-1`} />
              </label>
            ) : (
              <label className="block text-sm font-semibold">
                Ship to (state)
                <select value={shipToState} onChange={(e) => setShipToState(e.target.value)} className={`${inputCls} mt-1`}>
                  <option value="">Choose a state…</option>
                  {NIGERIAN_STATES.map((s) => <option key={s} value={s}>{s}</option>)}
                </select>
              </label>
            )}
            <div className="mix-trust space-y-2 p-4">
              <p className="text-sm font-bold">{/\bgig\b/i.test(listingTransport || "") ? "Where should GIG bring it?" : "Where should the transport bring it?"}</p>
              <p className="text-xs text-neutral-500">Private: only you and the PulseMarket team see your address and phone. The seller never sees them.{/\bgig\b/i.test(listingTransport || "") ? " We use your area to find your nearest GIG park." : " The team confirms the exact transport cost with the seller before the parcel is sent."}</p>
              {[["city","City","e.g. Port Harcourt"],["area","Area","e.g. Choba"],["address","Delivery address","House / street / landmark"],["phone","Phone for delivery","e.g. 0803 000 0000"]].map(([k,label,ph]) => (
                <label key={k} className="block text-sm font-semibold">{label}
                  <input value={buyerDelivery[k]} maxLength={k === "address" ? 240 : 80} placeholder={ph}
                    inputMode={k === "phone" ? "tel" : undefined} autoComplete={k === "phone" ? "tel" : k === "address" ? "street-address" : undefined}
                    onChange={(e) => setBuyerDelivery({ ...buyerDelivery, [k]: e.target.value })} className={`${inputCls} mt-1`} />
                </label>
              ))}
              <div className="grid grid-cols-2 gap-2">
                {[["pickup",/\bgig\b/i.test(listingTransport || "") ? "🏢 GIG park pickup" : "🏢 Park / office pickup",/\bgig\b/i.test(listingTransport || "") ? "We show your nearest park + pickup code" : "Team confirms the pickup place + code"],["home","🏠 Home delivery","Team confirms first — not promised yet"]].map(([v,t,d]) => (
                  <button key={v} type="button" onClick={() => setBuyerDelivery({ ...buyerDelivery, preference: v })}
                    className={optionCls(buyerDelivery.preference === v)}>{t}<span className="block text-xs font-normal text-neutral-500">{d}</span></button>
                ))}
              </div>
            </div>
            <WeightBreakdown listing={listing} className="text-sm"/>
            {/\bgig\b/i.test(listingTransport || "")
              ? <p className="text-sm">Shipping money goes to PulseMarket for GIG booking — PulseMarket pays GIG, seller only drops the parcel at the nearest GIG park and does not pay at the park.</p>
              : <p className="text-sm">Shipping shown is an estimate with handling. The team confirms the exact {listingTransport || "transport"} cost with the seller before the parcel is sent, and any difference is settled openly.</p>}
            {zone?.blocked ? (
              <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
                The seller has not added this item's parcel weight yet, so GIG shipping cannot be priced — we never guess it. Ask the seller to edit the listing and add the weight, or meet in person.
              </p>
            ) : zone ? (
              <p className="text-sm text-neutral-500">
                {zone.teamConfirmed
                  ? "Shipping to be confirmed by the team. Reserve now, but do not transfer yet — wait for the team to set the shipping fee, then the order page will show the exact total to send."
                  : `Shipping ${formatMoney(shippingFee, listingCurrency)} for this ${zone.weightKg}kg total parcel (includes handling). If the parcel weighs more at drop-off, we will tell you the difference first.`}
              </p>
            ) : null}
            {!zone && <p className="text-xs text-neutral-500">Choose the state to ship to — the shipping fee and total will update.</p>}
          </div>
        )}
      </section>

      <section className="space-y-3">
        <h2 className="text-lg font-bold">Pay with</h2>
        <div className="grid grid-cols-3 gap-2 text-center text-sm font-bold">
          <button
            type="button"
            onClick={() => { deliveryTouchedRef.current = true; setPaymentMethod("held"); if (deliveryMethod === "meetup" && !canMeet) setDeliveryMethod("shipping"); }}
            className={`pressable fx-tile rounded-2xl px-2 py-4 ${paymentMethod === "held" ? "bg-brown text-white" : "bg-neutral-100 dark:bg-neutral-900"}`}
          >🏦 Transfer</button>
          <button type="button" disabled className="rounded-2xl bg-neutral-100 px-2 py-4 opacity-50 dark:bg-neutral-900">💳 Card<span className="block text-xs font-normal">Coming soon</span></button>
          <button type="button" disabled className="rounded-2xl bg-neutral-100 px-2 py-4 opacity-50 dark:bg-neutral-900">📱 USSD<span className="block text-xs font-normal">Coming soon</span></button>
        </div>
        {paymentMethod === "cash" ? (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">Cash in hand chosen — you pay the seller directly when you meet. No fee, nothing held.</p>
        ) : (
          <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
            Bank transfer to PulseMarket — never directly to the seller. Your money is HELD until you confirm you received the item (with photo/video). If you do not confirm within 48 hours of delivery, it is released to the seller automatically. The seller keeps the full item price.
            {listingCurrency !== "NGN" ? " The PulseMarket team will share payment details by email." : ""}
          </p>
        )}
      </section>

      <section className="rounded-3xl border border-neutral-200 p-5 dark:border-neutral-800">
        {breakdown}
        {zone?.teamConfirmed && !zone.blocked ? (
          <p className="mt-2 text-xs text-neutral-500">Shipping to be confirmed by the PulseMarket team — no shipping fee is included above yet. Do not transfer yet: wait for the team to set the shipping fee (includes handling), then the order page will show the exact total to send before the money is held and the parcel is booked.</p>
        ) : null}
      </section>

      {convFailed && (
        <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">
          Could not check your agreed price — check your connection and try again.{" "}
          <button type="button" onClick={retryConversation} className="font-semibold underline">Try again</button>
        </p>
      )}
      {verifFailed && (
        <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">
          Could not check your verification — check your connection and try again.{" "}
          <button type="button" onClick={() => window.location.reload()} className="font-semibold underline">Try again</button>
        </p>
      )}
      {error && <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}
      {hiddenByState && (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
          This item is only for buyers in {listing?.state || listing?.country || "the seller's area"} — you are in {buyerState || buyerCountry}. You cannot reserve it.
        </p>
      )}
      {!user && (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
          Sign in to reserve this item. <Link to="/signin" className="font-semibold text-brown underline">Sign in</Link>
        </p>
      )}

      <PrimaryButton onClick={reserve} busy={reserving} busyLabel="Please wait — reserving…" disabled={convPending || !user || convFailed || verifFailed || hiddenByState || shippingBlocked || (deliveryMethod === "shipping" && shippingUnavailable) || (paymentMethod === "cash" && !canMeet)} className="w-full py-3 text-base">
        {convPending ? "Checking your agreed price…" : paymentMethod === "cash" ? "Reserve this item" : `Reserve — Put on Hold${deliveryMethod === "shipping" && (!zone || zone.teamConfirmed) ? ` · ${formatMoney(fees.total, listingCurrency)} + shipping to confirm` : ` · ${totalLabel}`}`}
      </PrimaryButton>
      <p className="text-center text-xs text-neutral-500">
        Reserving holds this item for you. {paymentMethod === "cash" ? "You pay nothing now." : "You will get the transfer instructions on the next screen — the PulseMarket team shares the account details by email."}
        {" "}Questions? {OWNER_EMAIL}
      </p>
    </div>
  );
}
