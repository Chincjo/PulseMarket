-- ===========================================================================
-- Milestone 40 — Agreed-terms snapshot (D-M3 fix).
--   Source: the Dec 6 morning deep check ("Agreed-deal fee-forcing")
--   and Richard's approval to build the snapshot (2026-12-06).
--   Every carried-forward function was taken from its LATEST
--   defining milestone file with ONLY the marked lines changed
--   (verified by diff — see the build log): §2 M36 §16, §3 M38 §3,
--   §4 M36 §12. create or replace keeps the existing trigger
--   bindings everywhere except §3 and §4, where the triggers are
--   re-created exactly as in the source (same name, same timing).
--
--   The problem: after a price was agreed in chat but before
--   checkout (no order yet), the seller could change the deal
--   fields — delivery method, courier, meetup spot, ships-to —
--   and checkout then refused cash (canMeet false) and forced held
--   payment plus fees, while the chat banner still promised cash
--   with no fee. Narrowing ships-to could strand the deal entirely.
--   The deal-field freeze only fires once an order exists, so the
--   agreed-but-not-yet-ordered window was unprotected. A listing
--   freeze was rejected Dec 5: the agreed price lingers after an
--   order is released, so a freeze could trap the seller's edits
--   forever.
--
--   The fix: when an offer is accepted, respond_offer (§2) saves a
--   snapshot of the deal as agreed — price (the OFFER amount),
--   delivery_methods, ships_to, courier, meetup_spot, accepted_at
--   — on conversations.agreed_terms (§1), beside the agreed price.
--   Checkout and createOrder read the SNAPSHOT, not the live
--   listing, so later listing edits do not move the deal. A new
--   offer accept writes a fresh snapshot. Cancelling the order
--   clears it with the agreed price (§4). After an order is
--   created, the order row is the record. Each snapshot field
--   applies only when present — a missing field falls back to the
--   live listing, so an older listing with no courier never becomes
--   un-orderable. The price is stored for the record only:
--   checkout still charges min(agreed price, listing price), so a
--   seller who LOWERED the price after the agreement still charges
--   the lower price. The 7-day offer-expiry rule bounds when a
--   snapshot can be CREATED (a stale offer cannot be accepted).
--   The accepted deal itself lives 48 hours from acceptance
--   (Richard, 2026-12-06): after that the snapshot is treated as
--   absent, checkout and createOrder fall back to the live
--   listing, the chat banner shows the deal as expired, and a
--   fresh offer is needed. The server enforces the same 48 hours
--   in §3, so a direct API call cannot use a lapsed agreed price
--   either. The chat shows a drift line when the seller changed
--   the delivery since the agreement ("the seller changed the
--   delivery details since you agreed — your deal still uses the
--   agreed terms").
--
--   §1 — conversations.agreed_terms (jsonb) is added. Idempotent.
--   §2 — respond_offer writes the snapshot at accept time, from
--     the same locked listing read the M30 check already does.
--   §3 — pm_validate_order_insert enforces the snapshot: the
--     delivery method must be one the snapshot offers, the
--     ships-to rule is the snapshot's, and a shipping order must
--     carry the agreed transport. The snapshot's price must equal
--     the agreed price (the tie that it is genuine). The shape
--     checks run in two steps so a garbage price can never reach
--     the cast. A snapshot older than 48 hours is treated as
--     absent (the live listing governs), a snapshot with no usable
--     accept time or one dated in the future is refused, and an
--     agreed price only prices an order while its deal is live.
--   §4 — pm_clear_agreed_price_on_order_cancel also clears the
--     snapshot, so a cancelled deal leaves nothing stale behind.
--   §5 — the snapshot column is revoked from the app roles, so
--     only the accept flow can write it: respond_offer (§2) and
--     the cancel-clear trigger (§4) are SECURITY DEFINER and
--     still write it; the app's legacy respondOffer path sets the
--     agreed price only (see chat.js). A direct update that sets
--     agreed_terms now fails with a permission error; an update
--     that does not touch the column is unaffected.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to
--      bottom, AFTER milestone-39.sql is live (M39 ran
--      2026-12-06 07:29 WAT). M37 and M38 ran live 2026-12-05 and
--      M31–M36 ran live earlier — NEVER re-run any of them, and
--      NEVER re-run milestone-7.sql or milestone-10.sql …
--      milestone-17.sql after later milestones are live. NEVER
--      re-run milestone-33.sql after milestone-34.sql or
--      milestone-36.sql have run (it would downgrade
--      pm_validate_ledger_insert). This file itself is idempotent
--      (add column if not exists; create or replace — a re-run
--      installs the same bodies again), BUT NEVER re-run this file
--      after milestone-42.sql ran: M42 §6 replaced
--      pm_validate_order_insert with the grace-aware version, and
--      re-running M40 would install the pre-grace version and
--      refuse every grace order. Run it once and check the
--      verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   The triggers below run as the SIGNED-IN user when called from
--   the app, but in the SQL Editor there is no signed-in user
--   (auth.uid() is null), so a raw test would skip every check.
--   For EVERY step below, act as a user first, in the SAME session,
--   with:
--     select set_config('request.jwt.claims',
--       '{"sub":"<user-uuid>","email":"<that-user-email>"}', false);
--   and reset it afterwards with:
--     select set_config('request.jwt.claims', '', false);
--   (The M38 header's 'V3–V5 need no JWT' is wrong — all three M38
--   triggers return NEW when auth.uid() is null, so without the
--   preamble V3/V4 pass vacuously and V5 fails outright. Use the
--   preamble for every step here too.)
--   These steps need the two-account test (a real offer accepted
--   in the app, then a real order) — they stay DEFERRED until the
--   buyer account is verified and the test runs. Do NOT run them
--   raw: a raw insert would create a real order.
--   V1  Accept an offer in the app (buyer rico76936, seller
--         rio-8350, test listing): select agreed_price,
--         agreed_terms from public.conversations where id =
--         '<the conversation id>'; expect agreed_terms with
--         price = the offer amount, delivery_methods / ships_to /
--         courier / meetup_spot matching the listing as it stood
--         at accept time, and accepted_at set.
--   V2  As the seller, change the listing's delivery_methods to
--         shipping-only (direct update — no open order yet, so
--         the freeze does not fire). As the BUYER, open checkout:
--         cash / meet in person must still be offered and the
--         reserve must succeed as a meetup order at the agreed
--         price. As a SECOND buyer with no agreement, open the
--         same checkout: only shipping is offered (proves the
--         live listing really changed, and only the agreed deal
--         is protected).
--   V3  Cancel the test order: select agreed_price, agreed_terms
--         from the conversation; expect BOTH null.
--   V4  Phone check: with an agreement in place, change the
--         listing's delivery details as the seller, open the chat
--         as the buyer — the banner must show "The seller changed
--         the delivery details since you agreed — your deal still
--         uses the agreed terms." Checkout must still use the
--         agreed terms.
--   V5  48-hour expiry (needs a second agreement, or the same one
--         aged by hand): accept an offer, then as the team move
--         its snapshot 49 hours back with
--           update public.conversations
--           set agreed_terms = jsonb_set(agreed_terms,
--             '{accepted_at}', to_jsonb(now() - interval '49 hours'))
--           where id = '<the conversation id>';
--         open checkout as the buyer — the agreed price must be
--         gone and the delivery must come from the live listing;
--         open the chat — the banner must say the deal expired.
--         A direct order insert priced at the agreed price must
--         now be refused ("The order price must match...").
--   V6  Edit-block: as the buyer, try a direct update of the
--         snapshot (SQL Editor as the user, or the API) —
--           update public.conversations
--           set agreed_terms = '{"price": 1}' where id = '...';
--         expect a permission error. Then accept a fresh offer in
--         the app and confirm the snapshot IS written (the RPC
--         still writes it) — V1 again.
-- ===========================================================================
-- ===========================================================================
-- §1) The snapshot column. Idempotent: a re-run adds nothing.
-- ===========================================================================
alter table public.conversations
  add column if not exists agreed_terms jsonb;

-- ===========================================================================
-- §2) M36 §16 — respond_offer(), carried forward from
--   supabase/milestone-36.sql §16 (the latest definition)
--   with THREE changes, marked (M40) and verified by diff:
--   the deal fields are read at accept time, and the
--   snapshot is written beside the agreed price.
-- ===========================================================================
create or replace function public.respond_offer(p_message_id uuid, p_status text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller uuid := auth.uid();
  v_msg public.messages%rowtype;
  v_buyer uuid;
  v_seller uuid;
  v_conv_id uuid;
  v_listing_id uuid;
  v_listing_status text;
  -- (M40) The deal fields read at accept time, for the agreed-terms
  -- snapshot written below.
  v_listing_price numeric;
  v_listing_methods text[];
  v_listing_ships_to text;
  v_listing_courier text;
  v_listing_meetup_spot text;
begin
  if p_message_id is null then
    raise exception 'An answer needs an offer.';
  end if;
  if p_status not in ('accepted', 'declined') then
    raise exception 'An offer can only be accepted or declined.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to answer this offer.';
  end if;

  -- (Milestone 23) Lock the conversation row FIRST, then the
  -- message row. The old order (message first, conversation
  -- second) could deadlock on two opposite accepts: each locked a
  -- different message row, then each waited on the other's lock
  -- (one on the conversation row, one on the message row in the
  -- mass-decline below). Locking the conversation first
  -- serialises all answers in one conversation. The message is
  -- still re-checked after its lock below, because another answer
  -- could have landed between the unlocked read here and the
  -- message lock.
  select conversation_id into v_conv_id
  from public.messages
  where id = p_message_id;
  if v_conv_id is null then
    raise exception 'Offer not found.';
  end if;
  select buyer_id, seller_id, listing_id into v_buyer, v_seller, v_listing_id
  from public.conversations
  where id = v_conv_id
  for update;
  if v_buyer is null then
    raise exception 'That offer has no conversation.';
  end if;

  -- Lock the message row: concurrent answers queue here, so
  -- only the first one sees 'pending'.
  select * into v_msg
  from public.messages
  where id = p_message_id
  for update;

  if not found then
    raise exception 'Offer not found.';
  end if;
  if v_msg.kind <> 'offer' then
    raise exception 'Only an offer can be accepted or declined.';
  end if;
  if coalesce(v_msg.offer_status, '') <> 'pending' then
    raise exception 'This offer was already answered.';
  end if;
  if v_msg.offer_amount is null then
    raise exception 'This offer has no amount to accept or decline.';
  end if;
  -- (M21) A ₦0 offer must never be accepted: it would set
  -- agreed_price = 0, which the order insert then refuses, leaving
  -- a stuck agreed price. Declining it is still allowed.
  if p_status = 'accepted' and v_msg.offer_amount <= 0 then
    raise exception 'An offer must be more than ₦0 to accept.';
  end if;
  -- (M28) The above-asking refusal at ACCEPT time is removed. The
  -- app still refuses an above-asking offer when it is SENT
  -- (chat.js sendOffer), and the offer amount is the buyer's own
  -- committed number — but if the seller lowers the price AFTER
  -- the offer, the honest accept was refused even though the offer
  -- was valid when sent. The buyer can never be overcharged by
  -- this: createOrder charges min(agreed price, listing price).
  -- (Milestone 23) The conversation row is already locked above
  -- (before the message row) — see the lock-order note there.
  if v_caller <> v_buyer and v_caller <> v_seller then
    raise exception 'Only a participant of this chat can answer an offer.';
  end if;
  -- (M28) A sender may decline (withdraw) their own offer — the
  -- message-update trigger already allows it, but this RPC refused
  -- both accept and decline, so withdrawing your own offer through
  -- the RPC was impossible. Withdrawal only ever removes an offer,
  -- so it returns early here, before the blocked / verification
  -- gates below (which are for answering someone else's offer).
  -- Accepting your own offer stays refused.
  if v_caller = v_msg.sender_id then
    if p_status = 'accepted' then
      raise exception 'You cannot accept your own offer.';
    end if;
    update public.messages
    set offer_status = 'declined'
    where id = v_msg.id;
    return;
  end if;
  -- (M36, moved from above the participant check — M35 put it
  -- first) Authorisation errors come first: a stranger, or the
  -- offer's own sender, gets their own error, not the stale-offer
  -- one. The check itself is unchanged: a stale offer must never
  -- be accepted — the app refuses offers over 7 days old (chat.js
  -- respondOffer), but a phone clock set back, or a direct RPC
  -- call, could accept a 3-week-old offer on a repriced item and
  -- set agreed_price to the stale discount. Server now() is the
  -- clock here, never the caller's. Declines skip this check
  -- entirely — withdrawing your own offer must always work (the
  -- self-decline early return above runs before this check). A
  -- missing created_at fails open (the comparison is NULL), same
  -- as the app rule.
  if p_status = 'accepted'
    and v_msg.created_at is not null
    and v_msg.created_at < now() - interval '7 days' then
    raise exception 'This offer is over 7 days old — ask for a fresh offer.';
  end if;
  -- Blocked students cannot answer offers (M18 §10, same rule as
  -- the message-update trigger).
  if exists (
    select 1 from public.blocked_users b
    where (b.blocker_id = v_buyer and b.blocked_id = v_seller)
       or (b.blocker_id = v_seller and b.blocked_id = v_buyer)
  ) then
    raise exception 'You cannot answer an offer in a chat with a blocked student.';
  end if;
  -- Offer answers stay gated even when the chat has an open order
  -- (D-1 exempts plain messages only).
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'You cannot answer this offer — one of the students in this chat is no longer verified.';
  end if;

  -- (Milestone 24) A price already agreed cannot be overwritten
  -- by accepting a later offer: the mass-decline below only
  -- declines offers pending AT accept time, so an offer sent after
  -- the agreement (a direct API call — the app refuses them in
  -- sendOffer) could otherwise move the agreed price. The earlier
  -- accepted offer stands; decline the new one instead. (An
  -- already-accepted offer can never reach here: it is not
  -- 'pending', so the check above refuses it.)
  if p_status = 'accepted' then
    if exists (
      select 1 from public.conversations
      where id = v_conv_id and agreed_price is not null
    ) then
      raise exception 'A price was already agreed for this item — no more offers can be accepted.';
    end if;
  end if;

  -- (M30) An offer can only be ACCEPTED while the listing is still
  -- on the market. A second conversation could accept its offer
  -- after buyer A had already reserved the item, and the stale
  -- agreed price became usable if buyer A's order was later
  -- cancelled. The app refuses it first (chat.js respondOffer);
  -- this is the server backstop, including for direct RPC calls.
  -- The listing row is locked FOR UPDATE so a concurrent accept
  -- and a reservation serialise (the order-insert trigger locks
  -- the same row). Declines skip this check entirely — a
  -- withdrawal must always work.
  if p_status = 'accepted' then
    -- (M40) Read the deal fields with the same locked read, so the
    -- snapshot below is the listing as it stands at accept time.
    select status, price, delivery_methods, ships_to, courier, meetup_spot
      into v_listing_status, v_listing_price, v_listing_methods, v_listing_ships_to, v_listing_courier, v_listing_meetup_spot
    from public.listings where id = v_listing_id for update;
    if v_listing_status is null then
      raise exception 'That item no longer exists.';
    end if;
    if v_listing_status <> 'active' then
      raise exception 'This item is no longer available — the offer cannot be accepted.';
    end if;
    if exists (
      select 1 from public.orders o
      where o.listing_id = v_listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      raise exception 'This item already has an open order — the offer cannot be accepted.';
    end if;
  end if;

  -- Flip the offer first: the conversation-update trigger requires
  -- a matching accepted offer before it lets the agreed price move.
  update public.messages
  set offer_status = p_status
  where id = v_msg.id;

  if p_status = 'accepted' then
    -- (M40) Snapshot the deal as agreed: the offer amount (the
    -- agreed price), the delivery methods, ships-to, courier and
    -- meetup spot, as they stand right now. Checkout and
    -- createOrder read this snapshot, not the live listing, so a
    -- seller changing the delivery details after the agreement
    -- cannot move the deal. A field the listing has nothing to say
    -- about (no courier, no methods) is stored null, and the app
    -- falls back to the live listing for it. The price stored is
    -- the OFFER amount, not the listing price — the two differ
    -- whenever the offer is below asking, and the snapshot must
    -- match the agreed price it sits beside.
    update public.conversations
    set agreed_price = v_msg.offer_amount,
        agreed_terms = jsonb_build_object(
          'price', v_msg.offer_amount,
          'delivery_methods', to_jsonb(v_listing_methods),
          'ships_to', v_listing_ships_to,
          'courier', v_listing_courier,
          'meetup_spot', v_listing_meetup_spot,
          'accepted_at', now()
        )
    where id = v_msg.conversation_id;
    -- (M22) Answer ALL other pending offers in this conversation,
    -- including ones this caller sent, so only one offer can stand
    -- accepted at a time. (M21 declined only the other student's:
    -- your own pending offers stayed open and the other student
    -- could still accept one, leaving two 'accepted' offers. The
    -- message-update trigger now lets a sender decline — withdraw —
    -- their own offer, so this no longer rolls the accept back.)
    update public.messages
    set offer_status = 'declined'
    where conversation_id = v_msg.conversation_id
      and kind = 'offer'
      and coalesce(offer_status, '') = 'pending'
      and id <> v_msg.id;
  end if;
  -- A decline flips the message only (above). A pending offer never
  -- set the agreed price, so nothing is cleared: an agreed price
  -- equal to this amount belongs to a different, still-valid accepted
  -- offer and must stay. Clearing it here would raise 'An agreed
  -- price cannot be removed.' from the conversation trigger and roll
  -- the whole answer back, stranding the offer as pending forever.
end;
$$;

-- ===========================================================================
-- §3) M38 §3 — pm_validate_order_insert(), carried forward
--   from supabase/milestone-38.sql §3 (the latest
--   definition) with EIGHT changes, marked (M40) /
--   (M40b) and verified by diff: the snapshot is read
--   and checked, the delivery / ships-to / courier
--   checks run against it when one exists, and a deal
--   older than 48 hours is treated as absent. The
--   trigger is re-created, as in M38.
-- ===========================================================================
create or replace function public.pm_validate_order_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_listing public.listings%rowtype;
  v_service integer;
  v_secure integer;
  -- (M40) The agreed-terms snapshot for this buyer / seller /
  -- listing, when a deal was agreed. Read once below and reused by
  -- the delivery checks.
  v_terms jsonb;
  v_agreed_price integer;
  v_term_methods text[];
  v_term_ships_to text;
  v_term_courier text;
  -- (M40b) The accept time of the snapshot, for the 48-hour
  -- deal expiry below.
  v_accepted_at timestamptz;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.status is distinct from 'reserved' then
    raise exception 'A new order always starts as reserved.';
  end if;
  if NEW.buyer_id is distinct from auth.uid() then
    raise exception 'An order can only be placed as yourself.';
  end if;
  if NEW.buyer_id = NEW.seller_id then
    raise exception 'You cannot buy your own listing.';
  end if;
  if NEW.seller_code is not null then
    raise exception 'Seller codes are stored in the handoff table, not on the order.';
  end if;
  if NEW.delivery_pin is not null then
    raise exception 'A new order has no delivery PIN yet.';
  end if;
  if coalesce(NEW.frozen, false) then
    raise exception 'A new order is never frozen.';
  end if;
  if coalesce(NEW.code_attempts, 0) <> 0
    or coalesce(NEW.handoff_locked, false)
    or NEW.handoff_scanned_at is not null
    or NEW.handoff_photo_buyer is not null
    or NEW.handoff_photo_seller is not null
    or coalesce(NEW.buyer_confirmed, false)
    or coalesce(NEW.seller_confirmed, false)
    or coalesce(NEW.shipping_advance_released, false)
    or NEW.return_status is not null
    -- (M36) Shipping / rider / return history must also start
    -- empty: a new order cannot already carry a waybill, a
    -- receipt, a driver, a rider, shipping-proof time or a
    -- return reason. (delivery_pin is refused just above.)
    or NEW.waybill_number is not null
    or NEW.waybill_photo is not null
    or NEW.receipt_photo is not null
    or NEW.driver_phone is not null
    or NEW.shipping_proof_at is not null
    or NEW.rider_name is not null
    or NEW.rider_phone is not null
    or NEW.return_reason is not null
    or NEW.paid_at is not null
    or NEW.held_at is not null
    or NEW.delivered_at is not null
    or NEW.released_at is not null
  then
    raise exception 'A new order cannot already carry handoff, shipping or payment history.';
  end if;

  -- Lock the listing row: two buyers reserving the same item at the
  -- same time now queue here instead of both reading it 'active'.
  -- (The partial unique index in Milestone 15 section 5 is the
  -- backstop — it refuses a second open order for the listing even
  -- if the lock were ever bypassed.)
  select * into v_listing from public.listings where id = NEW.listing_id for update;
  if not found then
    raise exception 'That listing does not exist.';
  end if;
  if v_listing.status <> 'active' then
    raise exception 'This item is no longer available.';
  end if;
  if v_listing.seller_id <> NEW.seller_id then
    raise exception 'That listing belongs to a different seller.';
  end if;

  -- (DB-5) Only a verified, unflagged student can place an order.
  -- The app requires verification before checkout; a direct API
  -- call could otherwise order with no verification row at all.
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id
      and status = 'approved'
  ) then
    raise exception 'Only approved students can place an order — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id and coalesce(flagged, false)
  ) then
    raise exception 'This account is flagged and cannot place orders.';
  end if;

  -- (M26 M7) The seller must be approved and unflagged too, in
  -- the exact shape of the buyer check above. The listing
  -- insert/update checks only run when the listing itself is
  -- written, so without this a flagged or never-verified
  -- seller's listing could still be bought.
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id
      and status = 'approved'
  ) then
    raise exception 'Only approved sellers can sell — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id and coalesce(flagged, false)
  ) then
    raise exception 'This seller account is flagged and cannot sell.';
  end if;

  -- (A c6) Cash is paid face to face, so a cash order can never
  -- ship — shipping proof needs status 'held', which a cash order
  -- never reaches. The app refuses this too; the database is the
  -- backstop.
  if NEW.payment_method = 'cash' and NEW.delivery_method = 'shipping' then
    raise exception 'Cash is paid face to face — choose meet in person.';
  end if;
  -- (M20 M-23) The agreed price is honoured: an item_price
  -- equal to the conversation's agreed_price is accepted when a
  -- conversation exists for this buyer and listing with that
  -- price agreed (0 < agreed <= listing price — the conversation
  -- update trigger already guarantees an agreed price only ever
  -- comes from an accepted offer). Fees below are re-derived
  -- from NEW.item_price, so no fee change is needed.
  if NEW.item_price <> v_listing.price
    and not exists (
      select 1 from public.conversations c
      where c.buyer_id = NEW.buyer_id
        and c.seller_id = NEW.seller_id
        and c.listing_id = NEW.listing_id
        and c.agreed_price = NEW.item_price
        and c.agreed_price > 0
        and c.agreed_price <= v_listing.price
        -- (M40b) The deal lives 48 hours from acceptance: an
        -- agreed price with no snapshot has no accept time to
        -- measure, so it is honoured as before; a snapshot older
        -- than 48 hours no longer prices an order. (The regex only
        -- guards the cast — a timestamp respond_offer never
        -- writes cannot crash the check; the shape check below
        -- refuses it instead.)
        and (c.agreed_terms is null
          or (c.agreed_terms->>'accepted_at' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
            and (c.agreed_terms->>'accepted_at')::timestamptz > now() - interval '48 hours'))
    ) then
    raise exception 'The order price must match the listing price or the price you agreed with the seller.';
  end if;

  -- (M40) The agreed-terms snapshot: when this buyer and seller
  -- agreed a deal on this listing, the delivery details on record
  -- are the ones from accept time. A seller changing them
  -- afterwards cannot move the deal — the checks below run
  -- against the SNAPSHOT, not the live listing, when one exists.
  -- The snapshot's price must equal the agreed price: the snapshot
  -- is only ever written by respond_offer at accept time, from the
  -- same offer amount, so a price that disagrees is not a real
  -- snapshot (§5 revokes the column from the app roles, so a
  -- direct rewrite is refused before it reaches here — the tie to
  -- the accepted offer is the second check that it is genuine).
  -- The shape checks run
  -- in two steps so a garbage price can never reach the cast: the
  -- first refuses a non-object, a missing agreed price, a
  -- non-numeric price or a ships-to outside the two known values,
  -- and only then is the price compared. Each snapshot field
  -- applies only when present; a missing field falls back to the
  -- live listing, so an older listing with no courier never becomes
  -- un-orderable. (The unique index on (listing_id, buyer_id)
  -- means one conversation per buyer and listing, so this read is
  -- unambiguous.)
  select agreed_terms, agreed_price into v_terms, v_agreed_price
  from public.conversations
  where buyer_id = NEW.buyer_id
    and seller_id = NEW.seller_id
    and listing_id = NEW.listing_id
    and agreed_terms is not null
  order by created_at desc
  limit 1;
  -- (M40b) The deal lives 48 hours from acceptance (Richard,
  -- 2026-12-06): an older snapshot is treated as ABSENT, not
  -- refused — the buyer simply orders on the live listing, as the
  -- app does when the deal has lapsed. A snapshot with no usable
  -- accept time, or one dated in the future, is not a real deal
  -- at all: only respond_offer writes snapshots, with now(), so
  -- refuse those the way the shape check refuses a bad price.
  if v_terms is not null then
    begin
      v_accepted_at := (v_terms->>'accepted_at')::timestamptz;
    exception when others then
      v_accepted_at := null;
    end;
    if v_accepted_at is null
      or v_accepted_at > now() + interval '5 minutes' then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if now() - v_accepted_at > interval '48 hours' then
      v_terms := null;
    end if;
  end if;
  if v_terms is not null then
    if jsonb_typeof(v_terms) <> 'object'
      or v_agreed_price is null
      or jsonb_typeof(v_terms->'price') <> 'number'
      or (v_terms->>'ships_to' is not null
        and v_terms->>'ships_to' not in ('same_state', 'nationwide')) then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if (v_terms->>'price')::numeric <> v_agreed_price then
      raise exception 'The agreed deal could not be checked — go back to the chat and check the agreed details.';
    end if;
    if jsonb_typeof(v_terms->'delivery_methods') = 'array'
      and jsonb_array_length(v_terms->'delivery_methods') > 0 then
      select array_agg(x) into v_term_methods
      from jsonb_array_elements_text(v_terms->'delivery_methods') x
      where x in ('meetup', 'shipping');
    end if;
    v_term_ships_to := nullif(v_terms->>'ships_to', '');
    v_term_courier := nullif(btrim(v_terms->>'courier'), '');
  end if;

  -- (F8) The delivery method must be one this listing offers, and a
  -- same_state listing never leaves the seller's state.
  -- (M40) When a snapshot exists, the agreed methods replace
  -- the live listing's: a seller who removed meetup after the
  -- agreement cannot force held payment, and a seller who narrowed
  -- ships-to cannot strand the deal.
  if coalesce(cardinality(v_term_methods), 0) > 0 then
    if not (NEW.delivery_method = any(v_term_methods)) then
      raise exception 'This seller does not offer that delivery method for this item.';
    end if;
  elsif cardinality(v_listing.delivery_methods) > 0
    and not (NEW.delivery_method = any(v_listing.delivery_methods)) then
    raise exception 'This seller does not offer that delivery method for this item.';
  end if;
  -- (M38) Regions are free text for ordinary sellers and
  -- international buyers, so "Greater Accra" vs "greater accra"
  -- is the same place — but the exact comparison above refused a
  -- buyer who WAS in the seller's region (and the app refused it
  -- too, before this fix). Compare trimmed and lowercased, like
  -- pm_shipping_fee (M37 §2) and the app's shippingZone already
  -- do. The country side is normalised the same way for safety,
  -- though both sides come from the country list today.
  -- (M40) The ships-to rule is the snapshot's when one exists
  -- (the state itself is still the live listing's — state is not
  -- a deal field).
  if coalesce(v_term_ships_to, v_listing.ships_to) = 'same_state'
    and NEW.delivery_method = 'shipping'
    and (lower(btrim(NEW.ship_to_state)) is distinct from lower(btrim(v_listing.state))
      or lower(btrim(coalesce(NEW.ship_to_country, v_listing.country))) is distinct from lower(btrim(v_listing.country))) then
    raise exception 'This item only ships within the seller''s state.';
  end if;

  -- (M40) When the deal has an agreed transport, the order must
  -- carry it: the seller changing the transport after the
  -- agreement cannot move the deal. A snapshot with no transport
  -- (older listing) leaves the courier to the app, which passes
  -- the live listing's.
  if NEW.delivery_method = 'shipping'
    and v_term_courier is not null
    and btrim(coalesce(NEW.courier, '')) is distinct from v_term_courier then
    raise exception 'The agreed transport for this item has changed — check the chat and reserve again.';
  end if;

  -- (M26 H2) The fees below are re-derived from NEW.currency,
  -- so the order currency must be the listing's currency:
  -- without this a buyer could pay NGN fees on a GHS-priced
  -- listing (or the reverse) and the total would mix two
  -- currencies. v_listing is already locked + loaded above.
  if coalesce(NEW.currency, 'NGN') is distinct from coalesce(v_listing.currency, 'NGN') then
    raise exception 'The order currency must match the listing currency.';
  end if;

  -- (M25) Fees, mirroring feeBreakdown: cash (or a free item) has
  -- no fees; a held order pays what pm_fee_breakdown() derives
  -- from the order currency (NGN constants flat 150, threshold
  -- 5000, cap 2000, secure flat 100, converted through the
  -- currency rate). NGN is unchanged. The fee-mismatch and
  -- total exceptions below are verbatim.
  select f.service_fee, f.secure_fee into v_service, v_secure
  from public.pm_fee_breakdown(
    NEW.item_price, NEW.payment_method, coalesce(NEW.currency, 'NGN')
  ) as f;
  if NEW.service_fee <> v_service or NEW.secure_fee <> v_secure then
    raise exception 'The fees on this order do not match the PulseMarket fee rules.';
  end if;
  if NEW.total <> NEW.item_price + NEW.service_fee + NEW.secure_fee + NEW.shipping_fee then
    raise exception 'The order total does not add up.';
  end if;

  if NEW.delivery_method = 'meetup' then
    if NEW.shipping_fee <> 0 then
      raise exception 'A meet-in-person order has no shipping fee.';
    end if;
    if NEW.meetup_spot is null or btrim(NEW.meetup_spot) = '' then
      raise exception 'Choose a safe meetup spot.';
    end if;
    -- (DB-5) The spot must be one of the app's safe meetup spots,
    -- not any string the caller invents. Students pick a campus
    -- spot (SAFE_MEETUP_SPOTS); ordinary users pick a generic
    -- spot (GENERIC_MEETUP_SPOTS) — both lists are allowed here.
    if NEW.meetup_spot not in ('University main gate', 'Student centre / SUG building', 'Campus library entrance', 'Faculty building lobby', 'Hostel common area (daytime)', 'Police station', 'Bank branch', 'Shopping mall', 'Busy public place (daytime only)') then
      raise exception 'Choose a safe meetup spot from the list.';
    end if;
    if NEW.courier is not null or NEW.transport_ref is not null then
      raise exception 'A meet-in-person order has no transport.';
    end if;
  elsif NEW.delivery_method = 'shipping' then
    -- The fee is priced from the ship-to state, not the buyer's
    -- university state: the parcel goes where ship_to_state says.
    if NEW.shipping_fee <> public.pm_shipping_fee(v_listing.state, NEW.ship_to_state, v_listing.country, NEW.ship_to_country, coalesce(NEW.currency, 'NGN')) then
      raise exception 'The shipping fee does not match the zone for the state to ship to.';
    end if;
    if NEW.ship_to_state is null or btrim(NEW.ship_to_state) = '' then
      raise exception 'Choose the state to ship to.';
    end if;
    -- (M25 shipping change) Free-text transport: orders.courier
    -- stores whatever transport name the seller types — any
    -- non-empty text is accepted, there is no allowlist, no
    -- tier and no per-transport rule. Only a missing name is
    -- refused. transport_ref (plate / flight number) is
    -- optional and is never checked here.
    if NEW.courier is null or btrim(NEW.courier) = '' then
      raise exception 'Type the name of the transport for this shipment.';
    end if;
  end if;

  return NEW;
end;
$$;
drop trigger if exists pm_validate_order_insert_trg on public.orders;
create trigger pm_validate_order_insert_trg
  before insert on public.orders
  for each row execute function public.pm_validate_order_insert();

-- ===========================================================================
-- §4) M36 §12 — pm_clear_agreed_price_on_order_cancel(),
--   carried forward from supabase/milestone-36.sql §12
--   (the latest definition) with ONE change, marked
--   (M40) and verified by diff: the snapshot is cleared
--   with the agreed price. The trigger is re-created,
--   as in M36.
-- ===========================================================================
create or replace function public.pm_clear_agreed_price_on_order_cancel()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if OLD.status not in ('cancelled', 'refunded') and NEW.status in ('cancelled', 'refunded') then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = NEW.listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      -- (M36) Clear only THIS buyer's agreed price for the
      -- listing: the old clear wiped every conversation on the
      -- listing, so cancelling one buyer's order destroyed
      -- another buyer's still-live agreement.
      -- (M40) The snapshot dies with the agreed price:
      -- cancelling frees the listing for a new deal, and a stale
      -- snapshot must not bind the next agreement. (The
      -- conversation trigger's null-clear exemption covers this
      -- update — the order is already 'cancelled' when this
      -- trigger runs, and agreed_terms is not gated by that
      -- trigger at all.)
      update public.conversations
      set agreed_price = null,
          agreed_terms = null
      where listing_id = NEW.listing_id
        and buyer_id = NEW.buyer_id
        and agreed_price is not null;
    end if;
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_clear_agreed_price_on_cancel_trg on public.orders;
create trigger pm_clear_agreed_price_on_cancel_trg
  after update on public.orders
  for each row execute function public.pm_clear_agreed_price_on_order_cancel();

-- ===========================================================================
-- §5) (M40b) The snapshot-column revoke — new, not
--   carried forward (see the note above).
-- ===========================================================================
-- ===========================================================================
-- §5) (M40b) Only the accept flow may write the snapshot.
--   The conversations RLS update policy is column-blind, so
--   a participant could rewrite agreed_terms directly and
--   hand-fake a deal (the trigger ties the snapshot price
--   to the agreed price, but the delivery fields could not
--   be checked against accept-time state). Revoke the
--   column from the app roles: respond_offer (§2) and the
--   cancel-clear trigger (§4) are SECURITY DEFINER, so
--   they still write it, and the app's legacy respondOffer
--   path sets the agreed price only (see chat.js). A direct
--   update that sets agreed_terms now fails with a
--   permission error; an update that does not touch the
--   column is unaffected. Idempotent: revoking a privilege
--   that is already revoked is a no-op.
-- ===========================================================================
revoke update (agreed_terms) on public.conversations from authenticated;
revoke update (agreed_terms) on public.conversations from anon;

-- End of milestone-40.sql. Verify with V1–V4 in the header
-- (deferred until the two-account test runs), then record
-- the run (date + who ran it) in the milestone log as usual.
