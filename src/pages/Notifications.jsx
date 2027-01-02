// Milestone 10 — Notifications page (route /notifications, added by
// the coordinator). Stored notifications (newest first, unread bold
// with a brown dot, tap to mark read + follow the link) plus a
// derived "Needs your attention" section computed at render from the
// user's own orders and listings — no stored rows needed for it:
//   - delivered orders: the 48h auto-release countdown ("Money
//     releases in Xh unless you confirm or dispute"), with reminder
//     copy that changes as the deadline approaches (12h / 24h / 47h
//     elapsed);
//   - open returns: always shown — return and dispute notices
//     always land (the Settings dispute toggle is disabled,
//     "always on"), so no device copy of the settings may hide
//     them;
//   - listings whose boost ends within 24h: "Boost ending soon".
//     There is no settings toggle for boosts, so this always shows.
//   - the checkpoints and ratings toggles have no derived section on
//     this page (checkpoints arrive as stored rows; ratings arrive as
//     stored rows when ratings exist). The toggles still gate
//     CREATION of those rows — see src/lib/notifications.js.
// Support: pulsemarketsupport@gmail.com.
import { useCallback, useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { useAuth } from "../lib/auth";
import { fetchAttentionOrdersChecked } from "../lib/orders";
import { fetchMyListingsChecked } from "../lib/listings";
import { formatMoney } from "../lib/fees";
import { OWNER_EMAIL } from "../lib/payments";
import { autoReleaseDue } from "../lib/autoRelease";
import {
  KIND_LABELS,
  fetchNotificationsChecked,
  markAllRead,
  markRead,
} from "../lib/notifications";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";

const BOOST_WARNING_HOURS = 24;

// Dashboard's 15s ceiling pattern (2026-12-27): mark-all / load-more
// used to hang on their busy labels forever on a dead connection.
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Network timed out — check your connection and try again.")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function timeAgo(iso) {
  if (!iso) return "";
  const seconds = Math.max(
    0,
    Math.floor((Date.now() - new Date(iso).getTime()) / 1000)
  );
  if (seconds < 60) return "just now";
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h ago`;
  const days = Math.floor(hours / 24);
  if (days < 7) return `${days}d ago`;
  return new Date(iso).toLocaleDateString("en-NG");
}

function hoursLabel(hours) {
  if (hours == null) return "";
  if (hours <= 0) return "less than an hour";
  if (hours === 1) return "1 hour";
  return `${hours} hours`;
}

// Reminder copy for a delivered order, by how much of the 48h has
// already passed. The buyer can still confirm the release or open a
// return before the deadline; the seller watches the money arrive.
function releaseReminder(order, hoursLeft) {
  const baseAt = Math.max(order.delivered_at?new Date(order.delivered_at).getTime()||0:0, order.return_rejected_at?new Date(order.return_rejected_at).getTime()||0:0);
  if (!baseAt) return "Delivery was confirmed — the 48-hour auto-release countdown starts from the delivery time.";
  const elapsedHours = Math.max(
    0,
    Math.floor((Date.now() - baseAt) / (60 * 60 * 1000))
  );
  if (elapsedHours >= 48) {
    return "The 48 hours are up — the money is due to release. If it has not moved, contact the PulseMarket team.";
  }
  if (elapsedHours >= 47) {
    return "Almost there — the money releases within the hour unless you confirm, open a return, or open a dispute first.";
  }
  if (elapsedHours >= 24) {
    return `More than a day has passed since delivery. Less than a day left — ${hoursLabel(hoursLeft)} until the money releases automatically.`;
  }
  if (elapsedHours >= 12) {
    return `12 hours have passed since delivery. ${hoursLabel(hoursLeft)} left — confirm the release or open a return before the time runs out.`;
  }
  return `Delivered ${elapsedHours === 0 ? "just now" : `${elapsedHours}h ago`}. You have the full 48 hours to check the item — confirm the release or open a return before then.`;
}

export default function Notifications() {
  const { user } = useAuth();
  const navigate = useNavigate();
  const [items, setItems] = useState([]);
  const [itemsHasMore, setItemsHasMore] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [orders, setOrders] = useState([]);
  const [listings, setListings] = useState([]);
  const [loading, setLoading] = useState(true);
  // Night deep check 2026-12-04: ~15s ceiling (Tracking's pattern)
  // — a hung fetch used to sit on "Loading notifications…" for
  // ever. Armed only for the first load and the retry tap. load()
  // clears the timer when it settles; a late fetch still heals
  // the page (load() clears the error once the lists land).
  const loadTimerRef = useRef(null);
  const loadGenRef = useRef(0); // 2027-01-02: late loads must not land on a switched account
  function armLoadTimer(gen = loadGenRef.current) {
    if (loadTimerRef.current) clearTimeout(loadTimerRef.current);
    loadTimerRef.current = setTimeout(() => {
      if (gen !== loadGenRef.current) return;
      setError("Could not load notifications. Try again.");
      setLoading(false);
    }, 15000);
  }
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  // Morning deep check 2026-12-01 (m13): synchronous ref guard
  // for mark-all-read — the `busy` state only disables the button
  // after a re-render, so two taps in the same tick both fired.
  const markAllRef = useRef(false);
  // 2027-01-02: clear the previous account's notices/orders/listings
  // the moment the signed-in account changes.
  const [notesUid, setNotesUid] = useState(user?.id || null);
  if (notesUid !== (user?.id || null)) {
    setNotesUid(user?.id || null);
    setItems([]); setItemsHasMore(false); setLoadingMore(false);
    setOrders([]); setListings([]); setLoading(true);
    setBusy(false); setError("");
  }
  useEffect(() => { // ref half of the account-switch reset above
    markAllRef.current = false;
    loadGenRef.current++;
    if (loadTimerRef.current) { clearTimeout(loadTimerRef.current); loadTimerRef.current = null; }
  }, [user?.id]);

  // Night deep check 2026-12-07: the open-return cards below used
  // to hide when this device's copy of the settings had disputes
  // off — with a dead-end hint to "turn it back on in Settings",
  // where the dispute toggle is disabled ("always on"). Return and
  // dispute notices always land, so the derived cards show
  // regardless of the device copy.
  const load = useCallback(async () => {
    if (!user) {
      setLoading(false);
      return;
    }
    const gen = ++loadGenRef.current;
    const stale = () => gen !== loadGenRef.current;
    try {
      // Clear a stale error from an earlier failed load, or the
      // banner stays up forever even after a later load succeeds.
      setError("");
      // Morning deep check 2026-12-01 (M5): the checked fetches
      // tell a failed read apart from an empty list — the plain
      // ones return [] on error, so the catch below never fired
      // and a failure showed "No notifications yet" with the 48h
      // countdown silently gone. Each list settles on its own: a
      // failed list keeps what was already on screen.
      const [notesRes, ordersRes, listingsRes] = await Promise.all([
        fetchNotificationsChecked(user.id),
        // Morning deep check 2026-12-08: only the orders that can
        // produce an attention card (delivered / frozen / return
        // open) — the old fetchMyOrdersChecked read capped at the
        // newest 200 rows, so an attention order past the cap lost
        // its card.
        fetchAttentionOrdersChecked(user.id),
        fetchMyListingsChecked(user.id),
      ]);
      if (stale()) return;
      let anyFailed = false;
      if (notesRes.failed) {
        anyFailed = true;
      } else {
        setItems(notesRes.rows || []);
        setItemsHasMore(notesRes.rows?.hasMore === true);
      }
      if (ordersRes.failed) {
        anyFailed = true;
      } else {
        setOrders(ordersRes.rows || []);
      }
      if (listingsRes.failed) {
        anyFailed = true;
      } else {
        setListings(listingsRes.rows || []);
      }
      if (anyFailed) {
        setError("Could not load notifications. Try again.");
      } else {
        // A late fetch heals the page: the timer may have set the
        // error while these reads were still in flight.
        setError("");
      }
    } catch (err) {
      if (!stale()) setError(err?.message || "Could not load notifications. Try again.");
    } finally {
      if (!stale()) {
        if (loadTimerRef.current) {
          clearTimeout(loadTimerRef.current);
          loadTimerRef.current = null;
        }
        setLoading(false);
      }
    }
    // Night deep check 2026-12-04: setError is listed so the
    // manual memoization stays preservable (the compiler infers
    // it as a dependency); it is a stable setter, so the callback
    // still only re-creates when `user` changes.
  }, [user, setError]);

  useEffect(() => {
    armLoadTimer(loadGenRef.current + 1); // the gen load() takes next
    load();
    return () => {
      if (loadTimerRef.current) {
        clearTimeout(loadTimerRef.current);
        loadTimerRef.current = null;
      }
    };
  }, [load]);

  async function openItem(item) {
    if (!user) return;
    if (!item.is_read) {
      // A failed markRead used to throw out of this handler, so the
      // tap did nothing at all — the notification never opened.
      // Marking read is best-effort; always follow the link.
      // Night deep check 2026-12-02: markRead returns false (not
      // a throw) when the server says no, and the old code marked
      // the row read locally anyway — the unread badge then lied.
      // Only mark locally when the server confirmed it.
      try {
        // (2026-12-12 morning check) Ceiling: a hung mark-read
        // left the tap doing nothing at all.
        const ok = await Promise.race([
          markRead(item.id, user.id),
          new Promise((resolve) => setTimeout(() => resolve(false), 3000)),
        ]);
        if (ok) {
          setItems((prev) =>
            prev.map((n) => (n.id === item.id ? { ...n, is_read: true } : n))
          );
        }
      } catch {
        // Still navigate below.
      }
    }
    // Night deep check 2026-12-04: only in-app links are ever
    // written now (M36 §11), but a legacy row could carry an
    // external URL — react-router would treat it as an in-app path
    // and land on NotFound. Navigate only for in-app links.
    // Morning deep check 2026-12-05: a "//evil.com" link also
    // starts with "/" — and react-router would follow it out of
    // the app as a protocol-relative URL. Refuse those too.
    const link = String(item.link || "");
    const clean = link.replace(/[\t\n\r]/g, ""); if (clean.startsWith("/") && !clean.startsWith("//") && !clean.startsWith("/\\")) navigate(clean); // 2026-12-29: tab/newline protocol-relative
  }

  async function onMarkAllRead() {
    if (!user) return;
    // Morning deep check 2026-12-01 (m13): synchronous ref guard —
    // see markAllRef above.
    if (markAllRef.current) return;
    markAllRef.current = true;
    const gen = loadGenRef.current;
    setBusy(true);
    try {
      const ok = await withTimeout(markAllRead(user.id));
      if (gen !== loadGenRef.current) return;
      if (ok) setItems((prev) => prev.map((n) => ({ ...n, is_read: true })));
      else setError("Could not mark all as read. Try again.");
    } catch (err) {
      if (gen === loadGenRef.current) setError(err?.message || "Could not mark all as read. Try again.");
    } finally {
      if (gen === loadGenRef.current) { markAllRef.current = false; setBusy(false); }
    }
  }

  // Next page of stored notifications, from the last row's created_at.
  async function loadMoreItems() {
    if (!user || loadingMore || !itemsHasMore || items.length === 0) return;
    const gen = loadGenRef.current;
    setLoadingMore(true);
    try {
      // Night deep check 2026-12-01: the checked fetch tells a
      // failed page apart from an empty one — the plain fetch
      // returned [] on error, so pagination silently ended and the
      // catch below never fired. A failed page shows an error and
      // keeps hasMore, so Load more stays available.
      const { rows, failed } = await withTimeout(fetchNotificationsChecked(user.id, {
        before: { created_at: items[items.length - 1].created_at, id: items[items.length - 1].id },
      }));
      if (gen !== loadGenRef.current) return;
      if (failed) {
        setError("Could not load older notifications. Try again.");
        return;
      }
      // Morning deep check 2026-11-30: the cursor is `lte` on
      // created_at, so the boundary notification comes back again —
      // dedupe by id, like Dashboard does.
      setItems((prev) => {
        const seen = new Set(prev.map((n) => n.id));
        return [...prev, ...(rows || []).filter((n) => !seen.has(n.id))];
      });
      setItemsHasMore(rows.hasMore === true);
    } catch {
      if (gen === loadGenRef.current) setError("Could not load older notifications. Try again.");
    } finally {
      if (gen === loadGenRef.current) setLoadingMore(false);
    }
  }

  if (loading) {
    return <p className="py-10 text-center text-sm text-neutral-500">Loading notifications…</p>;
  }

  if (!user) {
    return (
      <EmptyState
        title="Sign in to see notifications"
        body="Your order updates, messages and release reminders live here once you sign in."
        action={
          <Link to="/signin">
            <PrimaryButton>Sign in</PrimaryButton>
          </Link>
        }
      />
    );
  }

  // ---- Derived "Needs your attention" (computed at render) ----
  // Cash orders never auto-release (settled face to face — no held
  // money), and an open return pauses the release, so neither belongs
  // in the countdown list: open returns get their own card below.
  // A frozen order (open dispute) never auto-releases either — it
  // used to sit in this list with a countdown that would never fire.
  const deliveredOrders = orders.filter(
    (o) =>
      o.status === "delivered" &&
      o.payment_method !== "cash" &&
      o.return_status !== "opened" &&
      !o.frozen
  );
  // Morning deep check 2026-12-01 (m11): an order that is both
  // frozen AND return-open used to appear twice (one frozen card
  // and one return card) and counted twice. Return-open orders
  // live only in the return list below, so each order is counted
  // once.
  const frozenOrders = orders.filter((o) => o.frozen && o.return_status !== "opened");
  const openReturns = orders.filter((o) => o.return_status === "opened");
  const boostsEndingSoon = listings.filter((l) => {
    if (!l.boosted_until || l.status !== "active") return false;
    const msLeft = new Date(l.boosted_until).getTime() - Date.now();
    return msLeft > 0 && msLeft <= BOOST_WARNING_HOURS * 60 * 60 * 1000;
  });
  const attentionCount =
    deliveredOrders.length +
    frozenOrders.length +
    openReturns.length +
    boostsEndingSoon.length;

  return (
    <div className="space-y-8">
      <div className="flex items-start justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold">Notifications</h1>
          <p className="mt-1 text-sm text-neutral-500">
            Order updates, messages, delivery stops and release reminders.
          </p>
        </div>
        {items.some((n) => !n.is_read) && (
          <GhostButton disabled={busy} onClick={onMarkAllRead}>
            {busy ? "Marking…" : "Mark all read"}
          </GhostButton>
        )}
      </div>

      {error && (
        <p className="rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700">
          {error}{" "}
          <button type="button" className="font-semibold underline" onClick={() => { setLoading(true); armLoadTimer(loadGenRef.current + 1); load(); }}>
            Try again
          </button>
        </p>
      )}

      {/* ---- Needs your attention (derived, no stored rows) ---- */}
      {attentionCount > 0 && (
        <section className="space-y-3 rounded-2xl border border-brown bg-brown-soft p-4">
          <h2 className="text-lg font-bold">Needs your attention</h2>

          {deliveredOrders.map((order) => {
            const { hoursLeft } = autoReleaseDue(order);
            const isBuyer = order.buyer_id === user.id;
            // Morning deep check 2026-12-01 (m12): the seller copy
            // used to say "item price + shipping" without showing
            // either shipping amount — and it hid the 50/50 split:
            // half the shipping fee already went out as the
            // shipping advance when proof was submitted (see
            // lib/shipping.js), so only the rest releases now.
            const shippingFee = order.gig_direct_pay ? 0 : (order.shipping_fee || 0) - (order.handling_fee || 0); // GIG: item only
            const shippingAdvance = order.shipping_advance_released
              ? Math.floor(shippingFee / 2)
              : 0;
            const shippingLeft = shippingFee - shippingAdvance;
            const sellerReleaseText =
              `The buyer confirmed delivery. ${formatMoney(order.item_price, order.currency)}` +
              (shippingLeft > 0
                ? ` + ${formatMoney(shippingLeft, order.currency)} shipping`
                : "") +
              (shippingAdvance > 0
                ? ` (the other half of shipping, ${formatMoney(shippingAdvance, order.currency)}, is already in your available balance)`
                : "") +
              ` releases to your available balance ${hoursLeft != null ? `in ${hoursLabel(hoursLeft)}` : "48 hours after delivery"} unless the buyer opens a return first. Any partial release already paid to you comes off this amount.`;
            return (
              <div
                key={order.id}
                className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-700 dark:bg-[#0F172A]"
              >
                <p className="text-sm font-bold">
                  Order {order.code} —{" "}
                  {hoursLeft != null
                    ? `money releases in ${hoursLabel(hoursLeft)}`
                    : "money releases 48 hours after delivery"}
                </p>
                <p className="mt-1 text-sm text-neutral-600 dark:text-neutral-300">
                  {isBuyer
                    ? releaseReminder(order, hoursLeft)
                    : sellerReleaseText}
                </p>
                <p className="mt-2 text-sm">
                  <Link to={`/order/${order.id}`} className="font-semibold text-brown underline">
                    Open order {order.code}
                  </Link>
                </p>
              </div>
            );
          })}

          {frozenOrders.map((order) => (
            <div
              key={`frozen-${order.id}`}
              className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-700 dark:bg-[#0F172A]"
            >
              <p className="text-sm font-bold">Dispute open — order {order.code}</p>
              <p className="mt-1 text-sm text-neutral-600 dark:text-neutral-300">
                A dispute is open for this order, so the money is frozen while
                the PulseMarket team reviews it. The 48-hour auto-release is
                paused until then.
              </p>
              <p className="mt-2 text-sm">
                <Link to={`/order/${order.id}`} className="font-semibold text-brown underline">
                  Open order {order.code}
                </Link>
              </p>
            </div>
          ))}

          {openReturns.map((order) => (
            <div
              key={`return-${order.id}`}
              className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-700 dark:bg-[#0F172A]"
            >
              <p className="text-sm font-bold">Return open — order {order.code}</p>
              <p className="mt-1 text-sm text-neutral-600 dark:text-neutral-300">
                {order.return_reason || "A return is open for this order."} The
                PulseMarket team resolves it after looking at the evidence —
                the 48-hour auto-release is paused until then.
              </p>
              <p className="mt-2 text-sm">
                <Link to={`/order/${order.id}`} className="font-semibold text-brown underline">
                  Open order {order.code}
                </Link>
              </p>
            </div>
          ))}

          {boostsEndingSoon.map((listing) => {
            const hoursLeft = Math.max(
              0,
              Math.ceil(
                (new Date(listing.boosted_until).getTime() - Date.now()) /
                  (60 * 60 * 1000)
              )
            );
            return (
              <div
                key={`boost-${listing.id}`}
                className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-700 dark:bg-[#0F172A]"
              >
                <p className="text-sm font-bold">Boost ending soon — {listing.title}</p>
                <p className="mt-1 text-sm text-neutral-600 dark:text-neutral-300">
                  Your boost ends in {hoursLabel(hoursLeft)}. After that the
                  listing drops back to its normal place in search.
                </p>
                <p className="mt-2 text-sm">
                  <Link to={`/listing/${listing.id}`} className="font-semibold text-brown underline">
                    View listing
                  </Link>
                </p>
              </div>
            );
          })}
        </section>
      )}

      {/* ---- Stored notifications ---- */}
      {items.length === 0 ? (
        <EmptyState
          title="No notifications yet"
          body="When something happens on your orders, chats or deliveries, it will show up here. Delivered orders and ending boosts show under “Needs your attention” above."
          action={
            <Link to="/dashboard">
              <GhostButton>Back to dashboard</GhostButton>
            </Link>
          }
        />
      ) : (
        <>
          <p className="text-sm text-neutral-500">
            Showing the first {items.length} {items.length === 1 ? "notification" : "notifications"}
            {itemsHasMore ? " — older notifications are below." : "."}
          </p>
          <ul className="space-y-2">
            {items.map((item) => (
            <li key={item.id}>
              <button
                type="button"
                onClick={() => openItem(item)}
                className="flex w-full items-start gap-3 rounded-2xl border border-neutral-200 bg-white p-4 text-left dark:border-neutral-800 dark:bg-[#0F172A]"
              >
                <span
                  aria-hidden="true"
                  className={`mt-1.5 h-2.5 w-2.5 shrink-0 rounded-full ${
                    item.is_read ? "bg-neutral-300 dark:bg-neutral-700" : "bg-brown"
                  }`}
                />
                <span className="min-w-0 flex-1">
                  <span className="flex flex-wrap items-baseline gap-x-2">
                    <span
                      className={`text-sm ${item.is_read ? "font-semibold" : "font-bold"}`}
                    >
                      {item.title}
                    </span>
                    <span className="rounded-full bg-brown-soft px-2 py-0.5 text-xs font-semibold text-brown-dark">
                      {KIND_LABELS[item.kind] || item.kind}
                    </span>
                  </span>
                  {item.body && (
                    <span
                      className={`mt-1 block text-sm text-neutral-600 dark:text-neutral-300 ${
                        item.is_read ? "" : "font-semibold text-neutral-900 dark:text-white"
                      }`}
                    >
                      {item.body}
                    </span>
                  )}
                  <span className="mt-1 block text-xs text-neutral-400">
                    {/* M47 — show who the notice came from, so a notice from the
                    other party cannot pass as a PulseMarket notice. The server
                    now refuses forged system-semantics notices; this label is
                    the visible half. sender_id comes back from
                    fetchNotifications (select "*"). 'system' is team-only
                    by the server, so it is always PulseMarket. Note: a
                    genuine team notice of another kind (for example the
                    team's 'Money held') reads 'From the other party'
                    here, because the team is identified by email, not
                    by a user id this page knows — a server-stamped
                    team flag would be needed to label those exactly. */}
                    {item.sender_id === user?.id
                      ? "From you"
                      : item.kind === "system" && !item.sender_id
                        ? "From PulseMarket"
                        : !item.sender_id
                          ? "Sender not shown"
                        : "From the other party"}
                    {" · "}
                    {timeAgo(item.created_at)}
                    {item.link ? " · Tap to open" : ""}
                  </span>
                </span>
              </button>
            </li>
          ))}
          </ul>
          {itemsHasMore && (
            <GhostButton className="w-full py-3" disabled={loadingMore} onClick={loadMoreItems}>
              {loadingMore ? "Loading…" : "Load more"}
            </GhostButton>
          )}
        </>
      )}

      <p className="text-xs text-neutral-400">
        Notifications for {user.email}. Support: {OWNER_EMAIL}
      </p>
    </div>
  );
}
