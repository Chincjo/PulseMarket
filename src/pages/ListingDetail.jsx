// Listing detail — photos, seller card, delivery, automatic fee breakdown,
// watchlist save, and boost (owner only). Chat lives here too — the
// buyer opens a chat from this page and makes an offer inside the
// chat, once it opens.
import { useEffect, useRef, useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import { ngnRateFor, universityState } from "../lib/data";
import { gigCarrierRateNgn, validParcelWeightKg } from "../lib/gigRates";
import { feeBreakdown, formatMoney, serviceFeeLabel } from "../lib/fees";
import {
  BOOST_TIERS,
  boostListing,
  bumpViews,
  deleteListing,
  duplicateListing,
  displaySellerLabel,
  fetchListingChecked,
  fetchOpenOrderCount,
  fetchVerificationRowChecked,
  isWatchlisted,
  isBoosted,
  reactivateListing,
  setWatchlisted,
  updateListing,
  visibleTo,
} from "../lib/listings";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";
import { BoostedBadge } from "../components/ListingCard";
import ListingEditForm from "../components/ListingEditForm";
import { WeightBreakdown } from "../components/ParcelWeightField";
import SwapPanel from "../components/SwapPanel.jsx";
import { fetchParticipantsVerified, startConversation } from "../lib/chat";
import { fetchSellerRating } from "../lib/ratings";
import { fetchSaveCount, fetchSellerSales, notifyPriceDrop, trustTier } from "../lib/ideas";
import ShareButton from "../components/ShareButton";
import ListingComments from "../components/ListingComments";
import { PriceTruthMeter, ShopPoster } from "../components/RioUpgrades";
import { useAuth } from "../lib/auth";
import {
  expiryCountdown, fetchMyPlans, isListingExpired, listingDaysLeft,
  currentPlan, planBoostsLeft, redeemPlanBoost, renewListing,
} from "../lib/plans";
import { fetchWelcomeBonus, redeemWelcomeBoost } from "../lib/signup";
import { withTimeout } from "../lib/email";

export default function ListingDetail() {
  const { id } = useParams();
  const { user } = useAuth();
  const navigate = useNavigate();
  const [listing, setListing] = useState(null);
  const [loading, setLoading] = useState(true);
  const [photo, setPhoto] = useState(0);
  const [saved, setSaved] = useState(false);
  const [savingWatch, setSavingWatch] = useState(false);
  const [editing, setEditing] = useState(false);
  const [showBoost, setShowBoost] = useState(false);
  const [boosting, setBoosting] = useState(false);
  const [myPlan, setMyPlan] = useState(null);
  const [welcomeBoost, setWelcomeBoost] = useState("");
  const [boostReadFailed, setBoostReadFailed] = useState(false);
  const [boostChecking, setBoostChecking] = useState(true); // night 2026-12-28
  const [lifeBusy, setLifeBusy] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  // Night deep check 2026-12-07: the two-tap delete confirm used
  // to stay armed for ever — a stray first tap hours ago made the
  // next tap delete with no confirm at all. The timer below
  // disarms it after ~5 seconds; opening Edit disarms it too.
  const confirmDeleteTimerRef = useRef(null);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [chatting, setChatting] = useState(false);
  const [duplicating, setDuplicating] = useState(false);
  // Night deep check 2026-11-30: synchronous double-tap guards for
  // chat / watchlist / boost — state alone lets two taps in the
  // same tick double-fire before re-render disables the button.
  const chatRef = useRef(false);
  const watchRef = useRef(false);
  const boostRef = useRef(false);
  // Morning deep check 2026-12-01 (M3): synchronous double-tap
  // guards for the owner status actions and duplicate — the
  // state-only statusBusy / duplicating flags let two taps in the
  // same tick double-fire before re-render disables the buttons.
  const statusRef = useRef(false);
  const duplicateRef = useRef(false);
  // Morning deep check 2026-12-01 (M5): a failed listing fetch is
  // not "no longer available" — a network blip used to show that.
  const [loadFailed, setLoadFailed] = useState(false);
  // Re-run the load effect (retry button below).
  const [retryTick, setRetryTick] = useState(0);
  // Morning deep check 2026-12-01 (m14): a signed-out tap on Chat
  // or Save used to do nothing at all — the note below points the
  // visitor at sign-in instead.
  const [signinNote, setSigninNote] = useState("");
  // The signed-in buyer's state, from the server-checked
  // verification row — Home/Search hide same-state-only listings
  // from out-of-state buyers, but this page used to show every
  // listing to everyone who opened a direct link (morning deep
  // check 2026-11-28). Empty means "not known yet": visibleTo
  // treats that as visible, and the order itself is refused
  // server-side + in createOrder when the state really differs.
  const [buyerState, setBuyerState] = useState("");
  // Milestone 25: the buyer's country, for cross-country visibility.
  const [buyerCountry, setBuyerCountry] = useState("");
  const [statusBusy, setStatusBusy] = useState(false);
  // Morning 2026-12-28: one shared owner-action lock — delete could
  // race duplicate/boost/edit through separate busy refs.
  const ownerRef = useRef(false);
  const [ownerBusy, setOwnerBusy] = useState(false);
  const [sellerRating, setSellerRating] = useState(null);
  // Night deep check 2026-11-29: the "Verified seller" badge used
  // to be hardcoded text — a seller whose verification later lapsed
  // kept the badge on live listings. Check the seller's CURRENT
  // verification (null = still checking, so no badge either way).
  const [checkedVerified, setSellerVerified] = useState(null);
  const [fetchedSales, setSellerSales] = useState(null);
  // Night 2026-12-23: listing row carries seller_verified/sales;
  // participants RPC only answers after a chat, so badge almost
  // never showed. Row value is the fallback, live check wins.
  const sellerVerified = checkedVerified ?? (typeof listing?.seller_verified === "boolean" ? listing.seller_verified : null);
  const sellerSales = fetchedSales ?? (typeof listing?.seller_sales === "number" ? listing.seller_sales : null);
  const [saveCount, setSaveCount] = useState(null);
  useEffect(() => {
    if (!listing?.seller_id) return;
    let cancelled = false;
    fetchParticipantsVerified([listing.seller_id])
      .then((map) => {
        // Morning deep check 2026-12-06: the RPC returns no row
        // for a seller the viewer has not chatted with (and {} on
        // error), so a bare `map[id] === true` painted "Verification
        // lapsed" on sellers who are actually verified — on most
        // listings, since a browsing buyer has no conversation with
        // the seller yet. Only set the badge when the seller is in
        // the answer (Chat and ChatThread already guard this way);
        // otherwise it stays null — no badge either way, as the
        // comment above intends. (The "Verified seller" badge can
        // therefore only ever show for a seller the viewer has
        // chatted with — that is the RPC's design, not this fix.)
        if (!cancelled && listing.seller_id in map) {
          setSellerVerified(map[listing.seller_id] === true);
        }
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [listing?.seller_id]);
  // Route is keyed by pathname in App.jsx, so trust state resets
  // per listing; cancelled guards below stop late answers.
  useEffect(() => { if (!listing?.seller_id) return; let c=false; fetchSellerSales(listing.seller_id).then((v)=>{ if(!c) setSellerSales(v); }).catch(()=>{}); return ()=>{c=true;}; }, [listing?.seller_id]);
  useEffect(() => { if (!listing?.id || !user || listing.seller_id !== user.id) return; let c=false; fetchSaveCount(listing.id).then((v)=>{ if(!c) setSaveCount(v); }).catch(()=>{}); return ()=>{c=true;}; }, [listing?.id, listing?.seller_id, user]);
  // bumpViews used to fire once per effect run — the effect re-runs
  // when the user object settles, so one visit counted two views, and
  // the read-modify-write can lose a view when two people open the
  // listing at once. One bump per listing id per mount is enough.
  const bumpedListingId = useRef(null);

  // Milestone 11: the seller's rating summary for the seller card.
  useEffect(() => {
    if (!listing?.seller_id) return;
    let cancelled = false;
    // A failed rating read must not leave an unhandled rejection —
    // Morning deep check 2026-12-03: fetchSellerRating returns
    // null on a failed read now (not {0,0}), so the card hides the
    // rating line instead of claiming "No ratings yet".
    fetchSellerRating(listing.seller_id)
      .then((r) => {
        if (!cancelled) setSellerRating(r);
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [listing?.seller_id]);

  async function buyItem() {
    // Night deep check 2026-12-07: Buy had no sign-in check —
    // Chat and Save on this page do — so a signed-out tap rode
    // to Checkout only to be turned back there. Same signinNote
    // pattern, before navigating. Checkout still gates
    // verification itself.
    if (!user) {
      setSigninNote("Sign in to buy this item.");
      return;
    }
    navigate(`/checkout/${listing.id}`);
  }

  async function chatSeller() {
    // Morning deep check 2026-12-01 (m14): a signed-out tap used
    // to return silently — say so and point at sign-in instead.
    if (!user) {
      setSigninNote("Sign in to chat with the seller.");
      return;
    }
    if (!listing) return;
    // Night deep check 2026-11-30: synchronous ref guard — the
    // state-only guard let two taps in the same tick double-fire
    // startConversation (same pattern as Sell's publishingRef).
    if (chatRef.current) return;
    chatRef.current = true;
    setError("");
    setChatting(true);
    try {
      const { conversation, error: chatError } = await withTimeout(startConversation(listing)); // 2026-12-30 15s ceiling
      if (chatError || !conversation) {
        setError(chatError || "Could not start the chat. Please try again.");
        return;
      }
      navigate(`/chat/${conversation.id}`);
    } catch (err) {
      setError(err?.message || "Could not start the chat. Please try again.");
    } finally {
      chatRef.current = false;
      setChatting(false);
    }
  }

  // Bargain price: the same chat as chatSeller, but the chat
  // opens with the bargain form showing, so the buyer lands
  // straight on "Bargain completed at what price?". Buyer only
  // — this handler only runs from the buyer-actions block below,
  // which never renders for the seller's own listing.
  async function bargainSeller() {
    // Morning deep check 2026-12-01 (m14): a signed-out tap used
    // to return silently — say so and point at sign-in instead.
    if (!user) {
      setSigninNote("Sign in to bargain on this item.");
      return;
    }
    if (!listing) return;
    // Night deep check 2026-11-30: synchronous ref guard — the
    // state-only guard let two taps in the same tick double-fire
    // startConversation (same pattern as Sell's publishingRef).
    // Shared with chatSeller: the two buttons open the same chat,
    // so one guard covers both.
    if (chatRef.current) return;
    chatRef.current = true;
    setError("");
    setChatting(true);
    try {
      const { conversation, error: chatError } = await withTimeout(startConversation(listing)); // 2026-12-30 15s ceiling
      if (chatError || !conversation) {
        setError(chatError || "Could not start the chat. Please try again.");
        return;
      }
      navigate(`/chat/${conversation.id}`, { state: { bargain: true } });
    } catch (err) {
      setError(err?.message || "Could not start the chat. Please try again.");
    } finally {
      chatRef.current = false;
      setChatting(false);
    }
  }

  const isOwner = user && listing && listing.seller_id === user.id;

  useEffect(() => {
    let cancelled = false;
    // Night deep check 2026-12-03: ~15s ceiling (Checkout's
    // pattern) — a hung fetch used to sit on "Loading…" for ever
    // with no retry. The timer reports a load failure; a late fetch
    // still heals the page when it lands.
    const loadTimer = setTimeout(() => {
      if (!cancelled) {
        setListing(null);
        setLoadFailed(true);
        setLoading(false);
      }
    }, 15000);
    setLoading(true);
    // 2027-01-01: never carry the previous account's saved/state/
    // country into a sign-out or account switch.
    setSaved(false);
    setBuyerState("");
    setBuyerCountry("");
    // A new listing starts at its first photo: without this, viewing
    // photo 3 of one listing then opening another kept the old index
    // and a 1-photo listing rendered a broken image.
    setPhoto(0);
    // Morning deep check 2026-12-01 (M5): the checked fetch tells
    // a failed read apart from a missing listing — the old .catch
    // set the listing to null, so a network blip rendered "no
    // longer available".
    fetchListingChecked(id)
      .then(({ row, failed }) => {
        clearTimeout(loadTimer);
        if (cancelled) return;
        if (failed) {
          setListing(null);
          setLoadFailed(true);
          setLoading(false);
          return;
        }
        setLoadFailed(false);
        setListing(row);
        setLoading(false);
        if (row && row.id !== bumpedListingId.current && (!user || row.seller_id !== user.id)) {
          bumpedListingId.current = row.id;
          bumpViews(row);
        }
      })
      .catch(() => {
        clearTimeout(loadTimer);
        if (!cancelled) {
          setListing(null);
          setLoadFailed(true);
          setLoading(false);
        }
      });
    if (user) {
      // Night deep check 2026-12-04: ask for this one row instead
      // of the capped, unordered 500-row watchlist read — the old
      // read could miss an item saved long ago.
      isWatchlisted(user.id, id)
        .then((saved) => {
          if (!cancelled) setSaved(saved);
        })
        .catch(() => {});
      // Same-state visibility (see buyerState above): a failed read
      // leaves the state unknown and the listing stays visible —
      // the order is still refused when the state really differs.
      fetchVerificationRowChecked(user.id)
        .then(({ row }) => {
          if (!cancelled && row?.university) setBuyerState(universityState(row.university));
          if (!cancelled && row?.country) setBuyerCountry(row.country);
        })
        .catch(() => {});
    }
    return () => {
      clearTimeout(loadTimer);
      cancelled = true;
    };
  }, [id, user, retryTick]);

  async function toggleWatch() {
    // Morning deep check 2026-12-01 (m14): a signed-out tap used
    // to return silently — say so and point at sign-in instead.
    if (!user) {
      setSigninNote("Sign in to save this item to your watchlist.");
      return;
    }
    // Night deep check 2026-11-30: synchronous ref guard — two taps
    // in the same tick flipped the watchlist twice (ending unchanged).
    if (watchRef.current) return;
    watchRef.current = true;
    setSavingWatch(true);
    setError("");
    try {
      const ok = await setWatchlisted(user.id, id, !saved);
      if (ok) setSaved(!saved);
      else setError("Could not save to your watchlist. Try again.");
    } finally {
      watchRef.current = false;
      setSavingWatch(false);
    }
  }

  // eslint-disable-next-line react-hooks/set-state-in-effect
  useEffect(() => {
    if (!user || !listing || listing.seller_id !== user.id) { setBoostChecking(false); return; }
    setBoostChecking(true); let alive = true;
    // Mirror Dashboard (2026-12-24): free welcome boost first, then
    // plan, paid last; a failed read must not flip free into paid.
    withTimeout(Promise.all([ // 2026-12-29: 15s ceiling — a hung read left boost buttons checking for ever
      fetchMyPlans(user.id).then((r) => ({ rows: r.rows || [], failed: Boolean(r.error && !r.notOn) }), () => ({ rows: [], failed: true })),
      fetchWelcomeBonus().then((r) => ({ ...r, failed: r.status === "error" }), () => ({ status: "", failed: true })),
    ])).then(([plans, bonus]) => {
      if (!alive) return;
      setBoostChecking(false);
      setMyPlan(currentPlan(plans.rows));
      setWelcomeBoost(bonus.status || "");
      setBoostReadFailed(Boolean(plans.failed || bonus.failed));
    }).catch(() => { if (alive) { setBoostChecking(false); setBoostReadFailed(true); } });
    return () => { alive = false; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user, listing?.id]);

  const lifeRef = useRef(false);
  async function doLife(kind) {
    if (lifeBusy || lifeRef.current || ownerRef.current) return;
    if (kind === "welcome-boost" && !window.confirm("Use your FREE welcome boost on this listing? It runs 7 days and cannot be undone.")) return;
    if (kind === "plan-boost" && !window.confirm("Use one included plan boost on this listing for 7 days?")) return;
    if (kind !== "renew" && listingDaysLeft(listing) !== null && listingDaysLeft(listing) < 7
        && !window.confirm(`This listing expires in ${Math.max(0, listingDaysLeft(listing))} day(s), before a 7-day boost ends. Renew it first (free) so no boost days are wasted. Boost anyway?`)) return;
    lifeRef.current = true; ownerRef.current = true; setOwnerBusy(true);
    setLifeBusy(true); setError("");
    try {
      if (kind === "renew") {
        const until = await withTimeout(renewListing(id)); // 2026-12-30
        setListing((prev) => (prev ? { ...prev, expires_at: until } : prev));
        setNotice("Renewed — this listing is live for 30 more days.");
      } else {
        if (kind === "welcome-boost") await withTimeout(redeemWelcomeBoost(id));
        else await withTimeout(redeemPlanBoost(id));
        const fresh = await withTimeout(fetchListingChecked(id));
        if (fresh.row) setListing(fresh.row);
        if (kind === "welcome-boost") setWelcomeBoost("used");
        setNotice(kind === "welcome-boost"
          ? "Free welcome boost live — this listing shows first for 7 days."
          : "Plan boost live — this listing shows first for 7 days.");
      }
    } catch (err) {
      setError(err?.message || "Could not do that. Try again.");
    } finally { setLifeBusy(false); lifeRef.current = false; ownerRef.current = false; setOwnerBusy(false); }
  }

  async function doBoost(amount) {
    // No busy guard before: two fast taps called boostListing twice
    // (two purchase_boost RPC calls / two pending rows). The button
    // only disables after re-render.
    // Night deep check 2026-11-30: the state-only guard above was
    // replaced with a synchronous ref — same one-tick hole as chat.
    if (boostRef.current || ownerRef.current) return;
    if (listingDaysLeft(listing) !== null && listingDaysLeft(listing) < 7
        && !window.confirm(`This listing expires in ${Math.max(0, listingDaysLeft(listing))} day(s), before a 7-day boost ends. Renew it first (free) so no boost days are wasted. Boost anyway?`)) return;
    if (!window.confirm(`Request a ₦${amount} boost for 7 days? You pay into the PulseMarket account and the team confirms it arrived before the boost starts.`)) return;
    boostRef.current = true; ownerRef.current = true; setOwnerBusy(true);
    setBoosting(true);
    setError("");
    try {
      const updated = await withTimeout(boostListing(id, amount)); // 2026-12-30
      // Morning deep check 2026-12-04: boostListing returns { id }
      // alone when the follow-up re-read fails (network blip after a
      // successful boost) — replacing the listing with it blanked the
      // title/price and showed a wrong "Reserved" badge. Merge into
      // the listing we already have instead.
      setListing((prev) => (prev ? { ...prev, ...updated } : updated));
      setShowBoost(false);
      // Milestone 20 (M-2): when the RPC path ran, the boost is
      // only REQUESTED — the team confirms payment first — so show
      // the plain "requested" message, not "Boosted until …".
      if (updated.boostMessage) {
        setNotice(updated.boostMessage);
      } else if (updated.boosted_until) {
        setNotice(
          `Boosted — your listing ranks first until ${new Date(updated.boosted_until).toLocaleString("en-NG", { day: "numeric", month: "short", hour: "numeric", minute: "2-digit" })}.`
        );
      } else {
        // Boost applied but no expiry came back — never show
        // "until Invalid Date".
        setNotice("Boosted — your listing ranks first.");
      }
    } catch (err) {
      setError(err?.message || "Could not boost this listing. Try again.");
    } finally {
      boostRef.current = false; ownerRef.current = false; setOwnerBusy(false);
      setBoosting(false);
    }
  }

  async function setStatus(status) {
    // No busy guard before: a double-tap fired two status updates.
    // Morning deep check 2026-12-01 (M3): the state-only
    // statusBusy flag let two taps in the same tick both pass —
    // the synchronous statusRef below is the real guard.
    if (statusBusy || statusRef.current || ownerRef.current) return;
    statusRef.current = true; ownerRef.current = true; setOwnerBusy(true);
    setStatusBusy(true);
    setError("");
    try {
      // Milestone 22: "Mark sold" / "Mark reserved" used to check
      // nothing — the buttons only show while the listing is active,
      // but a direct call could flip it to 'sold' while a paid/held
      // order was open, and a later cancel would silently flip it
      // back to 'active'. Refuse while any order is open (same count
      // reactivateListing uses); the order flows move the status
      // themselves.
      if ((status === "sold" || status === "reserved") && (await withTimeout(fetchOpenOrderCount(id))) > 0) {
        throw new Error("This item has an open order on it — its status moves with the order, not by hand.");
      }
      const updated = await withTimeout(updateListing(id, { status })); // 2026-12-30
      setListing(updated);
      setNotice(
        status === "active"
          ? "Your listing is live again."
          : status === "reserved"
            ? "Marked as reserved — other students see it is on hold."
            : "Marked as sold. Congratulations on the sale."
      );
    } catch (err) {
      setError(err?.message || "Could not update the listing. Try again.");
    } finally {
      statusRef.current = false; ownerRef.current = false; setOwnerBusy(false);
      setStatusBusy(false);
    }
  }

  async function doReactivate() {
    // "Back to active" on a reserved listing with an open order
    // used to flip it live mid-order (see reactivateListing).
    // Morning deep check 2026-12-01 (M3): synchronous ref guard,
    // same one-tick hole as setStatus above.
    if (statusBusy || statusRef.current || ownerRef.current) return;
    statusRef.current = true; ownerRef.current = true; setOwnerBusy(true);
    setStatusBusy(true);
    setError("");
    try {
      const updated = await withTimeout(reactivateListing(id)); // 2026-12-30
      setListing(updated);
      setNotice("Your listing is live again.");
    } catch (err) {
      setError(err?.message || "Could not update the listing. Try again.");
    } finally {
      statusRef.current = false; ownerRef.current = false; setOwnerBusy(false);
      setStatusBusy(false);
    }
  }

  async function doDelete() {
    if (!confirmDelete) {
      setConfirmDelete(true);
      if (confirmDeleteTimerRef.current) clearTimeout(confirmDeleteTimerRef.current);
      confirmDeleteTimerRef.current = setTimeout(() => setConfirmDelete(false), 5000);
      return;
    }
    if (confirmDeleteTimerRef.current) {
      clearTimeout(confirmDeleteTimerRef.current);
      confirmDeleteTimerRef.current = null;
    }
    // No busy guard before: rapid taps after confirming fired delete
    // twice, and the second call's error replaced the navigation.
    // Morning deep check 2026-12-01 (M3): synchronous ref guard,
    // same one-tick hole as setStatus above.
    if (statusBusy || statusRef.current || ownerRef.current) return;
    statusRef.current = true; ownerRef.current = true; setOwnerBusy(true);
    setStatusBusy(true);
    try {
      await withTimeout(deleteListing(id)); // 2026-12-30
      navigate("/dashboard");
    } catch (err) {
      // A failed delete must re-arm the two-tap confirm — otherwise
      // the next tap deletes with no confirm at all.
      setConfirmDelete(false);
      setError(err?.message || "Could not delete the listing. Try again.");
    } finally {
      statusRef.current = false; ownerRef.current = false; setOwnerBusy(false);
      setStatusBusy(false);
    }
  }

  async function doDuplicate() {
    // Morning deep check 2026-12-01 (M3): the state-only
    // duplicating flag let two taps in the same tick create two
    // copies — the synchronous duplicateRef is the real guard.
    if (duplicating || duplicateRef.current || ownerRef.current) return;
    if (!window.confirm("Duplicate this listing only if you have another one of this item — two live copies of one item can sell twice. Continue?")) return;
    duplicateRef.current = true; ownerRef.current = true; setOwnerBusy(true);
    setDuplicating(true);
    setError("");
    // Morning 2026-12-31: on timeout the copy may still land — keep
    // the lock until it settles, or a retry makes two live copies.
    const work = duplicateListing(listing);
    try {
      const copy = await withTimeout(work);
      navigate(`/listing/${copy.id}`);
    } catch (err) {
      if (/timed out/i.test(err?.message || "")) {
        setError("Still copying — please wait, do not tap again. Check your dashboard before retrying.");
        try { const copy = await work; navigate(`/listing/${copy.id}`); }
        catch (err2) { setError(err2?.message || "Could not duplicate the listing. Try again."); }
      } else {
        setError(err?.message || "Could not duplicate the listing. Try again.");
      }
    } finally {
      duplicateRef.current = false; ownerRef.current = false; setOwnerBusy(false);
      setDuplicating(false);
    }
  }

  if (loading) {
    return <p className="pt-6 text-sm text-neutral-500">Loading listing…</p>;
  }

  if (!listing) {
    // Morning deep check 2026-12-01 (M5): a failed fetch gets a
    // retry — it is not "no longer available".
    if (loadFailed) {
      return (
        <EmptyState
          title="Could not load this listing"
          body="Check your connection and try again — the listing is still there."
          action={
            <div className="flex flex-wrap gap-2">
              <PrimaryButton onClick={() => setRetryTick((t) => t + 1)}>Try again</PrimaryButton>
              <Link to="/search">
                <GhostButton>Browse listings</GhostButton>
              </Link>
            </div>
          }
        />
      );
    }
    return (
      <EmptyState
        title="This listing is no longer available"
        body="It may have been sold or removed by the seller."
        action={
          <Link to="/search">
            <PrimaryButton>Browse listings</PrimaryButton>
          </Link>
        }
      />
    );
  }

  // Milestone 25: fees and prices in the seller's currency.
  const listingCurrency = listing.currency || "NGN";
  // Night deep check 2026-11-28: the shipping estimate used to
  // hardcode ₦ even for non-NGN listings. The zone fees are NGN
  // estimates — convert them into the listing's currency (same
  // static rate the fee breakdown uses); the "Far state" range
  // converts both ends.
  const parcelWeight = validParcelWeightKg(listing.parcel_weight_kg);
  const shippingEstimate = parcelWeight && parcelWeight <= 50 && /gig/i.test(listing.courier || "")
    && listing.ships_to === "nationwide" && (listing.country || "Nigeria") === "Nigeria"
    ? (() => { const totals = [1, 2, 3, 4].map((z) => { const c = Math.max(1, Math.round(gigCarrierRateNgn(z, parcelWeight) / ngnRateFor(listingCurrency))); return c + Math.round(c * 0.05); });
        return `${formatMoney(Math.min(...totals), listingCurrency)}–${formatMoney(Math.max(...totals), listingCurrency)} depending on distance`; })()
    : null;
  const listingCountry = listing.country || "Nigeria";
  const cash = feeBreakdown(listing.price, "cash", listingCurrency);
  // (M56) pages L2: the held box used to read the VIEWER's grace —
  // a seller viewing their own listing (or any viewer with free
  // days) saw a ₦0 service fee the buyer does not get. Show the
  // standard fee, as Sell.jsx does; the real total is computed at
  // checkout with the buyer's own grace state.
  const held = feeBreakdown(listing.price, "held", listingCurrency, { serviceFeeWaived: false });
  const boosted = isBoosted(listing);
  const meets = (listing.delivery_methods || []).includes("meetup");
  const ships = (listing.delivery_methods || []).includes("shipping");
  // Same-state-only listing, out-of-state buyer: hide Buy + Chat
  // (visibleTo fails open while the buyer's state is still unknown,
  // so this only hides once the state is known to differ).
  const hiddenByState = !visibleTo(listing, buyerState, buyerCountry || null);

  return (
    <div className="space-y-8">
      {listing.photos?.length ? (
        <div>
          <img
            src={listing.photos[photo]}
            alt={listing.title}
            className="h-72 w-full rounded-2xl object-cover"
          />
          {listing.photos.length > 1 ? (
            <div className="mt-2 flex gap-2">
              {listing.photos.map((p, i) => (
                <button key={i} onClick={() => setPhoto(i)} aria-label={`Photo ${i + 1}`}>
                  <img
                    src={p}
                    alt=""
                    className={`h-16 w-16 rounded-xl object-cover ${i === photo ? "ring-2 ring-brown" : "opacity-70"}`}
                  />
                </button>
              ))}
            </div>
          ) : null}
        </div>
      ) : (
        <div className="flex h-56 items-center justify-center rounded-2xl bg-neutral-100 text-sm text-neutral-400 dark:bg-neutral-900">
          No photo yet
        </div>
      )}

      <div>
        <div className="flex items-start justify-between gap-2">
          <h1 className="text-2xl font-bold">{listing.title}</h1>
          {boosted ? <BoostedBadge /> : null}
        </div>
        <p className="mt-1 text-2xl font-bold">{formatMoney(listing.price, listingCurrency)}</p>
        <p className="mt-1 inline-block rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
          {listingCountry}
        </p>
        <p className="mt-1 text-sm text-neutral-500">
          {listing.condition} · {listing.category} · {listing.views || 0} views
        </p>
        <table className="mix-spec-table mt-3"><tbody>
          {[["Condition",listing.condition],["Category",listing.category],["Location",[listing.state,listingCountry].filter(Boolean).join(", ")],["Views",listing.views||0]].filter(([,v])=>v!==undefined&&v!=="").map(([k,v])=>(<tr key={k}><td>{k}</td><td>{v}</td></tr>))}
        </tbody></table>
        {listing.status !== "active" || isListingExpired(listing) ? (
          <p className="mt-2 inline-block rounded-full bg-neutral-100 px-3 py-1 text-xs font-bold text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
            {isListingExpired(listing) ? "Expired" : listing.status === "sold" ? "Sold" : "Reserved"}
          </p>
        ) : null}
      </div>

      {listing.description ? (
        <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
          <p className="font-bold">About this item</p>
          <p className="mt-1 whitespace-pre-wrap text-neutral-600 dark:text-neutral-300">
            {listing.description}
          </p>
        </div>
      ) : null}

      {/* Seller card */}
      <div className="flex items-center gap-3 rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <div className="flex h-12 w-12 items-center justify-center rounded-full bg-brown text-base font-bold text-white">
          {displaySellerLabel(listing.seller_label)[0].toUpperCase()}
        </div>
        <div className="flex-1">
          <p className="font-bold">{displaySellerLabel(listing.seller_label)}{listing.seller_handle ? <span className="text-brown"> @{listing.seller_handle}</span> : null}</p>
          <p className="text-sm text-neutral-500">
            {listing.university ? `${listing.university} · ` : ""}
            {listing.state} · {listingCountry}
          </p>
          {sellerRating === null ? null : sellerRating.count > 0 ? (
            <p className="text-sm font-semibold text-brown">
              ★ {sellerRating.average} · {sellerRating.count} rating{sellerRating.count === 1 ? "" : "s"}
            </p>
          ) : (
            <p className="text-sm text-neutral-400">No ratings yet</p>
          )}
        </div>
        {sellerVerified === true && trustTier(sellerSales || 0) ? (
          <span className="ml-2 inline-block rounded-full bg-brown-soft px-2.5 py-1 text-xs font-bold text-brown-dark">
            {trustTier(sellerSales).icon} {trustTier(sellerSales).label} · {sellerSales} sales
          </span>
        ) : null}
        {sellerVerified === true ? (
          <span className="rounded-full bg-brown-soft px-2.5 py-1 text-xs font-bold text-brown-dark">
            Verified seller
          </span>
        ) : sellerVerified === false ? (
          <span className="rounded-full bg-neutral-100 px-2.5 py-1 text-xs font-bold text-neutral-500 dark:bg-neutral-900">
            Verification lapsed
          </span>
        ) : null}
      </div>

      {/* Delivery */}
      <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
        <p className="font-bold">Delivery</p>
        {meets ? (
          <p className="mt-1">
            Meet in person{listing.meetup_spot ? ` — ${listing.meetup_spot}` : ""}{listing.university ? ` (${listing.university})` : ""}
          </p>
        ) : null}
        {ships ? (
          <p className="mt-1">
            Ships with {listing.courier || "transport"} —{" "}
            {listing.ships_to === "nationwide"
              ? (listing.country && listing.country !== "Nigeria" ? "anywhere in the world" : "anywhere in Nigeria")
              : `within ${listing.state} only`}
          </p>
        ) : null}
        {ships ? <WeightBreakdown listing={listing} className="mt-2 text-neutral-500"/> : null}
        {ships ? (
          <p className="mt-2 text-neutral-500">
            {shippingEstimate
              ? <>Shipping for this {parcelWeight}kg total parcel (includes handling): {shippingEstimate}. Exact shipping is shown at checkout.</>
              : parcelWeight > 50
                ? <>This parcel is over 50kg — the team confirms shipping before any money is held.</>
                : parcelWeight
                  ? <>Exact shipping is shown at checkout.</>
                : /gig/i.test(listing.courier || "")
                  ? <>The seller has not added this item's parcel weight yet, so GIG shipping cannot be priced until they edit the listing and add it.</>
                  : <>Exact shipping is shown at checkout.</>}
          </p>
        ) : null}
      </div>

      {/* What the buyer pays — calculated automatically from the price.
          Night deep check 2026-12-06: this box used to render on sold
          and reserved listings too, quoting a price for an item that
          can no longer be bought — the buyer actions below are already
          gated on active, so the fee box is too. */}
      {listing.status === "active" && !isListingExpired(listing) ? (
        <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
          <p className="font-bold">What the buyer pays</p>
        {meets ? (
          <p className="mt-2 flex justify-between">
            <span>Cash face-to-face (no fees)</span>
            <span className="font-bold">{formatMoney(cash.total, listingCurrency)}</span>
          </p>
        ) : null}
        <p className="mt-1 flex justify-between text-neutral-500">
          <span>Item price</span>
          <span>{formatMoney(held.price, listingCurrency)}</span>
        </p>
        <p className="flex justify-between text-neutral-500">
          <span>
            Service fee{" "}
            {serviceFeeLabel(listing.price, listingCurrency, { serviceFeeWaived: false })}
          </span>
          <span>{formatMoney(held.serviceFee, listingCurrency)}</span>
        </p>
        <p className="mt-1 flex justify-between font-bold">
          <span>Pay through the app {ships ? "(held, before shipping)" : "(held)"}</span>
          <span>{formatMoney(held.total, listingCurrency)}</span>
        </p>
        <p className="mt-1 text-neutral-500">
          The seller keeps the full {formatMoney(listing.price, listingCurrency)}. Held money
          releases after the buyer confirms the item, or automatically 48 hours after
          delivery. If the buyer is in their free
          days, the service fee is waived at checkout and the held total is lower.
        </p>
        </div>
      ) : null}

      {listing.listing_type === "swap" ? (
        <SwapPanel listing={listing} user={user} isOwner={isOwner} hiddenByState={hiddenByState} />
      ) : null}

      {!isOwner && isListingExpired(listing) ? (
        <p className="rounded-xl bg-neutral-100 p-3 text-center text-sm text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
          This listing has expired and is no longer for sale.
        </p>
      ) : null}

      {/* Buyer actions */}
      {!isOwner && listing.status === "active" && !isListingExpired(listing) ? (
        <div className="space-y-2">
          {error ? (
            <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
              {error}
            </p>
          ) : null}
          {/* Morning deep check 2026-12-01 (m14): a signed-out tap
              on Chat or Save shows this, with a way to sign in. */}
          {signinNote ? (
            <p className="rounded-xl bg-brown-soft px-3 py-2 text-sm text-brown-dark">
              {signinNote}{" "}
              <Link to="/signin" className="font-semibold underline">
                Sign in
              </Link>
            </p>
          ) : null}
          <PrimaryButton
            onClick={buyItem}
            disabled={hiddenByState}
            className="w-full py-3 text-base"
          >
            Buy — Reserve this item
          </PrimaryButton>
          <div className="flex gap-2">
            <GhostButton onClick={chatSeller} disabled={chatting || hiddenByState} className="flex-1 py-2.5">
              {chatting ? "Opening chat…" : "Chat Seller"}
            </GhostButton>
            <GhostButton onClick={bargainSeller} disabled={chatting || hiddenByState} className="flex-1 py-2.5">
              {chatting ? "Opening chat…" : "Bargain price"}
            </GhostButton>
          </div>
          <button
            onClick={toggleWatch}
            disabled={savingWatch}
            className="min-h-11 w-full rounded-full border border-neutral-300 px-4 py-2.5 text-sm font-semibold dark:border-neutral-700"
          >
            {saved ? "★ Saved to watchlist" : "☆ Save to watchlist"}
          </button>
          <ShareButton listing={listing} tier={sellerVerified === true ? trustTier(sellerSales || 0) : null} />
          {hiddenByState ? (
            <p className="rounded-xl bg-neutral-100 px-3 py-2 text-center text-sm text-neutral-600 dark:bg-neutral-900">
              This item is only for buyers in {listing.state}.
            </p>
          ) : (
            <p className="text-center text-xs text-neutral-500">
              {/* Morning deep check 2026-12-01 (m14): the old copy
                  said "make an offer" here, but there is no offer
                  form on this page — offers are made inside the
                  chat, once it opens. */}
              Chat to ask questions — you can make an offer once the chat opens. Tap Bargain price to
              agree a final price in the chat: the seller confirms it before it locks, then checkout
              adds the fees on top. Buying puts the money on hold until you confirm the item.
            </p>
          )}
        </div>
      ) : null}

      {/* Owner actions */}
      {isOwner ? (
        <div className="space-y-3">
          <ShareButton listing={listing} tier={sellerVerified === true ? trustTier(sellerSales || 0) : null} />
          {saveCount != null ? (
            <p className="rounded-xl bg-neutral-100 p-3 text-sm dark:bg-neutral-900">
              🔖 {saveCount} {saveCount === 1 ? "person" : "people"} saved this item.
              {saveCount >= 8 && saveCount <= 15 ? " Hint: reduce price a bit (5–10%) — savers get a price-drop alert." : ""}
            </p>
          ) : null}
          {notice ? (
            <p className="rounded-xl bg-brown-soft px-3 py-2 text-sm text-brown-dark">{notice}</p>
          ) : null}
          {error ? (
            <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p>
          ) : null}
          {editing ? (
            <ListingEditForm key={listing.id}
              listing={listing}
              onCancel={() => setEditing(false)}
              onSave={async (patch) => {
                if (ownerRef.current) throw new Error("Another listing action is still running — wait a moment.");
                ownerRef.current = true; setOwnerBusy(true);
                try {
                const oldPrice = listing.price;
                const updated = await withTimeout(updateListing(id, patch)); // 2026-12-29: 15s ceiling
                setListing(updated);
                if (updated && updated.price < oldPrice) notifyPriceDrop(updated, oldPrice);
                // Morning deep check 2026-12-03: an edit that
                // shrinks the photo list left the old photo index
                // standing, so the main image read
                // photos[photo] past the end and broke. Back to
                // the first photo, like the load effect does.
                setPhoto(0);
                setEditing(false);
                setNotice("Your listing was updated.");
                } catch (err) {
                  // On timeout the edit may still have saved.
                  throw /timed out/i.test(err?.message || "")
                    ? new Error("That timed out — your edit may still have saved. Reload this listing and check before saving again.")
                    : err;
                } finally { ownerRef.current = false; setOwnerBusy(false); }
              }}
            />
          ) : (
            <div className="flex flex-wrap gap-2">
              <GhostButton disabled={ownerBusy}
                onClick={() => {
                  // Night deep check 2026-12-07: opening Edit
                  // disarms the delete confirm — the armed "Tap
                  // again" must not survive into the edit form.
                  if (confirmDeleteTimerRef.current) {
                    clearTimeout(confirmDeleteTimerRef.current);
                    confirmDeleteTimerRef.current = null;
                  }
                  setConfirmDelete(false);
                  setEditing(true);
                }}
              >
                Edit
              </GhostButton>
              <GhostButton onClick={doDuplicate} disabled={duplicating || ownerBusy}>
                {duplicating ? "Duplicating…" : "Duplicate"}
              </GhostButton>
              {/* Night deep check 2026-12-02: "Mark sold" on an
                  active listing was a dead button — the DB trigger
                  (milestone-29.sql) refuses active→sold ("An active
                  listing can only be reserved"), so the tap always
                  failed. Reserved→sold IS trigger-allowed, so the
                  button lives on reserved listings instead. */}
              {listing.status === "active" ? (
                <GhostButton disabled={statusBusy || ownerBusy} onClick={() => setStatus("reserved")}>Mark reserved</GhostButton>
              ) : listing.status === "reserved" ? (
                <>
                  <GhostButton disabled={statusBusy || ownerBusy} onClick={() => setStatus("sold")}>Mark sold</GhostButton>
                  <GhostButton disabled={statusBusy || ownerBusy} onClick={doReactivate}>Back to active</GhostButton>
                </>
              ) : listing.status === "sold" ? null : (
                // Morning deep check 2026-12-04: "sold" is terminal
                // (the M29 trigger refuses any status change on a
                // sold listing) — no "Back to active" on sold
                // listings; the tap used to fail with a raw error.
                // reactivateListing also refuses sold plainly.
                <GhostButton disabled={statusBusy || ownerBusy} onClick={doReactivate}>Back to active</GhostButton>
              )}
              <GhostButton disabled={statusBusy || ownerBusy} onClick={doDelete}>
                {confirmDelete ? "Tap again to confirm delete" : "Delete"}
              </GhostButton>
            </div>
          )}

          {/* Boost — only on a live listing: purchase_boost()
              refuses any non-active listing server-side, so showing
              the section on a reserved/sold one only led to a
              failed tap. */}
          {listing.status === "active" && listing.expires_at ? (
          <div className="rounded-2xl border border-brown bg-brown-soft p-4 text-sm text-brown-dark">
            <p className="font-bold">
              {isListingExpired(listing)
                ? "This listing has expired"
                : `Listing timer: ${expiryCountdown(listing)}`}
            </p>
            <p className="mt-1">
              Expires {new Date(listing.expires_at).toLocaleString("en-NG", { day: "numeric", month: "short", year: "numeric", hour: "numeric", minute: "2-digit" })}.
              {isListingExpired(listing)
                ? " Renew free now to show it again before buyers miss it, or get a plan to keep it live longer."
                : " Renew free in the last 7 days so it never disappears, or get a plan to keep it live longer with boosts included."}
            </p>
            <div className="mt-3 flex flex-wrap gap-2">
              {(isListingExpired(listing) || (listingDaysLeft(listing) !== null && listingDaysLeft(listing) <= 7)) ? (
                <PrimaryButton onClick={() => doLife("renew")} disabled={lifeBusy || ownerBusy}>
                  {lifeBusy ? "Renewing…" : "Renew free · 30 days"}
                </PrimaryButton>
              ) : null}
              <Link to="/plans"><GhostButton>Plans &amp; Boost</GhostButton></Link>
            </div>
          </div>
          ) : null}

          {listing.status === "active" && listing.listing_type !== "swap" && !isListingExpired(listing) && (
          <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            <p className="font-bold">Boost this listing — ₦500 · 7 days</p>
            {boosted ? (
              <p className="mt-1 text-neutral-500">
                Boosted until{" "}
                {new Date(listing.boosted_until).toLocaleString("en-NG", {
                  day: "numeric",
                  month: "short",
                  hour: "numeric",
                  minute: "2-digit",
                })}
                . Boosted listings show first with a “Boosted” label.
              </p>
            ) : (
              <p className="mt-1 text-neutral-500">
                Boosted listings show first with a “Boosted” label.
              </p>
            )}
            {showBoost ? (
              <div className="mt-3 space-y-2">
                {BOOST_TIERS.map((t) => (
                  <button
                    key={t.amount}
                    onClick={() => doBoost(t.amount)}
                    disabled={boosting || ownerBusy}
                    className="flex w-full items-center justify-between rounded-xl border border-brown bg-brown-soft px-4 py-3 font-semibold text-brown-dark disabled:opacity-50"
                  >
                    <span>{t.label}</span>
                    <span>{boosting ? "Boosting…" : "Boost"}</span>
                  </button>
                ))}
                <p className="text-xs text-neutral-500">
                  Pay ₦500 into the PulseMarket account — the team confirms
                  it arrived, then your 7-day boost starts.
                </p>
                <button onClick={() => setShowBoost(false)} className="text-sm text-neutral-500 underline">
                  Cancel
                </button>
              </div>
            ) : boosted ? (
              // Night deep check 2026-12-03: "Extend boost" was a dead
              // button — purchase_boost() refuses while a boost is
              // live, so the tap always failed. Offer nothing while
              // boosted; the "Boosted until" line above already says
              // when it ends. A real extension is a product decision
              // for Richard, not a bug fix.
              <p className="mt-3 text-sm text-neutral-500">
                Your boost is live — buy a new boost once it ends.
              </p>
            ) : (
              <div className="mt-3 flex flex-wrap gap-2">
                {boostChecking ? (
                  <PrimaryButton disabled>Checking boosts…</PrimaryButton>
                ) : welcomeBoost === "available" ? (
                  <PrimaryButton onClick={() => doLife("welcome-boost")} disabled={lifeBusy || ownerBusy}>
                    Use free welcome boost · 7 days
                  </PrimaryButton>
                ) : boostReadFailed ? (
                  <PrimaryButton disabled>Boost check failed — reload</PrimaryButton>
                ) : planBoostsLeft(myPlan) > 0 ? (
                  <PrimaryButton onClick={() => doLife("plan-boost")} disabled={lifeBusy || ownerBusy}>
                    Use plan boost · {planBoostsLeft(myPlan)} left
                  </PrimaryButton>
                ) : (
                  <PrimaryButton onClick={() => setShowBoost(true)} disabled={ownerBusy}>
                    Boost ₦500 · 7 days
                  </PrimaryButton>
                )}
              </div>
            )}
          </div>
          )}
        </div>
      ) : null}

      <PriceTruthMeter listing={listing} />
      {isOwner ? <ShopPoster listing={listing} /> : null}
      <ListingComments listing={listing} user={user} />
    </div>
  );
}
