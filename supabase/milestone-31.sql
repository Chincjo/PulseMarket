-- ===========================================================================
-- Milestone 31 — Night deep check 2026-12-01 (fixes).
--   Source: the night deep check 2026-12-01. All findings below were
--   re-verified claim by claim against the live files before building.
--   The app-code fixes for the same check ship in the working tree
--   with this change (App.jsx forged-device-copy clears + focus /
--   visibility / 30-minute re-verification, notifications checked
--   prefs read, Verify checked status read + foreign-record reset,
--   SignIn expired-link message + resend, auth getSession timeout).
--
--   §1 — an agreed price can now be cleared when an order is
--     cancelled. Before this: the conversation gate refused EVERY
--     clearing of agreed_price, and no order trigger cleared it, so
--     a cancelled order left a stale agreed price on the chat that
--     a later order could still be priced against. The gate now
--     allows clearing only when no open order exists for the
--     listing, and cancelling an order clears the price on every
--     conversation for that listing.
--   §2 — SKIPPED, not written: a messages.body <= 1000 CHECK
--     already exists (milestone-14.sql, constraint
--     messages_body_max_1000). Nothing to add.
--   §3 — cosmetic: refresh currency_rates.updated_at when
--     correcting the LYD rate (M30 §3 already enforces the 210
--     value; this stamps the row so the correction is visible).
--
--   RUNBOOK NOTE (operator discipline, not a trigger): when the
--   team corrects a listing's country/currency by hand (the M30 §2
--   team bypass), fix the PRICE in the same edit. Changing the
--   currency alone leaves the same price number in the new
--   currency — a ₦50,000 listing "corrected" to Ghana becomes
--   GH₵50,000. Always re-price to the intended amount in the new
--   currency in the same UPDATE.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (the code in this same change does
--      not depend on this SQL, and this SQL does not depend on the
--      code — either order works, but code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-30.sql. This file
--      itself is idempotent (every section says how), so a re-run is
--      safe, but run it once and check the verification steps.
--   4) Run milestone-30.sql FIRST if it has not run yet — §1 below
--      carries the M20 live function forward, and §3 assumes the
--      M30 §3 LYD correction, so the milestones must land in order.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1  Cancel a test order: the conversation(s) for its listing
--       must read agreed_price null afterwards, and the order itself
--       must read 'cancelled' (the cancel must not fail).
--   V2  Clearing an agreed price while an order is open must still
--       fail: as a participant, UPDATE conversations SET
--       agreed_price = null on a listing with a 'reserved' order —
--       expect 'An agreed price cannot be removed while an order
--       is open for this listing.'
--   V3  Normal accept still works: on an active listing with no
--       open order, accepting a pending offer must still set
--       agreed_price (M30 V6).
--   V4  LYD rate: select ngn_per_unit, updated_at from
--       currency_rates where currency = 'LYD' — expect 210 and a
--       fresh updated_at.
--
-- KNOWN GAP (not fixed here, by design): the 2-second chat throttle
--   stays app-only — there is no server-side throttle trigger in
--   this file. The 1000-character cap IS enforced server-side
--   (milestone-14, see §2 above).
-- ===========================================================================

-- ===========================================================================
-- Milestone 31, §1: agreed price is cleared on cancel.
--   The live pm_validate_conversation_update() is the M20 version
--   (supabase/milestone-20.sql, carried in supabase/m20/01-core.sql
--   — it adds the M20 M-10 last_message_at rule to the M19 version).
--   That whole function is carried forward here with ONLY the
--   agreed_price-null branch changed (marked M31 below): clearing
--   the price is now allowed when no open order exists for the
--   listing (open = 'reserved', 'paid', 'held', 'shipped',
--   'delivered' — the orders status CHECK in
--   supabase/milestone-6.sql). Clearing while an order is open
--   still raises, so a price can never be pulled out from under a
--   live order. Setting a price still needs an accepted offer at
--   that amount from an approved, unflagged pair, exactly as before.
--   The new orders trigger below does the clearing: when an order's
--   status becomes 'cancelled', every conversation for that listing
--   has its agreed_price cleared. It only clears when no OTHER open
--   order exists for the listing — without that guard the
--   conversation gate above would refuse the clear and roll back
--   the cancel itself. (A second open order for one listing should
--   not exist — the listing is reserved while an order is open —
--   but a legit cancel must never fail on it.)
--   The trigger function is SECURITY DEFINER so the cleanup lands
--   whoever cancels (buyer, seller, or the team account, who is not
--   a conversation participant and would otherwise fail the
--   conversations RLS update policy). It only ever clears a price,
--   never sets one.
--   Verify: V1 + V2 + V3 above.
--   Idempotent: create or replace function + drop/create trigger.
-- ===========================================================================

create or replace function public.pm_validate_conversation_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.listing_id is distinct from OLD.listing_id
    or NEW.buyer_id is distinct from OLD.buyer_id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.listing_title is distinct from OLD.listing_title
    or NEW.listing_price is distinct from OLD.listing_price
    or NEW.seller_label is distinct from OLD.seller_label
    or NEW.created_at is distinct from OLD.created_at
  then
    raise exception 'A conversation cannot be moved to another listing or person.';
  end if;
  if NEW.agreed_price is distinct from OLD.agreed_price then
    if NEW.agreed_price is null then
      -- (M31) An agreed price may be cleared ONLY when no open
      -- order exists for this listing. At cancel time the order
      -- itself is already 'cancelled', so the orders trigger below
      -- passes this check; a direct caller clearing the price
      -- under a live order is still refused.
      if exists (
        select 1 from public.orders o
        where o.listing_id = OLD.listing_id
          and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
      ) then
        raise exception 'An agreed price cannot be removed while an order is open for this listing.';
      end if;
    else
      if not exists (
        select 1 from public.messages m
        where m.conversation_id = OLD.id
          and m.kind = 'offer'
          and m.offer_status = 'accepted'
          and m.offer_amount = NEW.agreed_price
      ) then
        raise exception 'An agreed price can only be set to an offer the other side accepted.';
      end if;
      -- (M19) Later-rejected / flagged: the agreed price cannot be
      -- set in a chat where either side is no longer an approved,
      -- unflagged student.
      if not public.pm_chat_verification_ok(OLD.buyer_id, OLD.seller_id) then
        raise exception 'An agreed price cannot be set — one of the students in this chat is no longer verified.';
      end if;
    end if;
  end if;
  if NEW.buyer_last_read_at is distinct from OLD.buyer_last_read_at
    and auth.uid() <> OLD.buyer_id then
    raise exception 'Only the buyer can mark their side read.';
  end if;
  if NEW.seller_last_read_at is distinct from OLD.seller_last_read_at
    and auth.uid() <> OLD.seller_id then
    raise exception 'Only the seller can mark their side read.';
  end if;
  -- (M20 M-10) last_message_at may only move forward to about now.
  -- A far-future value would pin the chat at the top of the list
  -- and a backwards value would bury it. Five minutes of slack
  -- covers a phone clock running fast.
  if NEW.last_message_at is distinct from OLD.last_message_at then
    if NEW.last_message_at is null
      or NEW.last_message_at < coalesce(OLD.last_message_at, NEW.last_message_at)
      or NEW.last_message_at > now() + interval '5 minutes' then
      raise exception 'last_message_at can only move to now.';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_conversation_update_trg on public.conversations;
create trigger pm_validate_conversation_update_trg
  before update on public.conversations
  for each row execute function public.pm_validate_conversation_update();

-- Cancel trigger: an order reaching 'cancelled' clears the agreed
-- price on every conversation for its listing, so the stale price
-- cannot be used by a later order. Fires only on the transition
-- INTO 'cancelled' (not on every update of an already-cancelled
-- order), and only when no other open order exists for the listing
-- (see the note above — the conversation gate would otherwise
-- refuse the clear and roll the cancel back).
create or replace function public.pm_clear_agreed_price_on_order_cancel()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if OLD.status <> 'cancelled' and NEW.status = 'cancelled' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = NEW.listing_id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      update public.conversations
      set agreed_price = null
      where listing_id = NEW.listing_id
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
-- Milestone 31, §2: SKIPPED — message length server backstop already
--   exists. milestone-14.sql adds constraint messages_body_max_1000
--   (check (char_length(body) <= 1000) not valid) on public.messages,
--   the same 1000-character cap as the app. No new CHECK is added
--   here; re-running this file must not duplicate it.
-- ===========================================================================

-- ===========================================================================
-- Milestone 31, §3: LYD rate correction stamps updated_at.
--   Cosmetic only: the value (210) is already enforced by M30 §3,
--   which raises if the row is not 210 after correction. This
--   re-states the same value and stamps updated_at so the correction
--   is visible in the row. currency_rates.updated_at exists since
--   the M25 seed (supabase/milestone-25.sql).
--   Verify: V4 above.
--   Idempotent: a plain guarded update — re-running sets the same
--   value again.
-- ===========================================================================

update public.currency_rates set ngn_per_unit = 210, updated_at = now() where currency = 'LYD';
