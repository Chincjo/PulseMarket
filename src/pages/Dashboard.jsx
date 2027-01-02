// Dashboard — the seller's own real listings (Milestone 4) with
// edit / duplicate / mark sold / mark reserved / delete.
import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";
import { BoostedBadge } from "../components/ListingCard";
import ListingEditForm from "../components/ListingEditForm";
import { fetchMyOrdersChecked } from "../lib/orders";
import {
  boostListing,
  deleteListing,
  duplicateListing,
  fetchMyListingsChecked,
  fetchOpenOrderCount,
  isBoosted,
  reactivateListing,
  updateListing,
} from "../lib/listings";
import { useAuth } from "../lib/auth";
import { fetchSaveCounts, notifyPriceDrop } from "../lib/ideas";
import { SellerRadar } from "../components/RioUpgrades";
import {
  currentPlan, expiryCountdown, fetchMyPlans, isListingExpired, listingDaysLeft, planBoostsLeft,
  cancelOwnBoostRequest, fetchMyPendingBoostListingIds, redeemPlanBoost, renewListing,
} from "../lib/plans";
import { fetchWelcomeBonus, redeemWelcomeBoost } from "../lib/signup";

// (M56) L3: the actions below used to await with no ceiling — a
// hung connection left the button on its busy label for ever (same
// hang the 15s load timer above already guards for reload). Same
// 15s ceiling as the other pages; the timer is cleared once the
// call settles, and the action's own catch shows the plain timeout
// message.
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

export default function Dashboard() {
  const { user } = useAuth();
  const [listings, setListings] = useState([]);
  const [saveCounts, setSaveCounts] = useState({});
  const [loading, setLoading] = useState(true);
  const [hasMoreListings, setHasMoreListings] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  // My orders (buyer + seller): a buyer who closed the app after
  // checkout used to have no way back to the order from here — the
  // Dashboard was listings-only, and the Evidence Locker's "My
  // orders" button pointed at this page.
  const [orders, setOrders] = useState([]);
  const [hasMoreOrders, setHasMoreOrders] = useState(false);
  const [loadingMoreOrders, setLoadingMoreOrders] = useState(false);
  const [editingId, setEditingId] = useState(null);
  const [error, setError] = useState("");
  // A failed reload must never overwrite an action's own outcome:
  // reload() runs fire-and-forget after every action, so a slow
  // connection used to paint "Could not load your listings" over a
  // listing that had just been marked sold. Reload failures get
  // their own banner instead.
  const [loadError, setLoadError] = useState("");
  const [busyId, setBusyId] = useState(null);
  // (M56) L4: whether the ORDERS list failed to load — the empty
  // state below must not say "No orders yet" when the read failed.
  const [ordersFailed, setOrdersFailed] = useState(false);
  // Plans & boost (Richard, 2026-12-13): active plan + included
  // boosts left, for the per-item Renew / Boost buttons.
  const [myPlan, setMyPlan] = useState(null);
  const [welcomeBoost, setWelcomeBoost] = useState("");
  const [boostReadFailed, setBoostReadFailed] = useState(false);
  const [pendingBoostIds, setPendingBoostIds] = useState([]);
  // Fix 7 (Richard design 2): Buying / Selling rows filter the
  // orders list below and scroll to it. "all" = everything.
  const [orderFilter, setOrderFilter] = useState("all");
  const ordersRef = useRef(null);
  const [planNotice, setPlanNotice] = useState("");
  // busyId is per-render state: two fast taps on different listings
  // both read the old null and both proceed, and the first action's
  // finally clears the second one's busy state. The ref below is
  // checked and set synchronously, so the second tap is refused.
  const busyRef = useRef(null);
  // reload() is called from handlers as well as the effect, so it
  // guards against setting state after unmount itself.
  const mounted = useRef(true);
  const reloadGenRef = useRef(0); // night 2026-12-28
  const userIdRef = useRef(user?.id); userIdRef.current = user?.id; // live uid for load-more stale guard
  // 2027-01-02: account switch must clear the previous account's
  // listings/orders/plan at once — a failed reload keeps what is on
  // screen, so without this the old account's data stayed visible.
  const [dashUid, setDashUid] = useState(user?.id || null);
  if (dashUid !== (user?.id || null)) {
    setDashUid(user?.id || null);
    setListings([]); setSaveCounts({}); setLoading(true);
    setHasMoreListings(false); setLoadingMore(false);
    setOrders([]); setHasMoreOrders(false); setLoadingMoreOrders(false);
    setEditingId(null); setError(""); setLoadError(""); setBusyId(null);
    setOrdersFailed(false); setMyPlan(null); setWelcomeBoost("");
    setBoostReadFailed(false); setPendingBoostIds([]);
    setOrderFilter("all"); setPlanNotice("");
  }
  useEffect(() => { // ref half of the account-switch reset above
    busyRef.current = null;
    reloadGenRef.current++; // late reloads from the old account land nowhere
  }, [user?.id]);

  async function reload() {
    // A signed-out visitor used to stare at "Loading your orders…"
    // for ever: the early return left `loading` true, and the effect
    // never re-ran once auth had settled on no user.
    if (!user) {
      reloadGenRef.current++;
      if (mounted.current) { setListings([]); setOrders([]); setMyPlan(null); setWelcomeBoost(""); setPendingBoostIds([]); setSaveCounts({}); setLoading(false); }
      return;
    }
    const gen = ++reloadGenRef.current;
    // Morning deep check 2026-12-04: ~15s ceiling (ChatThread's
    // pattern) — a hung fetch used to sit on "Loading your orders…"
    // for ever with no retry. The timer frees loading and shows the
    // loadError banner; a late fetch still heals the page.
    const loadTimer = setTimeout(() => {
      if (mounted.current && gen === reloadGenRef.current) {
        setLoadError("Could not load your listings and orders. Check your connection and try again.");
        setLoading(false);
      }
    }, 15000);
    try {
      // Night deep check 2026-12-01: the checked fetchers tell a
      // failed read apart from "no listings / no orders" — the plain
      // ones return [] on error, so a failed reload wiped both lists
      // to their empty states and the catch below never fired. Each
      // list settles on its own: a failed list keeps what was already
      // on screen, and the loadError banner says so.
      // Deep check 2026-12-21: race the fetchers themselves — the
      // banner timer alone left reload()'s promise pending forever
      // on a hung fetch, and every action awaits reload() before
      // clearing its busy lock.
      const [listingsRes, ordersRes, plansRes, bonusRes, pendingBoostRes] = await Promise.race([
        Promise.all([
        fetchMyListingsChecked(user.id),
        fetchMyOrdersChecked(user.id),
        fetchMyPlans(user.id).then((r) => ({ rows: r.rows || [], failed: Boolean(r.error && !r.notOn) }), () => ({ rows: [], failed: true })),
        fetchWelcomeBonus().then((r) => ({ ...r, failed: r.status === "error" }), () => ({ status: "", failed: true })),
        fetchMyPendingBoostListingIds(user.id).catch(() => ({ ids: [], failed: true })),
        ]),
        new Promise((resolve) => setTimeout(() => resolve([
          { rows: [], failed: true }, { rows: [], failed: true },
          { rows: [], failed: true }, { status: "", failed: true },
          { ids: [], failed: true },
        ]), 15000)),
      ]);
      if (mounted.current && gen === reloadGenRef.current) {
        setMyPlan(currentPlan(plansRes.rows));
        setWelcomeBoost(bonusRes.status || "");
        // 2026-12-19: failed plan/bonus read must not flip a free
        // boost into a paid one.
        setBoostReadFailed(Boolean(plansRes.failed || bonusRes.failed));
        setPendingBoostIds(pendingBoostRes?.failed ? [] : pendingBoostRes?.ids || []);
      }
      if (mounted.current && gen === reloadGenRef.current) {
        if (listingsRes.failed || ordersRes.failed) {
          setLoadError("Could not load your listings and orders. Check your connection and try again.");
        } else {
          setLoadError("");
        }
        if (!listingsRes.failed) {
          setListings(listingsRes.rows);
          fetchSaveCounts(listingsRes.rows.map((l) => l.id)).then((c) => { if (gen === reloadGenRef.current) setSaveCounts(c); }).catch(() => {});
          setHasMoreListings(listingsRes.rows.hasMore === true);
        }
        if (!ordersRes.failed) {
          setOrders(ordersRes.rows || []);
          setHasMoreOrders(ordersRes.rows?.hasMore === true);
        }
        // (M56) L4: remember the orders failure separately, so the
        // empty state below can tell "could not load" apart from
        // "no orders yet" (loadError covers both lists at once).
        setOrdersFailed(ordersRes.failed === true);
      }
    } catch (err) {
      if (mounted.current && gen === reloadGenRef.current) setLoadError(err?.message || "Could not load your listings. Try again.");
    } finally {
      clearTimeout(loadTimer);
      if (mounted.current && gen === reloadGenRef.current) setLoading(false);
    }
  }

  async function loadMoreOrders() {
    if (!user || loadingMoreOrders || !hasMoreOrders || orders.length === 0) return;
    const uid = user.id; const gen = reloadGenRef.current;
    const stale = () => gen !== reloadGenRef.current || uid !== userIdRef.current;
    setLoadingMoreOrders(true);
    setError("");
    try {
      const last = orders[orders.length - 1];
      // Night deep check 2026-12-01: the checked fetcher tells a
      // failed page apart from "no more orders" — the plain one
      // returns [] on error, which silently ended pagination.
      const res = await withTimeout(fetchMyOrdersChecked(uid, { before: { created_at: last.created_at, id: last.id } }));
      if (mounted.current && !stale()) {
        if (res.failed) {
          setError("Could not load more orders. Check your connection and try again.");
          return;
        }
        const rows = res.rows || [];
        // The cursor is `<=` (see lib/orders.js) — dedupe by id so
        // the overlap row is never shown twice.
        setOrders((prev) => {
          const seen = new Set(prev.map((o) => o.id));
          return [...prev, ...(rows || []).filter((o) => !seen.has(o.id))];
        });
        setHasMoreOrders(rows?.hasMore === true);
      }
    } catch (err) {
      if (mounted.current && !stale()) setError(err?.message || "Could not load more orders. Try again.");
    } finally {
      if (mounted.current && !stale()) setLoadingMoreOrders(false);
    }
  }

  // "Load more" for sellers with more than 200 listings: the list
  // fetch pages by created_at, newest first.
  async function loadMoreListings() {
    if (!user || loadingMore || !hasMoreListings || listings.length === 0) return;
    const uid = user.id; const gen = reloadGenRef.current;
    const stale = () => gen !== reloadGenRef.current || uid !== userIdRef.current;
    setLoadingMore(true);
    setError("");
    try {
      const last = listings[listings.length - 1];
      // Night deep check 2026-12-01: the checked fetcher tells a
      // failed page apart from "no more listings" — the plain one
      // returns [] on error, which silently ended pagination.
      const res = await withTimeout(fetchMyListingsChecked(uid, { before: { created_at: last.created_at, id: last.id } }));
      if (mounted.current && !stale()) {
        if (res.failed) {
          setError("Could not load more listings. Check your connection and try again.");
          return;
        }
        const rows = res.rows || [];
        // The cursor is `<=` (see lib/listings.js) — dedupe by id so
        // the overlap row is never shown twice.
        setListings((prev) => {
          const seen = new Set(prev.map((d) => d.id));
          return [...prev, ...rows.filter((d) => !seen.has(d.id))];
        });
        setHasMoreListings(rows.hasMore === true);
      }
    } catch (err) {
      if (mounted.current && !stale()) setError(err?.message || "Could not load more listings. Try again.");
    } finally {
      if (mounted.current && !stale()) setLoadingMore(false);
    }
  }

  useEffect(() => {
    mounted.current = true;
    reload();
    return () => {
      mounted.current = false;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user]);

  const active = listings.filter((l) => l.status === "active");
  // Night deep check 2026-11-29: the total used to add every
  // currency together and label it ₦. Sum per currency instead.
  const totalValueByCurrency = active.reduce((acc, d) => {
    const cur = d.currency || "NGN";
    acc[cur] = (acc[cur] || 0) + (d.price || 0);
    return acc;
  }, {});
  const totalValueText = Object.entries(totalValueByCurrency)
    .sort(([a], [b]) => (a === "NGN" ? -1 : b === "NGN" ? 1 : a.localeCompare(b)))
    .map(([cur, amt]) => formatMoney(amt, cur))
    .join(" + ");

  async function setStatus(listing, status) {
    // No busy guard before: a double-tap fired two status updates and
    // two reloads for one tap.
    if (busyRef.current) return;
    busyRef.current = listing.id;
    setBusyId(listing.id);
    setError("");
    try {
      // Night deep check 2026-11-27: "Mark sold" / "Mark reserved"
      // used to check nothing — ListingDetail got this guard in
      // Milestone 22 but Dashboard was missed, so a seller with a
      // paid/held order open could mark the listing Sold while the
      // buyer's order and held money were still live. Refuse while
      // any order is open (same count reactivateListing uses); the
      // order flows move the status themselves. The database (M23)
      // refuses it too.
      if (
        (status === "sold" || status === "reserved") &&
        (await withTimeout(fetchOpenOrderCount(listing.id))) > 0
      ) {
        throw new Error("This item has an open order on it — its status moves with the order, not by hand.");
      }
      await withTimeout(updateListing(listing.id, { status }));
      // Night deep check 2026-12-07: reload() used to run
      // un-awaited here (and in reactivate/remove/duplicate
      // below), so the finally cleared the busy guard while the
      // list was still stale — a repeat tap on Duplicate in that
      // window created a second identical copy, and a repeat
      // Mark-reserved re-fired against the stale row. Wait for
      // the fresh list before freeing the button. reload() never
      // throws (it catches its own failures), so awaiting it is
      // safe.
      await reload();
    } catch (err) {
      setError(err?.message || "Could not update the listing. Try again.");
    } finally {
      busyRef.current = null;
      setBusyId(null);
    }
  }

  async function reactivate(listing) {
    // "Back to active" on a reserved listing with an open order
    // used to flip it live mid-order (see reactivateListing).
    if (busyRef.current) return;
    busyRef.current = listing.id;
    setBusyId(listing.id);
    setError("");
    try {
      await withTimeout(reactivateListing(listing.id));
      await reload();
    } catch (err) {
      setError(err?.message || "Could not update the listing. Try again.");
    } finally {
      busyRef.current = null;
      setBusyId(null);
    }
  }

  async function remove(listing) {
    // Busy check first: asking "are you sure?" and then doing
    // nothing (because another action was already running) is a
    // confusing dead end.
    if (busyRef.current) return;
    // Deleting is permanent — ask first. (The listing detail page
    // already asks with a two-tap confirm; this page had none.)
    if (!window.confirm(`Delete "${listing.title}"? This cannot be undone.`)) return;
    // No busy guard before: a double-click deleted twice, and the
    // second call's "not found" error replaced the success.
    busyRef.current = listing.id;
    setBusyId(listing.id);
    setError("");
    try {
      await withTimeout(deleteListing(listing.id));
      await reload();
    } catch (err) {
      setError(err?.message || "Could not delete the listing. Try again.");
    } finally {
      busyRef.current = null;
      setBusyId(null);
    }
  }

  async function duplicate(listing) {
    if (busyRef.current) return;
    if (!window.confirm(listing.status === "sold" ? "This item is marked sold. Duplicate it only if you have another one to sell — continue?" : "Duplicate this listing only if you have another one of this item — two live copies of one item can sell twice. Continue?")) return;
    busyRef.current = listing.id;
    setError("");
    setBusyId(listing.id);
    const work = duplicateListing(listing);
    let keepLock = false;
    try {
      await withTimeout(work);
      await reload();
    } catch (err) {
      if (/timed out/i.test(err?.message || "")) {
        // Night check 2026-12-26: don't await a hung duplicate —
        // say so now, hold the busy lock until it settles.
        keepLock = true; // outer finally must not clear the held lock
        setError("That took too long — the copy may already exist. Check your listings before duplicating again.");
        work.catch(() => {}).finally(() => { busyRef.current = null; setBusyId(null); reload().catch(() => {}); });
        return;
      } else setError(err?.message || "Could not duplicate the listing. Try again.");
    } finally {
      if (!keepLock) { busyRef.current = null; setBusyId(null); }
    }
  }

  // Renew free (+30 days), boost ₦500 (team confirms payment),
  // or spend an included plan boost. Same busy guard as above.
  async function lifeAction(listing, kind) {
    if (busyRef.current) return;
    // Morning deep check 2026-12-14: spending money/credit needs
    // a confirm — one accidental tap used to do it.
    if (kind === "welcome-boost" && !window.confirm(`Use your FREE welcome boost on "${listing.title}"? It runs 7 days and cannot be undone.`)) return;
    if (kind === "plan-boost" && !window.confirm(`Use one included plan boost on "${listing.title}"? It runs 7 days and cannot be undone.`)) return;
    if (kind === "cancel-boost" && !window.confirm(`Cancel the pending boost request on "${listing.title}"? Only do this if you have NOT paid for it.`)) return;
    if (["boost", "plan-boost", "welcome-boost"].includes(kind) && listingDaysLeft(listing) !== null && listingDaysLeft(listing) < 7
        && !window.confirm(`This listing expires in ${Math.max(0, listingDaysLeft(listing))} day(s), before a 7-day boost ends. Renew it first (free) so no boost days are wasted. Boost anyway?`)) return;
    if (kind === "boost" && !window.confirm(`Boost "${listing.title}" for ₦500 (7 days)? You pay into the PulseMarket account and the team starts it after confirming payment.`)) return;
    busyRef.current = listing.id;
    setBusyId(listing.id);
    setError(""); setPlanNotice("");
    try {
      if (kind === "renew") {
        await withTimeout(renewListing(listing.id));
        setPlanNotice(`"${listing.title}" renewed — live for 30 more days.`);
      } else if (kind === "welcome-boost") {
        await withTimeout(redeemWelcomeBoost(listing.id));
        setPlanNotice(`Free welcome boost live on "${listing.title}" for 7 days.`);
      } else if (kind === "plan-boost") {
        await withTimeout(redeemPlanBoost(listing.id));
        setPlanNotice(`Plan boost live on "${listing.title}" for 7 days.`);
      } else if (kind === "cancel-boost") {
        await withTimeout(cancelOwnBoostRequest(listing.id));
        setPlanNotice(`Pending boost request on "${listing.title}" cancelled.`);
      } else {
        const res = await withTimeout(boostListing(listing.id, 500));
        setPlanNotice(res.boostMessage || "Boost requested.");
      }
      await reload();
    } catch (err) {
      // 2026-12-15: a timeout may still have landed server-side —
      // reload before the button can spend again, and say so.
      if (/timed out|timeout/i.test(err?.message || "")) {
        setError("Network timed out — it may have gone through. Check the listing below before tapping again.");
        await reload().catch(() => {});
      } else setError(err?.message || "Could not do that. Try again.");
    } finally {
      busyRef.current = null;
      setBusyId(null);
    }
  }

  return (
    <div className="space-y-8 pb-24">
      <h1 className="text-2xl font-bold">Dashboard</h1>
      {myPlan ? (
        <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">
          Your {myPlan.plan_months === 12 ? "1 year" : `${myPlan.plan_months} months`} plan is active
          until {new Date(myPlan.expires_at).toLocaleDateString("en-NG", { day: "numeric", month: "short", year: "numeric" })}
          {" "}· {planBoostsLeft(myPlan)} included boost{planBoostsLeft(myPlan) === 1 ? "" : "s"} left.
        </p>
      ) : null}
      {welcomeBoost === "available" ? (
        <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">
          <b>Free welcome boost ready.</b> Tap “Use free boost” on your first listing — 7 days at the top, free.
        </p>
      ) : welcomeBoost === "pending" ? (
        <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">
          Your free welcome boost unlocks after verification approval.
        </p>
      ) : null}
      {planNotice ? (
        <p className="rounded-xl bg-brown-soft p-3 text-sm text-brown-dark">{planNotice}</p>
      ) : null}
      <div className="grid grid-cols-3 gap-3 text-center">
        <div className="rounded-[18px] border border-neutral-200 bg-neutral-50 px-2 py-[18px] dark:border-neutral-800 dark:bg-[#13263F]">
          <p className="text-2xl font-extrabold">{listings.length}</p>
          <p className="mt-1 text-xs text-neutral-500">Listings</p>
        </div>
        <div className="rounded-[18px] border border-neutral-200 bg-neutral-50 px-2 py-[18px] dark:border-neutral-800 dark:bg-[#13263F]">
          <p className="text-2xl font-extrabold">{listings.filter((l) => l.status === "sold").length}</p>
          <p className="mt-1 text-xs text-neutral-500">Sold</p>
        </div>
        <div className="rounded-[18px] border border-brown bg-neutral-50 px-2 py-[18px] dark:bg-[#13263F]">
          <p className="break-words text-2xl font-extrabold text-brown dark:text-[#FFB59F]">{totalValueText || formatMoney(0, "NGN")}</p>
          <p className="mt-1 text-xs text-neutral-500">Active value</p>
        </div>
      </div>
      <SellerRadar listings={listings} orders={orders} saveCounts={saveCounts} userId={user?.id} />
      <Link
        to="/plans"
        className="flex min-h-14 items-center justify-between gap-3 rounded-[18px] border border-brown bg-brown-soft p-[18px] dark:bg-[#13263F]"
      >
        <span>
          <span className="block font-bold">Boost your items</span>
          <span className="mt-0.5 block text-sm text-brown-dark dark:text-[#FFB59F]">From ₦500 · plans available</span>
        </span>
        <span aria-hidden="true" className="text-2xl text-brown dark:text-[#FFB59F]">›</span>
      </Link>
      {/* Morning deep check 2026-12-01 (m37): the tiles above count
          only the loaded page, while the list below says "Showing
          the first N listings" — without this note the tiles read as
          full totals. */}
      {hasMoreListings && (
        <p className="text-xs text-neutral-500">
          Totals above cover the {listings.length} listings shown — load more below for the rest.
        </p>
      )}

      <div>
        <h2 className="px-1 text-xs font-semibold uppercase tracking-wide text-neutral-500">My orders</h2>
        <div className="mt-2 overflow-hidden rounded-[18px] border border-neutral-200 bg-neutral-50 dark:border-neutral-800 dark:bg-[#13263F]">
          {[
            ["buying", "🧾 Buying", orders.filter((o) => o.buyer_id === user?.id).length],
            ["selling", "📦 Selling", orders.filter((o) => o.buyer_id !== user?.id).length],
          ].map(([key, label, count], i) => (
            <button
              key={key}
              type="button"
              onClick={() => {
                setOrderFilter(orderFilter === key ? "all" : key);
                ordersRef.current?.scrollIntoView({ behavior: "smooth", block: "start" });
              }}
              className={`flex min-h-14 w-full items-center justify-between px-[18px] text-left text-[15px] ${i ? "border-t border-neutral-200 dark:border-neutral-800" : ""} ${orderFilter === key ? "font-bold text-brown dark:text-[#FFB59F]" : ""}`}
            >
              <span>{label}</span>
              <span className="text-neutral-500">{count} ›</span>
            </button>
          ))}
        </div>
        {orderFilter !== "all" ? (
          <p className="mt-2 px-1 text-xs text-neutral-500">
            Showing {orderFilter} orders only.{" "}
            <button type="button" className="font-semibold text-brown underline" onClick={() => setOrderFilter("all")}>
              Show all
            </button>
          </p>
        ) : null}
      </div>
      <div ref={ordersRef} className="scroll-mt-24">
      {loading ? (
        <p className="text-sm text-neutral-500">Loading your orders…</p>
      ) : orders.length === 0 ? (
        <p className="text-sm text-neutral-500">
          {ordersFailed
            ? "Could not load your orders — check your connection and try again."
            : "No orders yet — items you buy or sell will show up here, so you can always find them again after checkout."}
        </p>
      ) : (
        <div className="space-y-3">
          {orders.filter((o) => orderFilter === "all" || (orderFilter === "buying") === (o.buyer_id === user?.id)).map((o) => (
            <Link
              key={o.id}
              to={`/order/${o.id}`}
              className="flex min-h-14 items-center gap-3 rounded-[18px] border border-neutral-200 bg-neutral-50 p-[18px] dark:border-neutral-800 dark:bg-[#13263F]"
            >
              <div className="flex-1">
                <p className="text-sm font-semibold">
                  Order {o.code} · {o.buyer_id === user?.id ? "You bought" : "You sold"}
                </p>
                <p className="text-sm text-neutral-500">
                  {formatMoney(o.total, o.currency)} · <span className="capitalize">{o.status}</span>
                  {o.payment_method === "cash" ? " · Cash" : " · Held"}
                </p>
              </div>
              <span className="text-sm font-semibold text-brown">Open →</span>
            </Link>
          ))}
          {orders.filter((o) => orderFilter === "all" || (orderFilter === "buying") === (o.buyer_id === user?.id)).length === 0 ? (
            <p className="text-sm text-neutral-500">No {orderFilter} orders yet.</p>
          ) : null}
          {hasMoreOrders ? (
            <div className="pt-1 text-center">
              <p className="text-xs text-neutral-500">Showing the first {orders.length} orders.</p>
              <GhostButton onClick={loadMoreOrders} disabled={loadingMoreOrders}>
                {loadingMoreOrders ? "Loading…" : "Load more"}
              </GhostButton>
            </div>
          ) : null}
        </div>
      )}
      </div>

      <h2 className="px-1 text-xs font-semibold uppercase tracking-wide text-neutral-500">My listings</h2>
      {error ? (
        <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
          {error}
        </p>
      ) : null}
      {loadError ? (
        <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
          {loadError}{" "}
          <button type="button" className="font-semibold underline" onClick={() => reload()}>
            Try again
          </button>
        </p>
      ) : null}
      {loading ? (
        <p className="text-sm text-neutral-500">Loading your listings…</p>
      ) : listings.length === 0 ? (
        <EmptyState
          title="You have no listings yet"
          body="Post your first item — it takes less than a minute."
          action={
            <Link to="/sell">
              <PrimaryButton>Sell an item</PrimaryButton>
            </Link>
          }
        />
      ) : (
        <div className="space-y-3">
          {listings.map((d) => (
            <div key={d.id}>
              <div className="flex items-center gap-3 rounded-[18px] border border-neutral-200 bg-neutral-50 p-[18px] dark:border-neutral-800 dark:bg-[#13263F]">
                <Link to={`/listing/${d.id}`} className="shrink-0">
                  {d.photos?.[0] ? (
                    <img src={d.photos[0]} alt={d.title} className="h-14 w-14 rounded-xl object-cover" />
                  ) : (
                    <div className="flex h-14 w-14 items-center justify-center rounded-xl bg-neutral-100 text-xs text-neutral-400 dark:bg-neutral-900">No photo</div>
                  )}
                </Link>
                <div className="flex-1">
                  <Link to={`/listing/${d.id}`} className="text-sm font-semibold underline-offset-2 hover:underline">
                    {d.title}
                  </Link>
                  <p className="text-sm text-neutral-500">{formatMoney(d.price, d.currency)} · {d.condition} · {d.state}</p>
                  <div className="mt-1 flex flex-wrap items-center gap-2">
                    <span className="text-xs font-semibold text-neutral-500">
                      {d.status === "active"
                        ? isListingExpired(d)
                          ? "Expired — renew to show it again"
                          : expiryCountdown(d)
                            ? `Live · ${expiryCountdown(d)} · expires ${new Date(d.expires_at).toLocaleDateString("en-NG", { day: "numeric", month: "short" })}`
                            : "Live"
                        : d.status === "reserved" ? "Reserved" : "Sold"}
                    </span>
                    {isBoosted(d) ? <BoostedBadge /> : null}
                    {saveCounts[d.id] != null ? <span className="text-xs font-semibold text-neutral-500">🔖 {saveCounts[d.id]} saved</span> : null}
                    {saveCounts[d.id] >= 8 && saveCounts[d.id] <= 15 ? (
                      <button type="button" onClick={() => setEditingId(d.id)} className="text-xs font-bold text-brown-dark underline dark:text-brown-soft">
                        Hint: {saveCounts[d.id]} people saved this — reduce price 5–10% to sell faster
                      </button>
                    ) : null}
                  </div>
                </div>
              </div>
              {/* Morning deep check 2026-12-01 (m38): every action
                  button is disabled while any action is running —
                  before, only the busy listing's buttons were
                  disabled, so tapping another listing's button mid-
                  action silently did nothing. */}
              <div className="mt-2 flex flex-wrap gap-2 pl-1">
                <GhostButton onClick={() => setEditingId(editingId === d.id ? null : d.id)} disabled={busyId !== null}>
                  {editingId === d.id ? "Close edit" : "Edit"}
                </GhostButton>
                {(saveCounts[d.id] || 0) > 0 ? (
                  <GhostButton onClick={() => setEditingId(d.id)} disabled={busyId !== null}>
                    Offer watchers — drop price
                  </GhostButton>
                ) : null}
                <GhostButton onClick={() => duplicate(d)} disabled={busyId !== null}>
                  {busyId === d.id ? "Duplicating…" : "Duplicate"}
                </GhostButton>
                {/* Night deep check 2026-12-02: "Mark sold" on an
                    active listing was a dead button — the DB trigger
                    (milestone-29.sql) refuses active→sold ("An active
                    listing can only be reserved"), so the tap always
                    failed. Reserved→sold IS trigger-allowed, so the
                    button lives on reserved listings instead. */}
                {d.status === "active" ? (
                  <GhostButton disabled={busyId !== null} onClick={() => setStatus(d, "reserved")}>Mark reserved</GhostButton>
                ) : d.status === "reserved" ? (
                  <>
                    <GhostButton disabled={busyId !== null} onClick={() => setStatus(d, "sold")}>Mark sold</GhostButton>
                    <GhostButton disabled={busyId !== null} onClick={() => reactivate(d)}>Back to active</GhostButton>
                  </>
                ) : /* Night deep check 2026-12-04: sold is terminal
                        — "Back to active" used to render here too
                        (ListingDetail lost it in the morning;
                        Dashboard was missed) and the tap could only
                        fail with plain words. */
                null}
                {d.status === "active" && (isListingExpired(d) || (listingDaysLeft(d) !== null && listingDaysLeft(d) <= 7)) ? (
                  <GhostButton disabled={busyId !== null} onClick={() => lifeAction(d, "renew")}>
                    {busyId === d.id ? "Renewing…" : "Renew free · 30 days"}
                  </GhostButton>
                ) : null}
                {d.status === "active" && d.listing_type !== "swap" && !isListingExpired(d) && !isBoosted(d) ? (
                  welcomeBoost === "available" ? (
                    <GhostButton disabled={busyId !== null} onClick={() => lifeAction(d, "welcome-boost")}>
                      Use free boost · 7 days
                    </GhostButton>
                  ) : boostReadFailed ? (
                    <GhostButton disabled>Boost check failed — reload</GhostButton>
                  ) : planBoostsLeft(myPlan) > 0 ? (
                    <GhostButton disabled={busyId !== null} onClick={() => lifeAction(d, "plan-boost")}>
                      Use plan boost · 7 days
                    </GhostButton>
                  ) : (
                    <GhostButton disabled={busyId !== null} onClick={() => lifeAction(d, "boost")}>
                      Boost ₦500 · 7 days
                    </GhostButton>
                  )
                ) : null}
                {d.status === "active" && d.listing_type !== "swap" && !isBoosted(d) && pendingBoostIds.includes(d.id) ? (
                  <GhostButton disabled={busyId !== null} onClick={() => lifeAction(d, "cancel-boost")}>Cancel pending boost</GhostButton>
                ) : null}
                <GhostButton disabled={busyId !== null} onClick={() => remove(d)}>Delete</GhostButton>
              </div>
              {editingId === d.id ? (
                <div className="mt-2">
                  <ListingEditForm key={d.id}
                    listing={d}
                    onCancel={() => setEditingId(null)}
                    onSave={async (patch) => {
                      // Morning 2026-12-28: edit-save takes the same
                      // busy lock as duplicate/delete and waits for
                      // the fresh list before unlocking.
                      if (busyRef.current) throw new Error("Another listing action is still running — wait a moment.");
                      busyRef.current = d.id; setBusyId(d.id);
                      try {
                        const updated = await withTimeout(updateListing(d.id, patch));
                        if (updated && updated.price < d.price) notifyPriceDrop(updated, d.price);
                        setEditingId(null);
                        await reload();
                      } finally { busyRef.current = null; setBusyId(null); }
                    }}
                  />
                </div>
              ) : null}
            </div>
          ))}
          {hasMoreListings ? (
            <div className="pt-1 text-center">
              <p className="text-xs text-neutral-500">Showing the first {listings.length} listings.</p>
              <GhostButton onClick={loadMoreListings} disabled={loadingMore}>
                {loadingMore ? "Loading…" : "Load more"}
              </GhostButton>
            </div>
          ) : null}
        </div>
      )}
    </div>
  );
}
