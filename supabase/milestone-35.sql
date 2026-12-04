-- ===========================================================================
-- Milestone 35 — Night deep check 2026-12-03 (fix).
--   Source: the night deep check 2026-12-03. Three fixes, each
--   carried forward from the live file with only the marked lines
--   changed (verified by diff — see the check log):
--   §1 respond_offer() gains the 7-day offer-expiry check the app
--   already enforces (src/lib/chat.js respondOffer) — without it
--   a phone clock set back, or a direct RPC call, could accept a
--   3-week-old offer on a repriced item and set agreed_price to
--   the stale discount. Server now() is the clock, never the
--   caller's. Declines skip the check — withdrawing your own offer
--   must always work.
--   §2 a duplicate-withdrawal backstop trigger: the app refuses an
--   identical payout recorded in the last 10 minutes
--   (src/lib/wallet.js recordWithdrawalPayout), but two tabs (or
--   a retry racing the first insert) can both pass that
--   read-then-insert check. The trigger refuses the second row.
--   It runs AFTER pm_validate_ledger_insert_trg (trigger names
--   fire alphabetically, and 'zz_...' sorts after 'pm_...'), so
--   the per-user advisory lock that function takes for
--   withdrawals is already held and two concurrent payouts
--   serialise here — the second one sees the first one's row.
--   A genuine second payout of the same amount is still possible:
--   give it a note that tells it apart, or wait 10 minutes.
--   §3 review_verification() gains the student ID-photo
--   file-existence check (the ordinary branch already checks the
--   selfie file — a direct RPC call could otherwise approve a
--   student whose ID photos were deleted from the bucket) and
--   treats a NULL account_type as 'student' in the rejection
--   -reason guard. (Morning deep check 2026-12-04 correction: NULL
--   is impossible — M25 added the column as NOT NULL DEFAULT
--   'student', backfilling every pre-existing row — so the
--   coalesce is belt-and-braces only, not a fix for real NULL
--   rows. The guard itself is unchanged.)
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run supabase/milestone-32.sql FIRST (still unrun), then
--      supabase/milestone-33.sql, then supabase/milestone-34.sql,
--      then this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-34.sql.
--      milestone-31.sql already ran ONCE on 2026-12-01 — do NOT
--      run it again. This file itself is idempotent (create or
--      replace / drop trigger if exists — a re-run installs the
--      same bodies again), so a re-run is safe, but run it once
--      and check the verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1  respond_offer carries the age check:
--         select pg_get_functiondef(oid) from pg_proc where
--         proname = 'respond_offer'; — expect the '7 days'
--         check on v_msg.created_at in the accept path.
--   V2  An 8-day-old pending offer cannot be accepted:
--         respond_offer(<its id>, 'accepted') must raise 'This
--         offer is over 7 days old — ask for a fresh offer.';
--         respond_offer(<its id>, 'declined') must still work.
--   V3  A fresh pending offer still accepts exactly as before.
--   V4  The duplicate-withdrawal trigger exists and fires after
--         the validation trigger:
--         select tgname from pg_trigger where tgrelid =
--         'public.wallet_ledger'::regclass and tgname like
--         '%withdrawal%'; — expect zz_no_duplicate_withdrawal_trg.
--   V5  A second identical withdrawal leg (same seller, amount,
--         currency, note) within 10 minutes is refused with 'A
--         payout of the same amount was just recorded…'; the same
--         amount with a different note, or after 10 minutes, is
--         accepted. Clean the test rows up afterwards.
--   V6  review_verification carries the student file check:
--         select pg_get_functiondef(oid) from pg_proc where
--         proname = 'review_verification'; — expect the
--         storage.objects existence checks on id_front_url and
--         id_back_url, and coalesce(v_account_type, 'student').
--   V7  Approving a student whose ID photo files were deleted
--         from the verification-ids bucket is refused; approving
--         one whose files exist still works. Rejecting a student
--         row with 'blurry selfie' is refused. (Morning deep check
--         2026-12-04: the old V7 tried to stage a NULL
--         account_type row — impossible, M25 backfilled NOT NULL
--         DEFAULT 'student' — so V7 now tests a student row.)
-- ===========================================================================

-- §1 respond_offer() — carried forward from
-- supabase/milestone-30.sql §4 with ONE change: the 7-day
-- expiry check on accept (marked (M35) below). Everything else
-- is byte-identical to the live M30 copy.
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
  -- (M35) A stale offer must never be accepted: the app refuses
  -- offers over 7 days old (chat.js respondOffer), but the RPC
  -- never checked age — a phone clock set back, or a direct RPC
  -- call, could accept a 3-week-old offer on a repriced item and
  -- set agreed_price to the stale discount. Server now() is the
  -- clock here, never the caller's. Declines skip this check
  -- entirely — withdrawing your own offer must always work. A
  -- missing created_at fails open (the comparison is NULL), same
  -- as the app rule.
  if p_status = 'accepted'
    and v_msg.created_at is not null
    and v_msg.created_at < now() - interval '7 days' then
    raise exception 'This offer is over 7 days old — ask for a fresh offer.';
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
    select status into v_listing_status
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
    update public.conversations
    set agreed_price = v_msg.offer_amount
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

-- §2 Duplicate-withdrawal backstop — new, no carry-forward.
--   Night deep check 2026-12-03: see the header. The function
--   only inspects withdrawal legs; every other kind returns NEW
--   untouched, so no other money flow can be affected. The
--   trigger name starts 'zz_' on purpose: BEFORE INSERT triggers
--   on one table fire in alphabetical order, so this runs after
--   pm_validate_ledger_insert_trg (and after
--   pm_m21_validate_remaining_shipping_trg), when the per-user
--   advisory lock for withdrawals is already held.
create or replace function public.pm_no_duplicate_withdrawal()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if NEW.kind <> 'withdrawal' then
    return NEW;
  end if;
  if exists (
    select 1 from public.wallet_ledger
    where user_id = NEW.user_id
      and kind = 'withdrawal'
      and amount = NEW.amount
      and coalesce(currency, 'NGN') = coalesce(NEW.currency, 'NGN')
      and coalesce(btrim(note), '') = coalesce(btrim(NEW.note), '')
      and created_at >= now() - interval '10 minutes'
  ) then
    raise exception 'A payout of the same amount was just recorded for this seller — check the ledger before recording it again.';
  end if;
  return NEW;
end;
$$;

drop trigger if exists zz_no_duplicate_withdrawal_trg on public.wallet_ledger;
create trigger zz_no_duplicate_withdrawal_trg
before insert on public.wallet_ledger
for each row execute function public.pm_no_duplicate_withdrawal();


-- §3 review_verification() — carried forward from
-- supabase/milestone-28.sql §1 with TWO changes (marked (M35)
-- below): the student ID-photo file-existence check, and
-- coalesce(v_account_type, 'student') in the rejection-reason
-- guard. Everything else is byte-identical to the live M28 copy.
drop function if exists public.review_verification(uuid, text);

create or replace function public.review_verification(p_user_id uuid, p_status text, p_reason text default null, p_note text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_account_type text;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can review verifications.';
  end if;
  if p_status not in ('approved', 'rejected') then
    raise exception 'A verification can only be approved or rejected.';
  end if;
  if p_user_id is null then
    raise exception 'A verification needs a student.';
  end if;
  -- (M19) A rejection without a reason fails — the student must be
  -- told what to fix. The fixed list matches the column CHECK in
  -- §1 and VERIFICATION_REJECTION_REASONS in src/lib/listings.js.
  -- (M25) Extended with the three face reasons for ordinary
  -- verifications: 'blurry selfie', 'face not clear',
  -- 'face does not match ID'. The column CHECK is extended in
  -- M25 §5 alongside this RPC.
  if p_status = 'rejected' then
    if p_reason is null
      or p_reason not in ('blurry', 'wrong document', 'name mismatch', 'expired', 'other', 'blurry selfie', 'face not clear', 'face does not match ID') then
      raise exception 'A rejection needs a reason: blurry, wrong document, name mismatch, expired, other, blurry selfie, face not clear or face does not match ID.';
    end if;
    if v_note is not null and char_length(v_note) > 280 then
      raise exception 'Keep the note to the student under 280 characters.';
    end if;
    -- (M26, L14) The reason must match the row's account type.
    -- The three face reasons are ordinary-only (M25: 'face
    -- reasons for ordinary verifications', src/lib/listings.js
    -- VERIFICATION_REJECTION_REASONS and src/pages/Admin.jsx
    -- REJECT_REASONS); the four M19 ID reasons are student-only
    -- (ordinary approval needs only the selfie, so an
    -- ID-document reason cannot apply to it). 'other' is
    -- generic and stays allowed for both types.
    -- Verify: rejecting a student row with 'blurry selfie'
    -- must fail; rejecting an ordinary row with 'expired' must
    -- fail; rejecting either type with 'other' must pass.
    -- (M35) Belt-and-braces: coalesce a NULL account_type to
    -- 'student' in this guard. (Morning deep check 2026-12-04: NULL
    -- is impossible — M25 added the column NOT NULL DEFAULT
    -- 'student' — so this only guards a hypothetical NULL, never a
    -- real pre-M25 row.)
    select account_type into v_account_type
      from public.verifications
      where user_id = p_user_id;
    if coalesce(v_account_type, 'student') = 'student'
      and p_reason in ('blurry selfie', 'face not clear', 'face does not match ID') then
      raise exception 'That reason is for face verification - use a student ID reason for this verification.';
    elsif coalesce(v_account_type, 'student') = 'ordinary'
      and p_reason in ('blurry', 'wrong document', 'name mismatch', 'expired') then
      raise exception 'That reason is for student ID verification - use a face reason or ''other'' for this verification.';
    end if;
  end if;
  -- (M18) Approval needs ID photos to review. Grandfathered rows
  -- are already approved, so they never pass through here again;
  -- a photo-less row must resubmit with photos first.
  -- (M25) Ordinary rows have no student ID photos: approval
  -- needs the selfie (face_photo_url) instead. A government ID
  -- photo is optional for ordinary users, so it is not required
  -- here.
  if p_status = 'approved' then
    -- (M26, L14) An already-approved row cannot be approved
    -- again: a second approval would silently re-stamp a
    -- finished decision. A rejected row can still be approved
    -- later (its status is 'rejected', not 'approved').
    -- Verify: review_verification(<approved user>, 'approved')
    -- must raise 'That verification is already approved.';
    -- review_verification(<pending user>, 'approved') still works.
    if exists (
      select 1 from public.verifications
      where user_id = p_user_id
        and status = 'approved'
    ) then
      raise exception 'That verification is already approved.';
    end if;
    if exists (
      select 1 from public.verifications
      where user_id = p_user_id
        and account_type = 'ordinary'
    ) then
      -- (M28) Keep the M27 §4 file-existence check: the selfie must
      -- not only be NAMED on the row — the file must really exist
      -- in the private 'verification-ids' bucket, in this user's
      -- own folder. Same folder check as the insert trigger (M25
      -- §5). M27 copied this function from M25 and dropped the M26
      -- guards below; this section restores them AND keeps the
      -- file check.
      if not exists (
        select 1 from public.verifications v
        where v.user_id = p_user_id
          and nullif(btrim(v.face_photo_url), '') is not null
          and exists (
            select 1 from storage.objects o
            where o.bucket_id = 'verification-ids'
              and o.name = split_part(v.face_photo_url, '?', 1)
              and (storage.foldername(o.name))[1] = p_user_id::text
          )
      ) then
        raise exception 'That user has no selfie to review — ask them to submit a selfie first.';
      end if;
    elsif not exists (
      select 1 from public.verifications v
      where v.user_id = p_user_id
        and nullif(btrim(v.id_front_url), '') is not null
        and nullif(btrim(v.id_back_url), '') is not null
        -- (M35) The URLs alone are not proof: both files must
        -- really exist in the private 'verification-ids' bucket,
        -- in this user's own folder — the same check the ordinary
        -- branch above applies to the selfie. A direct RPC call
        -- could otherwise approve a student whose ID photos were
        -- deleted from the bucket.
        and exists (
          select 1 from storage.objects o
          where o.bucket_id = 'verification-ids'
            and o.name = split_part(v.id_front_url, '?', 1)
            and (storage.foldername(o.name))[1] = p_user_id::text
        )
        and exists (
          select 1 from storage.objects o
          where o.bucket_id = 'verification-ids'
            and o.name = split_part(v.id_back_url, '?', 1)
            and (storage.foldername(o.name))[1] = p_user_id::text
        )
    ) then
      raise exception 'That student has no ID photos to review — ask them to submit photos first.';
    end if;
  end if;
  update public.verifications
    set status = p_status,
        -- (M19) An approval carries no reason or note; a rejection
        -- carries exactly the reason and note given. Either way the
        -- row never keeps a reason from an earlier decision.
        rejection_reason = case when p_status = 'rejected' then p_reason else null end,
        rejection_note = case when p_status = 'rejected' then v_note else null end
    where user_id = p_user_id;
  if not found then
    raise exception 'That student has no verification to review.';
  end if;
end;
$$;

revoke execute on function public.review_verification(uuid, text, text, text) from public;
grant execute on function public.review_verification(uuid, text, text, text) to authenticated;

-- End of milestone-35.sql. Verify with V1–V7 in the header,
-- then record the run (date + who ran it) in the milestone log as usual.
