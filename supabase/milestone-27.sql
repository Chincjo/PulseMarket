-- ===========================================================================
-- Milestone 27 — Night deep check 2026-11-29 (multi-currency hardening,
--   evidence role checks, wallet RPC).
--   Source: the morning deep check 2026-11-29 (12 medium, 37 low across
--   four reviewers) + this night run's follow-up fixes. No critical or
--   high hole was found; everything here is a medium/low hardening fix.
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (the code in this same change already
--      calls the new RPC in §1 and writes ledger currency; the app
--      works without this SQL, falling back to grouped client-side
--      sums — but the RPC is what makes the Wallet page exact).
--   2) Run this file ONCE in the Supabase SQL Editor, top to bottom.
--   3) NEVER re-run milestone-14.sql … milestone-26.sql. This file
--      itself is idempotent (every section says how), so a re-run is
--      safe, but run it once and check the verification steps.
--
-- PRE-RUN CHECKS (read-only, run first):
--   select count(*) from public.wallet_ledger where currency is null;
--     -- expect 0: every leg carries a currency since milestone-25.
--   select distinct currency from public.currency_rates
--     where ngn_per_unit <= 0;
--     -- expect 0 rows: §7's CHECK must pass on the existing seed.
--
-- CORRECTIONS TO THE MILESTONE-26 RECORD (no live change needed):
--   * M26 §10's header said the free-boost hole was still open until
--     M26 loosened the boost-insert policy. That was wrong: M21 §5
--     had already closed it (status must be 'pending_payment'). The
--     M26 wording only made 'cancelled' newly insertable, which is
--     inert — a cancelled purchase applies no boost (the apply
--     trigger only fires on paid rows). §2 below restores the M21
--     wording and records the correction here.
--   * M26 §8's header claimed its ON CONFLICT DO UPDATE kept re-runs
--     idempotent while preserving team-corrected rates. It did the
--     first, not the second: DO UPDATE overwrites a team-corrected
--     rate on every re-run. §10 below re-seeds the same six rows
--     with DO NOTHING, so a re-run never overwrites a correction.
--     Do NOT edit milestone-26.sql itself — the correction lives
--     here, in this file's header and §10.
--
-- DEFERRED (needs Richard's decision — NOT built here):
--   * Shipped-order ghost exit: a shipped order whose buyer never
--     confirms can only auto-release from 'delivered'; there is no
--     team mark-delivered step. Do not build it until he decides.
--
-- VALIDATION ORDER (M26 §5 lesson): every statement that VALIDATES
-- existing rows sits at the very END of this file (§11). §7 adds its
-- CHECK as NOT VALID, so a mid-file failure can never abort §8–§10.
-- ===========================================================================


-- ===========================================================================
-- Milestone 27, §1: per-currency wallet balances RPC.
--   The Wallet page used to sum every ledger leg into one ₦ balance.
--   With worldwide users (milestone-25) a seller can hold NGN, USD
--   and GHS at once, and one summed number is meaningless — worse,
--   it hid money in other currencies. The app now calls this RPC
--   (src/lib/wallet.js) and falls back to grouped client-side sums
--   until this SQL has run. Same auth pattern as get_wallet_balances
--   (milestone-18.sql line 931): the caller must be the wallet owner
--   or the team.
--   Verify: select * from get_wallet_balances_by_currency('<own-uid>')
--   as the owner returns one row per (bucket, currency) held.
-- ===========================================================================

create or replace function public.get_wallet_balances_by_currency(p_user_id uuid)
returns table (bucket text, currency text, balance bigint)
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Sign in first to read a wallet.';
  end if;
  if auth.uid() <> p_user_id and not public.pm_is_owner() then
    raise exception 'You can only read your own wallet.';
  end if;
  return query
    select w.bucket, coalesce(w.currency, 'NGN'), coalesce(sum(w.amount), 0)
    from public.wallet_ledger w
    where w.user_id = p_user_id
    group by w.bucket, coalesce(w.currency, 'NGN');
end;
$$;

revoke execute on function public.get_wallet_balances_by_currency(uuid) from public;
grant execute on function public.get_wallet_balances_by_currency(uuid) to authenticated;


-- ===========================================================================
-- Milestone 27, §2: restore the M21 boost-insert policy wording.
--   M26 §10 loosened the policy to `status is distinct from
--   'paid'` and its header claimed the free-boost hole was still
--   open. It was not: M21 §5 had already closed it (new rows must
--   be 'pending_payment'; only the team flips one to 'paid' after
--   confirming payment). The only status M26 newly allowed was
--   'cancelled', which is inert — a cancelled purchase applies no
--   boost, because pm_apply_paid_boost only fires on paid rows.
--   This section restores the exact M21 wording (milestone-21.sql
--   lines 269–272). No live row changes: a 'cancelled' row inserted
--   under the M26 wording stays cancelled and harmless.
--   Verify: as a seller, insert into boost_purchases with
--   status 'paid' → refused by RLS; status 'pending_payment' → OK.
-- ===========================================================================

drop policy if exists "Sellers insert their own boost purchases" on public.boost_purchases;
create policy "Sellers insert their own boost purchases"
  on public.boost_purchases for insert
  with check (seller_id = auth.uid() and status = 'pending_payment');


-- ===========================================================================
-- Milestone 27, §3: backfill boost_applied_at for pre-M26 paid rows.
--   Milestone-26 §10 added boost_applied_at so a paid purchase
--   cannot apply its boost twice, but rows paid before that column
--   existed still carry NULL. Their updated_at is when the team
--   confirmed the payment — i.e. when the boost was applied — so
--   stamp that. Idempotent: the WHERE clause skips rows already
--   stamped, so a re-run changes nothing.
--   Verify: select count(*) from boost_purchases where status =
--   'paid' and boost_applied_at is null; → 0 after this runs.
-- ===========================================================================

update public.boost_purchases
set boost_applied_at = updated_at
where status = 'paid'
  and boost_applied_at is null;


-- ===========================================================================
-- Milestone 27, §4: review_verification() — ordinary approval needs
--   a REAL selfie file, not just a named one.
--   Source: the LIVE copy in supabase/milestone-25.sql lines
--   958–1036, copied verbatim except for the change marked
--   (M27 §4) below. The insert trigger (M25 §5) checks the selfie
--   exists at submit time, but a row written before that trigger —
--   or through any path that skipped it — could otherwise be
--   approved on a selfie that was never uploaded, and the team
--   would approve a face they never saw. The check mirrors the
--   insert trigger exactly: the file must exist in the private
--   'verification-ids' bucket, in this user's own folder
--   (storage.foldername(name)[1] is the first folder, the user id).
--   The student branch is unchanged. No trigger statement is
--   included: review_verification is an RPC, not a trigger.
--   Verify: approve an ordinary user whose face_photo_url points
--   at a file that does not exist → refused with 'no selfie to
--   review'; approve one with a real uploaded selfie → approved.
-- ===========================================================================

drop function if exists public.review_verification(uuid, text);

create or replace function public.review_verification(p_user_id uuid, p_status text, p_reason text default null, p_note text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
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
  end if;
  -- (M18) Approval needs ID photos to review. Grandfathered rows
  -- are already approved, so they never pass through here again;
  -- a photo-less row must resubmit with photos first.
  -- (M25) Ordinary rows have no student ID photos: approval
  -- needs the selfie (face_photo_url) instead. A government ID
  -- photo is optional for ordinary users, so it is not required
  -- here.
  if p_status = 'approved' then
    if exists (
      select 1 from public.verifications
      where user_id = p_user_id
        and account_type = 'ordinary'
    ) then
      -- (M27 §4) The selfie must not only be NAMED on the row —
      -- the file must really exist in the private
      -- 'verification-ids' bucket, in this user's own folder.
      -- Same folder check as the insert trigger (M25 §5).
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
      select 1 from public.verifications
      where user_id = p_user_id
        and nullif(btrim(id_front_url), '') is not null
        and nullif(btrim(id_back_url), '') is not null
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


-- ===========================================================================
-- Milestone 27, §5: a conversation must be about a real listing
--   owned by its seller.
--   Source: the LIVE copy of public.pm_validate_conversation_insert()
--   in supabase/milestone-17.sql lines 408–444, copied verbatim
--   except for the change marked (M27 §5) below. The app re-reads
--   the listing in startConversation (src/lib/chat.js), but a
--   direct API insert used to open a chat "about" a listing the
--   seller never posted — or that never existed at all — and the
--   chat page would then show a dead listing card. The two-sided
--   approved-verification check, the flagged check and the blocked
--   check are unchanged. Existing conversations are untouched — this
--   trigger only fires on INSERT.
--   Verify: insert a conversation with a listing_id that belongs to
--   another seller → refused; with the seller's own listing → OK.
-- ===========================================================================

create or replace function public.pm_validate_conversation_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  -- (M27 §5) The listing must exist and belong to the
  -- conversation's seller.
  if NEW.listing_id is null or not exists (
    select 1 from public.listings
    where id = NEW.listing_id
      and seller_id = NEW.seller_id
  ) then
    raise exception 'That listing does not exist or does not belong to this seller.';
  end if;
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


-- ===========================================================================
-- Milestone 27, §6: evidence trigger — role, kind and mimetype.
--   Source: the LIVE copy of public.pm_verify_evidence_insert() in
--   supabase/milestone-26.sql §2 (lines 228+), copied verbatim
--   except for the changes marked (M27 §6) below. Three holes the
--   app already closes but the database did not:
--     (a) role: a direct API insert let the BUYER file the seller's
--         packing / waybill / receipt proof, or the SELLER file the
--         buyer's unboxing / dispute / return proof — and earn a
--         verified tick for it. Now each kind is tied to its side
--         of the order (team exempt, as everywhere).
--     (b) mimetype: the trigger trusted the caller's media_type
--         field, so a video renamed .jpg earned a photo tick (and
--         a photo renamed .webm earned a video tick). The stored
--         file's real mimetype in storage.objects must now match.
--     (c) order: evidence with no order_id earned a tick no order
--         page could ever show.
--   The fail-closed behaviour is unchanged: a failed check marks
--   the row unverified with a reason and never raises. The
--   duration_seconds residual from M26 §2 is still open (no trigger
--   can measure a video file) — unchanged here.
--   Verify (live, after this section runs):
--     1) Buyer inserts a 'packing' video for their own order with
--        a real file → row lands UNVERIFIED ('Only the seller can
--        add this proof.').
--     2) Seller inserts a 'packing' video whose stored file is a
--        photo → UNVERIFIED ('This must be a video file, not a
--        photo.').
--     3) Honest upload through the app → verified = true as before.
-- ===========================================================================


create or replace function public.pm_verify_evidence_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_seconds integer;
  v_path text;
  v_order public.orders%rowtype;
  v_mimetype text;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  -- (M27 §6) Evidence belongs to an order. A direct API insert used
  -- to be able to file evidence with no order at all; the row then
  -- earned a tick that no order page could ever show.
  if NEW.order_id is null then
    NEW.verified := false;
    NEW.verified_reason := 'Evidence needs an order.';
    return NEW;
  end if;

  -- (M26 H1) The file must really exist in the caller's own folder in
  -- the evidence-media bucket. A direct API insert used to be able to
  -- claim any URL with any duration and earn a verified tick: this
  -- trigger only recomputed verified from caller-supplied fields and
  -- never checked the file existed. Parse the stored URL back to its
  -- storage path (public URL, signed URL, or bare path — see
  -- storagePathFromUrl in src/lib/evidence.js), require the path to
  -- sit under the caller's own user folder, and require a matching
  -- row in storage.objects. Anything else fails closed as unverified
  -- (verified := false + reason, the trigger's existing behaviour for
  -- every failed check — it never raises), so the row is still stored
  -- and the student can see why it did not count.
  if NEW.url like '%/evidence-media/%' then
    v_path := split_part(split_part(NEW.url, '/evidence-media/', 2), '?', 1);
  else
    -- Bare storage path (no URL at all), query string stripped.
    v_path := split_part(NEW.url, '?', 1);
  end if;
  if v_path is null
    or v_path = ''
    or v_path not like auth.uid()::text || '/%'
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'evidence-media'
        and name = v_path
    ) then
    NEW.verified := false;
    NEW.verified_reason := 'Evidence must be a file you uploaded from this app.';
    return NEW;
  end if;

  -- (M27 §6) The stored file's mimetype must match the claimed
  -- media_type: a video renamed .jpg (or a photo renamed .webm)
  -- used to earn a tick, because the trigger only trusted the
  -- caller's media_type field. Supabase stores the real mimetype
  -- at upload; a missing mimetype fails closed like every other
  -- failed check here (unverified, never raised).
  select (o.metadata ->> 'mimetype') into v_mimetype
  from storage.objects o
  where o.bucket_id = 'evidence-media'
    and o.name = v_path;
  if NEW.media_type = 'photo'
    and (v_mimetype is null or v_mimetype not like 'image/%') then
    NEW.verified := false;
    NEW.verified_reason := 'This must be a photo file, not a video.';
    return NEW;
  end if;
  if NEW.media_type = 'video'
    and (v_mimetype is null or v_mimetype not like 'video/%') then
    NEW.verified := false;
    NEW.verified_reason := 'This must be a video file, not a photo.';
    return NEW;
  end if;

  -- (M27 §6) Role check: packing / waybill / receipt are the
  -- seller's proof that the parcel went out; unboxing / dispute /
  -- return are the buyer's proof of what arrived. The app enforces
  -- this, but a direct API insert used to let the buyer "pack" the
  -- parcel or the seller file a "dispute" video against their own
  -- order. Handoff photos are left open — both sides are at the
  -- meetup, and either may take the photo. The team is exempt, as
  -- everywhere else in this file.
  select * into v_order from public.orders where id = NEW.order_id;
  if not found then
    NEW.verified := false;
    NEW.verified_reason := 'That order does not exist.';
    return NEW;
  end if;
  if NEW.kind in ('packing', 'waybill', 'receipt')
    and auth.uid() <> v_order.seller_id
    and not public.pm_is_owner() then
    NEW.verified := false;
    NEW.verified_reason := 'Only the seller can add this proof.';
    return NEW;
  end if;
  if NEW.kind in ('unboxing', 'dispute', 'return')
    and auth.uid() <> v_order.buyer_id
    and not public.pm_is_owner() then
    NEW.verified := false;
    NEW.verified_reason := 'Only the buyer can add this proof.';
    return NEW;
  end if;

  if NEW.kind in ('handoff', 'waybill', 'receipt', 'return') then
    -- Photo kinds: a photo present is enough; videos never count.
    NEW.duration_seconds := null;
    if NEW.media_type <> 'photo' then
      NEW.verified := false;
      NEW.verified_reason := 'This must be a photo, not a video.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
    return NEW;
  end if;

  -- Video kinds.
  if NEW.media_type <> 'video' then
    NEW.verified := false;
    NEW.verified_reason := 'This must be a video — record it in the app.';
    return NEW;
  end if;
  if NEW.duration_seconds is null then
    NEW.verified := false;
    NEW.verified_reason := 'Could not measure the video length.';
    return NEW;
  end if;
  v_seconds := NEW.duration_seconds;

  if NEW.kind = 'dispute' then
    if v_seconds < 10 or v_seconds > 20 then
      NEW.verified := false;
      NEW.verified_reason := 'Video is ' || v_seconds || 's — dispute evidence must be 10–20s.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
  elsif NEW.kind = 'packing' then
    if v_seconds < 15 or v_seconds > 30 then
      NEW.verified := false;
      NEW.verified_reason := 'Video is ' || v_seconds || 's — packing video must be 15–30s.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
  elsif NEW.kind = 'unboxing' then
    if v_seconds <= 0 or v_seconds > 60 then
      NEW.verified := false;
      NEW.verified_reason := 'Video is ' || v_seconds || 's — unboxing video must be no longer than 60 seconds.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
  else
    NEW.verified := false;
    NEW.verified_reason := 'Unknown evidence kind.';
  end if;
  return NEW;
end;
$$;

-- ===========================================================================
-- Milestone 27, §7: currency_rates must hold a positive rate.
--   A zero or negative ngn_per_unit would make fee math divide by
--   (or multiply to) nonsense — pm_fee_breakdown divides by the
--   rate — and a rate of 0 would price every fee at nothing. The
--   seed has never held such a row, but nothing in the database
--   refused one. Added as NOT VALID here and validated in §11 at
--   the very end of this file, so a bad legacy row (none expected —
--   see the pre-run check in the header) fails loudly at §11
--   instead of aborting §8–§10 mid-file (M26 §5 lesson).
--   Guarded by a pg_constraint check, so a re-run is a no-op.
-- ===========================================================================

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'currency_rates_ngn_per_unit_positive'
      and conrelid = 'public.currency_rates'::regclass
  ) then
    alter table public.currency_rates
      add constraint currency_rates_ngn_per_unit_positive
      check (ngn_per_unit > 0) not valid;
  end if;
end $$;


-- ===========================================================================
-- Milestone 27, §8 + §9: ledger trigger — currency backstop and the
--   H6 refund guard.
--   Source: the LIVE copy of public.pm_validate_ledger_insert() in
--   supabase/milestone-26.sql §6 (lines 2084+), copied verbatim
--   except for the changes marked (M27 §8) and (M27 §9) below.
--   §8: a ledger leg for an order is always in the order's
--   currency — see the inline comment. §9: the team-only zero-leg
--   repair (H6) now also refuses a released order that already has
--   refund legs, mirroring release_order() (M24).
--   No trigger statement is included: the trigger already exists
--   on wallet_ledger; this CREATE OR REPLACE redefines the
--   function it calls.
--   Verify:
--     1) Call release_order() on a delivered order, then check the
--        two release legs carry the order's currency (not NULL).
--     2) On a 'released' order with refund legs and no release
--        legs, a team insert of a release held leg is refused.
-- ===========================================================================


create or replace function public.pm_validate_ledger_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_half integer := 0;
  v_held_sum integer := 0;
  v_owed integer := 0;
  v_avail_sum integer := 0;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund')
    and NEW.order_id is null then
    raise exception 'A % ledger entry needs an order.', NEW.kind;
  end if;

  if NEW.order_id is not null then
    -- (F4) Lock the order row first: every sum read below (advance,
    -- held sum, owed debt) is then taken after the lock, so two
    -- concurrent money moves for this order queue here and the
    -- second one sees the first one's committed rows. The app's
    -- paired insert holds the lock for both of its rows (same
    -- transaction), and auto_release_overdue_orders() already holds
    -- it (FOR UPDATE SKIP LOCKED) — re-locking in the same
    -- transaction is a no-op.
    select * into v_order from public.orders where id = NEW.order_id for update;
    if not found then
      raise exception 'That order does not exist.';
    end if;
    -- (M27 §8) Currency backstop: a ledger leg for an order is
    -- always in the order's currency. The app writes it in
    -- recordLedgerMove (src/lib/orders.js), but RPC-written legs
    -- (release_order, auto_release_overdue_orders) never set it,
    -- so those legs used to land with no currency and the
    -- per-currency wallet sums dropped them. The order's currency
    -- wins over whatever the caller sent; legs with no order keep
    -- the caller's currency untouched.
    NEW.currency := coalesce(v_order.currency, 'NGN');
    -- Shipping advance already paid out for this order.
    select coalesce(sum(amount), 0) into v_advance
    from public.wallet_ledger
    where order_id = NEW.order_id
      and kind = 'shipping_advance'
      and bucket = 'available';
  end if;

  -- Frozen money does not move: the team resolves the dispute first.
  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'debt')
    and NEW.order_id is not null
    and coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  if NEW.kind = 'hold' then
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can hold money for an order.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never hold money.';
    end if;
    -- (F11) A hold is the team confirming the buyer's transfer
    -- arrived, which only ever happens while the order is 'paid'.
    if v_order.status <> 'paid' then
      raise exception 'A hold can only be recorded once the buyer has marked the order paid.';
    end if;
    if NEW.user_id <> v_order.seller_id or NEW.bucket <> 'held'
      or NEW.amount <> v_order.total then
      raise exception 'A hold must put the order total in the seller''s held bucket.';
    end if;
  elsif NEW.kind = 'release' then
    -- (DB-1a) Only the buyer, the team, or the seller after 48h can
    -- release held money. Without this, the seller could insert
    -- the two release rows themselves while the order is still
    -- 'held' and take the money before delivery — the trigger only
    -- checked amounts and status, never who was writing. The seller
    -- branch mirrors the order-update trigger (48h auto-release
    -- only). The buyer-fault remaining-shipping leg is written by
    -- the team, so pm_is_owner() covers it.
    -- (Milestone 24) The seller branch also covers a 'released'
    -- order: release_order() completes a half-move there, and the
    -- bucket branches below only ever allow the exact missing
    -- completion leg on a released order, so a seller still cannot
    -- write anything else. The 48h gate still applies.
    if not (auth.uid() = v_order.buyer_id or public.pm_is_owner()
      or (auth.uid() = v_order.seller_id and v_order.status in ('delivered', 'released')
          and v_order.delivered_at is not null
          and v_order.delivered_at <= now() - interval '48 hours')) then
      raise exception 'Only the buyer, the PulseMarket team, or the seller after 48 hours can release held money.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never release held money.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A release pays the seller of the order.';
    end if;
    if not exists (
      select 1 from public.wallet_ledger
      where order_id = NEW.order_id and kind = 'hold' and bucket = 'held'
    ) then
      raise exception 'A release needs the money to be held first.';
    end if;
    if NEW.bucket = 'held' then
      -- (Milestone 23) A release held leg is also allowed on a
      -- 'released' order when it completes a missing leg — the
      -- available leg is already there with the right amount
      -- (release_order §4a verifies it before writing). Any other
      -- released-order release is still refused.
      -- Verify: (Milestone 26, H6) team-only zero-leg repair — a
      -- 'released' order with NO release leg at all (both legs were
      -- lost / never written) may gain its held leg, but only from
      -- the team. Non-team callers are still refused, and the
      -- exact-amount check (-(total - advance)) and the return-open
      -- check below still apply. The matching available leg needs
      -- no change: its branch already accepts a 'released' order
      -- once this held leg exists (actor check allows the team;
      -- amount must be item_price + shipping_fee - advance).
      if v_order.status <> 'delivered'
        and not (
          v_order.status = 'released'
          and exists (
            select 1 from public.wallet_ledger
            where order_id = NEW.order_id and kind = 'release' and bucket = 'available'
              and amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance, 0)
          )
          or (
            v_order.status = 'released'
            and public.pm_is_owner()
            and not exists (
              select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind = 'release'
            )
            -- (M27 §9) ... and no refund leg exists. A 'released'
            -- order that was actually refunded (refund legs present,
            -- status wrong) must never gain release legs on top of
            -- the refund — that would pay the seller money the buyer
            -- already got back. Mirrors release_order() (M24), which
            -- refuses to complete a half-move when refund legs exist.
            and not exists (
              select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind = 'refund'
            )
          )
        ) then
        raise exception 'A release can only be written once delivery is confirmed.';
      end if;
      if coalesce(v_order.return_status, '') = 'opened' then
        raise exception 'A return is open — the held money cannot be released.';
      end if;
      if NEW.amount <> -(v_order.total - v_advance) then
        raise exception 'A release must take exactly what is still held (total minus any advance already paid).';
      end if;
    elsif NEW.bucket = 'available' then
      -- The full release, or the remaining-shipping leg of a
      -- buyer-fault return (the buyer gets the item price back, the
      -- seller keeps the rest of the shipping fee).
      if NEW.amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance, 0)
        and coalesce(v_order.return_status, '') <> 'opened' then
        -- (Milestone 23) Same completion allowance as the held leg
        -- above: a 'released' order may gain its missing available
        -- leg when the held leg is already there with the right
        -- amount (release_order §4a verifies it first).
        if v_order.status <> 'delivered'
          and not (
            v_order.status = 'released'
            and exists (
              select 1 from public.wallet_ledger
              where order_id = NEW.order_id and kind = 'release' and bucket = 'held'
                and amount = -(v_order.total - v_advance)
            )
          ) then
          raise exception 'A release can only be written once delivery is confirmed.';
        end if;
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = NEW.order_id and kind = 'release' and bucket = 'held'
        ) then
          raise exception 'A release to the seller needs its held leg first.';
        end if;
      elsif coalesce(v_order.return_status, '') = 'opened'
        and NEW.amount = greatest(v_order.shipping_fee - v_advance, 0) then
        -- Buyer-fault return leg: written while the order is still
        -- shipped or delivered, as part of resolving the return.
        if v_order.status not in ('shipped', 'delivered') then
          raise exception 'The remaining-shipping leg can only be written while the order is shipped or delivered.';
        end if;
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = NEW.order_id and kind = 'refund' and bucket = 'held'
        ) then
          raise exception 'The remaining-shipping leg needs the refund held leg first.';
        end if;
        -- (Milestone 24) This leg is the buyer-fault remainder
        -- ONLY: on a seller-fault return the buyer is refunded the
        -- FULL total (shipping included), so paying the seller the
        -- shipping remainder too would conjure money from nothing.
        -- And the buyer's refund must already be written — the old
        -- check only required the held leg, so in the window after
        -- the refund legs were written but before the order flipped
        -- to refunded, a seller-fault return could still take this
        -- leg (a seller after 48h on a delivered order passes the
        -- release actor check above).
        if v_order.return_reason not like 'Buyer fault%' then
          raise exception 'The remaining-shipping leg is only for a buyer-fault return.';
        end if;
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = NEW.order_id and kind = 'refund' and bucket = 'available'
        ) then
          raise exception 'The remaining-shipping leg needs the buyer refund first.';
        end if;
      else
        raise exception 'A release must pay the seller exactly the item price plus the shipping fee, minus any advance already paid.';
      end if;
    else
      raise exception 'A release moves money between held and available only.';
    end if;
  elsif NEW.kind = 'shipping_advance' then
    -- (DB-1d) Only the seller (or the team fixing a record) can
    -- claim the shipping advance. The trigger already checks the
    -- row pays the seller; this checks who is writing it.
    if auth.uid() <> v_order.seller_id and not public.pm_is_owner() then
      raise exception 'Only the seller can claim the shipping advance.';
    end if;
    if v_order.payment_method <> 'held' or v_order.status not in ('shipped', 'delivered') then
      raise exception 'A shipping advance is only paid once the order has shipped.';
    end if;
    -- (M25 shipping change) No courier allowlist any more: the
    -- advance is proof-complete only. Any transport name earns it
    -- once the waybill number + receipt photo are on the order
    -- (checked just below) — the old allowlist check is gone.
    -- A meet-in-person order can never reach here with a real
    -- advance anyway: its shipping fee is 0, so the only legs it
    -- could ever write are a pair of 0 rows.
    -- The proof must already be on the order: the app saves the
    -- waybill number + receipt photo and ships the order first, so
    -- an advance with no proof behind it is refused here.
    if v_order.waybill_number is null or btrim(v_order.waybill_number) = ''
      or v_order.receipt_photo is null then
      raise exception 'A shipping advance needs the waybill number and receipt photo on the order.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A shipping advance pays the seller of the order.';
    end if;
    v_half := v_order.shipping_fee / 2;
    if NEW.bucket = 'held' and NEW.amount <> -v_half then
      raise exception 'A shipping advance moves exactly half the shipping fee out of hold.';
    elsif NEW.bucket = 'available' then
      if NEW.amount <> v_half then
        raise exception 'A shipping advance pays exactly half the shipping fee.';
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'shipping_advance' and bucket = 'held'
      ) then
        raise exception 'A shipping advance to the seller needs its held leg first.';
      end if;
    elsif NEW.bucket not in ('held', 'available') then
      raise exception 'A shipping advance moves money between held and available only.';
    end if;
  elsif NEW.kind = 'refund' then
    -- (M20 D-3 / M-1 — READ THIS BEFORE CHANGING THE AMOUNTS
    -- BELOW.) A buyer who is refunded loses NOTHING when the
    -- seller is at fault (seller-fault return: FULL total), and
    -- the books must still balance. A TEAM refund with no return
    -- open is different: the buyer gets item + shipping back and
    -- the fees stay with PulseMarket (owner decision 2026-11-26).
    -- The old amounts created money whenever a shipping advance
    -- had been paid: the buyer leg paid item + shipping in full
    -- (8,500) while the seller KEPT the advance (1,750) with no
    -- debt recorded — 8,500 + 1,750 = 10,250 out of 8,925 held,
    -- so 1,325 naira was conjured out of nothing on a 5,000 /
    -- 3,500 order with a 1,750 advance. The fixed leg design is:
    --   * refund held leg, seller: -(total - advance)
    --   * refund available leg, buyer: +total for a seller-fault
    --     return (the FULL total, fees included); +(item_price +
    --     shipping_fee) for a team refund with no return open
    --     (NOT the total, NOT total - advance)
    --   * seller debt leg, seller available: -advance (kind
    --     'debt', written by the team via recordSellerDebt; skip
    --     it when advance = 0)
    -- The buyer nets the refund amount; the seller nets 0
    -- (advance received, then owed straight back); the hold
    -- drains to 0; on a team refund the fee stays with
    -- PulseMarket.
    -- WHY THERE IS NO SEPARATE +advance BUYER LEG: the
    -- wallet_ledger_one_refund_idx unique index allows exactly
    -- ONE 'refund' row per (order, bucket), so a second
    -- buyer-available refund row and a seller-available refund
    -- row can never exist — the +advance is folded into the
    -- buyer's leg instead (+total on a seller-fault return,
    -- +item + shipping on a team refund), and the clawback rides
    -- on the existing 'debt' kind (one debt per order, draft §2
    -- index), which is exactly what resolveReturn already
    -- records. The net money movement is identical to the
    -- four-leg sketch (held -(total-advance); buyer +(refund
    -- amount - advance); seller -advance; buyer +advance) —
    -- only the row shape differs.
    -- Buyer-fault is unchanged and already balances: refund
    -- available pays the buyer the item price only, and the
    -- 'release' remaining-shipping leg pays the seller
    -- (shipping - advance), so the buyer nets
    -- item + shipping - advance and the seller keeps the advance.
    -- (Milestone 26, H8) NO check in this trigger requires the
    -- seller-debt leg before a refund leg — deliberately. The
    -- debt leg is ALWAYS written AFTER both refund legs: the app
    -- writes both refund legs in one recordLedgerMove call, held
    -- leg first (src/lib/orders.js:76, src/lib/shipping.js:106);
    -- resolveReturn seller-fault writes the refund legs at
    -- src/lib/shipping.js:1227, then recordSellerDebt at :1235,
    -- then flips to refunded; refundHeldOrder writes the refund
    -- legs at src/lib/orders.js:1254, then the debt write at
    -- :1297, then closeOut() flips to refunded. Requiring the
    -- debt first would refuse every real refund with an advance.
    -- Enforcement lives at the flip instead: M21's
    -- pm_m21_require_refund_debt() (supabase/milestone-21.sql:90)
    -- refuses to mark an order refunded while an advance is owed
    -- with no debt row. Residual gap, stated plainly: refund legs
    -- written but the order never flipped to refunded (a crash,
    -- or a team session stopping after the legs) leaves the buyer
    -- refunded and the seller keeping the advance until someone
    -- next tries the flip or re-runs the team flow.
    -- (DB-2) Cash orders never hold money, so they can never refund
    -- through the ledger. A cash return is sorted out face to face.
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never refund through the ledger.';
    end if;
    -- (DB-1b) A refund while a return is open is the team's job:
    -- the buyer opens the return, the team adjudicates fault. A
    -- buyer inserting refund rows directly could pick 'Seller
    -- fault' and pay themselves in full with no adjudication. (A
    -- cancel reversal from reserved/paid has no return open, so it
    -- is unaffected.)
    if coalesce(v_order.return_status, '') = 'opened' and not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can write a refund while a return is open.';
    end if;
    if NEW.bucket = 'held' then
      if NEW.user_id <> v_order.seller_id
        or NEW.amount <> -(v_order.total - v_advance) then
        raise exception 'A refund must take exactly what is still held (total minus any advance already paid).';
      end if;
      -- Either a return is open (the normal refund), or the order
      -- is still reserved/paid and the hold is being reversed on
      -- cancellation — or (F2) the team is refunding a held order
      -- the seller never shipped, with no return open.
      if coalesce(v_order.return_status, '') <> 'opened'
        and v_order.status not in ('reserved', 'paid')
        and not (public.pm_is_owner() and v_order.status in ('held', 'shipped', 'delivered')) then
        raise exception 'A refund out of hold needs an open return, or a team refund of a held, shipped or delivered order.';
      end if;
      -- Verify: (Milestone 26, H7) when no return is open and the
      -- order is still reserved/paid, the hold reversal is the
      -- buyer or the team cancelling — a seller must never write
      -- it. Safe for the honest flow: cancelOrder
      -- (src/lib/orders.js:1690) only lets the buyer or the team
      -- cancel a paid order, and a seller cancelling reserved
      -- writes no leg (no hold exists yet on a reserved order).
      if coalesce(v_order.return_status, '') <> 'opened'
        and v_order.status in ('reserved', 'paid')
        and not (auth.uid() = v_order.buyer_id or public.pm_is_owner()) then
        raise exception 'Only the buyer or the PulseMarket team can reverse a hold on a reserved or paid order.';
      end if;
    elsif NEW.bucket = 'available' then
      if public.pm_is_owner() and v_order.status in ('held', 'shipped', 'delivered')
        and coalesce(v_order.return_status, '') <> 'opened' then
        -- (F2) Team refund with no return open (refundHeldOrder):
        -- owner decision 2026-11-26 — team refunds KEEP the fee:
        -- the buyer gets item + shipping back, NOT the total. A
        -- held order never shipped has no advance; on a
        -- shipped/delivered order the app must also record the
        -- shipping advance as a seller debt (recordSellerDebt,
        -- -advance) so the seller does not keep money the buyer
        -- was refunded — see the M-1 note at the top of the
        -- refund branch. No return is open, so the fault-amount
        -- rules below do not apply.
        if NEW.user_id <> v_order.buyer_id
          or NEW.amount <> v_order.item_price + v_order.shipping_fee then
          raise exception 'A team refund pays the buyer the item price plus the shipping fee — the fees stay with PulseMarket.';
        end if;
      else
        if coalesce(v_order.return_status, '') <> 'opened' then
          raise exception 'A refund to the buyer needs an open return.';
        end if;
        if v_order.status not in ('shipped', 'delivered') then
          raise exception 'A refund to the buyer can only be written once the order has shipped.';
        end if;
        if NEW.user_id <> v_order.buyer_id then
          raise exception 'A refund pays the buyer of the order.';
        end if;
        if v_order.return_reason like 'Seller fault%' then
          -- (M20 D-3 / M-1) The buyer gets the FULL total back,
          -- fees included. The amount is the total — NOT
          -- item + shipping and NOT total - advance (the advance
          -- is clawed back separately as a seller debt; see the
          -- note at the top of the refund branch).
          if NEW.amount <> v_order.total then
            raise exception 'A seller-fault refund pays the buyer the order total in full.';
          end if;
        elsif v_order.return_reason like 'Buyer fault%' then
          if NEW.amount <> v_order.item_price then
            raise exception 'A buyer-fault refund pays the buyer the item price only.';
          end if;
        else
          raise exception 'A refund to the buyer needs a return reason that says whose fault it is.';
        end if;
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'refund' and bucket = 'held'
      ) then
        raise exception 'A refund to the buyer needs its held leg first.';
      end if;
    else
      raise exception 'A refund moves money between held and available only.';
    end if;
  elsif NEW.kind = 'debt' then
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can record a seller debt.';
    end if;
    if NEW.order_id is not null and NEW.user_id <> v_order.seller_id then
      raise exception 'A seller debt belongs to the seller of the order.';
    end if;
    if NEW.bucket <> 'available' or NEW.amount >= 0 then
      raise exception 'A seller debt is a negative available entry.';
    end if;
  elsif NEW.kind = 'repayment' then
    -- (DB-1c) A repayment is the team recording money the seller
    -- paid back. A seller writing repayment rows for themselves
    -- would clear their own debt with no payment — and no app code
    -- ever writes a repayment, so a direct API insert is currently
    -- the only way one appears.
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can record a repayment.';
    end if;
    if NEW.order_id is null then
      raise exception 'A repayment needs an order.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A repayment belongs to the seller who owed the debt.';
    end if;
    -- (Milestone 22) A repayment settles the debt WITHOUT crediting
    -- the seller's withdrawable balance, so it lives in the
    -- 'settled' bucket, never 'available'. The old rule wrote it as
    -- a positive 'available' entry: after a seller-fault refund the
    -- seller's available balance is advance (+1,750) + debt (-1,750)
    -- = 0, and recording the genuine 1,750 repayment as +1,750
    -- 'available' put the balance back to +1,750 — money the seller
    -- had already received once as the advance and then paid back.
    -- Withdrawing it would have paid the advance twice. The debt
    -- math is unchanged: sellerDebtAmount() nets 'debt' against
    -- 'repayment' by kind (no bucket filter), and the balances RPC
    -- and the app only sum the 'held' and 'available' buckets, so a
    -- 'settled' repayment is invisible to withdrawable balances.
    -- The cap below is kind-based, so it still caps the repayment
    -- at the outstanding debt. (The wallet_ledger bucket CHECK is
    -- widened to include 'settled' in §8 of milestone-22.sql.)
    if NEW.bucket <> 'settled' or NEW.amount <= 0 then
      raise exception 'A repayment settles a debt without crediting the seller — it lives in the settled bucket.';
    end if;
    -- A repayment may never exceed what the seller still owes on
    -- this order — otherwise a seller could mint money by writing
    -- repayment rows for themselves. (The order-row lock above
    -- serialises concurrent repayments, so two at once cannot both
    -- pass against the same outstanding debt.)
    select coalesce(sum(abs(amount)), 0) into v_owed
    from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'debt';
    select v_owed - coalesce(sum(amount), 0) into v_owed
    from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'repayment';
    if NEW.amount > v_owed then
      raise exception 'A repayment cannot exceed the debt still owed on this order.';
    end if;
  elsif NEW.kind = 'withdrawal' then
    if NEW.bucket <> 'available' or NEW.amount >= 0
      or NEW.user_id <> auth.uid() then
      raise exception 'A withdrawal takes money out of your own available balance.';
    end if;
    -- (F4) A withdrawal usually has no order to lock, so serialise
    -- per user instead: two concurrent withdrawals can no longer
    -- both read the same balance and both pass.
    perform pg_advisory_xact_lock(727001, hashtext(NEW.user_id::text));
    select coalesce(sum(amount), 0) into v_avail_sum
    from public.wallet_ledger
    where user_id = NEW.user_id and bucket = 'available';
    if v_avail_sum + NEW.amount < 0 then
      raise exception 'A withdrawal cannot take more than the available balance.';
    end if;
  else
    -- Verify: (Milestone 26) defence in depth — the M6:121 CHECK
    -- already limits kind to ('hold', 'release', 'refund',
    -- 'shipping_advance', 'withdrawal', 'debt', 'repayment') and
    -- all seven kinds have a branch above, so no honest insert
    -- reaches this ELSE; it exists so an unknown kind can never
    -- slip through silently if the CHECK is ever widened.
    raise exception 'Unknown ledger kind: %.', NEW.kind;
  end if;

  -- Held money can never leave hold more than entered: the order's
  -- held sum must stay >= 0 after this row. This is the backstop
  -- against a release and a refund (or any two racing money moves)
  -- draining the same hold twice — the unique indexes only stop
  -- two rows of the SAME kind. (F4) The order-row lock taken above
  -- is what makes this read-then-check safe against a concurrent
  -- move: the second move waits, then re-reads the sum including
  -- the first move's committed rows.
  if NEW.bucket = 'held' and NEW.amount < 0 and NEW.order_id is not null then
    select coalesce(sum(amount), 0) into v_held_sum
    from public.wallet_ledger
    where order_id = NEW.order_id and bucket = 'held';
    if v_held_sum + NEW.amount < 0 then
      raise exception 'There is not enough money held for this order to cover this move.';
    end if;
  end if;

  return NEW;
end;
$$;

-- ===========================================================================
-- Milestone 27, §10: re-seed the six M26 §8 currencies — DO NOTHING.
--   Same six rows, same rates and symbols as milestone-26.sql §8
--   (CDF 0.5, GYD 7, KGS 17, KYD 1740, XCD 535, ZWL 0.06 — anchors
--   in src/lib/data.js COUNTRIES, quoted in the M26 §8 header).
--   The ONLY change from M26 is ON CONFLICT DO NOTHING instead of
--   DO UPDATE: M26's header claimed DO UPDATE preserved
--   team-corrected rates, but it overwrites one on every re-run.
--   DO NOTHING keeps a team-corrected rate intact and is still
--   idempotent — a re-run inserts nothing new. Do NOT edit
--   milestone-26.sql itself; the correction lives here.
--   Verify: select currency, ngn_per_unit from currency_rates
--   where currency in ('CDF','GYD','KGS','KYD','XCD','ZWL');
--   → six rows, rates as above (or a team-corrected rate, kept).
-- ===========================================================================

insert into public.currency_rates (currency, symbol, ngn_per_unit)
values
  ('CDF', 'FC', 0.5), ('GYD', 'G$', 7), ('KGS', 'с', 17),
  ('KYD', '$', 1740), ('XCD', '$', 535), ('ZWL', 'Z$', 0.06)
on conflict (currency) do nothing;


-- ===========================================================================
-- Milestone 27, §11: validate the §7 CHECK (runs LAST, on purpose).
--   The constraint was added NOT VALID in §7 so that a bad legacy
--   row could not abort §8–§10 mid-file (M26 §5 lesson). This is
--   the only validating statement in the file, and it sits here at
--   the end. If it fails, a legacy currency_rates row holds a rate
--   of 0 or less — fix that row first, do not weaken the CHECK.
-- ===========================================================================

alter table public.currency_rates
  validate constraint currency_rates_ngn_per_unit_positive;
