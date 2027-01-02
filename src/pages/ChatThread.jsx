// Milestone 5 — one chat thread: /chat/:id (the route is added by the
// coordinator). Polling-based: messages refresh every 10 seconds.
// Offers render as cards: the person who did NOT send the offer can
// Accept or Decline it while it is pending; accepting sets the agreed
// price on the conversation. Pickup tickets only plan the meetup — the
// seller-code handoff that proves the handover arrives in Milestone 7.
import { useEffect, useRef, useState } from "react";
import { Link, useLocation, useParams } from "react-router-dom";
import { EmptyState, GhostButton, PrimaryButton, inputCls } from "../components/ui";
import { ScamShield } from "../components/RioUpgrades";
import { useAuth } from "../lib/auth";
import { GENERIC_MEETUP_SPOTS, SAFE_MEETUP_SPOTS, currencySymbol } from "../lib/data";
import { formatMoney } from "../lib/fees";
import { agreedPriceLive, agreedTermsDrifted, fetchListingChecked, displaySellerLabel } from "../lib/listings";
import { fetchSellerHandle } from "../lib/sellerHandle";
import {
  MAX_MESSAGE_LENGTH,
  OFFER_EXPIRY_DAYS,
  QUICK_REPLIES,
  blockUser,
  cancelPickupTicket,
  fetchBlockedIdsChecked,
  fetchConversation,
  fetchConversationChecked,
  fetchMessagesChecked,
  fetchParticipantsVerified,
  fetchPickupTicketsChecked,
  getLastChatError,
  hasOpenOrderForConversation,
  markRead,
  maxOfferFor,
  respondOffer,
  schedulePickup,
  sendMessage,
  sendOffer,
  unblockUser,
} from "../lib/chat";

function timeAgo(iso) {
  if (!iso) return "";
  const d = new Date(iso);
  return d.toLocaleString("en-NG", {
    day: "numeric",
    month: "short",
    hour: "2-digit",
    minute: "2-digit",
  });
}

// Design 3 (Richard, 2026-12-13): day separator label + clock
// time inside bubbles, from the message timestamps already here.
function dayLabel(iso) {
  const d = new Date(iso);
  const today = new Date();
  today.setHours(0, 0, 0, 0);
  const day = new Date(d);
  day.setHours(0, 0, 0, 0);
  const diff = Math.round((today - day) / 86400000);
  if (diff <= 0) return "Today";
  if (diff === 1) return "Yesterday";
  return d.toLocaleDateString("en-NG", { day: "numeric", month: "short", year: "numeric" });
}
function clockTime(iso) {
  return new Date(iso).toLocaleTimeString("en-NG", {
    hour: "numeric",
    minute: "2-digit",
  });
}

// Morning deep check 2026-12-08: a send with a ~15s ceiling —
// send / offer / respond / meetup used to await with no ceiling,
// so a hung connection left Send disabled until reload and the
// user could not tell whether the message had landed. The timer
// is cleared once the send settles either way.
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Timed out")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

export default function ChatThread({ verification }) {
  const { id } = useParams();
  const location = useLocation();
  const { user } = useAuth();
  const [conversation, setConversation] = useState(null);
  const [messages, setMessages] = useState([]);
  const [tickets, setTickets] = useState([]);
  const [blockedIds, setBlockedIds] = useState([]);
  // Milestone 19: true when the OTHER party is the seller and the
  // seller is no longer a verified student (rejected later, or
  // flagged). The note below shows only for the buyer, never for
  // the seller's own view of a buyer — and never while the seller
  // is still approved.
  const [sellerNoLongerVerified, setSellerNoLongerVerified] = useState(false);
  // Night deep check 2026-12-06: the mirror — true when the viewer
  // is the SELLER and the buyer is no longer verified (rejected
  // later, or flagged). The buyer view never checked this at all,
  // so a lapsed buyer could still send offers and book meetups.
  // The note below shows only for the seller, never for the buyer.
  const [buyerNoLongerVerified, setBuyerNoLongerVerified] = useState(false);
  const [otherVerified, setOtherVerified] = useState(false); // tick only on positive true
  const [sellerHandle, setSellerHandle] = useState("");
  // Either side lapsed, for the send / offer / meetup gates below:
  // only one of the two flags is ever set at a time (the buyer view
  // sets the seller flag, the seller view sets the buyer flag), so
  // the gates read one value instead of two.
  const otherNoLongerVerified = sellerNoLongerVerified || buyerNoLongerVerified;
  // Milestone 20 (D-1): true when an open order exists between the
  // two participants for this conversation's listing. Plain messages
  // stay open for that order (the note below says so, and the
  // message box stays enabled); offers and meetups stay paused.
  // 2027-01-02: null = not checked yet / could not tell (the lib
  // returns null on a failed read) — offers stay paused then too,
  // instead of unknown reading as "no open order".
  const [hasOpenOrder, setHasOpenOrder] = useState(null);
  // Milestone 40 (D-M3): the live listing's delivery details, read
  // only while a price was agreed — the banner below compares them
  // with the agreed snapshot and says when the seller changed them
  // after the agreement. The ref holds the last stored value so the
  // 10s poll does not re-render on every tick.
  const [listingDeal, setListingDeal] = useState(null);
  const listingDealJsonRef = useRef("");
  const [loading, setLoading] = useState(true);
  const [notFound, setNotFound] = useState(false);
  // Morning deep check 2026-12-01 (m8): a failed fetch is not "not
  // found" — a network blip used to show "Chat not found". Keep the
  // two apart so a failure gets a retry instead of a dead end.
  const [loadFailed, setLoadFailed] = useState(false);
  const [messagesError, setMessagesError] = useState("");
  // Night deep check 2026-12-03: the inline messages retry used to
  // give no feedback while it re-ran — the error note just sat
  // there. Retrying… shows until the read settles.
  const [messagesRetrying, setMessagesRetrying] = useState(false);
  // Night deep check 2026-12-03: the offer-expiry display needs the
  // current time, but Date.now() in render trips the purity lint
  // (and re-renders unpredictably). The clock lives in state and
  // refreshes on every load/poll below; the render only reads it.
  const [nowMs, setNowMs] = useState(0);
  // Re-run the load effect (retry button below).
  const [retryTick, setRetryTick] = useState(0);
  const [draft, setDraft] = useState("");
  const [offerAmount, setOfferAmount] = useState("");
  // Bargain price: the listing page navigates here with
  // { bargain: true } — the offer form starts open in bargain
  // mode, so the buyer lands straight on "Bargain completed at
  // what price?" instead of a blank chat. Initialised from the
  // navigation state (not an effect) so the linter stays quiet;
  // closing the form clears it, and a refresh loses nothing —
  // the chat itself is unchanged.
  const [showOffer, setShowOffer] = useState(() => location.state?.bargain === true);
  // Bargain price: when true, the offer form below asks "Bargain
  // completed at what price?" and sends the amount as a bargain
  // offer (sendOffer, { bargain: true }) — the other side still
  // has to confirm it before the price locks, exactly like a
  // plain offer.
  const [bargainMode, setBargainMode] = useState(() => location.state?.bargain === true);
  const [spot, setSpot] = useState(SAFE_MEETUP_SPOTS[0]);
  const [date, setDate] = useState("");
  const [time, setTime] = useState("");
  const [showPickup, setShowPickup] = useState(false);
  const [error, setError] = useState("");
  const [sending, setSending] = useState(false);
  const [respondingId, setRespondingId] = useState(null);
  const [savingPickup, setSavingPickup] = useState(false);
  const [cancellingTicketId, setCancellingTicketId] = useState(null);
  const [blocking, setBlocking] = useState(false);
  // Night deep check 2026-11-29: ordinary (non-student) users get
  // the generic meetup spots, not the campus ones. The spot resets
  // when the account type is known, so an ordinary user never saves
  // a campus spot by default.
  const spotOptions =
    verification?.accountType === "ordinary" ? GENERIC_MEETUP_SPOTS : SAFE_MEETUP_SPOTS;
  useEffect(() => {
    if (!conversation?.seller_id) return;
    fetchSellerHandle(conversation.seller_id).then((h) => setSellerHandle(h || "")).catch(() => {});
  }, [conversation?.seller_id]);
  useEffect(() => {
    setSpot((prev) => (spotOptions.includes(prev) ? prev : spotOptions[0]));
  }, [verification?.accountType]); // eslint-disable-line react-hooks/exhaustive-deps
  // Poll guards: one load at a time (a slow fetch must never stack
  // up overlapping polls), no polling while the tab is hidden, and
  // markRead only when a new message actually arrived — the old code
  // rewrote the read timestamp on every 10s tick, even with nothing new.
  const loadRunning = useRef(false);
  const loadGenRef = useRef(0);
  const lastMarkedId = useRef(null);
  // Morning deep check 2026-12-08: a generation token for load() —
  // the 15s ceiling used to free loadRunning for a NEWER load's
  // guard too: a hung load's finally cleared it while the next
  // poll was still in flight, so polls stacked. Each load takes
  // the next number; only the current generation may clear the
  // guard or trip the retry note.
  // Morning deep check 2026-12-01 (M1/m7): synchronous one-tick
  // guards. The `sending` / `respondingId` / `savingPickup` state
  // flags only disable buttons AFTER a re-render, so two taps in
  // the same tick both passed and the lib 2s throttle only stamps
  // lastSendAt after the insert resolves — duplicates landed.
  // These refs are checked-and-set before the await and cleared
  // in finally. Cap/throttle values are unchanged.
  const sendRef = useRef(false);
  const respondRef = useRef(false);
  const pickupRef = useRef(false);
  // Night deep check 2026-12-01: same synchronous guard for
  // handleBlock — see item 10, same pattern as sendRef above.
  const blockRef = useRef(false);
  // Night deep check 2026-12-02: same synchronous guard for
  // handleCancelTicket — a double-tap must not cancel the same
  // meetup twice (same pattern as sendRef above).
  const cancelRef = useRef(false);

  const isParticipant =
    conversation &&
    user &&
    (conversation.buyer_id === user.id || conversation.seller_id === user.id);
  const otherId =
    conversation && user
      ? conversation.buyer_id === user.id
        ? conversation.seller_id
        : conversation.buyer_id
      : null;
  const isBlocked = otherId ? blockedIds.includes(otherId) : false;

  useEffect(() => {
    if (!user || !id) return;
    let cancelled = false;
    async function load() {
      if (loadRunning.current) return;
      loadRunning.current = true;
      // Morning deep check 2026-12-08: this load's generation —
      // only the current generation may clear the guard (see
      // loadGenRef above).
      const gen = ++loadGenRef.current;
      // Night deep check 2026-12-07: the ~15s ceiling used to be
      // created once per effect run and cleared by the first
      // load()'s finally — later 10s polls had no ceiling, so a
      // hung poll held loadRunning for ever and froze the chat
      // (no new messages, no error) until reload. The ceiling is
      // now created inside every load() (Chat.jsx's pattern): a
      // hung poll frees loadRunning and shows the retry note, and
      // a good fetch clears the note again.
      const loadTimer = setTimeout(() => {
        if (!cancelled && gen === loadGenRef.current) {
          loadRunning.current = false;
          setLoadFailed(true);
          setLoading(false);
        }
      }, 15000);
      // Refresh the render clock (offer-expiry display) on every
      // load and poll — a failed read still refreshes it, so the
      // buttons never go stale on a dead connection.
      setNowMs(Date.now());
      try {
        // Night deep check 2026-12-01: the checked fetch tells a
        // failed read apart from a missing chat — the plain version
        // returns null for both, so the morning m8 try/catch around
        // it never fired and a network blip showed "Chat not
        // found". A failure now gets the retry state instead.
        const { row: conv, failed: convFailed } = await fetchConversationChecked(id);
        if (gen !== loadGenRef.current) return; // stale load, newer one owns the screen
        if (convFailed) {
          if (!cancelled) {
            setLoadFailed(true);
            setLoading(false);
          }
          return;
        }
        if (cancelled) return;
        if (!conv) {
          setNotFound(true);
          setLoading(false);
          return;
        }
        // A transient fetch failure above sets loadFailed — clear
        // it on a good fetch, or one bad poll latches the error
        // forever even after later polls succeed.
        setNotFound(false);
        setLoadFailed(false);
        setConversation(conv);
        if (conv.buyer_id !== user.id && conv.seller_id !== user.id) {
          setLoading(false);
          return;
        }
        // (Milestone 40) When a price was agreed, also read the
        // live listing's delivery details, so the banner below can
        // say when the seller changed them after the agreement.
        // Only while a LIVE agreement exists — a lapsed deal
        // (Milestone 40b, 48 hours) needs no drift check — and no
        // extra read for plain chats. The 10s poll re-runs this
        // load, so a change lands within a poll; the value is only
        // stored when it actually changed, so the poll does not
        // re-render every time.
        // Morning 2026-12-28: read the live listing for every chat,
        // not only live deals — the header showed the title/price
        // snapshot from when the chat started after seller edits.
        if (conv.listing_id) {
          fetchListingChecked(conv.listing_id)
            .then(({ row }) => {
              if (cancelled || !row) return;
              const deal = {
                title: row.title,
                price: row.price,
                currency: row.currency,
                status: row.status,
                delivery_methods: row.delivery_methods,
                ships_to: row.ships_to,
                courier: row.courier,
                meetup_spot: row.meetup_spot,
              };
              const key = JSON.stringify(deal);
              if (listingDealJsonRef.current !== key) {
                listingDealJsonRef.current = key;
                setListingDeal(deal);
              }
            })
            .catch(() => {});
        }
        // Morning deep check 2026-12-01 (m8): this Promise.all used
        // to have no catch, and loading was cleared before it
        // finished, so a failed messages read flashed "No messages
        // yet". Loading now clears only after the messages read
        // settles, and a failure shows a retry note instead.
        // Night deep check 2026-12-01: `msgs` used to be declared
        // inside the try below and read after it, so every load
        // threw a ReferenceError and markRead never ran. It lives
        // here now, and only a successful messages read fills it.
        let msgs = [];
        try {
          const [msgsRes, tksRes, blockedRes] = await Promise.all([
            fetchMessagesChecked(id),
            fetchPickupTicketsChecked(id),
            fetchBlockedIdsChecked(user.id),
          ]);
          if (cancelled || gen !== loadGenRef.current) return;
          // Night deep check 2026-12-01: a failed messages read
          // keeps the messages already on screen and shows the
          // retry note — the plain fetchers return [] on error,
          // which used to clear the list and flash "No messages
          // yet". Same for tickets and blocked ids: a failed read
          // keeps the previous values, never clears them.
          if (msgsRes.failed) {
            setMessagesError("Could not load the messages — check your connection and try again.");
          } else {
            msgs = msgsRes.rows;
            setMessages(msgs);
            setMessagesError("");
          }
          if (!tksRes.failed) setTickets(tksRes.rows);
          if (!blockedRes.failed) setBlockedIds(blockedRes.rows);
        } catch {
          if (!cancelled) {
            setMessagesError("Could not load the messages — check your connection and try again.");
          }
        } finally {
          if (!cancelled) {
            setLoading(false);
            setMessagesRetrying(false);
          }
        }
        // Morning deep check 2026-12-02: mark read FIRST, before the
        // secondary verification / open-order reads below — those
        // reads used to run first with no try/catch, so a slow or
        // hung one delayed markRead, held loadRunning (stalling the
        // 10s poll) and left unread badges uncleared. Marking read
        // only needs the fresh messages above.
        const newestId = msgs.length ? msgs[msgs.length - 1].id : null;
        // Night deep check 2026-12-01: only mark read when a fresh
        // messages read actually landed — a failed read leaves msgs
        // empty, and stamping lastMarkedId with null would mark the
        // chat read without ever loading it.
        if (newestId && newestId !== lastMarkedId.current) {
          lastMarkedId.current = newestId;
          markRead(id, user.id).catch(() => {});
        }
        // Milestone 19: when the viewer is the BUYER, ask whether
        // the seller is still verified. The check is skipped for
        // the seller's own view (the note is buyer-only) and an
        // unknown answer (RPC not run yet, or no row back) leaves
        // the note off — the send/offer/pickup gates still refuse
        // the write, and the database triggers are the backstop.
        // Milestone 20 (D-1): also ask whether an open order
        // exists for this chat — plain messages stay open for it.
        if (conv.buyer_id === user.id && conv.seller_id) {
          const [verified, openOrder] = await Promise.all([
            fetchParticipantsVerified([conv.seller_id]),
            hasOpenOrderForConversation(id, user.id),
          ]);
          if (!cancelled) {
            setSellerNoLongerVerified(
              conv.seller_id in verified && verified[conv.seller_id] !== true
            );
            setBuyerNoLongerVerified(false);
            setOtherVerified(verified[conv.seller_id] === true);
            setHasOpenOrder(openOrder);
          }
        } else if (conv.seller_id === user.id && conv.buyer_id) {
          // Night deep check 2026-12-06: the seller's view never
          // checked the BUYER's verification — a buyer whose
          // verification lapsed (rejected later, or flagged) could
          // still send offers and book meetups here. Same rule as
          // the buyer view above, mirrored: the note is seller-only.
          const [buyerVerified, openOrder] = await Promise.all([
            fetchParticipantsVerified([conv.buyer_id]),
            hasOpenOrderForConversation(id, user.id),
          ]);
          if (!cancelled) {
            setBuyerNoLongerVerified(
              conv.buyer_id in buyerVerified && buyerVerified[conv.buyer_id] !== true
            );
            setSellerNoLongerVerified(false);
            setOtherVerified(buyerVerified[conv.buyer_id] === true);
            setHasOpenOrder(openOrder);
          }
        } else if (!cancelled) {
          setSellerNoLongerVerified(false);
          setBuyerNoLongerVerified(false);
          setHasOpenOrder(await hasOpenOrderForConversation(id, user.id));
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
    const timer = setInterval(() => {
      if (!document.hidden) load();
    }, 10000);
    return () => {
      // Night deep check 2026-12-07: the ceiling timer lives
      // inside load() now — its body is guarded by `cancelled`,
      // so unmount needs no clearTimeout here.
      cancelled = true;
      clearInterval(timer);
    };
  }, [user, id, retryTick]);

  async function refreshMessages() {
    // Milestone 20 (APP-13): a failed refresh after a send must
    // never throw out of the send handler — the message was already
    // sent, so the refresh failing only means the list is stale
    // until the next 10s poll.
    try {
      // Night deep check 2026-12-01: the checked fetch tells a
      // failed refresh apart from "no messages" — the plain version
      // returns [] on error, so a failed refresh after a send wiped
      // the messages just sent until the next poll. A failure now
      // keeps the list stale instead.
      const { rows, failed } = await fetchMessagesChecked(id);
      if (failed) return;
      setMessages(rows);
      markRead(id, user.id).catch(() => {});
    } catch {
      // Stale list until the next poll — nothing to show.
    }
  }

  async function handleSend(e) {
    e.preventDefault();
    if (!draft.trim() || sending) return;
    if (draft.trim().length > MAX_MESSAGE_LENGTH) {
      setError(`Message is too long — keep it under ${MAX_MESSAGE_LENGTH} characters.`);
      return;
    }
    // Morning deep check 2026-12-01 (M1): synchronous ref guard —
    // see sendRef above.
    if (sendRef.current) return;
    sendRef.current = true;
    setSending(true);
    setError("");
    // Morning deep check 2026-11-30 (M12): a thrown send used to
    // leave `sending` true forever, disabling Send until reload.
    // handleRespond/handlePickup already use try/finally; match them.
    try {
      // Morning deep check 2026-12-08: a send used to await with
      // no ceiling — a hung connection left Send disabled until
      // reload and the user could not tell whether the message
      // had landed. On a timeout, show the chat again instead of
      // inviting a duplicate send.
      let sent;
      const sentText = draft;
      try {
        sent = await withTimeout(sendMessage(id, sentText));
      } catch (err) {
        if (err?.message === "Timed out") {
          setError("The connection timed out — your message may have been sent. Check the chat before sending it again.");
          refreshMessages();
          return;
        }
        throw err;
      }
      if (!sent) {
        // Milestone 19: the lib keeps the plain reason a send was
        // refused (e.g. the other student is no longer verified) —
        // show that instead of a generic failure.
        setError(getLastChatError() || "Could not send the message. Try again.");
        return;
      }
      // Night 2026-12-31: only clear what was sent — text typed
      // while sending used to be wiped.
      setDraft((d) => (d === sentText ? "" : d));
      refreshMessages();
    } finally {
      sendRef.current = false;
      setSending(false);
    }
  }

  async function handleOffer(e) {
    e.preventDefault();
    // Night deep check 2026-12-07: the submit button is disabled
    // for an unverified viewer, a blocked chat or a
    // no-longer-verified other side — but the handler itself never
    // re-checked, so only the button enforced it. Refuse here too,
    // in the banners' own words (the lib refuses the write as well).
    if (!verification) {
      setError("Get verified first — only verified people can chat, make offers or book meetups.");
      return;
    }
    if (isBlocked) {
      setError("You blocked this student — unblock them below to talk again.");
      return;
    }
    if (otherNoLongerVerified) {
      setError("New offers and meetups are paused for this chat — the other person is no longer verified.");
      return;
    }
    // 2027-01-02: re-check open-order state here too — the submit
    // button is disabled while an order is open or the check is
    // unknown, but the handler must not rely on the button alone.
    if (hasOpenOrder === true) {
      setError("An order is already open for this item — offers pause until it finishes.");
      return;
    }
    if (hasOpenOrder !== false) {
      setError("Could not check whether an order is already open for this item — check your connection and try again in a moment.");
      return;
    }
    // No in-flight guard before: a double-tap sent the same offer
    // twice (the disabled button only helps after a re-render).
    // Morning deep check 2026-12-08: the silent return used to
    // do nothing while a message was sending — pressing Enter in
    // the offer box then looked broken. Say so instead.
    if (sending) {
      setError("Still sending your message — try again in a moment.");
      return;
    }
    // Morning deep check 2026-12-06: a decimal offer used to be
    // silently rounded (8500.6 → 8501) — the same class as the Sell
    // price fix on 2026-12-05. Refuse anything but whole digits,
    // in the same words as ListingEditForm.
    if (!/^\d+$/.test(offerAmount.trim())) {
      setError("Enter a whole-number offer — no decimals, commas or symbols.");
      return;
    }
    const amount = Number(offerAmount.trim());
    if (amount <= 0) {
      setError(`Enter an offer amount above ${formatMoney(0, conversation?.listing_currency || "NGN")}.`);
      return;
    }
    // No upper bound before: an offer of ₦999,999,999 went through.
    // Night deep check 2026-11-29: the cap is ₦50,000,000 in the
    // LISTING's currency, not raw.
    const offerCap = maxOfferFor(conversation?.listing_currency || "NGN");
    if (amount > offerCap) {
      setError(`Offer is too high — keep it under ${formatMoney(offerCap, conversation?.listing_currency || "NGN")}.`);
      return;
    }
    // Morning deep check 2026-12-01 (M1): same shared synchronous
    // guard as handleSend — one ref for both, so a message and an
    // offer cannot race each other in the same tick either.
    if (sendRef.current) return;
    sendRef.current = true;
    setSending(true);
    setError("");
    // Morning deep check 2026-11-30 (M12): same try/finally as
    // handleSend above — a thrown offer used to disable Send until
    // reload.
    try {
      // Bargain price: same send as a plain offer, marked as a
      // bargain — the other side still has to confirm it before
      // the price locks (respondOffer), so one person alone can
      // never lock a price the other side never agreed to.
      // Morning deep check 2026-12-08: same ~15s ceiling as
      // handleSend — a hung offer used to leave Send disabled
      // until reload. On a timeout, show the chat again instead
      // of inviting a duplicate offer.
      let sent;
      try {
        sent = await withTimeout(sendOffer(id, amount, { bargain: bargainMode }));
      } catch (err) {
        if (err?.message === "Timed out") {
          setError("The connection timed out — your offer may have been sent. Check the chat before sending it again.");
          refreshMessages();
          return;
        }
        throw err;
      }
      if (!sent) {
        setError(getLastChatError() || "Could not send the offer. Try again.");
        return;
      }
      setOfferAmount("");
      setShowOffer(false);
      setBargainMode(false);
      refreshMessages();
    } finally {
      sendRef.current = false;
      setSending(false);
    }
  }

  async function handleRespond(messageId, decision) {
    // No busy guard before: a double-tap sent the response twice and
    // the second call failed (offer no longer pending), showing a
    // misleading "Could not update the offer" error for a tap that
    // had already worked.
    // Morning deep check 2026-12-01 (m7): synchronous ref guard —
    // the state-only respondingId let two taps in the same tick
    // both pass (see respondRef above).
    if (respondingId || respondRef.current) return;
    respondRef.current = true;
    setRespondingId(messageId);
    setError("");
    try {
      // Morning deep check 2026-12-08: same ~15s ceiling as
      // handleSend — a hung response used to leave the offer
      // buttons disabled until reload. On a timeout the response
      // may have landed, so refresh the conversation and the
      // messages instead of inviting a second tap.
      let ok;
      try {
        ok = await withTimeout(respondOffer(messageId, decision));
      } catch (err) {
        if (err?.message === "Timed out") {
          setError("The connection timed out — your answer may have gone through. Check the chat before answering again.");
          const conv = await withTimeout(fetchConversation(id)).catch(() => null);
          if (conv) setConversation(conv);
          refreshMessages();
          return;
        }
        throw err;
      }
      if (!ok) {
        setError(getLastChatError() || "Could not update the offer. Try again.");
        return;
      }
      // A failed re-read after a successful response used to throw
      // out of this handler (unhandled rejection, no message shown)
      // even though the offer had already been updated — the next
      // 10s poll repairs the display, so swallow it here.
      const conv = await withTimeout(fetchConversation(id)).catch(() => null);
      if (conv) setConversation(conv);
      refreshMessages();
    } finally {
      respondRef.current = false;
      setRespondingId(null);
    }
  }

  async function handlePickup(e) {
    e.preventDefault();
    // Night deep check 2026-12-07: same re-check as handleOffer
    // above — the button alone enforced the verification / blocked
    // / no-longer-verified gates.
    if (!verification) {
      setError("Get verified first — only verified people can chat, make offers or book meetups.");
      return;
    }
    if (isBlocked) {
      setError("You blocked this student — unblock them below to talk again.");
      return;
    }
    if (otherNoLongerVerified) {
      setError("New offers and meetups are paused for this chat — the other person is no longer verified.");
      return;
    }
    if (!spot || !date || !time) {
      setError("Pick a spot, a date and a time for the meetup.");
      return;
    }
    // A meetup in the past used to save without complaint — and the
    // old check only compared the DATE: "today at 08:00" saved fine
    // at 15:00. Compare the full date + time against now.
    const now = new Date();
    const today = new Date();
    today.setHours(0, 0, 0, 0);
    const picked = new Date(`${date}T00:00:00`);
    if (Number.isNaN(picked.getTime())) {
      setError("Pick a valid date for the meetup.");
      return;
    }
    if (picked < today) {
      setError("That date is in the past — pick a date from today onwards.");
      return;
    }
    const pickedAt = new Date(`${date}T${time}:00`);
    if (Number.isNaN(pickedAt.getTime())) { setError("Pick a valid time for the meetup."); return; } // 2026-12-29
    if (pickedAt < now) {
      setError("That time is in the past — pick a later time today or another day.");
      return;
    }
    if (picked.getTime() - today.getTime() > 90 * 24 * 60 * 60 * 1000) {
      setError("Pick a date within the next 90 days.");
      return;
    }
    // Morning deep check 2026-12-01 (m7): synchronous ref guard —
    // the state-only savingPickup let two taps in the same tick
    // save the same pickup twice (see pickupRef above).
    if (savingPickup || pickupRef.current) return;
    pickupRef.current = true;
    setSavingPickup(true);
    setError("");
    try {
      // Morning deep check 2026-12-08: same ~15s ceiling as
      // handleSend — a hung meetup save used to leave the form
      // disabled until reload. On a timeout the meetup may have
      // been saved; the tickets refresh on the next 10s poll, so
      // wait and check them before booking again.
      let ticket;
      try {
        ticket = await withTimeout(schedulePickup(id, { spot, date, time }));
      } catch (err) {
        if (err?.message === "Timed out") {
          setError("The connection timed out — your meetup may have been saved. Wait a moment and check the tickets below before booking again.");
          return;
        }
        throw err;
      }
      if (!ticket) {
        setError(getLastChatError() || "Could not save the pickup. Try again.");
        return;
      }
      setTickets((t) => [ticket, ...t]);
      setDate("");
      setTime("");
      setShowPickup(false);
    } finally {
      pickupRef.current = false;
      setSavingPickup(false);
    }
  }

  // Night deep check 2026-12-02: a planned meetup could not be
  // cancelled at all. cancelPickupTicket throws with a plain reason
  // on failure, so catch it here and show the reason; on success
  // refresh the ticket in place (the cancelled ticket stays
  // visible, status shown — it is not removed from the list).
  async function handleCancelTicket(ticketId) {
    if (cancellingTicketId || cancelRef.current) return;
    cancelRef.current = true;
    setCancellingTicketId(ticketId);
    setError("");
    try {
      // Morning deep check 2026-12-08: same ~15s ceiling as
      // handleSend — a hung cancel used to leave the ticket
      // stuck until reload. On a timeout the cancel may have
      // landed; the tickets refresh on the next 10s poll.
      const updated = await withTimeout(cancelPickupTicket(ticketId));
      setTickets((t) => t.map((x) => (x.id === ticketId ? updated : x)));
    } catch (err) {
      setError(
        err?.message === "Timed out"
          ? "The connection timed out — your meetup may have been cancelled. Wait a moment and check the tickets below before trying again."
          : getLastChatError() || err?.message || "Could not cancel this meetup. Try again."
      );
    } finally {
      cancelRef.current = false;
      setCancellingTicketId(null);
    }
  }

  async function handleBlock() {
    if (!otherId || blockRef.current) return;
    if (isBlocked) {
      blockRef.current = true;
      setBlocking(true);
      try {
        if (await withTimeout(unblockUser(user.id, otherId)).catch(() => false)) {
          setBlockedIds((b) => b.filter((x) => x !== otherId));
        } else {
          // Night deep check 2026-12-06: unblockUser returns false
          // on failure and used to be swallowed silently — the
          // button looked done while the student stayed blocked.
          setError("Could not unblock this student — check your connection and try again.");
        }
      } finally {
        blockRef.current = false;
        setBlocking(false);
      }
      return;
    }
    if (!window.confirm("Block this student? They will not be able to start a new chat with you.")) return;
    blockRef.current = true;
    setBlocking(true);
    try {
      if (await withTimeout(blockUser(user.id, otherId)).catch(() => false)) {
        setBlockedIds((b) => [...b, otherId]);
      } else {
        // Night deep check 2026-12-06: same as the unblock path
        // above — a failed block used to look done while the
        // student could still message.
        setError("Could not block this student — check your connection and try again.");
      }
    } finally {
      blockRef.current = false;
      setBlocking(false);
    }
  }

  // Morning deep check 2026-11-30 (M11): a signed-out visit used
  // to sit on "Loading…" forever — loading starts true and the load
  // effect returns early with no user, so nothing ever cleared it.
  // Gate the spinner on `user` so the sign-in prompt below shows
  // instead (no setState-in-effect, which the linter flags).
  if (loading && user) {
    return (
      <div className="space-y-5">
        <p className="text-sm text-neutral-500">Loading chat…</p>
      </div>
    );
  }

  if (!user) {
    return (
      <div className="space-y-5">
        <EmptyState
          title="Sign in to see your chats"
          body="You need to sign in first."
          action={
            <Link to="/signin">
              <PrimaryButton>Sign in</PrimaryButton>
            </Link>
          }
        />
      </div>
    );
  }

  // Morning deep check 2026-12-01 (m8): a failed fetch gets its
  // own retry state — it is not "Chat not found". Only a first
  // load with no conversation on screen takes the full-screen
  // retry; a failed later poll shows the small note below instead
  // of blanking a chat that is already open.
  if (loadFailed && !conversation) {
    return (
      <div className="space-y-5">
        <EmptyState
          title="Could not load this chat"
          body="Check your connection and try again — the chat is still there."
          action={
            <div className="flex flex-wrap gap-2">
              <PrimaryButton
                onClick={() => {
                  // Morning deep check 2026-12-03: the retry only
                  // bumped retryTick, so the failure card stayed on
                  // screen with no feedback while the retry ran —
                  // same pattern as Home.jsx / Chat.jsx.
                  setLoading(true);
                  setLoadFailed(false);
                  setRetryTick((t) => t + 1);
                }}
              >
                Try again
              </PrimaryButton>
              <Link to="/chat">
                <GhostButton>Back to chats</GhostButton>
              </Link>
            </div>
          }
        />
      </div>
    );
  }

  if (notFound || !conversation) {
    return (
      <div className="space-y-5">
        <EmptyState
          title="Chat not found"
          body="This conversation does not exist, or the chat tables have not been switched on yet."
          action={
            <Link to="/chat">
              <PrimaryButton>Back to chats</PrimaryButton>
            </Link>
          }
        />
      </div>
    );
  }

  // (Milestone 40b) The agreed deal is live for 48 hours from
  // acceptance, then it lapses: the subtitle and the banner below
  // stop promising it, and the expired note tells both sides a
  // fresh offer is needed.
  const dealLive = agreedPriceLive(conversation.agreed_price, conversation.agreed_terms);

  if (!isParticipant) {
    return (
      <div className="space-y-5">
        <EmptyState
          title="This chat is not yours"
          body="You can only open conversations you are part of."
          action={
            <Link to="/chat">
              <PrimaryButton>Back to chats</PrimaryButton>
            </Link>
          }
        />
      </div>
    );
  }

  return (
    <div className="space-y-5 pb-24">
      <div>
        <Link to="/chat" className="text-sm font-semibold text-brown">
          ← All chats
        </Link>
        {/* Design 3: item card pinned at the top of the chat.
            No listing photo rides on the conversation row, so the
            tile is a plain item mark — never a fake photo. Buy /
            View opens the listing, where checkout lives. */}
        <div className="mt-3 flex items-center gap-3 rounded-[18px] border border-neutral-200 bg-neutral-50 p-3.5 dark:border-neutral-800 dark:bg-neutral-950">
          <span
            aria-hidden="true"
            className="flex shrink-0 items-center justify-center rounded-xl bg-neutral-200 text-xl dark:bg-neutral-800"
            style={{ height: 52, width: 52 }}
          >
            ▦
          </span>
          <div className="min-w-0 flex-1">
            <h1 className="truncate text-base font-bold">
              {listingDeal?.title || conversation.listing_title || "Listing"}
            </h1>
            <p className="text-sm font-bold text-brown">
              {formatMoney(
                dealLive ? conversation.agreed_price : (listingDeal?.price ?? conversation.listing_price),
                listingDeal?.currency || conversation.listing_currency || "NGN"
              )}
              {dealLive ? (
                <span className="font-semibold text-neutral-500"> · agreed price</span>
              ) : (
                <span className="font-semibold text-neutral-500">
                  {" "}· listed at{" "}
                  {formatMoney(listingDeal?.price ?? conversation.listing_price, listingDeal?.currency || conversation.listing_currency || "NGN")}
                </span>
              )}
            </p>
            <p className="truncate text-xs text-neutral-500">
              {conversation.buyer_id === user.id
                ? `Seller: ${displaySellerLabel(conversation.seller_label)}${sellerHandle ? ` @${sellerHandle}` : ""}${otherVerified && !sellerNoLongerVerified ? " ✓ verified" : ""}`
                : `You are the seller${otherVerified && !buyerNoLongerVerified ? " · buyer ✓ verified" : ""}`}
            </p>
          </div>
          {conversation.listing_id ? (
            <Link
              to={`/listing/${conversation.listing_id}`}
              className="pressable shrink-0 rounded-full bg-brown px-5 py-2.5 text-sm font-bold text-white"
            >
              {conversation.buyer_id === user.id ? "Buy" : "View"}
            </Link>
          ) : null}
        </div>
      </div>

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

      {dealLive ? (
        <div className="rounded-2xl border border-brown/40 bg-brown-soft p-4 text-sm">
          <p className="font-bold text-brown-dark">
            Agreed price: {formatMoney(conversation.agreed_price, conversation.listing_currency || "NGN")}
          </p>
          <p className="mt-1 text-brown-dark/80">
            You both agreed this price. Pay cash face to face (no fee) or pay through the app — the money is held until the buyer confirms delivery.
          </p>
          {/* Night deep check 2026-12-07: the banner never said the
              app payment adds fees on top — a buyer could read the
              agreed price as the total they pay. Name it plainly. */}
          <p className="mt-1 text-brown-dark/80">
            Paying through the app adds the 6% service fee (plus shipping if it is shipped) on top of this price.
          </p>
          {listingDeal?.price != null && Number(listingDeal.price) < Number(conversation.agreed_price) ? (
            <p className="mt-1 text-brown-dark/80">
              The seller lowered the asking price below your agreed price — checkout charges the lower asking price.
            </p>
          ) : null}
          {agreedTermsDrifted(conversation.agreed_terms, listingDeal) ? (
            <p className="mt-1 text-brown-dark/80">
              The seller changed the delivery details since you agreed — your deal still uses the agreed terms.
            </p>
          ) : null}
        </div>
      ) : conversation.agreed_price ? (
        <div className="rounded-2xl border border-neutral-300 bg-neutral-100 p-4 text-sm dark:border-neutral-700 dark:bg-neutral-900">
          <p className="font-bold">This deal expired</p>
          <p className="mt-1 text-neutral-500">
            You agreed a price here, but 48 hours have passed since then, so the deal has lapsed — make a fresh offer to agree a new price.
          </p>
        </div>
      ) : null}

      {isBlocked ? (
        <div className="rounded-2xl border border-neutral-300 bg-neutral-100 p-4 text-sm dark:border-neutral-700 dark:bg-neutral-900">
          <p className="font-bold">You blocked this student.</p>
          <p className="mt-1 text-neutral-500">They cannot start a new chat with you. Unblock them below to talk again.</p>
        </div>
      ) : null}

      {/* Milestone 19: buyer-only. Shown only when the other party
          is the seller and that seller is no longer a verified
          student (rejected later, or flagged). Never shown for a
          buyer, and never while the seller is still approved.
          Milestone 20 (D-1): when an open order exists for this
          chat, plain messages still work for that order — only new
          offers and meetups are paused. */}
      {sellerNoLongerVerified ? (
        <div className="rounded-2xl border border-neutral-300 bg-neutral-100 p-4 text-sm dark:border-neutral-700 dark:bg-neutral-900">
          <p className="font-bold">This seller is no longer verified</p>
          <p className="mt-1 text-neutral-500">
            {hasOpenOrder
              ? "Messages still work for your open order, so you can arrange delivery with the seller. New offers and meetups are paused for this chat."
              : "New messages, offers and meetups are paused for this chat. Any order you already placed will still run to completion."}
          </p>
        </div>
      ) : null}

      {/* Night deep check 2026-12-06: the mirror of the buyer-only
          banner above — shown only for the seller, when the buyer is
          no longer verified. Same open-order rule: plain messages
          still work for an open order, offers and meetups pause. */}
      {buyerNoLongerVerified ? (
        <div className="rounded-2xl border border-neutral-300 bg-neutral-100 p-4 text-sm dark:border-neutral-700 dark:bg-neutral-900">
          <p className="font-bold">This buyer is no longer verified</p>
          <p className="mt-1 text-neutral-500">
            {hasOpenOrder
              ? "Messages still work for your open order, so you can arrange delivery with the buyer. New offers and meetups are paused for this chat."
              : "New messages, offers and meetups are paused for this chat. Any order already placed will still run to completion."}
          </p>
        </div>
      ) : null}

      {error ? <p className="text-sm font-semibold text-red-700">{error}</p> : null}
      {loadFailed ? (
        <p className="text-sm text-neutral-500">
          Could not refresh this chat — check your connection. It will try again on its own.
        </p>
      ) : null}

      {/* Morning deep check 2026-12-01 (m8): a failed messages
          read shows a retry note instead of "No messages yet". */}
      {messagesRetrying ? (
        <p className="text-sm text-neutral-500">Retrying…</p>
      ) : messagesError ? (
        <p className="text-sm text-neutral-500">
          {messagesError}{" "}
          <button type="button" className="font-semibold text-brown underline" onClick={() => { setMessagesError(""); setMessagesRetrying(true); setRetryTick((t) => t + 1); }}>
            Try again
          </button>
        </p>
      ) : null}

      {/* Messages */}
      <div className="space-y-3">
        {messages.length === 0 ? (
          <p className="text-sm text-neutral-500">
            No messages yet. Say hello — agree the price and where to meet before you pay anything.
          </p>
        ) : (
          messages.map((m, i) => {
            const mine = m.sender_id === user.id;
            const showDay =
              i === 0 || dayLabel(messages[i - 1].created_at) !== dayLabel(m.created_at);
            const daySep = showDay ? (
              <p className="py-1 text-center text-xs font-semibold text-neutral-400">
                {dayLabel(m.created_at)}
              </p>
            ) : null;
            if (m.kind === "offer") {
              // Bargain price: a bargain offer is a plain offer
              // whose body reads "Bargain completed at …" (see
              // sendOffer) — the card says so, and the accept
              // button says Confirm, because the price only locks
              // once the other side confirms it. Everything else
              // (expiry, verification, blocked) is the same as a
              // plain offer.
              const isBargain =
                typeof m.body === "string" && m.body.startsWith("Bargain completed at");
              // Milestone 19: a pending offer cannot be answered
              // once either side is no longer verified — the
              // buttons hide instead of failing on tap.
              // Night deep check 2026-12-02: a blocked student
              // still saw Accept/Decline — the tap always failed
              // via respondOffer's block check, so hide them here
              // like the offer/pickup buttons below already do.
              // Night deep check 2026-12-03: a pending offer older
              // than 7 days can no longer be accepted (respondOffer
              // refuses it, and the server refuses it too once
              // milestone-35 runs) — hide the buttons instead of
              // letting the tap fail, and say so below.
              const offerAgeMs = m.created_at ? nowMs - new Date(m.created_at).getTime() : 0;
              const offerExpired = Number.isFinite(offerAgeMs) && offerAgeMs > OFFER_EXPIRY_DAYS * 24 * 60 * 60 * 1000;
              const canRespond = !mine && m.offer_status === "pending" && !otherNoLongerVerified && !isBlocked && !offerExpired && hasOpenOrder === false;
              // 2027-01-02: Decline is always available on a pending
              // offer (expired, blocked, unverified, open/unknown
              // order) — only Accept is gated. Withdraw (mine,
              // below) was already always shown.
              const canDecline = !mine && m.offer_status === "pending";
              return (
                <div key={m.id} className="space-y-3">
                  {daySep}
                <div
                  className={`rounded-[18px] border p-4 ${
                    mine
                      ? "ml-8 border-neutral-200 bg-neutral-50 dark:border-neutral-800 dark:bg-neutral-950"
                      : "mr-8 border-brown/40 bg-brown-soft"
                  }`}
                >
                  <p className="text-xs font-semibold text-neutral-500">
                    {mine
                      ? isBargain
                        ? "Your bargain price"
                        : "Your offer"
                      : isBargain
                        ? "Bargain price from the other person"
                        : "Offer from the other person"}
                  </p>
                  <p className="mt-1 text-lg font-bold">{formatMoney(m.offer_amount, conversation.listing_currency || "NGN")}</p>
                  <p className="text-sm text-neutral-500">
                    {m.offer_status === "pending"
                      ? "Waiting for a reply"
                      : m.offer_status === "accepted"
                        ? // Night deep check 2026-12-07: the card used
                          // to say "this is now the agreed price"
                          // from the row alone — after the 48-hour
                          // deal lapsed (or a newer deal replaced
                          // it) that was wrong. The agreed-price
                          // wording shows only when this offer IS the
                          // live deal (same amount as the
                          // conversation's agreed price, deal still
                          // live — the banner above is the truth).
                          dealLive && m.offer_amount === conversation.agreed_price
                          ? isBargain
                            ? "Confirmed — this is now the agreed price"
                            : "Accepted — this is now the agreed price"
                          : dealLive
                            ? "Accepted — a newer deal replaced this one"
                            : "Accepted — this deal has expired"
                        : "Declined"}
                    {" · "}
                    {timeAgo(m.created_at)}
                  </p>
                  {mine && m.offer_status === "pending" ? ( // 2026-12-30 expired offers stay withdrawable
                    <div className="mt-3">
                      <GhostButton disabled={respondingId === m.id} onClick={() => handleRespond(m.id, "declined")}>
                        {respondingId === m.id ? "Saving…" : "Withdraw offer"}
                      </GhostButton>
                    </div>
                  ) : null}
                  {canDecline && !canRespond ? (
                    <div className="mt-3">
                      <GhostButton disabled={respondingId === m.id} onClick={() => handleRespond(m.id, "declined")}>
                        {respondingId === m.id ? "Saving…" : offerExpired ? "Decline expired offer" : "Decline"}
                      </GhostButton>
                    </div>
                  ) : null}
                  {canRespond ? (
                    <div className="mt-3 flex gap-2">
                      <PrimaryButton disabled={respondingId === m.id} onClick={() => handleRespond(m.id, "accepted")}>
                        {respondingId === m.id ? "Saving…" : isBargain ? "Confirm bargain" : "Accept offer"}
                      </PrimaryButton>
                      <GhostButton disabled={respondingId === m.id} onClick={() => handleRespond(m.id, "declined")}>
                        Decline
                      </GhostButton>
                    </div>
                  ) : null}
                  {/* Night deep check 2026-12-07: the 7-day note
                      used to render only for the OTHER side's
                      offer — your own expired offer sat on "Waiting
                      for a reply" for ever. Show it for both sides. */}
                  {m.offer_status === "pending" && offerExpired ? (
                    <p className="mt-3 text-sm text-neutral-500">
                      {mine
                        ? "This offer is over 7 days old — send a fresh offer."
                        : "This offer is over 7 days old — ask for a fresh offer."}
                    </p>
                  ) : null}
                </div>
                </div>
              );
            }
            // Read tick from the other side's real last-read stamp
            // on the conversation row — ✓ sent, ✓✓ seen.
            const otherReadAt =
              conversation.buyer_id === user.id
                ? conversation.seller_last_read_at
                : conversation.buyer_last_read_at;
            const seen =
              mine && otherReadAt && new Date(m.created_at) <= new Date(otherReadAt);
            return (
              <div key={m.id} className="space-y-3">
                {daySep}
                <div className={`fx-bubble flex ${mine ? "justify-end" : "justify-start"}`}>
                  <div
                    className={`max-w-[80%] rounded-[18px] px-4 py-3 text-sm leading-relaxed ${
                      mine
                        ? "rounded-br-md bg-brown text-white"
                        : "rounded-bl-md border border-neutral-200 bg-neutral-100 dark:border-neutral-800 dark:bg-neutral-900"
                    }`}
                  >
                    <p className="whitespace-pre-wrap break-words">{m.body}</p>
                    <p
                      className={`mt-1 text-right text-[11px] ${
                        mine ? "text-white/75" : "text-neutral-400"
                      }`}
                    >
                      {clockTime(m.created_at)}
                      {mine ? (seen ? " ✓✓" : " ✓") : ""}
                    </p>
                  </div>
                </div>
              </div>
            );
          })
        )}
      </div>

      {/* Quick replies */}
      <div className="flex flex-wrap gap-2">
        {QUICK_REPLIES.map((q) => (
          <button
            key={q}
            type="button"
            onClick={() => setDraft(q)}
            className="rounded-full border border-neutral-300 px-3 py-1.5 text-sm font-semibold dark:border-neutral-700"
          >
            {q}
          </button>
        ))}
      </div>

      {/* Message input — Milestone 20 (D-1): stays open while an
          open order exists for this chat, even when the seller is
          no longer verified, so delivery can still be coordinated.
          Offers and meetups below stay paused. */}
      {/* Design 3 action pills — wired to the existing offer /
          bargain / meetup handlers below. There is no photo
          message kind in chat yet, so no fake Send-photo pill. */}
      <div className="flex gap-2.5">
        <button
          type="button"
          disabled={!verification || isBlocked || otherNoLongerVerified || hasOpenOrder !== false}
          onClick={() => {
            setBargainMode(true);
            setShowOffer(true);
          }}
          className="pressable min-h-11 flex-1 rounded-full border border-brown px-4 text-sm font-bold text-brown disabled:cursor-not-allowed disabled:opacity-50"
        >
          Bargain {currencySymbol(conversation.listing_currency || "NGN").trim() || "₦"}
        </button>
        <button
          type="button"
          disabled={!verification || isBlocked || otherNoLongerVerified}
          onClick={() => setShowPickup(true)}
          className="pressable min-h-11 flex-1 rounded-full border border-neutral-300 px-4 text-sm font-bold disabled:cursor-not-allowed disabled:opacity-50 dark:border-neutral-700"
        >
          Plan meetup
        </button>
      </div>

      <ScamShield text={draft} />
      {/* Warn the person RECEIVING a scam message too, not only the sender. */}
      <ScamShield text={messages.filter((m) => m.sender_id !== user.id).slice(-5).map((m) => m.body).join(" \n ")} />
      <form onSubmit={handleSend} className="flex items-center gap-2.5">
        <input
          className="min-h-12 flex-1 rounded-full border border-neutral-300 bg-white px-5 text-base focus:border-brown focus:shadow-[0_0_0_3px_rgb(255_107_74/0.18)] dark:border-neutral-700 dark:bg-[#0F172A] sm:text-sm"
          value={draft}
          onChange={(e) => setDraft(e.target.value.slice(0, MAX_MESSAGE_LENGTH))}
          placeholder="Message…"
          aria-label="Write a message"
          maxLength={MAX_MESSAGE_LENGTH}
          // Night deep check 2026-11-29: the box used to stay enabled
          // for an unverified viewer even though the banner above
          // says only verified people can chat — typing then failed
          // on send. Disable it until verification is approved.
          disabled={!verification || isBlocked || (otherNoLongerVerified && !hasOpenOrder)}
        />
        <button
          type="submit"
          aria-label="Send message"
          disabled={sending || !draft.trim() || !verification || isBlocked || (otherNoLongerVerified && !hasOpenOrder)}
          className="pressable flex h-12 w-12 shrink-0 items-center justify-center rounded-full bg-brown text-lg text-white shadow-[0_2px_10px_rgb(11_60_109/0.3)] disabled:cursor-not-allowed disabled:opacity-50"
        >
          ➤
        </button>
      </form>

      {/* Offer — and bargain price: the same offer flow, opened
          in bargain mode by the "Bargain completed" button (or the
          listing page's Bargain button). The price only locks once
          the other side confirms it — see sendOffer. */}
      <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        {isBlocked ? (
          <p className="text-sm text-neutral-500">You blocked this student — unblock them below to make an offer.</p>
        ) : null}
        {showOffer ? (
          <form onSubmit={handleOffer} className="flex flex-wrap items-end gap-2">
            <label className="flex-1 text-sm font-semibold">
              {bargainMode
                ? `Bargain completed at what price? (${currencySymbol(conversation?.listing_currency || "NGN").trim() || "₦"})`
                : `Your offer (${currencySymbol(conversation?.listing_currency || "NGN").trim() || "₦"})`}
              <input
                className={inputCls}
                type="number"
                min="1"
                value={offerAmount}
                onChange={(e) => setOfferAmount(e.target.value)}
                placeholder="e.g. 45000"
              />
            </label>
            <PrimaryButton type="submit" busy={sending} busyLabel="Sending…" disabled={!verification || isBlocked || otherNoLongerVerified || hasOpenOrder !== false}>
              {bargainMode ? "Send bargain price" : "Send offer"}
            </PrimaryButton>
            <GhostButton
              type="button"
              onClick={() => {
                setShowOffer(false);
                setBargainMode(false);
              }}
            >
              Cancel
            </GhostButton>
            {bargainMode ? (
              <p className="w-full text-sm text-neutral-500">
                The other person confirms it first — the price only locks after they confirm. Paying
                through the app adds the 6% service fee on top; cash face-to-face has no fee.
              </p>
            ) : null}
            {hasOpenOrder === true ? (
              <p className="w-full text-sm text-neutral-500">An order is already open for this item — offers pause until it finishes.</p>
            ) : hasOpenOrder !== false ? (
              <p className="w-full text-sm text-neutral-500">Checking whether an order is already open for this item — offers unlock once that check finishes.</p>
            ) : null}
          </form>
        ) : (
          <>
          <div className="flex flex-wrap gap-2">
            <GhostButton
              onClick={() => {
                setBargainMode(false);
                setShowOffer(true);
              }}
              disabled={!verification || isBlocked || otherNoLongerVerified || hasOpenOrder !== false}
            >
              Make an offer
            </GhostButton>
            <GhostButton
              onClick={() => {
                setBargainMode(true);
                setShowOffer(true);
              }}
              disabled={!verification || isBlocked || otherNoLongerVerified || hasOpenOrder !== false}
            >
              Bargain completed
            </GhostButton>
          </div>
          {/* Night deep check 2026-12-09: offers stay live while an
              order is open, but the backend always refuses them
              (the listing is reserved, not active) — a wasted tap
              and a refused error. Pause them with a plain note
              instead. Pickup planning stays live: it is how the
              open order's meetup gets planned. */}
          {hasOpenOrder === true ? (
            <p className="mt-2 text-sm text-neutral-500">
              An order is already open for this item — offers pause until it finishes.
            </p>
          ) : hasOpenOrder !== false ? (
            <p className="mt-2 text-sm text-neutral-500">
              Checking whether an order is already open for this item — offers unlock once that check finishes.
            </p>
          ) : null}
          </>
        )}
      </div>

      {/* Schedule pickup */}
      <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
        <div className="flex items-center justify-between gap-2">
          <h2 className="font-bold">Schedule pickup</h2>
          <GhostButton onClick={() => setShowPickup((s) => !s)} disabled={!verification || isBlocked || otherNoLongerVerified}>
            {showPickup ? "Close" : "Plan a meetup"}
          </GhostButton>
        </div>
        <p className="mt-1 text-sm text-neutral-500">
          Pickup tickets are for agreeing where and when to meet. The seller-code handoff that proves
          the item changed hands happens on the order page — the buyer scans the seller's code there.
        </p>
        {showPickup ? (
          <form onSubmit={handlePickup} className="mt-3 space-y-3">
            <label className="block text-sm font-semibold">
              Safe meetup spot
              <select className={inputCls} value={spot} onChange={(e) => setSpot(e.target.value)}>
                {spotOptions.map((s) => (
                  <option key={s} value={s}>
                    {s}
                  </option>
                ))}
              </select>
            </label>
            <div className="flex gap-2">
              <label className="flex-1 text-sm font-semibold">
                Date
                <input className={inputCls} type="date" value={date} onChange={(e) => setDate(e.target.value)} />
              </label>
              <label className="flex-1 text-sm font-semibold">
                Time
                <input className={inputCls} type="time" value={time} onChange={(e) => setTime(e.target.value)} />
              </label>
            </div>
            <PrimaryButton type="submit" disabled={savingPickup || !verification || isBlocked || otherNoLongerVerified}>
              {savingPickup ? "Saving…" : "Save pickup"}
            </PrimaryButton>
          </form>
        ) : null}
        {tickets.length > 0 ? (
          <ul className="mt-3 space-y-2">
            {tickets.map((t) => (
              <li
                key={t.id}
                className="flex items-center justify-between gap-2 rounded-xl border border-neutral-200 px-3 py-2 text-sm dark:border-neutral-800"
              >
                <span>
                  <span className="font-semibold">{t.meetup_spot}</span> · {t.date} at {t.time} ·{" "}
                  <span className="text-neutral-500">{t.status}</span>
                </span>
                {/* Night deep check 2026-12-02: a planned meetup
                    can be cancelled — the cancelled ticket stays
                    in the list with its status shown. */}
                {t.status === "scheduled" ? (
                  <GhostButton className="shrink-0 px-3 py-1 text-xs" disabled={cancellingTicketId === t.id} onClick={() => handleCancelTicket(t.id)}>
                    {cancellingTicketId === t.id ? "Cancelling…" : "Cancel"}
                  </GhostButton>
                ) : null}
              </li>
            ))}
          </ul>
        ) : null}
      </div>

      <div className="flex justify-between gap-2">
        <GhostButton onClick={handleBlock} disabled={blocking}>
          {blocking ? "Saving…" : isBlocked ? "Unblock student" : "Block student"}
        </GhostButton>
        <p className="text-xs text-neutral-400">
          Need help? Support: pulsemarketsupport@gmail.com
        </p>
      </div>
    </div>
  );
}
