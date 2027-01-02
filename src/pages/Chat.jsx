import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { EmptyState, GhostButton, PrimaryButton } from "../components/ui";
import { useAuth } from "../lib/auth";
import { fetchConversationsChecked, fetchParticipantsVerified } from "../lib/chat";
import { agreedPriceLive, displaySellerLabel } from "../lib/listings";
import { formatMoney } from "../lib/fees";
import { withTimeout } from "../lib/email";

// Design 3 (Richard, 2026-12-13): WhatsApp-style stamp —
// time today, "Yesterday", then the date.
function timeAgo(iso) {
  if (!iso) return "";
  const d = new Date(iso);
  const today = new Date();
  today.setHours(0, 0, 0, 0);
  const day = new Date(d);
  day.setHours(0, 0, 0, 0);
  const diff = Math.round((today - day) / 86400000);
  if (diff <= 0)
    return d.toLocaleTimeString("en-NG", { hour: "numeric", minute: "2-digit" });
  if (diff === 1) return "Yesterday";
  return d.toLocaleDateString("en-NG", { day: "numeric", month: "short" });
}

export default function Chat({ verification }) {
  const { user } = useAuth();
  const [conversations, setConversations] = useState([]);
  // Design 3: search chats by name or item (client-side only —
  // filters the chats already loaded, no extra reads).
  const [query, setQuery] = useState("");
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
  const [verifiedIds, setVerifiedIds] = useState({}); // tick only on positive true (2026-12-17)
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
  const loadingMoreRef = useRef(false);
  // 2027-01-02: account switch on a shared phone must not show the
  // previous account's chats while the new load runs (or keep them
  // if it fails — hasLoadedOnce made a failed poll keep the list).
  const [chatUid, setChatUid] = useState(user?.id || null);
  if (chatUid !== (user?.id || null)) {
    setChatUid(user?.id || null);
    setConversations([]); setHasMore(false); setLoadingMore(false);
    setLoading(true); setRefreshError(""); setLoadFailed(false); setQuery("");
    setUnverifiedSellerIds({}); setUnverifiedBuyerIds({}); setVerifiedIds({});
  }
  useEffect(() => { // ref half of the account-switch reset above
    hasLoadedOnce.current = false; loadRunning.current = false;
    loadingMoreRef.current = false; pagesLoaded.current = 1;
    loadGenRef.current++; // late loads from the old account land nowhere
  }, [user?.id]);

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
      // 2026-12-19: cursor is <=, boundary row repeats — dedupe.
      const seen = new Set(rows.map((c) => c.id));
      rows = rows.concat((page.rows || []).filter((c) => !seen.has(c.id)));
      more = page.hasMore === true;
      if (!more || page.rows.length === 0) break;
      const last = page.rows[page.rows.length - 1];
      before = last?.last_message_at ? { last_message_at: last.last_message_at, id: last.id } : null;
      if (!before) {
        more = false;
        break;
      }
    }
    return { rows, hasMore: more, failed: false };
  }

  // Next page of chats, from the last row's last_message_at.
  async function loadMore() {
    if (!user || loadingMore || loadingMoreRef.current || !hasMore || conversations.length === 0) return;
    const last = conversations[conversations.length - 1];
    const before = last?.last_message_at ? { last_message_at: last.last_message_at, id: last.id } : null;
    if (!before) {
      setHasMore(false);
      return;
    }
    loadingMoreRef.current = true;
    const gen = loadGenRef.current;
    setLoadingMore(true);
    try {
      const page = await withTimeout(fetchConversationsChecked(user.id, { before }));
      // Night deep check 2026-12-01: a failed page keeps the list
      // and the Load more button — the plain fetch returned [] on
      // error, so pagination silently ended.
      if (gen !== loadGenRef.current) return;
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
    } catch {
      if (gen === loadGenRef.current)
        setRefreshError("Could not load older chats — check your connection. Your chats are still here.");
    } finally {
      if (gen === loadGenRef.current) { loadingMoreRef.current = false; setLoadingMore(false); }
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
        // 2026-12-18: a slow older load must not overwrite a newer
        // refresh that started after its timeout freed the guard.
        if (cancelled || gen !== loadGenRef.current) return;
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
            const verified = await withTimeout(fetchParticipantsVerified(sellerIds));
            if (!cancelled && gen === loadGenRef.current) {
              const bad = {};
              for (const id of sellerIds) {
                if (id in verified && verified[id] !== true) bad[id] = true;
              }
              setUnverifiedSellerIds(bad);
              setVerifiedIds((prev) => { const next = { ...prev }; for (const id of sellerIds) { if (verified[id] === true) next[id] = true; else delete next[id]; } return next; });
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
            const verified = await withTimeout(fetchParticipantsVerified(buyerIds));
            if (!cancelled && gen === loadGenRef.current) {
              const bad = {};
              for (const id of buyerIds) {
                if (id in verified && verified[id] !== true) bad[id] = true;
              }
              setUnverifiedBuyerIds(bad);
              setVerifiedIds((prev) => { const next = { ...prev }; for (const id of buyerIds) { if (verified[id] === true) next[id] = true; else delete next[id]; } return next; });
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
    <div className="space-y-6 pb-24">
      <h1 className="text-2xl font-extrabold">Chat</h1>
      {!verification ? (
        <div className="rounded-[18px] border border-brown/40 bg-brown-soft p-5 text-sm dark:bg-brown-dark/40">
          <p className="font-bold text-brown-dark dark:text-brown-soft">Only verified people can chat</p>
          <p className="mt-1 text-brown-dark/80 dark:text-brown-soft/80">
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
          <input
            value={query} maxLength={200}
            onChange={(e) => setQuery(e.target.value.slice(0, 200))}
            placeholder="Search name or item…"
            aria-label="Search chats"
            className="min-h-12 w-full rounded-2xl border border-neutral-200 bg-neutral-50 px-4 text-base focus:border-brown dark:border-neutral-800 dark:bg-neutral-950 sm:text-sm"
          />
          {(() => {
            const q = query.trim().toLowerCase();
            const shown = q
              ? conversations.filter((c) =>
                  [c.listing_title, c.seller_label, c.lastMessage?.body]
                    .filter(Boolean)
                    .some((v) => v.toLowerCase().includes(q))
                )
              : conversations;
            if (shown.length === 0)
              return (
                <p className="py-6 text-center text-sm text-neutral-500">
                  No chats match “{query.trim()}”.
                </p>
              );
            return (
              <ul className="divide-y divide-neutral-200 dark:divide-neutral-800">
                {shown.map((c) => {
                  const isBuyer = c.buyer_id === user?.id;
                  const other = isBuyer ? displaySellerLabel(c.seller_label) : "Buyer";
                  const lapsed = isBuyer
                    ? unverifiedSellerIds[c.seller_id]
                    : unverifiedBuyerIds[c.buyer_id];
                  const dealLive = agreedPriceLive(c.agreed_price, c.agreed_terms);
                  const preview =
                    c.lastMessage?.kind === "offer"
                      ? `Offer: ${formatMoney(c.lastMessage.offer_amount, c.listing_currency || "NGN")}`
                      : c.lastMessage?.body || "Chat started";
                  const unread = c.unreadCount > 0;
                  return (
                    <li key={c.id}>
                      <Link
                        to={`/chat/${c.id}`}
                        className="flex min-h-[76px] items-center gap-3.5 px-1 py-3.5"
                      >
                        <span
                          aria-hidden="true"
                          className={`flex h-14 w-14 shrink-0 items-center justify-center rounded-full text-xl font-extrabold text-white ${
                            isBuyer ? "bg-brown" : "bg-neutral-500 dark:bg-neutral-700"
                          }`}
                        >
                          {(other.trim()[0] || "?").toUpperCase()}
                        </span>
                        <span className="min-w-0 flex-1">
                          <span className="flex items-baseline justify-between gap-2">
                            <span className="truncate font-bold">
                              {other}
                              {verifiedIds[isBuyer ? c.seller_id : c.buyer_id] && !lapsed ? (
                                <span className="text-brown" title="Verified"> ✓</span>
                              ) : null}
                            </span>
                            <span
                              className={`shrink-0 text-xs ${
                                unread ? "font-bold text-brown" : "text-neutral-400"
                              }`}
                            >
                              {timeAgo(c.last_message_at || c.created_at)}
                            </span>
                          </span>
                          <span
                            className={`mt-0.5 block truncate text-sm ${
                              unread
                                ? "font-bold text-neutral-900 dark:text-white"
                                : "text-neutral-500"
                            }`}
                          >
                            {preview}
                          </span>
                          <span className="mt-0.5 block truncate text-xs text-neutral-400">
                            {c.listing_title || "Listing"} ·{" "}
                            {formatMoney(
                              dealLive ? c.agreed_price : c.listing_price,
                              c.listing_currency || "NGN"
                            )}
                            {dealLive ? " (agreed price)" : " (price when chat started)"}
                            {isBuyer ? "" : " · You are the seller"}
                          </span>
                          {lapsed ? (
                            <span className="mt-0.5 block text-xs font-semibold text-neutral-500">
                              This {isBuyer ? "seller" : "buyer"} is no longer verified
                            </span>
                          ) : null}
                        </span>
                        {unread ? (
                          <span className="flex h-6 min-w-6 shrink-0 items-center justify-center rounded-full bg-brown px-1.5 text-xs font-extrabold text-white">
                            {c.unreadCount}
                          </span>
                        ) : null}
                      </Link>
                    </li>
                  );
                })}
              </ul>
            );
          })()}
          <p className="text-sm text-neutral-500">
            Showing the first {conversations.length} {conversations.length === 1 ? "chat" : "chats"}
            {hasMore ? " — older chats are below." : "."}
          </p>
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
