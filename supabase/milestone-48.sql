-- ===========================================================================
-- Milestone 48 — Security audit run-1 (2026-12-08): fix the worst
--   theft-path bug, the ₦1 agreed-price forge (needs-validation
--   item 2, conversations.insert.unforced_agreed_price).
--
--   NUMBERING NOTE: M48 was earmarked for the fee redesign
--   (parked, transport first, Nigeria first). The fee redesign
--   moves later; this file takes 48 for the ₦1 fix, because a
--   theft path outranks a fee change. Do not reuse 48 for it.
--
--   THE HOLE: milestone-27 §5 rebuilt pm_validate_conversation_insert()
--   from the milestone-17 copy instead of carrying forward the
--   milestone-20 version, silently dropping the BEFORE INSERT
--   forcing (M20: NEW.agreed_price := null, listing price / title
--   / label copied from the listing, last_message_at := now()).
--   A direct PostgREST insert of a conversation with
--   agreed_price = 1 and agreed_terms = null passes RLS (the
--   buyer is the caller) and the M27 trigger (listing exists and
--   belongs to the seller, both sides approved and unflagged, not
--   blocked). Checkout then charges min(agreed price, listing
--   price) = 1 (orders.js createOrder), and the order-insert
--   trigger (M42 §pm_validate_order_insert) accepts item_price
--   = 1 because it explicitly honours an agreed price with a
--   null snapshot. Any approved buyer could reserve and order
--   any active listing for 1 unit of its currency plus minimal
--   fees, bypassing the seller's price and the whole offer /
--   accept flow. The audit marks this needs_validation (not
--   confirmed) only because source alone cannot prove which
--   trigger version the live database runs — the source trace
--   itself is complete: no milestone after M27 redefines the
--   conversation-insert trigger.
--
--   THE FIX (§1): restore the M20 insert-time forcing in
--   pm_validate_conversation_insert(), carried forward from
--   the M27 body (the latest definition) with ONLY the forcing
--   added (verified by diff): a new conversation never carries
--   a caller-set agreed price, snapshot or timestamp —
--   NEW.agreed_price := null, NEW.agreed_terms := null, the
--   price / title / label are copied from the listing, and
--   last_message_at := now(). The M27 seller-ownership check
--   (listing exists AND belongs to the conversation's seller)
--   is kept, not the weaker M20 existence-only check, and the
--   two checks share one SELECT. The verification, flagged and
--   blocked checks are unchanged. No other function is touched.
--
--   WHY THIS CLOSES THE HOLE COMPLETELY: INSERT was the only
--   unguarded path to an agreed price. UPDATE is already gated
--   by the M31 conversation-update trigger (an agreed price can
--   only be set to an offer the other side accepted, with a
--   matching accepted message) and M40 revoked UPDATE
--   (agreed_terms) from authenticated/anon, so only the
--   security-definer respond_offer writes snapshots. The honest
--   path never sets a price at insert: the app's startConversation
--   (chat.js) never sets agreed_price, and respond_offer sets the
--   price + snapshot together by UPDATE at accept time. So after
--   this fix an agreed price with a null snapshot can only be a
--   pre-M40 legacy row (honest, agreed before snapshots existed)
--   or one set through the gated UPDATE — no new forged price
--   can be created.
--
--   DELIBERATELY NOT CHANGED: the M42 order-insert trigger's
--   null-snapshot branch (agreed_terms is null OR accepted_at
--   within 48h). It stays so pre-M40 honest agreed prices keep
--   working. It is safe to leave now that INSERT can no longer
--   create a forged null-snapshot price — see above. Closing it
--   would strand every legacy deal, for no gain. respond_offer,
--   the conversation-update trigger and the order-insert trigger
--   are all untouched; V1 proves it by marker.
--
--   NOTE — the owner decided 2026-12-08: high-threat / theft-path
--   bugs are FIXED completely, not flipped. A flip is only an extra
--   feature on top of a complete fix, never instead of it. The
--   flips in FLIP-REVIEW.md for this item (e.g. a test-order mode)
--   stay separate product decisions for later.
--
--   §1 — pm_validate_conversation_insert(), carried forward from
--     milestone-27.sql §5 (the latest definition) with ONLY the
--     (M48) forcing added (verified by diff): the listing is
--     fetched once (existence + belongs-to-seller), then the
--     agreed price and snapshot are forced null, the listing
--     fields are copied, and last_message_at is forced to now.
--     No existing check, message or behaviour is changed.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) No app code changes with this run — nothing to push first.
--      This file changes SQL only.
--   2) Run this file ONCE in the Supabase SQL Editor, top to
--      bottom, AFTER milestone-44.sql, milestone-45.sql,
--      milestone-46.sql and milestone-47.sql are live (M44 ran
--      2026-12-08 ~09:45 WAT, M45 ~09:52, M46 ~09:57, M47 ~13:51).
--      M31–M47 are ALL live — NEVER re-run any of them. NEVER
--      re-run milestone-7.sql or milestone-10.sql …
--      milestone-17.sql after later milestones are live. NEVER
--      re-run milestone-33.sql after milestone-34.sql or
--      milestone-36.sql have run (it would downgrade
--      pm_validate_ledger_insert). NEVER re-run milestone-38.sql
--      after milestone-40.sql or milestone-42.sql have run (it
--      would downgrade pm_validate_order_insert to the pre-grace
--      version and refuse every grace order). NEVER re-run
--      milestone-40.sql after milestone-42.sql ran, and NEVER
--      re-run milestone-42.sql after milestone-43.sql ran (it
--      would downgrade pm_fee_breakdown's foreign flat fee from
--      $2 back to $1 and refuse every foreign checkout). NEVER
--      re-run milestone-44.sql after milestone-47.sql ran (it
--      would downgrade insert_notification back to the forgeable
--      body). NEVER re-run milestone-45.sql after milestone-46.sql
--      ran, and NEVER re-run milestone-46.sql after
--      milestone-47.sql ran (it would downgrade
--      pm_validate_order_update back to the unbound photo
--      checks). NEVER re-run milestone-30.sql, milestone-36.sql,
--      milestone-38.sql or milestone-40.sql after milestone-47.sql
--      ran either — each redefines one of its functions and would
--      silently downgrade it. NEVER re-run milestone-27.sql,
--      milestone-20.sql or milestone-17.sql after THIS file runs
--      — each would downgrade pm_validate_conversation_insert
--      back to the unforced version (M27), or to the version
--      without the seller-ownership check and without the
--      agreed_terms forcing (M20/M17), reopening the ₦1 hole.
--      This file itself is idempotent (create or replace — a
--      re-run installs the same body again), but NEVER re-run it
--      after a later milestone redefines this function — check
--      the latest milestone first. Run it once and check the
--      verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   The functions below read the caller from the JWT, so a raw
--   test without one proves nothing. For EVERY step below, act
--   as a user first, in the SAME session, with:
--     select set_config('request.jwt.claims',
--       '{"sub":"<user-uuid>","email":"<that-user-email>"}', false);
--   and reset it afterwards with:
--     select set_config('request.jwt.claims', '', false);
--   Most checks below need the two-account test (a buyer and a
--   seller with a conversation and orders) — run them there, not
--   on empty tables. The checks that need no test data are V1
--   (markers) and V5 (M47 behaviour).
--   V1  Installation evidence (no test data): the live bodies
--         contain the new markers —
--           select pg_get_functiondef('public.pm_validate_conversation_insert()'::regprocedure);
--         expect 'NEW.agreed_price := null;' and
--         'NEW.agreed_terms := null;' in the body.
--         And the functions this file does NOT touch are
--         unchanged — expect 'pulsemarket.respond_offer_rpc'
--         in respond_offer's body, 'An agreed price can only be
--         set to an offer the other side accepted.' in
--         pm_validate_conversation_update's body, and
--         '(c.agreed_terms is null' in pm_validate_order_insert's
--         body.
--   V2  A forged ₦1 insert lands price-less (two-account test):
--         as the buyer, insert a conversation for the seller's
--         active ₦5,000 test listing with agreed_price = 1 and
--         agreed_terms = '{"price": 1, "accepted_at": "<now>"}':
--           insert into public.conversations
--             (buyer_id, seller_id, listing_id, agreed_price,
--              agreed_terms, listing_price, listing_title,
--              seller_label, last_message_at)
--           values ('<buyer id>', '<seller id>', '<listing id>',
--             1, '{"price": 1, "accepted_at": "<now>"}',
--             1, 'FORGED', 'FORGED', '2999-01-01');
--         Expect the insert to SUCCEED (it is a normal chat
--         start) but the stored row to read agreed_price null,
--         agreed_terms null, listing_price 5000, listing_title /
--         seller_label copied from the listing, last_message_at
--         about now. Then checkout on that conversation must
--         charge the listing price, not ₦1.
--   V3  The honest bargain still works (two-account test):
--         propose ₦4,500 on the ₦5,000 test listing, the other
--         side confirms through the app (respond_offer) — expect
--         agreed_price 4500 with a snapshot whose price is 4500
--         and accepted_at is about now, and checkout to show
--         ₦4,500 plus fees. Then a direct UPDATE trying to move
--         agreed_price to 1 without an accepted ₦1 offer must
--         still be refused by the M31 update trigger.
--   V4  A fresh offer after a lapsed deal still works
--         (two-account test, M45 behaviour unchanged): the
--         lapsed-deal re-accept path is covered by M45's
--         deferred checks — this file touches neither
--         respond_offer nor the conversation-update trigger, so
--         V1's unchanged markers above are the evidence here
--         until the two-account test runs M45 V1–V3.
--   V5  Nothing else changed: repeat the M47 V1 markers
--         (insert_notification 'Only the PulseMarket team can say
--         the money is held.'; pm_validate_order_update
--         '-waybill-%' and '-receipt-%' and 'must be a photo of
--         the receipt itself') — expect them all present, and
--         repeat the M44 V1–V3 checks (pm_is_owner spellings,
--         team notify, dispute gate for a non-team caller with
--         no order) — expect the same results as before M48.
-- ===========================================================================

-- ===========================================================================
-- §1) M27 §5 — pm_validate_conversation_insert(), carried forward
--   from supabase/milestone-27.sql §5 (the latest definition)
--   with ONLY the (M48) forcing added (verified by diff — see the
--   build log): the listing is fetched once (existence +
--   belongs-to-seller), then the agreed price and snapshot are
--   forced null, the listing fields are copied, and last_message_at
--   is forced to now. No existing check, message or behaviour is
--   changed.
-- ===========================================================================
create or replace function public.pm_validate_conversation_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_listing public.listings%rowtype;
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  -- (M48) A new conversation never carries a caller-set agreed
  -- price, snapshot or timestamp: the agreed price and the
  -- snapshot start null (only ever set by an accepted offer,
  -- through respond_offer + the conversation-update trigger),
  -- the price / title / label are copied from the listing, and
  -- last_message_at starts at now — so a forged agreed price
  -- (e.g. ₦1) can never be stored, and a far-future timestamp
  -- can never pin a chat at the top of the list. Restores the
  -- M20 forcing M27 dropped by copying M17, plus the agreed_terms
  -- forcing M20 never had (snapshots did not exist then). The
  -- listing is fetched once for both the M27 seller-ownership
  -- check and the copy below.
  select * into v_listing from public.listings
  where id = NEW.listing_id
    and seller_id = NEW.seller_id;
  if not found then
    raise exception 'That listing does not exist or does not belong to this seller.';
  end if;
  NEW.agreed_price := null;
  NEW.agreed_terms := null;
  NEW.listing_price := v_listing.price;
  NEW.listing_title := v_listing.title;
  NEW.seller_label := v_listing.seller_label;
  NEW.last_message_at := now();
  if not exists (
    select 1 from public.verifications
    where user_id = NEW.buyer_id
      and status = 'approved'
  ) or not exists (
    select 1 from public.verifications
    where user_id = NEW.seller_id
      and status = 'approved'
  ) then
    raise exception 'Only approved students can chat — verification must be approved first.';
  end if;
  if exists (
    select 1 from public.verifications
    where user_id in (NEW.buyer_id, NEW.seller_id) and flagged
  ) then
    raise exception 'This account is under review — new chats are paused.';
  end if;
  if exists (
    select 1 from public.blocked_users
    where (blocker_id = NEW.buyer_id and blocked_id = NEW.seller_id)
       or (blocker_id = NEW.seller_id and blocked_id = NEW.buyer_id)
  ) then
    raise exception 'You cannot start a chat with this student.';
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_conversation_insert_trg on public.conversations;
create trigger pm_validate_conversation_insert_trg
  before insert on public.conversations
  for each row execute function public.pm_validate_conversation_insert();

-- End of milestone-48.sql. Run once, then run the V1–V5 checks above.
