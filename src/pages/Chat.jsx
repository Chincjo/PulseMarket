import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";
import { useAuth } from "../lib/auth";
import { fetchConversationsChecked, fetchParticipantsVerified } from "../lib/chat";
import { agreedPriceLive } from "../lib/listings";
import { formatMoney } from "../lib/fees";

function timeAgo(iso) {
  if (!iso) return "";
  const s = Math.floor((Date.now() - new Date(iso).getTime()) / 1000);
  if (s < 60) return "Just now";
  if (s < 3600) return `${Math.floor(s / 60)}m ago`;
  if (s < 86400) return `${Math.floor(s / 3600)}h ago`;
  return `${Math.floor(s / 86400)}d ago`;
}

export default function Chat({ verification }) {
  const { user } = useAuth();
  const [conversations, setConversations] = useState([]);
  const [hasMore, setHasMore] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loading, setLoading] = useState(true);
  // Morning deep check 2026-12-01 (M4): a failed 20s poll used to
  // wipe the whole chat list until the next poll. Keep the chats
  // already on screen on a poll failure, and show a small note.
  const [refreshError, setRefreshError] = useState("");
  // Night deep check 2026-12-01: a failed FIRST load gets its own
  // retry state, not "No conversations yet".
  const [loadFailed, setLoadFailed] = useState(false);
  // Re-run the load effect (retry button below).
  const [retryTick, setRetryTick] = useState(0);
  // True once the first load has landed — only a first-load
  // failure may clear the list (there is nothing to keep yet).
  const hasLoadedOnce = useRef(false);
  // Milestone 19: seller ids whose verification is no longer
  // approved, for the buyer-side conversations in the list. The
  // note shows only there — never for a buyer, never while the
  // seller is still approved.
  const [unverifiedSellerIds, setUnverifiedSellerIds] = useState({});
  // (M56) L5: the same warning for the seller's side — a buyer who
  // is no longer verified. The check below only covered sellers.
  const [unverifiedBuyerIds, setUnverifiedBuyerIds] = useState({});
  // Poll guard: one load at a time, and none while the tab is hidden —
  // a slow fetch used to stack overlapping 20s polls.
  const loadRunning = useRef(false);
  // Morning deep check 2026-12-08: a generation token for load()
  // (same fix as ChatThread) — the 15s ceiling used to free
  // loadRunning for a NEWER load's guard too, so polls stacked.
  // Each load takes the next number; only the current generation
  // may clear the guard or trip the retry note.
  const loadGenRef = useRef(0);
  // How many pages are currently shown. The 20s poll re-fetches this
  // many pages so a user who tapped "Load more" does not lose the
  // older chats on the next refresh.
  const pagesLoaded = useRef(1);

  // Fetch `count` pages in order, using each page's last row as the
  // cursor for the next. Stops early when a page is short or its last
  // row has no last_message_at to page from.
  async function loadPages(userId, count) {
    let rows = [];
    let more = false;
    let before = null;
    for (let i = 0; i < count; i++) {
      const page = await fetchConversationsChecked(
        userId,
        before ? { before } : {}
      );
      // Night deep check 2026-12-01: a failed page fails the whole
      // load — the plain fetch returned [] on error, so the morning
      // M4 catch never fired and a failed poll wiped the list.
      if (page.failed) return { rows, hasMore: more, failed: true };
      rows = rows.concat(page.rows || []);
      more = page.hasMore === true;
      if (!more || page.rows.length === 0) break;
      before = page.rows[page.rows.length - 1]?.last_message_at || null;
      if (!before) {
        more = false;
        break;
      }
    }
    return { rows, hasMore: more, failed: false };
  }

  // Next page of chats, from the last row's last_message_at.
  async function loadMore() {
    if (!user || loadingMore || !hasMore || conversations.length === 0) return;
    const before = conversations[conversations.length - 1]?.last_message_at;
    if (!before) {
      setHasMore(false);
      return;
    }
    setLoadingMore(true);
    try {
      const page = await fetchConversationsChecked(user.id, { before });
      // Night deep check 2026-12-01: a failed page keeps the list
      // and the Load more button — the plain fetch returned [] on
      // error, so pagination silently ended.
      if (page.failed) {
        setRefreshError("Could not load older chats — check your connection. Your chats are still here.");
        return;
      }
      // The cursor is `<=` (see lib/chat.js) — dedupe by id so the
      // overlap row is never shown twice.
      setConversations((prev) => {
        const seen = new Set(prev.map((c) => c.id));
        return [...prev, ...(page.rows || []).filter((c) => !seen.has(c.id))];
      });
      setHasMore(page.hasMore === true);
      pagesLoaded.current += 1;
    } finally {
      setLoadingMore(false);
    }
  }

  useEffect(() => {
    if (!user) return;
    let cancelled = false;
    async function load() {
      if (loadRunning.current) return;
      loadRunning.current = true;
      // Morning deep check 2026-12-08: this load's generation —
      // only the current generation may clear the guard (see
      // loadGenRef above).
      const gen = ++loadGenRef.current;
      // Night deep check 2026-12-04: ~15s ceiling (ChatThread's
      // pattern) — a hung first fetch used to hold loadRunning for
      // ever, so every later poll returned early and "Loading your
      // chats…" never cleared. The timer frees loadRunning: a hung
      // first load gets the retry screen, a hung later poll gets
      // the refresh note instead (the chats stay on screen). A
      // late fetch still heals the page (the success path below
      // clears loadFailed / the refresh error).
      const loadTimer = setTimeout(() => {
        if (!cancelled && gen === loadGenRef.current) {
          loadRunning.current = false;
          if (!hasLoadedOnce.current) {
            setConversations([]);
            setHasMore(false);
            setLoadFailed(true);
            setLoading(false);
          } else {
            setRefreshError("Could not refresh your chats — check your connection. They will refresh on their own.");
          }
        }
      }, 15000);
      try {
        const { rows, hasMore: more, failed } = await loadPages(user.id, pagesLoaded.current);
        if (cancelled) return;
        if (failed) {
          // Night deep check 2026-12-01: the checked fetch makes
          // this branch reachable at last — the plain fetch returned
          // [] on error, so the catch below never fired and a failed
          // poll wiped the list. A failed first load gets the retry
          // state; a failed later poll keeps the chats and says so.
          if (!hasLoadedOnce.current) {
            setConversations([]);
            setHasMore(false);
            setLoadFailed(true);
          } else {
            setRefreshError("Could not refresh your chats — check your connection. They will refresh on their own.");
          }
          setLoading(false);
          return;
        }
        setConversations(rows);
        setHasMore(more);
        setLoading(false);
        setRefreshError("");
        setLoadFailed(false);
        hasLoadedOnce.current = true;
        // Milestone 19: one batch check for the sellers in the
        // buyer-side conversations. An unknown answer (RPC not
        // run yet, or no row back) leaves the note off. A failure
        // of this secondary check must never wipe the chat list
        // below — it is caught here, not by the outer catch.
        const sellerIds = [...new Set(
          rows.filter((c) => c.buyer_id === user.id && c.seller_id).map((c) => c.seller_id)
        )];
        if (sellerIds.length > 0) {
          try {
            const verified = await fetchParticipantsVerified(sellerIds);
            if (!cancelled) {
              const bad = {};
              for (const id of sellerIds) {
                if (id in verified && verified[id] !== true) bad[id] = true;
              }
              setUnverifiedSellerIds(bad);
            }
          } catch {
            // Secondary check failed — leave the note off, keep chats.
          }
        } else if (!cancelled) {
          setUnverifiedSellerIds({});
        }
        // (M56) L5: the same batch check for the buyers in the
        // seller-side conversations — a seller was never warned
        // when their buyer was no longer verified.
        const buyerIds = [...new Set(
          rows.filter((c) => c.seller_id === user.id && c.buyer_id).map((c) => c.buyer_id)
        )];
        if (buyerIds.length > 0) {
          try {
            const verified = await fetchParticipantsVerified(buyerIds);
            if (!cancelled) {
              const bad = {};
              for (const id of buyerIds) {
                if (id in verified && verified[id] !== true) bad[id] = true;
              }
              setUnverifiedBuyerIds(bad);
            }
          } catch {
            // Secondary check failed — leave the note off, keep chats.
          }
        } else if (!cancelled) {
          setUnverifiedBuyerIds({});
        }
      } catch {
        if (!cancelled) {
          // Morning deep check 2026-12-01 (M4): a failed poll must
          // never wipe the list — only the very first load clears
          // it, and a later failure keeps the chats and says so.
          // (The checked fetch above normally reports the failure
          // as `failed`; this is the safety net for a real throw.)
          if (!hasLoadedOnce.current) {
            setConversations([]);
            setHasMore(false);
            setLoadFailed(true);
          } else {
            setRefreshError("Could not refresh your chats — check your connection. They will refresh on their own.");
          }
          setLoading(false);
        }
      } finally {
        clearTimeout(loadTimer);
        // Morning deep check 2026-12-08: only the current
        // generation clears the guard — a hung load's finally
        // used to free a newer load's guard, stacking polls.
        if (gen === loadGenRef.current) loadRunning.current = false;
      }
    }
    load();
    // Polling-based chat (no realtime dependency): refresh the list.
    const timer = setInterval(() => {
      if (!document.hidden) load();
    }, 20000);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [user, retryTick]);

  return (
    <div className="space-y-5">
      <h1 className="text-2xl font-bold">Chat</h1>
      {!verification ? (
        <div className="rounded-2xl border border-brown/40 bg-brown-soft p-4 text-sm">
          <p className="font-bold text-brown-dark">Only verified people can chat</p>
          <p className="mt-1 text-brown-dark/80">
            Get verified first, then you can message sellers and buyers.
          </p>
          <Link to="/verify" className="mt-3 inline-block">
            <PrimaryButton>Get verified</PrimaryButton>
          </Link>
        </div>
      ) : null}

      {/* Morning deep check 2026-11-30 (M11): the spinner is gated
          on `user` — a signed-out visit used to sit on "Loading…"
          forever, because loading starts true and the load effect
          returns early with no user. */}
      {/* Morning deep check 2026-12-01 (M4): a failed refresh
          keeps the chats below and says so here. */}
      {refreshError ? (
        <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm text-neutral-600 dark:bg-neutral-900">
          {refreshError}
        </p>
      ) : null}

      {loading && user ? (
        <p className="text-sm text-neutral-500">Loading your chats…</p>
      ) : !user ? (
        <EmptyState
          title="Sign in to see your chats"
          body="You need to sign in first."
          action={
            <Link to="/signin">
              <PrimaryButton>Sign in</PrimaryButton>
            </Link>
          }
        />
      ) : loadFailed ? (
        <EmptyState
          title="Could not load your chats"
          body="Check your connection and try again — your chats are still there."
          action={
            <PrimaryButton
              onClick={() => {
                setLoadFailed(false);
                setLoading(true);
                setRetryTick((t) => t + 1);
              }}
            >
              Try again
            </PrimaryButton>
          }
        />
      ) : conversations.length === 0 ? (
        <EmptyState
          title="No conversations yet"
          body="When you message a seller or a buyer replies to your listing, your chats appear here."
          action={
            <Link to="/search">
              <PrimaryButton>Browse items</PrimaryButton>
            </Link>
          }
        />
      ) : (
        <>
          <p className="text-sm text-neutral-500">
            Showing the first {conversations.length} {conversations.length === 1 ? "chat" : "chats"}
            {hasMore ? " — older chats are below." : "."}
          </p>
          <ul className="space-y-3">
            {conversations.map((c) => {
            const isBuyer = c.buyer_id === user?.id;
            const other = isBuyer ? c.seller_label : "Buyer";
            // (Milestone 40b) A deal older than 48 hours has
            // lapsed: the list shows the listing price, not a
            // dead agreed price.
            const dealLive = agreedPriceLive(c.agreed_price, c.agreed_terms);
            const preview =
              c.lastMessage?.kind === "offer"
                ? `Offer: ${formatMoney(c.lastMessage.offer_amount, c.listing_currency || "NGN")}`
                : c.lastMessage?.body || "Chat started";
            return (
              <li key={c.id}>
                <Link
                  to={`/chat/${c.id}`}
                  className="block rounded-2xl border border-neutral-200 bg-white p-4 dark:border-neutral-800 dark:bg-neutral-950"
                >
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <p className="truncate font-semibold">{c.listing_title || "Listing"}</p>
                      <p className="mt-0.5 text-sm text-neutral-500">
                        {isBuyer ? `Seller: ${other}` : "You are the seller"} ·{" "}
                        {formatMoney(dealLive ? c.agreed_price : c.listing_price, c.listing_currency || "NGN")}
                        {dealLive ? " (agreed price)" : ""}
                      </p>
                      {/* Milestone 19: buyer-side only — the other
                          party is the seller, and that seller is no
                          longer verified. */}
                      {isBuyer && unverifiedSellerIds[c.seller_id] ? (
                        <p className="mt-1 text-sm font-semibold text-neutral-500">
                          This seller is no longer verified
                        </p>
                      ) : null}
                      {/* (M56) L5: seller-side mirror — the buyer is
                          no longer verified. */}
                      {!isBuyer && unverifiedBuyerIds[c.buyer_id] ? (
                        <p className="mt-1 text-sm font-semibold text-neutral-500">
                          This buyer is no longer verified
                        </p>
                      ) : null}
                      <p className="mt-1 truncate text-sm text-neutral-500">{preview}</p>
                    </div>
                    <div className="flex shrink-0 flex-col items-end gap-1">
                      <span className="text-xs text-neutral-400">
                        {timeAgo(c.last_message_at || c.created_at)}
                      </span>
                      {c.unreadCount > 0 ? (
                        <span className="flex h-6 min-w-6 items-center justify-center rounded-full bg-brown px-1.5 text-xs font-bold text-white">
                          {c.unreadCount}
                        </span>
                      ) : null}
                    </div>
                  </div>
                </Link>
              </li>
            );
          })}
          </ul>
          {hasMore && (
            <GhostButton className="w-full py-3" disabled={loadingMore} onClick={loadMore}>
              {loadingMore ? "Loading…" : "Load more"}
            </GhostButton>
          )}
        </>
      )}
    </div>
  );
}
