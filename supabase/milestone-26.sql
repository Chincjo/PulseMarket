-- =====================================================================
-- PulseMarket — Milestone 26 (night deep check fixes, 2026-11-28)
-- Code first, then SQL; push + live run only with Richard's approval.
-- =====================================================================
-- HOW TO RUN (only after Richard approves, code first then SQL):
--   1. Open the Supabase SQL Editor for project jkvrkhqmzvpiovalhybf.
--   2. Paste this whole file and run it ONCE. It is idempotent:
--      CREATE OR REPLACE functions, ALTER TABLE ... IF NOT EXISTS,
--      INSERT ... ON CONFLICT DO UPDATE, and DO blocks guarded by
--      pg_constraint checks, so a second run changes nothing and
--      returns "Success. No rows returned".
--   3. Do NOT run milestone-14..19 or milestone-23..25 again — all
--      already live. This file only carries the §1–§10 changes below.
--   4. PRE-RUN CHECKS (read-only queries in each section header):
--      §5 L13: no blank university/student_id/full_name/country/
--      face_photo_url on verifications, or VALIDATE fails loudly.
--      §8: no live row holds a currency with no currency_rates row,
--      or the FK/CHECK adds fail loudly naming the values.
--      §9 L11: no live orders row holds courier/transport_ref over
--      120 chars or waybill over 64, or ADD CONSTRAINT fails.
--
-- WHAT THIS FIXES (from the 2026-11-28 night deep check):
--   §1 pm_server_now() — the app-side 48h auto-release and the
--   reservation-expiry sweep used to compare the server-written
--   delivered_at / created_at against Date.now(), the phone's own
--   clock. A seller who set their clock >48h ahead and opened the
--   app could release themselves early, before the buyer had 48h
--   to inspect or raise an issue. The app now asks the server for
--   the time (src/lib/autoRelease.js) and falls back to the device
--   clock only until this file has run. The countdown display is
--   unchanged (display only, no money moves on it).
--   §2 H1 — pm_verify_evidence_insert(): verified is set only when
--   the evidence url resolves to a real object in the
--   evidence-media bucket in the caller's own folder (storage.
--   objects existence check). Defence-in-depth: the live M18
--   trigger pm_evidence_url_check already raises on bogus URLs.
--   Residual: duration_seconds is still caller-supplied; full
--   closure needs server-side measurement later.
--   §3 H2/H3/M7/M17 — pm_validate_order_insert() + pm_shipping_fee():
--   order currency must match the listing currency; seller must
--   be approved + unflagged; same_state also compares country;
--   shipping_fee is in the ORDER's currency (domestic = NGN zone
--   fee converted via pm_currency_rate, minimum 1; international
--   = 0, team confirms the real price). New 5-arg overload of
--   pm_shipping_fee; the 2-arg form is unchanged. NOTE: the M25
--   validation test T25 bakes in the old behaviour and must be
--   updated (international shipping 3500 -> 0). App side changed
--   in the same run: payments.js shippingZone() now converts the
--   NGN zone fee into the order currency, and orders.js +
--   Checkout.jsx pass listing.currency (verified in Node: GHS far
--   39, USD same 1, KWD domestic 1, international 0; NGN unchanged).
--   §4 H4/M8/M9/L8/L9/L16 — pm_validate_order_update() +
--   release_order(): courier may change only in the held→shipped
--   proof move; a buyer may freeze only with an open dispute;
--   the half-move completion branch now checks frozen + open
--   returns; seller 48h branch no longer relies on three-valued
--   logic for NULL delivered_at (still refuses); handoff changes
--   blocked when NEW.frozen is true too; team photo-correction
--   checks the subject's folder, not the caller's. Zero-leg
--   release error message corrected (no money moved). Caveat:
--   the standalone pm_freeze_handoff_fields() (M23 §13) still
--   checks OLD.frozen only — align in a future milestone.
--   §5 H5/M6/L13/L14 — pm_validate_verification_update() +
--   review_verification(): approved rows lock account_type,
--   full_name, country, currency; cross-type photos locked on
--   both OLD and NEW account_type (closes the two-step
--   student→ordinary switch with no face review); review refuses
--   approving an already-approved row and mismatched rejection
--   reasons; §1 CHECK now also refuses blank strings. Pending
--   rows may still change account_type (reviewed under the new
--   type — deliberate, see §5 header).
--   §6 H6/H7/H8 — pm_validate_ledger_insert(): refund held-leg on a
--   reserved/paid order now requires buyer-or-team; team-only
--   repair path for a zero-leg released order (held leg allowed
--   when no release legs exist); ELSE raises 'Unknown ledger
--   kind' (M6:121 CHECK verified to exist). H8: NO new check —
--   the app writes the debt leg AFTER the refund legs, so no
--   safe point exists here; the debt IS enforced at the flip by
--   M21's pm_m21_require_refund_debt(). Residual gap (crash
--   between legs and flip) is documented in §6.
--   §7 M14/M15 — pm_apply_paid_boost(): SELECT ... FOR UPDATE on
--   the listing row first (double-confirm race); per-purchase
--   boost_applied_at marker so a paid→pending→paid flip after
--   expiry cannot re-apply a free boost. Tier validation left
--   alone (already constrained to 500/1000 three ways).
--   §8 M16/L12 — currency seed + pm_currency_rate(): adds CDF 0.5,
--   GYD 7, KGS 17, XCD 535, ZWL 0.06 and KYD 1740 (six, not five
--   — KYD was also missing); ZWG kept untouched (different
--   currency from ZWL). Currency columns get CHECKs against the
--   seeded set; pm_currency_rate() now RAISES on unknown instead
--   of silently falling back to USD 1450. NOT FIXED: ~50
--   pre-existing seed rates drift from the app's data.js rates
--   (sharpest: COP seed 0.38 vs app 380; LYD seed 26 vs app
--   290) — needs a rate-by-rate reconciliation against a live
--   reference; do not bulk-copy either side.
--   §9 M13/L6/L11/L17/L18 — pm_rate_limit_security_log() (NULL rows
--   get their own rate-limit bucket); transport length CHECKs
--   (courier/transport_ref ≤120, waybill ≤64); pickup tickets
--   refused on cancelled/refunded/released orders. Verified
--   already covered, no SQL: L6 (pickup status CHECK exists
--   since M5); L17 (notifications has no order_id/
--   conversation_id columns, so the IDs have nowhere to live).
--   L7 SKIPPED deliberately: M23 §1 allows description/
--   condition edits mid-order by design — needs Richard's
--   decision, not a silent patch.
--   §10 Free boost via direct insert-as-paid (found during the M26
--   review — pre-existing since M24): the seller insert policy on
--   boost_purchases checked only seller_id = auth.uid(), and the
--   M24 AFTER INSERT trigger applies the boost for any new row
--   with status 'paid' (OLD is NULL on insert). A seller could
--   insert a 'paid' row through the API and get a free boost with
--   no team confirmation and no payment. Sellers may now only
--   insert non-'paid' rows; the team has no insert policy (they
--   confirm by updating pending rows) and purchase_boost() inserts
--   pending rows via its SECURITY DEFINER RPC, so no honest flow
--   is affected.
-- =====================================================================

-- §1 — Server clock for the app-side 48h checks.
-- A plain read of the database clock. No arguments, no writes, no
-- user data: any signed-in user may call it (the app calls it on
-- sign-in next to the auto-release check). STABLE + SECURITY
-- INVOKER: it runs with the caller's rights and only returns now().
create or replace function public.pm_server_now()
returns timestamptz
language sql
stable
as $$
  select now();
$$;

grant execute on function public.pm_server_now() to authenticated;
revoke execute on function public.pm_server_now() from anon;

-- ===========================================================================
-- Milestone 26, §2 — H1: a fake "verified" evidence tick could be faked
--   by a direct Supabase insert.
--
--   BEFORE: public.pm_verify_evidence_insert() (milestone-14.sql §7)
--   recomputed verified from caller-supplied fields only (kind,
--   media_type, duration_seconds) and never looked at the file. A
--   direct API insert could claim any URL — including a URL that
--   points at nothing — with a duration inside the kind's range and
--   earn verified = true. The app path (src/lib/evidence.js
--   uploadEvidence) measures the video and uploads it first, but a
--   caller who skips the app bypasses all of that.
--
--   FIX (this section, one gate only): verified may only be set true
--   when the stored URL resolves to a real object in the evidence
--   storage bucket inside the caller's own folder — the URL parses
--   to a storage path under <auth.uid()>/ AND a matching row exists
--   in storage.objects for bucket 'evidence-media' + that path. If
--   the file does not exist (or the URL points at someone else's
--   folder, another bucket, or nothing at all), verified stays
--   false with a plain verified_reason and the row is still stored
--   — that is this trigger's existing behaviour for every failed
--   check (it never raises), so the student can see why the row did
--   not count. Chosen over raising because raising would change
--   insert semantics for every failed check and diverge from the
--   M14 design; the hard reject for a bogus URL already lives in
--   the M18 trigger (see overlap note below).
--
--   URL FORMAT FOUND (src/lib/evidence.js uploadEvidence):
--   bucket EVIDENCE_BUCKET = 'evidence-media'. The app uploads to
--   storage path <user-id>/evidence-<orderId>-<kind>-<timestamp>.<ext>
--   (jpg for photos; mp4/webm for videos, upsert: false) and stores
--   the FULL PUBLIC URL returned by getPublicUrl(path):
--     .../storage/v1/object/public/evidence-media/<user-id>/evidence-<orderId>-<kind>-<ts>.<ext>
--   Reads may mint signed URLs instead
--     (.../storage/v1/object/sign/evidence-media/<path>?token=...),
--   but the STORED url is the public form. The gate therefore parses
--   both URL forms plus a bare storage path, mirroring the app's own
--   storagePathFromUrl() helper (same '/evidence-media/' split, '?'
--   query stripped), and requires the parsed path to start with
--   auth.uid() || '/'.
--
--   DECLARATION: unchanged from M14 — SECURITY DEFINER with
--   set search_path = public. SECURITY DEFINER is what lets this
--   function read storage.objects (the same pattern the live M18
--   pm_evidence_url_check uses). The existing trigger
--   pm_verify_evidence_insert_trg (BEFORE INSERT ON public.evidence)
--   already executes this function, so no trigger DDL is needed here.
--   The auth.uid() IS NULL early return is preserved verbatim:
--   service-role inserts (no auth.uid()) bypass verification
--   recompute exactly as before.
--
--   KNOWN OVERLAP (defence-in-depth, not the first line): the live
--   M18 trigger pm_evidence_url_check already raises on a bogus
--   evidence URL, including a storage.objects existence check, and
--   it fires BEFORE this function (triggers on the same table/event
--   fire in alphabetical order by trigger name, and
--   pm_evidence_url_check_trg < pm_verify_evidence_insert_trg).
--   This gate exists so verified can never become true inside the
--   verify function itself even if the M18 trigger is ever dropped
--   or bypassed. Note the M18 check additionally requires the exact
--   public-URL prefix; this gate deliberately also accepts the
--   signed-URL and bare-path forms (as storagePathFromUrl does), so
--   it stays correct if the stored form ever changes.
--
--   RESIDUAL (honest, NOT closed by this section): duration_seconds
--   is still caller-supplied. A REAL video file that is too short
--   (or a photo renamed .webm) uploaded with a faked duration
--   inside the kind's range will still pass, because no trigger can
--   measure a video file. The app measures duration from the file
--   itself in the browser (measureVideoDuration in evidence.js), but
--   a direct API insert skips the app entirely. Full closure needs
--   server-side measurement later (an RPC / edge function that reads
--   the stored file and measures it). This section only closes the
--   "URL points at nothing" hole.
--
--   Verify (live, after this section runs):
--   1) Bogus URL: insert an evidence row with url =
--      'https://<project>.supabase.co/storage/v1/object/public/evidence-media/<your-uid>/evidence-<order>-packing-1.webm'
--      and duration_seconds = 20 for kind 'packing', where no such
--      file exists. Expected: the row stays UNVERIFIED
--      (verified = false, verified_reason = 'Evidence must be a file
--      you uploaded from this app.'). Live, the M18 trigger raises
--      first for the same insert, so the insert errors instead of
--      landing unverified — that error is the expected live outcome;
--      to observe THIS gate on its own, run the same insert in a
--      scratch DB with pm_evidence_url_check_trg dropped.
--   2) Real file: upload a real packing video through the app, then
--      insert with its stored public URL and a duration in range.
--      Expected: verified = true as before (no behaviour change for
--      honest uploads).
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
begin
  if auth.uid() is null then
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

-- =====================================================================
-- §3) Order-insert trigger: currency match (H2), seller
-- verification (M7), same_state country check (M17), and a
-- currency-aware shipping fee (H3).
--
-- SOURCE: pm_validate_order_insert() is the LIVE copy redefined
-- from M20 in supabase/milestone-25.sql lines 356-538. The body
-- below is that body VERBATIM except for the four changes marked
-- (M26 H2), (M26 M7), (M26 M17) and (M26 H3). Verified by diff
-- before writing: the only differences from the M25 body are
-- those four changes (plus their comment lines) — no other line
-- moved, no message reworded, no check reordered.
--
-- ship_to_country: ALREADY EXISTS — no ALTER TABLE in this
-- section. It was added by M25 §1 (milestone-25.sql line 154:
-- `alter table public.orders add column if not exists
-- ship_to_country text;`), listings.country already exists too
-- (M25 §1 line 126, not null default 'Nigeria'), and the app
-- already populates orders.ship_to_country
-- (src/lib/orders.js line ~424: ship_to_country =
-- shipToCountry || checkedBuyerCountry on shipping orders).
-- A missing ship_to_country counts as the listing's country,
-- the same convention M25 §11 uses for rider details
-- (coalesce(NEW.ship_to_country, v_listing.country)).
--
-- pm_shipping_fee — CONTRACT (the app side will be changed to
-- match exactly this; shipping_fee is stored in the ORDER's
-- currency):
--   * The old 2-arg form pm_shipping_fee(seller_state,
--     ship_to_state) is NOT redefined here. It stays exactly as
--     in milestone-15.sql lines 116-143: the NGN domestic zone
--     fee — 1500 same state (or unknown state), 2500
--     neighbouring state, 3500 far state, same neighbour lists.
--   * NEW 5-arg overload below:
--       pm_shipping_fee(p_seller_state, p_ship_to_state,
--         p_seller_country, p_ship_to_country, p_currency)
--     - International (ship-to country differs from the
--       listing/seller country): fee = 0. The team confirms the
--       real price; no number is invented.
--     - Domestic (same country; a null ship-to country counts
--       as the seller's country): fee = the NGN zone fee from
--       the 2-arg form converted to the order currency via
--       pm_currency_rate (NGN per 1 unit), rounded to a whole
--       unit (Postgres round = half up for positive amounts),
--       minimum 1 — greatest(1, round(ngn_fee / rate)), the
--       same greatest(1, ...) rule pm_fee_breakdown() uses.
--       Without the minimum, KWD would round a real domestic
--       fee to 0.
--     - Worked examples (rates from M25 currency_rates):
--       NGN (R=1):    1500 / 2500 / 3500 unchanged.
--       GHS (R=90):   1500->17, 2500->28, 3500->39.
--       USD (R=1450): 1500->1, 2500->2, 3500->2.
--       KWD (R=4700): 1500->1 (minimum-1 case: round(0.32)=0).
--   * Why an overload, not a signature change: CREATE OR REPLACE
--     cannot add parameters, and the 2-arg form has other
--     callers (see below). An overload needs no DROP and cannot
--     break an existing caller; the neighbour lists live in
--     exactly one place (the 2-arg body) because the overload
--     delegates to it. STABLE (it reads currency_rates through
--     pm_currency_rate); no GRANT lines, matching the 2-arg
--     function, which has none — the trigger is SECURITY DEFINER
--     so it can call it, and the app prices shipping in JS.
--
-- OTHER CALLERS OF pm_shipping_fee FOUND (grep over
-- supabase/*.sql and src/):
--   * Live: only pm_validate_order_insert() itself — the M25
--     copy patched below (this section updates its call to the
--     5-arg form). No src/ file calls pm_shipping_fee; the app
--     prices shipping with shippingZone() in JS.
--   * Historical copies of the SAME trigger function, all
--     superseded by the M25 live copy and untouched here:
--     milestone-15.sql:354, milestone-16.sql:1140,
--     milestone-17.sql:602, milestone-20.sql:2763 and
--     m20/01-core.sql:2703 (each the 2-arg call inside its own
--     redefinition of pm_validate_order_insert). No other live
--     function calls pm_shipping_fee. Milestones 18, 19, 21,
--     22, 23, 24 do not mention it at all.
--   * Test-only: supabase/validate-m25-tests.sql T25-T30 call
--     the 2-arg form to compute expected fees. The 2-arg form
--     is unchanged, so T26-T30 stay valid as written.
--
-- M25 VALIDATION TEST T25 MUST BE UPDATED (it bakes in the old
-- wrong behaviour): validate-m25-tests.sql T25 inserts a
-- Ghana -> Nigeria order (item ₵5,000, currency GHS) with
-- shipping_fee = pm_shipping_fee('Greater Accra', 'Lagos') =
-- ₵3,500 — the 2-arg NGN zone fee passed off as a GHS fee.
-- Under the new contract that shipment is international, so
-- shipping_fee must be 0: compute it as
-- pm_shipping_fee('Greater Accra', 'Lagos', 'Ghana',
-- 'Nigeria', 'GHS') = 0 and set total = 5000 + v_s + v_c + 0.
-- T25's PASS then means "international order accepted with
-- shipping 0", and a companion test should refuse the same
-- order with shipping_fee 3500.
--
-- APP-SIDE GAP (not SQL — the app must change to match):
-- src/lib/payments.js shippingZone() currently returns fee 0
-- for EVERY non-Nigeria domestic shipment as well as for
-- international ones. It must change to: domestic (same
-- country, any country) = the NGN zone fee converted to the
-- order currency (same greatest(1, round(fee / rate)) rule),
-- international = 0. Until then the checkout total for a
-- non-Nigeria domestic order will show 0 shipping while this
-- trigger demands the converted fee, and the order will be
-- refused at insert.
--
-- Idempotent: CREATE OR REPLACE only; a second run changes
-- nothing. No ALTER TABLE, no data writes, no DROP.
-- =====================================================================

-- ---------------------------------------------------------------------------
-- §3a) pm_shipping_fee() 5-arg overload — currency-aware shipping.
-- The 2-arg form (milestone-15.sql lines 116-143) is left alone.
-- ---------------------------------------------------------------------------
create or replace function public.pm_shipping_fee(
  p_seller_state text, p_ship_to_state text,
  p_seller_country text, p_ship_to_country text, p_currency text
)
returns integer
language sql
stable
as $$
  select case
    when coalesce(p_ship_to_country, p_seller_country, 'Nigeria')
         is distinct from coalesce(p_seller_country, 'Nigeria')
      then 0
    else greatest(1, round(
      public.pm_shipping_fee(p_seller_state, p_ship_to_state)
      / public.pm_currency_rate(coalesce(p_currency, 'NGN'))
    )::integer)
  end;
$$;


-- ---------------------------------------------------------------------------
-- §3b) pm_validate_order_insert() — M25 body verbatim except
-- (M26 H2) order currency must match the listing currency,
-- (M26 M7) seller must be approved + unflagged (mirrors the buyer
-- check), (M26 M17) same_state also compares ship-to country,
-- (M26 H3) shipping-fee check calls the 5-arg overload above.
-- The trigger is re-created so it points at the new body.
-- ---------------------------------------------------------------------------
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
    ) then
    raise exception 'The order price must match the listing price or the price you agreed with the seller.';
  end if;

  -- (F8) The delivery method must be one this listing offers, and a
  -- same_state listing never leaves the seller's state.
  if cardinality(v_listing.delivery_methods) > 0
    and not (NEW.delivery_method = any(v_listing.delivery_methods)) then
    raise exception 'This seller does not offer that delivery method for this item.';
  end if;
  if v_listing.ships_to = 'same_state'
    and NEW.delivery_method = 'shipping'
    and (NEW.ship_to_state is distinct from v_listing.state
      or coalesce(NEW.ship_to_country, v_listing.country) is distinct from v_listing.country) then
    raise exception 'This item only ships within the seller''s state.';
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

-- ---------------------------------------------------------------------------
-- Verify (comments only — run by hand in the SQL Editor, do NOT
-- paste as live statements when running this file):
--   H2 — order in GHS on an NGN listing must fail with
--     'The order currency must match the listing currency.';
--     the same order with the listing's currency passes the
--     currency check.
--   M7 — an order whose seller has no APPROVED verification row
--     (or a flagged one) must fail with 'Only approved sellers
--     can sell ...' / 'This seller account is flagged ...';
--     an approved, unflagged seller passes.
--   M17 — a same_state listing shipped to its own state but a
--     DIFFERENT country must fail with 'This item only ships
--     within the seller's state.'; same state + same country
--     passes.
--   H3 — a domestic Ghana -> Ghana GHS order must pass with
--     shipping_fee 17 (greatest(1, round(1500/90))) and fail
--     with 1500; an international Ghana -> Nigeria GHS order
--     must pass with shipping_fee 0 and fail with 3500; a
--     domestic KWD order must pass with shipping_fee 1
--     (the greatest(1, ...) minimum, not 0).
-- ---------------------------------------------------------------------------

-- =====================================================================
-- Milestone 26, §4: order-update trigger + release_order (H4 / H6 /
--   M8 / M9 / L8 / L9 / L16).
--   Source: the LIVE copies, copied verbatim except for the changes
--   marked (Milestone 26, ...) below.
--   * pm_validate_order_update() — supabase/milestone-25.sql lines
--     2056-2583 (the M24 copy is superseded):
--     (H4) `courier` removed from the §1 lock; a standalone gate
--     right after §1 lets the courier name change ONLY on the
--     held -> shipped move (submitShippingProof re-sends it).
--     (M8) the buyer freeze branch in §6 now requires an open
--     dispute (status 'open' or 'under_review'); team branch
--     untouched. (L9) new block after §6: handoff field changes
--     are blocked when OLD.frozen OR NEW.frozen is true, for
--     non-team callers, with the M23 §13 message. (L8) the seller
--     48h branch now uses coalesce(OLD.delivered_at, now()) —
--     behaviour-identical, fails closed on NULL explicitly.
--     (L16) the §7 team photo-correction bypass checks the URL
--     against the subject's folder (OLD.buyer_id / OLD.seller_id),
--     not the caller's (v_uid). The §8 dual-confirm OLD-photo/scan
--     requirement is NOT touched.
--   * release_order(p_order_id uuid) — supabase/milestone-24.sql
--     lines 1212-1525 (confirmed NOT redefined in M25):
--     (H6) the zero-leg message corrected (wording only).
--     (M9) the half-move completion branch now has the main
--     path's frozen check and open-return check, copied verbatim.
--   No GRANT/REVOKE lines: neither live copy carries any.
--   NOTE (recorded, not fixed — outside this section's scope):
--   the standalone pm_freeze_handoff_fields() (M23 §13) still
--   checks OLD.frozen only. The L9 bypass is closed in practice
--   because both triggers fire on the same UPDATE, but a future
--   milestone should align it to check NEW.frozen too.
--   Idempotent: CREATE OR REPLACE FUNCTION, matching M24/M25.
-- =====================================================================


-- ---------------------------------------------------------------------------
-- §4, continued: pm_validate_order_update() (M25 §1-§11).
-- M26 changes only: (H4) courier gate, (M8) buyer-freeze dispute
-- requirement, (L9) handoff-freeze block, (L8) 48h NULL guard,
-- (L16) photo folder subject. Every other check, message and
-- behaviour is the M25 live version verbatim.
-- ---------------------------------------------------------------------------
create or replace function public.pm_validate_order_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner boolean := public.pm_is_owner();
  v_is_buyer boolean := v_uid = OLD.buyer_id;
  v_is_seller boolean := v_uid = OLD.seller_id;
  v_via_rpc boolean := coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false);
  -- (Milestone 23) Set (transaction-local) by the dispute triggers
  -- in §2/§9 before THEY flip the frozen flag, so their updates
  -- pass the §6 branch below even when the caller is the buyer.
  v_via_unfreeze boolean := coalesce(current_setting('pulsemarket.unfreeze_rpc', true) = 'true', false);
  v_handoff_ok boolean;
  v_flag_only boolean;
  -- (M25 shipping change) Same-city check for the rider branch:
  -- the listing's state/country, looked up when rider details
  -- change (see §11 below).
  v_listing_state text;
  v_listing_country text;
begin
  if v_uid is null then
    return NEW;
  end if;

  -- (a) Money timestamps are stamped here, from the database clock,
  -- not the phone's clock. A caller-supplied value is overwritten.
  if OLD.status = 'reserved' and NEW.status = 'paid' then
    NEW.paid_at := now();
  end if;
  if OLD.status = 'paid' and NEW.status = 'held' then
    NEW.held_at := now();
  end if;
  if OLD.status is distinct from 'delivered' and NEW.status = 'delivered' then
    NEW.delivered_at := now();
  end if;
  if OLD.status is distinct from 'released' and NEW.status = 'released' then
    NEW.released_at := now();
  end if;

  -- 1) Money and identity fields never change after the order is placed.
  if NEW.id is distinct from OLD.id
    or NEW.code is distinct from OLD.code
    or NEW.listing_id is distinct from OLD.listing_id
    or NEW.buyer_id is distinct from OLD.buyer_id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.item_price is distinct from OLD.item_price
    or NEW.service_fee is distinct from OLD.service_fee
    or NEW.secure_fee is distinct from OLD.secure_fee
    or NEW.shipping_fee is distinct from OLD.shipping_fee
    or NEW.total is distinct from OLD.total
    or NEW.payment_method is distinct from OLD.payment_method
    or NEW.delivery_method is distinct from OLD.delivery_method
    or NEW.created_at is distinct from OLD.created_at
    or NEW.meetup_spot is distinct from OLD.meetup_spot
    or NEW.ship_to_state is distinct from OLD.ship_to_state
  then
    raise exception 'Order details cannot be changed after the order is placed.';
  end if;

  -- (Milestone 26, H4) Courier name may change ONLY on the held -> shipped
  -- move: submitShippingProof always re-sends the transport name and the
  -- seller re-types it, so any difference used to fail the move in §1
  -- above. Any other courier change is still refused, with the §1 message.
  -- Verify: courier change outside held -> shipped is refused; held ->
  -- shipped with a (re-typed) courier name passes.
  if NEW.courier is distinct from OLD.courier
    and not (OLD.status = 'held' and NEW.status = 'shipped') then
    raise exception 'Order details cannot be changed after the order is placed.';
  end if;

  -- The seller code never lives on the order any more (Milestone 14).
  if NEW.seller_code is not null then
    raise exception 'Seller codes are stored in the handoff table, not on the order.';
  end if;

  -- 2) Timestamps only move with the status move they belong to.
  -- (They are stamped above, so a change here means the caller is
  -- trying to move one without its status move.)
  if NEW.paid_at is distinct from OLD.paid_at
    and not (OLD.status = 'reserved' and NEW.status = 'paid') then
    raise exception 'paid_at can only be set when the order is marked paid.';
  end if;
  if NEW.held_at is distinct from OLD.held_at
    and not (OLD.status = 'paid' and NEW.status = 'held') then
    raise exception 'held_at can only be set when the transfer is confirmed.';
  end if;
  if NEW.delivered_at is distinct from OLD.delivered_at
    and not (OLD.status is distinct from 'delivered' and NEW.status = 'delivered') then
    raise exception 'delivered_at can only be set when delivery is confirmed.';
  end if;
  if NEW.released_at is distinct from OLD.released_at
    and not (OLD.status is distinct from 'released' and NEW.status = 'released') then
    raise exception 'released_at can only be set when the money is released.';
  end if;

  -- 3) Frozen money does not move at all until the team resolves the
  -- dispute and unfreezes the order.
  if coalesce(OLD.frozen, false) and NEW.status is distinct from OLD.status then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (DB-15) A return cannot be opened or changed while the order is
  -- frozen — the team resolves the dispute first, then the return.
  -- The unfreeze itself only flips `frozen`, so this never blocks
  -- it. (Handoff confirms are left alone: the status gate above
  -- and the ledger frozen check already stop any money moving.)
  if coalesce(OLD.frozen, false)
    and (NEW.return_status is distinct from OLD.return_status
         or NEW.return_reason is distinct from OLD.return_reason) then
    raise exception 'This order is frozen — a return cannot be opened or changed until the dispute is resolved.';
  end if;

  -- 4) Status moves: only the listed actor may make each move.
  if NEW.status is distinct from OLD.status then
    -- (c) A return that is open stops any release: the money must
    -- stay put until the team resolves the return.
    if NEW.status = 'released' and coalesce(OLD.return_status, '') = 'opened' then
      raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
    end if;

    -- Milestone 17: held -> released is forbidden for EVERYONE,
    -- including the team. Money is only released after delivery is
    -- confirmed (delivered -> released, below). A held order the
    -- seller never ships exits through held -> refunded (team
    -- refund, kept below), never through release — so a buyer can
    -- never release before the item arrives, and the team cannot
    -- do it for them either. Deleting the old branch alone would
    -- have left the generic "cannot move" error; this says why.
    if OLD.status = 'held' and NEW.status = 'released' then
      raise exception 'Money is only released after delivery is confirmed — it cannot be released while the order is still held.';
    end if;

    if OLD.status = 'reserved' and NEW.status = 'paid' and v_is_buyer and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'cash' then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'cancelled' and v_is_buyer then
      null;
    elsif OLD.status = 'reserved' and NEW.status = 'cancelled' and v_is_seller then
      -- (M18) The seller may cancel a reserved order the buyer has
      -- ghosted on — the listing goes back to active. Never from
      -- 'paid': the buyer may already have transferred, and only
      -- the team can unwind that.
      null;
    elsif OLD.status = 'paid' and NEW.status = 'held' and v_owner and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'paid' and NEW.status = 'cancelled' and v_is_buyer then
      null;
    elsif OLD.status in ('reserved', 'paid') and NEW.status = 'cancelled' and v_owner then
      -- (M18) The team may cancel a reserved or paid order (a
      -- ghosted buyer, a fraudulent listing). Cancelling a paid
      -- order is a team-only unwind — the transfer is returned by
      -- hand, outside the ledger.
      null;
    elsif OLD.status = 'held' and NEW.status = 'shipped' and v_is_seller and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'held' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and OLD.delivery_method = 'meetup' then
      -- (M21) held -> delivered is the meet-in-person path only. A
      -- shipping order must pass through 'shipped' (waybill + PIN +
      -- tracking) before it can be delivered.
      null;
    elsif OLD.status = 'held' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held' then
      -- (F2) Team refund of an order the seller never shipped
      -- (refundHeldOrder, /admin). The refund legs must already
      -- exist — the (b) check below enforces that — and the app
      -- refuses it while a return is open or the order is frozen.
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' then
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held' then
      null;
    -- (Milestone 26, L8) coalesce(OLD.delivered_at, now()): a NULL
    -- delivered_at now refuses the seller branch explicitly instead of
    -- silently (now() is never <= now() - 48h). Behaviour-identical;
    -- no default that would GRANT the branch is used.
    elsif OLD.status = 'delivered' and NEW.status = 'released'
      and (v_is_buyer or v_owner
           or (v_is_seller and coalesce(OLD.delivered_at, now()) <= now() - interval '48 hours'))
      and OLD.payment_method = 'held' then
      -- The seller branch is the 48h auto-release only: once the
      -- buyer confirmed delivery 48h ago, the release is due
      -- whoever's phone runs the check. A seller can never release
      -- early — that would skip the buyer's return window.
      null;
    elsif OLD.status = 'delivered' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held' then
      null;
    else
      raise exception 'Order cannot move from % to %.', OLD.status, NEW.status;
    end if;

    -- Delivery needs the handoff (meet in person) or the verified
    -- unboxing video (shipping). Release of a meet-in-person order
    -- needs the handoff too.
    if NEW.status = 'delivered' or (NEW.status = 'released' and OLD.delivery_method = 'meetup') then
      if OLD.delivery_method = 'meetup' then
        v_handoff_ok := OLD.handoff_scanned_at is not null
          and OLD.handoff_photo_buyer is not null
          and OLD.handoff_photo_seller is not null
          and coalesce(OLD.buyer_confirmed, false)
          and coalesce(OLD.seller_confirmed, false);
        if not v_handoff_ok then
          raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
        end if;
      elsif NEW.status = 'delivered' and OLD.delivery_method = 'shipping' then
        if not public.pm_has_verified_unboxing(OLD.id) then
          raise exception 'Add your unboxing video first — it must be recorded in the app and no longer than 60 seconds.';
        end if;
      end if;
    end if;

    -- (b) The status must have its money behind it already: the
    -- app writes the ledger rows first and then moves the status,
    -- so at this point the rows must exist. A status-only update
    -- (no ledger) used to mark money held / released / refunded
    -- that never moved.
    if OLD.status = 'paid' and NEW.status = 'held' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'hold' and bucket = 'held'
      ) then
        raise exception 'No hold is recorded for this order — the money cannot be marked held.';
      end if;
      -- (Milestone 24) A hold leg alone does not prove the money is
      -- there: a cancel that crashed after writing its reversal
      -- leaves a hold leg AND a refund leg in the held bucket, and
      -- the sum is zero. The whole held bucket must equal the
      -- order total, or the order cannot be marked held (marking
      -- it would resurrect a cancelled order).
      if (select coalesce(sum(amount), 0) from public.wallet_ledger
          where order_id = OLD.id and bucket = 'held') <> OLD.total then
        raise exception 'The held amount does not match this order total — the money cannot be marked held.';
      end if;
    end if;
    if NEW.status = 'released' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'release' and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'release' and bucket = 'available'
      ) then
        raise exception 'No release is recorded for this order — the money cannot be marked released.';
      end if;
    end if;
    if NEW.status = 'refunded' then
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'refund' and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = OLD.id and kind = 'refund' and bucket = 'available'
      ) then
        raise exception 'No refund is recorded for this order — it cannot be marked refunded.';
      end if;
    end if;

    -- (d) Shipping needs proof: a held order becomes shipped only
    -- with a waybill number, a waybill photo and a delivery PIN.
    if OLD.status = 'held' and NEW.status = 'shipped' then
      if NEW.waybill_number is null or btrim(NEW.waybill_number) = ''
        or NEW.waybill_photo is null
        or NEW.delivery_pin is null then
        raise exception 'Shipping proof needs a waybill number, a waybill photo and a delivery PIN.';
      end if;
    end if;
  end if;

  -- 5) Handoff scan / attempts / lock: only the server-side code
  -- check (verify_seller_code) or the team may write these. A buyer
  -- typing the code into a direct API call cannot mark their own
  -- handoff scanned.
  if NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
    or NEW.code_attempts is distinct from OLD.code_attempts
    or NEW.handoff_locked is distinct from OLD.handoff_locked
  then
    if not (v_via_rpc or v_owner) then
      raise exception 'The seller code can only be checked through the handoff scan.';
    end if;
  end if;

  -- 6) Frozen flag: the buyer may freeze (file a dispute); only the
  -- team may unfreeze (resolve it).
  if NEW.frozen is distinct from OLD.frozen then
    if v_owner then
      null;
    elsif v_is_buyer and NEW.frozen = true and coalesce(OLD.frozen, false) = false then
      -- (Milestone 26, M8) A buyer may freeze only while a dispute is open.
      -- Verify: freeze with no open dispute is refused. Safe for real
      -- filings: fileDispute (src/lib/disputes.js) inserts the dispute
      -- (status 'open') BEFORE its follow-up frozen=true update, so the
      -- dispute already exists when this check runs. Team branch untouched.
      if not exists (select 1 from public.disputes d where d.order_id = OLD.id and d.status in ('open', 'under_review')) then
        raise exception 'You can only freeze an order while a dispute is open — file a dispute first and the PulseMarket team will look at it.';
      end if;
      null;
    -- (Milestone 23) The dispute triggers set this flag
    -- (transaction-local) when THEY flip the flag — §2 unfreezing
    -- on delete, §9 re-freezing on re-open — so their updates pass
    -- even when the caller is the buyer deleting their own dispute.
    -- Without it, §2's whole DELETE failed here: the deleter is the
    -- buyer, and only the team may unfreeze. A caller cannot set
    -- the flag through the API (set_config is not exposed there),
    -- and it dies with the transaction — same as handoff_rpc.
    elsif v_via_unfreeze then
      null;
    else
      raise exception 'Only the PulseMarket team can change the frozen flag.';
    end if;
  end if;

  -- (Milestone 26, L9) Handoff fields are blocked while the order is frozen
  -- in EITHER direction: the standalone pm_freeze_handoff_fields() (M23
  -- §13) checks OLD.frozen only, so a single combined update flipping
  -- frozen=true together with a handoff field slipped past it. Non-team
  -- callers only; the team bypasses this, as in M23 §13. The unfreeze
  -- itself only flips `frozen`, so it is never blocked here.
  -- Verify: a handoff change with OLD.frozen or NEW.frozen true is refused
  -- for non-team callers, with the M23 §13 message.
  -- NOTE (not fixed here, recorded): pm_freeze_handoff_fields() itself
  -- still checks OLD.frozen only — it is a third function outside this
  -- section's scope. The bypass is closed in practice because both
  -- triggers fire on the same UPDATE, but a future milestone should
  -- align it to check NEW.frozen too.
  if not v_owner
    and (coalesce(OLD.frozen, false) or coalesce(NEW.frozen, false))
    and (NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller
         or NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed) then
    raise exception 'This order is frozen — the handoff cannot change until the dispute is resolved.';
  end if;

  -- 7) Handoff photos: each side sets only its own, and it must be a
  -- file they uploaded to their own folder in the evidence bucket
  -- (the URL pattern the app's own uploads produce). (e) A photo is
  -- frozen once that side has confirmed — the evidence cannot be
  -- swapped after the handoff is agreed.
  if NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer then
    -- (Milestone 24) The team may correct a handoff photo too —
    -- before this, only the buyer could set it, so a wrong photo
    -- could only be fixed outside the app. The "cannot change
    -- after confirm" rule below still applies to everyone.
    if not (v_is_buyer or v_owner) then
      raise exception 'Only the buyer can set the buyer handoff photo.';
    end if;
    if coalesce(OLD.buyer_confirmed, false) then
      raise exception 'The buyer handoff photo cannot be changed after the buyer confirmed.';
    end if;
    -- (Milestone 26, L16) Checked against the BUYER's folder (OLD.buyer_id),
    -- not the caller's: a team correction of the buyer photo used to fail
    -- because the URL is in the buyer's folder, not the team's.
    -- Verify: team correction of a buyer photo in the buyer's folder passes.
    if NEW.handoff_photo_buyer is not null
      and NEW.handoff_photo_buyer not like '%/storage/v1/object/public/evidence-media/' || OLD.buyer_id::text || '/%' then
      raise exception 'The handoff photo must be a photo uploaded from this app.';
    end if;
  end if;
  if NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller then
    -- (Milestone 24) Same team bypass as the buyer photo above.
    if not (v_is_seller or v_owner) then
      raise exception 'Only the seller can set the seller handoff photo.';
    end if;
    if coalesce(OLD.seller_confirmed, false) then
      raise exception 'The seller handoff photo cannot be changed after the seller confirmed.';
    end if;
    -- (Milestone 26, L16) Checked against the SELLER's folder (OLD.seller_id),
    -- not the caller's — same precedent as the §9 waybill/receipt checks.
    -- Verify: team correction of a seller photo in the seller's folder passes.
    if NEW.handoff_photo_seller is not null
      and NEW.handoff_photo_seller not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
      raise exception 'The handoff photo must be a photo uploaded from this app.';
    end if;
  end if;

  -- 8) Dual confirm: only your own flag, only after the scan and
  -- your own photo, and never un-confirming.
  if NEW.buyer_confirmed is distinct from OLD.buyer_confirmed then
    if not v_is_buyer or NEW.buyer_confirmed is not true
      or OLD.handoff_scanned_at is null or OLD.handoff_photo_buyer is null then
      raise exception 'Only the buyer can confirm, after scanning the code and taking the handoff photo.';
    end if;
  end if;
  if NEW.seller_confirmed is distinct from OLD.seller_confirmed then
    if not v_is_seller or NEW.seller_confirmed is not true
      or OLD.handoff_scanned_at is null or OLD.handoff_photo_seller is null then
      raise exception 'Only the seller can confirm, after the code is scanned and taking the handoff photo.';
    end if;
  end if;

  -- 9) Shipping proof: seller only, only with the held -> shipped move.
  -- (f) One exception: setting ONLY the shipping_advance_released
  -- flag, on a shipped/delivered order whose proof is complete and
  -- whose advance is already in the ledger — the retry step in
  -- submitShippingProof, after the advance was paid but the flag
  -- update was lost.
  if NEW.delivery_pin is distinct from OLD.delivery_pin
    or NEW.waybill_number is distinct from OLD.waybill_number
    or NEW.waybill_photo is distinct from OLD.waybill_photo
    or NEW.receipt_photo is distinct from OLD.receipt_photo
    or NEW.driver_phone is distinct from OLD.driver_phone
    or NEW.shipping_proof_at is distinct from OLD.shipping_proof_at
    or NEW.shipping_advance_released is distinct from OLD.shipping_advance_released
  then
    v_flag_only :=
      NEW.delivery_pin is not distinct from OLD.delivery_pin
      and NEW.waybill_number is not distinct from OLD.waybill_number
      and NEW.waybill_photo is not distinct from OLD.waybill_photo
      and NEW.receipt_photo is not distinct from OLD.receipt_photo
      and NEW.driver_phone is not distinct from OLD.driver_phone
      and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
      and NEW.shipping_advance_released is distinct from OLD.shipping_advance_released;
    if v_flag_only then
      if not (v_is_seller and NEW.shipping_advance_released = true
              and OLD.status in ('shipped', 'delivered') and NEW.status = OLD.status
              and OLD.waybill_number is not null and OLD.receipt_photo is not null
              and exists (
                select 1 from public.wallet_ledger
                where order_id = OLD.id and kind = 'shipping_advance'
                  and bucket = 'available' and amount > 0
              )) then
        raise exception 'The shipping advance flag can only be set once the advance is in the ledger.';
      end if;
    else
      -- (M21) Team correction: a wrong delivery PIN blocks the buyer
      -- at handover and a typo'd waybill number breaks tracking, so
      -- the team may fix the text fields after shipping. Team-only,
      -- no status change, and the photos stay locked (a re-uploaded
      -- photo cannot be re-pointed here).
      -- (Milestone 22) The flag stays locked here too: the old
      -- condition let the team flip shipping_advance_released in
      -- the same update as a PIN fix, even with no advance in the
      -- ledger — which then made the advance retry skip a
      -- legitimate advance. (A flag-only change still goes through
      -- the seller path above, which requires the advance.)
      if v_owner and NEW.status = OLD.status and OLD.status in ('shipped', 'delivered')
        and NEW.waybill_photo is not distinct from OLD.waybill_photo
        and NEW.receipt_photo is not distinct from OLD.receipt_photo
        and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
        and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released then
        null;
      elsif not (v_is_seller and OLD.status = 'held' and NEW.status = 'shipped') then
        raise exception 'Shipping proof can only be submitted by the seller when the money is held.';
      end if;
      if NEW.delivery_pin is not null and NEW.delivery_pin !~ '^[0-9]{6}$' then
        raise exception 'The delivery PIN must be 6 digits.';
      end if;
      if NEW.waybill_number is not null and btrim(NEW.waybill_number) = '' then
        raise exception 'The waybill number cannot be empty.';
      end if;
      -- (M21) Only a photo that actually changed is re-checked, and
      -- it is checked against the seller's folder, not the caller's:
      -- the team correcting a PIN must not trip on the seller's
      -- existing photo.
      if NEW.waybill_photo is distinct from OLD.waybill_photo
        and NEW.waybill_photo is not null
        and NEW.waybill_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
        raise exception 'The waybill photo must be a photo uploaded from this app.';
      end if;
      if NEW.receipt_photo is distinct from OLD.receipt_photo
        and NEW.receipt_photo is not null
        and NEW.receipt_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/%' then
        raise exception 'The receipt photo must be a photo uploaded from this app.';
      end if;
    end if;
  end if;

  -- 10) Returns: the buyer opens (after shipping), the team resolves.
  if NEW.return_status is distinct from OLD.return_status then
    if NEW.return_status = 'opened' then
      if not v_is_buyer or OLD.status not in ('shipped', 'delivered') then
        raise exception 'A return can only be opened by the buyer after the item has shipped.';
      end if;
      -- (M21) A return that was already resolved cannot be opened
      -- again — re-opening stalled every release while it sat open.
      -- Something new after a resolution goes through a dispute.
      -- (Milestone 24) A rejected return is terminal too.
      if OLD.return_status in ('resolved', 'rejected') then
        raise exception 'This return was already resolved or rejected — it cannot be opened again. If something new came up, file a dispute and the PulseMarket team will look at it.';
      end if;
      -- (M20 M-7) The reason must travel with the opening: a
      -- return opened without a fault-prefixed reason can never
      -- be refunded, because the ledger prices the refund from
      -- the stored reason prefix. The app always sets it; this
      -- is the backstop for a direct API call.
      if NEW.return_reason is null
        or (NEW.return_reason not like 'Seller fault%'
            and NEW.return_reason not like 'Buyer fault%') then
        raise exception 'Opening a return needs a reason that starts with "Seller fault" or "Buyer fault".';
      end if;
    elsif NEW.return_status = 'resolved' then
      if not v_owner or OLD.return_status <> 'opened' then
        raise exception 'Only the PulseMarket team can resolve an open return.';
      end if;
    elsif NEW.return_status = 'rejected' then
      -- (Milestone 24) A bogus return can be rejected by the team:
      -- the order carries on as if the return never happened
      -- (release and the 48h auto-release already unblock on
      -- anything but 'opened'), and the buyer's recourse if
      -- something is still wrong is a dispute. Terminal: a
      -- rejected return cannot be re-opened (see above).
      if not v_owner or OLD.return_status <> 'opened' then
        raise exception 'Only the PulseMarket team can reject an open return.';
      end if;
    else
      raise exception 'Unknown return status.';
    end if;
  end if;
  if NEW.return_reason is distinct from OLD.return_reason then
    -- (M20 §12-B, WIDENED — see the file header, note B-2.) The
    -- team may correct the fault label while the return is open
    -- (staying 'opened') or in the same update that resolves it.
    -- The correction MUST land before the refund legs are written:
    -- the ledger prices the refund from the stored reason at
    -- insert time, and once the return is resolved the ledger
    -- refuses refund legs outright — so a correction allowed ONLY
    -- at resolution would always arrive too late to price the
    -- refund. resolveReturn must therefore write the corrected
    -- reason FIRST (its own order update), then the refund legs,
    -- then the resolving update.
    if v_owner and OLD.return_status = 'opened'
      and NEW.return_status in ('opened', 'resolved') then
      null;
    elsif not (v_is_buyer and NEW.return_status = 'opened'
            and OLD.return_status is distinct from 'opened') then
      raise exception 'The return reason can only be set when the return is opened.';
    end if;
  end if;

  -- 11) Rider details (M19 Decision 6). The team may set them
  -- any time, as before. The SELLER may also set them, but ONLY
  -- for their own order, ONLY while the order is held or shipped,
  -- and ONLY when the order is SAME-CITY — ship_to_state equals
  -- the listing's state AND ship_to_country equals the listing's
  -- country (looked up below; a missing ship_to_country on a
  -- pre-M25 order counts as the listing's country, as in
  -- pm_validate_order_insert). The transport name plays no part:
  -- any free-text transport qualifies when the order is
  -- same-city. Every other status or actor is still team-only,
  -- and a rider edit may not smuggle a status change with it.
  if (NEW.rider_name is distinct from OLD.rider_name
      or NEW.rider_phone is distinct from OLD.rider_phone) then
    -- (M25 shipping change) Same-city is judged from the listing,
    -- not from a courier name (see §11 above).
    select state, country into v_listing_state, v_listing_country
      from public.listings where id = OLD.listing_id;
    -- (M20 §12-C) The team may set rider details any time
    -- EXCEPT on a terminal order, and never smuggled with a status
    -- change.
    if v_owner and NEW.status = OLD.status
      and OLD.status not in ('cancelled', 'refunded', 'released') then
      null;
    elsif v_is_seller
      and OLD.status in ('held', 'shipped')
      and OLD.ship_to_state is not distinct from v_listing_state
      and coalesce(OLD.ship_to_country, v_listing_country) is not distinct from v_listing_country
      and NEW.status = OLD.status
      -- (Milestone 24) No rider edits while a dispute is open —
      -- the rider details are part of what the team is reviewing.
      and not coalesce(OLD.frozen, false)
    then
      if NEW.rider_name is not null and btrim(NEW.rider_name) = '' then
        raise exception 'The rider name cannot be empty.';
      end if;
      if NEW.rider_phone is not null
        and NEW.rider_phone !~ '^\+?[0-9][0-9 ()-]{6,14}$' then
        raise exception 'That rider phone number does not look right.';
      end if;
    else
      raise exception 'Only the PulseMarket team can set rider details, except the seller for a held or shipped same-city order.';
    end if;
  end if;

  return NEW;
end;
$$;


-- ---------------------------------------------------------------------------
-- §4, continued: release_order() (M24).
-- M26 changes only: (H6) zero-leg message, (M9) frozen / open-return
-- checks in the half-move completion branch. Every other check,
-- message and behaviour is the M24 live version verbatim.
-- ---------------------------------------------------------------------------
create or replace function public.release_order(p_order_id uuid)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  -- Captured ONCE, up front: every check below uses v_caller (and
  -- pm_is_owner(), which reads the caller's JWT email), never a
  -- re-read after a trigger could have run.
  v_caller uuid := auth.uid();
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_held_out integer;
  v_avail_in integer;
  v_has_held_leg boolean := false;
  v_has_avail_leg boolean := false;
  v_held_amount integer;
  v_avail_amount integer;
begin
  if p_order_id is null then
    raise exception 'A release needs an order.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to release this order.';
  end if;

  -- Lock the order row first: concurrent releases queue here, and
  -- the sums below are read after the lock (same pattern as the
  -- ledger trigger and auto_release_overdue_orders()).
  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found.';
  end if;

  if v_order.payment_method <> 'held' then
    raise exception 'Cash orders are settled face to face — there is no held money to release.';
  end if;

  -- (M20-a) Party check FIRST: nobody who is not the buyer, the
  -- seller or the team learns anything about this order — not even
  -- whether it is already released. (The full actor check with the
  -- seller's 48h rule still runs below, before any money moves.)
  if not (v_caller = v_order.buyer_id
          or v_caller = v_order.seller_id
          or public.pm_is_owner()) then
    raise exception 'Only the buyer, the seller or the PulseMarket team can release this order.';
  end if;

  -- Which release legs, if any, are already written? Read now so
  -- the idempotency branches below and the inserts both use the
  -- same picture.
  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held'
  ) into v_has_held_leg;

  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available'
  ) into v_has_avail_leg;

  -- Money math, re-derived from the order: the shipping advance
  -- already paid is subtracted from both legs so the seller is
  -- never paid the same money twice. An advance can never exceed
  -- the shipping fee (the ledger trigger's held-sum backstop
  -- refuses it), so total - advance stays positive for any real
  -- order; a negative value here means corrupt data, so refuse
  -- instead of writing a nonsense leg.
  -- (M20-b) Computed here, before the early return, so the leg
  -- amounts below can be verified against it.
  select coalesce(sum(amount), 0) into v_advance
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'shipping_advance'
    and bucket = 'available';

  v_held_out := v_order.total - v_advance;
  v_avail_in := v_order.item_price + v_order.shipping_fee - v_advance;

  if v_held_out < 0 then
    raise exception 'There is nothing left held for this order — the advance already covered it.';
  end if;
  if v_avail_in < 0 then
    raise exception 'There is nothing left to release for this order.';
  end if;

  -- Already released, money already moved: return the order
  -- as-is, never pay twice. (A 'released' order with NO release
  -- legs cannot exist — the order-update trigger refuses it — so
  -- one that is ever found is refused loudly instead of papered
  -- over.)
  if v_order.status = 'released' then
    if v_has_held_leg and v_has_avail_leg then
      -- (M20-b) A half-move leg with a WRONG amount must never be
      -- papered over by returning the order as-is.
      select amount into v_held_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'held';
      if v_held_amount <> -v_held_out then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      select amount into v_avail_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'available';
      if v_avail_amount <> v_avail_in then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      return v_order;
    end if;
    -- (Milestone 23) A released order missing ONE leg is a pre-M19
    -- half-move (or a crash between the two leg writes): complete
    -- the missing leg instead of stranding the seller's money with
    -- no repair path. The existing leg is verified against the
    -- expected amount first, and only the missing leg is written.
    -- Buyer or team only. The ledger trigger (§4b) accepts a
    -- release leg on a released order only when it completes a
    -- missing leg, so no other path can use this to pay twice.
    if v_has_held_leg or v_has_avail_leg then
      -- (Milestone 24) A refunded order must never be completed:
      -- if the money was already refunded, finishing the release
      -- would pay the seller too. And the seller may complete
      -- their own half-move after 48h (same time gate as a normal
      -- release) — the old check excluded them, so a half-released
      -- order could only be completed by the buyer or the team.
      if exists (
        select 1 from public.wallet_ledger
        where order_id = v_order.id and kind = 'refund'
      ) then
        raise exception 'This order was already refunded — the release cannot be completed.';
      end if;
      -- (Milestone 26, M9) The half-move completion must refuse a frozen
      -- order and an open return, exactly like the main release path
      -- below — completing a half-move would otherwise pay the seller
      -- while a dispute or return is open. Checks and messages copied
      -- verbatim from the main path.
      -- Verify: frozen or open-return half-move completion is refused.
      if coalesce(v_order.frozen, false) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      if coalesce(v_order.return_status, '') = 'opened' then
        raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
      end if;
      if not (v_caller = v_order.buyer_id or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and v_order.delivered_at <= now() - interval '48 hours')) then
        raise exception 'Only the buyer, the PulseMarket team, or the seller after 48 hours can complete this release.';
      end if;
      if v_has_held_leg then
        select amount into v_held_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'held';
        if v_held_amount <> -v_held_out then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if v_has_avail_leg then
        select amount into v_avail_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'available';
        if v_avail_amount <> v_avail_in then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if not v_has_held_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
           'Released from hold for order ' || v_order.code, v_order.buyer_id);
      end if;
      if not v_has_avail_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
           'Released to seller for order ' || v_order.code, v_order.buyer_id);
      end if;
      update public.listings
      set status = 'sold'
      where id = v_order.listing_id
        and status = 'reserved';
      return v_order;
    end if;
    -- (Milestone 26, H6) Wording only: this branch runs when the order is
    -- marked released but NO release legs exist, so no money moved — the old
    -- message claimed the opposite. (The ledger-trigger repair is another
    -- worker's section.)
    -- Verify: zero-leg released order reports no money moved.
    raise exception 'This order is marked released but no release legs exist — no money moved. Ask the PulseMarket team to repair it.';
  end if;

  -- Milestone 17: release opens only after delivery is confirmed.
  if v_order.status = 'held' then
    raise exception 'The money is still held — release opens once delivery is confirmed. Confirm delivery first, then release the money to the seller.';
  end if;
  if v_order.status <> 'delivered' then
    raise exception 'This order is % — there is no held money to release.', v_order.status;
  end if;

  -- Milestone 12: a frozen order (open dispute) cannot release
  -- until the team resolves it.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- A return that is open stops any release: the money must stay
  -- put until the team resolves the return.
  if coalesce(v_order.return_status, '') = 'opened' then
    raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
  end if;

  -- A refund already drained the hold (a return was resolved, or
  -- the team refunded a held order): there is nothing left to
  -- release. This cannot happen for a 'delivered' order through
  -- the app — resolving a return always moves the order to
  -- 'refunded' — but a direct API write could leave the rows
  -- behind, so refuse in plain words instead of letting the
  -- ledger trigger's held-sum backstop refuse it cryptically.
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'refund' and bucket = 'held'
  ) then
    raise exception 'This order was already refunded — there is no held money to release.';
  end if;

  -- Actor: buyer any time; team any time; seller only once 48h
  -- have passed since delivery (the auto-release branch — a
  -- seller releasing early would skip the buyer's return window).
  if not (v_caller = v_order.buyer_id
          or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and v_order.delivered_at <= now() - interval '48 hours')) then
    if v_caller = v_order.seller_id then
      raise exception 'The seller can only release 48 hours after delivery — the buyer still has time to check the item.';
    end if;
    raise exception 'Only the buyer or the PulseMarket team can release this order.';
  end if;

  -- Milestone 7: a meet-in-person order releases only after the
  -- handoff is complete — code scanned, both photos, both sides
  -- confirmed. (Shipping orders were gated on the verified
  -- unboxing video at delivery, not at release — same as the
  -- order-update trigger, which checks the handoff only for a
  -- meet-in-person release.)
  if v_order.delivery_method = 'meetup' then
    if not (v_order.handoff_scanned_at is not null
            and v_order.handoff_photo_buyer is not null
            and v_order.handoff_photo_seller is not null
            and coalesce(v_order.buyer_confirmed, false)
            and coalesce(v_order.seller_confirmed, false)) then
      raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
    end if;
  end if;

  -- (M20-b) Any release leg already written must equal the expected
  -- amount — a retried call or a pre-M19 half-move with a wrong
  -- amount is refused loudly instead of completed blindly.
  if v_has_held_leg then
    select amount into v_held_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held';
    if v_held_amount <> -v_held_out then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;
  if v_has_avail_leg then
    select amount into v_avail_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available';
    if v_avail_amount <> v_avail_in then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;

  -- Ledger legs first, held leg before available leg (the ledger
  -- trigger requires the held leg to exist before the available
  -- leg). Each leg is skipped when it already exists, so a retried
  -- call or a pre-M19 half-move never pays twice. created_by is
  -- the buyer, matching the app-side release and M10's
  -- auto-release.
  if not v_has_held_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
       'Released from hold for order ' || v_order.code, v_order.buyer_id);
  end if;

  if not v_has_avail_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
       'Released to seller for order ' || v_order.code, v_order.buyer_id);
  end if;

  -- Status second, in the SAME transaction: either the money and
  -- the status move together, or neither does. The order-update
  -- trigger re-checks the same gates and stamps released_at from
  -- the database clock, so only the status is set here.
  update public.orders
  set status = 'released',
      updated_at = now()
  where id = v_order.id
  returning * into v_order;

  -- (M20-c) The listing flips to sold in the same transaction.
  -- The old code left it to the app's best-effort follow-up, so an
  -- app crash after the RPC left a released order's listing
  -- buyable again. (The app may still set it — setting 'sold'
  -- twice is harmless.)
  -- (M21) Only flip a listing that is still 'reserved'. The seller
  -- may have flipped it back to 'active' mid-order, and an active
  -- listing can only be reserved — so an unconditional flip failed
  -- the whole release and stranded the money. The money move must
  -- never fail over a listing label.
  update public.listings
  set status = 'sold'
  where id = v_order.listing_id
    and status = 'reserved';

  return v_order;
end;
$$;

-- =====================================================================
-- Milestone 26, §5: verification hardening (H5 / M6 / L13 / L14).
--   Source: the LIVE copies in supabase/milestone-25.sql, copied
--   verbatim except for the changes marked (M26, ...) below.
--   * pm_validate_verification_update() (M25 lines 1064-1211):
--     (H5) the photo lock now branches on BOTH OLD and NEW
--     account_type and locks both photo sets per branch, closing
--     the two-step student -> ordinary switch; (M6) account_type,
--     full_name, country and currency are locked on APPROVED rows.
--   * review_verification() (M25 lines 960-1038): (L14) refuses
--     to approve an already-approved row, and refuses a
--     face-specific rejection reason on a student row and a
--     student-specific reason on an ordinary row.
--   * verifications_account_type_fields_check (M25 §1, lines
--     104-122): (L13) the same fields now also require
--     btrim() <> '', so blank strings no longer pass.
--   NOT changed here, deliberately: account_type on PENDING rows
--   is NOT locked. A pending flip is still reviewed by
--   review_verification() under the NEW type (selfie check for
--   ordinary, both ID photos for student), the §1 CHECK enforces
--   the new type's required fields, and after the H5 photo lock
--   a pending student cannot gain a selfie by direct update at
--   all — so no concrete bypass was found, and locking it would
--   only remove the pre-approval 'wrong type picked' correction.
--   The owner bypass (auth.uid() is null OR pm_is_owner() ->
--   return NEW) at the top of pm_validate_verification_update()
--   is preserved exactly, so team corrections still work.
--   Order in this file: functions first, CHECK last, so a
--   VALIDATE failure on dirty live rows cannot block the
--   function fixes from being installed.
--   Idempotent: CREATE OR REPLACE + trigger re-create + the
--   DROP / pg_constraint-guarded ADD for the CHECK, matching M25.
-- =====================================================================


-- ---------------------------------------------------------------------------
-- §5, continued: pm_validate_verification_update() (M19 §6, M25 §5).
-- M26 changes only: (H5) cross-type photo lock, (M6) approved-row
-- identity lock. Every other check, message and behaviour is the
-- M25 live version verbatim.
-- ---------------------------------------------------------------------------
create or replace function public.pm_validate_verification_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_resubmit boolean := coalesce(current_setting('pulsemarket.verification_resubmit', true) = 'true', false);
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  -- Milestone 17 resubmit path: resubmit_verification() sets the
  -- transaction flag 'pulsemarket.verification_resubmit' (the same
  -- pattern as the handoff flag the flagged check below
  -- recognises), and the RPC itself already checked the caller is
  -- the row owner and the row is 'rejected'. Only exactly rejected
  -- -> 'pending review' may pass here, and only with new ID
  -- photos — every other column is still locked, so university /
  -- student ID / student email / invite code / referral /
  -- chat_verified_only cannot move on a resubmit.
  -- (M19) replace_verification_photos() sets the same flag, and
  -- its RPC already checked the row is 'pending review', so the
  -- branch also allows 'pending review' -> 'pending review' with
  -- new photos — and nothing else. Both RPCs clear the rejection
  -- reason/note, so they must end up null here.
  if v_resubmit then
    if auth.uid() <> OLD.user_id then
      raise exception 'Only the student can resubmit their own verification.';
    end if;
    if OLD.status not in ('rejected', 'pending review') or NEW.status <> 'pending review' then
      raise exception 'A resubmission can only move a rejected or waiting verification back to pending review.';
    end if;
    if NEW.flagged is distinct from OLD.flagged
      or NEW.university is distinct from OLD.university
      or NEW.student_id is distinct from OLD.student_id
      or NEW.student_email is distinct from OLD.student_email
      or NEW.invite_code is distinct from OLD.invite_code
      or NEW.referred_by is distinct from OLD.referred_by
      or NEW.chat_verified_only is distinct from OLD.chat_verified_only
      or NEW.user_id is distinct from OLD.user_id then
      raise exception 'A resubmission can only update the ID photos.';
    end if;
    -- (M25) Photo rules branch on account type. Student rows keep
    -- the M19 checks verbatim (both ID photos, own folder).
    -- Ordinary rows have no student ID photos: the resubmit /
    -- replace needs the selfie (face_photo_url) instead, in the
    -- caller's own folder, and the optional government ID photo
    -- (gov_id_front_url) must be in the caller's own folder and
    -- a different file from the selfie when one is given.
    if coalesce(NEW.account_type, 'student') = 'ordinary' then
      if NEW.face_photo_url is null or btrim(NEW.face_photo_url) = '' then
        raise exception 'A resubmission needs a selfie photo for face verification.';
      end if;
      if split_part(NEW.face_photo_url, '?', 1) not like auth.uid()::text || '/%' then
        raise exception 'The selfie must be a photo you uploaded from this app.';
      end if;
      if NEW.gov_id_front_url is not null and btrim(NEW.gov_id_front_url) <> '' then
        if split_part(NEW.gov_id_front_url, '?', 1) not like auth.uid()::text || '/%' then
          raise exception 'The ID photo must be a photo you uploaded from this app.';
        end if;
        if NEW.gov_id_front_url = NEW.face_photo_url then
          raise exception 'The selfie and the ID photo must be different files.';
        end if;
      end if;
    else
      if NEW.id_front_url is null or btrim(NEW.id_front_url) = ''
        or NEW.id_back_url is null or btrim(NEW.id_back_url) = ''
        or NEW.id_front_url = NEW.id_back_url then
        raise exception 'A resubmission needs photos of the front and back of your student ID.';
      end if;
      if split_part(NEW.id_front_url, '?', 1) not like auth.uid()::text || '/%'
        or split_part(NEW.id_back_url, '?', 1) not like auth.uid()::text || '/%' then
        raise exception 'The ID photos must be photos you uploaded from this app.';
      end if;
    end if;
    -- (M19) A resubmit / replace clears the earlier rejection
    -- reason and note — it must never smuggle a new one in.
    if NEW.rejection_reason is not null or NEW.rejection_note is not null then
      raise exception 'A resubmission clears the earlier rejection reason.';
    end if;
    return NEW;
  end if;
  -- (M18) ID photos can only change through resubmit_verification()
  -- (the branch above, which returns early). A direct update that
  -- swaps the photo URLs is refused — otherwise the resubmit RPC's
  -- own-folder check means nothing.
  -- (M19) Same for replace_verification_photos(): the branch above
  -- is the only way photos change.
  -- (M25) Same branch as above, outside the resubmit flag:
  -- photo URLs can only change through the resubmit / replace
  -- RPCs. Student rows lock the two ID photos; ordinary rows
  -- lock the selfie and the optional government ID photo instead.
  -- (M26, H5) Cross-type photo lock. The old if/else branched
  -- on NEW.account_type only and locked only the row's own-type
  -- photos, so a student row could freely gain a selfie + gov ID
  -- photo and then flip to ordinary in a second statement with
  -- no face review. Each branch below fires when EITHER side is
  -- that type, and each branch locks BOTH photo sets: own-type
  -- photos stay locked exactly as before, and the other type's
  -- photos are locked too. Net effect on a direct (non-resubmit,
  -- non-owner) update: all four photo columns are locked, which
  -- is what the comments above already promise. The resubmit
  -- branch returns early and the owner bypass at the top returns
  -- NEW, so both legitimate paths are untouched.
  -- Verify: as a student, a direct UPDATE setting face_photo_url
  -- must fail; as an ordinary user, a direct UPDATE setting
  -- id_front_url must fail; a resubmit RPC still changes photos.
  if coalesce(OLD.account_type, 'student') = 'student'
    or coalesce(NEW.account_type, 'student') = 'student' then
    if NEW.id_front_url is distinct from OLD.id_front_url
      or NEW.id_back_url is distinct from OLD.id_back_url then
      raise exception 'ID photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
    if NEW.face_photo_url is distinct from OLD.face_photo_url
      or NEW.gov_id_front_url is distinct from OLD.gov_id_front_url then
      raise exception 'Face verification photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
  end if;
  if coalesce(OLD.account_type, 'student') = 'ordinary'
    or coalesce(NEW.account_type, 'student') = 'ordinary' then
    if NEW.face_photo_url is distinct from OLD.face_photo_url
      or NEW.gov_id_front_url is distinct from OLD.gov_id_front_url then
      raise exception 'Face verification photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
    if NEW.id_front_url is distinct from OLD.id_front_url
      or NEW.id_back_url is distinct from OLD.id_back_url then
      raise exception 'ID photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
  end if;
  -- (M26, H5 + M6) Once approved, the verified identity is
  -- frozen: a direct update must not change account_type,
  -- full_name, country or currency. The owner bypass at the top
  -- of this function still lets the team correct a row, and the
  -- resubmit branch above only runs for rejected / pending-review
  -- rows, so neither legitimate path is affected. Pending rows
  -- are deliberately NOT locked here (see the section header):
  -- a pending flip is still reviewed under the new type.
  -- Verify: as the user, UPDATE verifications SET country =
  -- 'Ghana' on an approved row must fail with the message below;
  -- the same update on a pending row must pass this check.
  if OLD.status = 'approved' then
    if NEW.account_type is distinct from OLD.account_type
      or NEW.full_name is distinct from OLD.full_name
      or NEW.country is distinct from OLD.country
      or NEW.currency is distinct from OLD.currency then
      raise exception 'Account type, name, country and currency cannot be changed after verification is approved.';
    end if;
  end if;
  -- (M19) The rejection reason and note are set only by the team
  -- review RPC (§3). A student writing them directly — e.g. to
  -- fake a rejection, or to wipe a real one — is refused.
  if NEW.rejection_reason is distinct from OLD.rejection_reason
    or NEW.rejection_note is distinct from OLD.rejection_note then
    raise exception 'Only the PulseMarket team can set a rejection reason.';
  end if;
  if NEW.status is distinct from OLD.status then
    raise exception 'Only the PulseMarket team can change a verification status.';
  end if;
  if NEW.flagged is distinct from OLD.flagged
    and not coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false) then
    raise exception 'Only the PulseMarket team can flag an account.';
  end if;
  if NEW.university is distinct from OLD.university
    or NEW.student_id is distinct from OLD.student_id
    or NEW.student_email is distinct from OLD.student_email
  then
    raise exception 'University, student ID and student email cannot be changed after verification is submitted.';
  end if;
  -- (DB-9) Invite codes may be backfilled exactly once: rows created
  -- before invite codes existed have invite_code NULL, and
  -- getOrCreateInviteCode() fills it in. Any other change is refused.
  if NEW.invite_code is distinct from OLD.invite_code
    and OLD.invite_code is not null
  then
    raise exception 'Invite code cannot be changed after verification is submitted.';
  end if;
  if NEW.referred_by is distinct from OLD.referred_by then
    if OLD.referred_by is not null then
      raise exception 'A referral cannot be changed once recorded.';
    end if;
    if NEW.referred_by = NEW.invite_code then
      raise exception 'You cannot refer yourself.';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_verification_update_trg on public.verifications;
create trigger pm_validate_verification_update_trg
  before update on public.verifications
  for each row execute function public.pm_validate_verification_update();

-- ---------------------------------------------------------------------------
-- §5, continued: review_verification() (M19 §3, M25 §5).
-- M26 changes only: (L14) already-approved refusal + reason/type
-- mismatch refusal. The owner-only gate, the reason list, the
-- 280-char note cap, the approval photo check and the
-- approve-clears-reason behaviour are the M25 live version verbatim.
-- The old 2-arg overload drop (M25 line 958) is kept so this
-- section stays self-contained.
-- ---------------------------------------------------------------------------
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
    select account_type into v_account_type
      from public.verifications
      where user_id = p_user_id;
    if v_account_type = 'student'
      and p_reason in ('blurry selfie', 'face not clear', 'face does not match ID') then
      raise exception 'That reason is for face verification - use a student ID reason for this verification.';
    elsif v_account_type = 'ordinary'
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
      if not exists (
        select 1 from public.verifications
        where user_id = p_user_id
          and nullif(btrim(face_photo_url), '') is not null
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

-- ---------------------------------------------------------------------------
-- §5, continued: L13 — §1 CHECK replacement (see the note above
-- for why NOT VALID + VALIDATE was chosen over a plain ADD).
-- ---------------------------------------------------------------------------
-- (M26, L13) The §1 CHECK (verifications_account_type_fields_check)
-- tested IS NOT NULL only, so a blank string ('', '   ') passed as
-- a university, student_id, full_name, country or face_photo_url.
-- The CHECK is replaced with the same shape plus btrim() <> ''
-- on every field it already covered. Currency is NOT added: the
-- §1 CHECK never covered it (currency is NOT NULL DEFAULT 'NGN').
-- Replacement method: DROP + ADD ... NOT VALID, then VALIDATE.
-- NOT VALID lets the constraint be created even if a live row
-- already holds a blank string, so new/updated rows are protected
-- immediately; VALIDATE then fails loudly if dirty rows exist
-- (the team cleans them and re-runs) instead of silently leaving
-- blanks. A plain ADD would fail the same way but leave the table
-- with NO constraint at all after the DROP, which is worse. The
-- DO block keeps the M25 pg_constraint guard so a re-run is safe:
-- the DROP above removes the constraint first, the guard then
-- always sees it missing and re-adds it, and VALIDATE re-checks.
-- Verify: INSERT a student row with university = '   ' must fail;
-- INSERT an ordinary row with face_photo_url = '' must fail.
alter table public.verifications
  drop constraint if exists verifications_account_type_fields_check;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'verifications_account_type_fields_check'
      and conrelid = 'public.verifications'::regclass
  ) then
    alter table public.verifications
      add constraint verifications_account_type_fields_check
      check (
        (account_type = 'student'
          and university is not null and btrim(university) <> ''
          and student_id is not null and btrim(student_id) <> '')
        or (account_type = 'ordinary'
          and full_name is not null and btrim(full_name) <> ''
          and country is not null and btrim(country) <> ''
          and face_photo_url is not null and btrim(face_photo_url) <> '')
      )
      not valid;
  end if;
end $$;

alter table public.verifications
  validate constraint verifications_account_type_fields_check;

-- =====================================================================
-- Milestone 26, §6: ledger trigger hardening (H6 / H7 / H8).
--   Source: the LIVE copy of public.pm_validate_ledger_insert() in
--   supabase/milestone-25.sql lines 1604-2052, copied verbatim
--   except for the changes marked (Milestone 26, ...) below.
--   (M24's copy is superseded — the M25 copy is patched here only.)
--   * (H6) release held leg: a third allowance in the status gate —
--     status 'released' AND the team AND no release leg exists at
--     all for the order (team-only zero-leg repair). The available
--     leg needs no change: it already accepts a released order
--     once the held leg exists.
--   * (H7) refund held leg: when no return is open and the order
--     is reserved/paid, the caller must be the buyer or the team.
--   * (H8) no new check for the seller-debt leg in this trigger
--     (comment only — see the note in the refund branch).
--   * Defence in depth: an ELSE raising 'Unknown ledger kind'
--     at the end of the kind dispatch.
--   No trigger statement is included: the trigger already exists
--   on wallet_ledger (created in an earlier milestone); this
--   CREATE OR REPLACE redefines the function it calls.
-- =====================================================================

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
-- Milestone 26, section 7 -- Boost (M14 + M15)
-- ---------------------------------------------------------------------------
-- MERGE NOTE: both findings patch the SAME function,
-- public.pm_apply_paid_boost(). Milestone 24's copy (supabase/milestone-24.sql
-- lines 1041-1098) is the live one -- it replaced Milestone 23's copy via
-- CREATE OR REPLACE, and Milestone 25 does not redefine it (verified: no
-- "boost" mention in milestone-25.sql). So this section holds ONE merged
-- function body: the Milestone 24 copy verbatim, plus the M15 row lock and
-- the M14 per-purchase applied marker. Writing the two patches as two
-- separate CREATE OR REPLACE bodies would let the second clobber the first
-- and lose Milestone 24's fail-loudly checks.
--
-- M14 (Milestone 23 section 11 guard, pm_apply_paid_boost()): the old
-- guard only blocked re-apply while the listing's boost was still live
-- (the UPDATE's boosted_until condition). Once the boost expired, a
-- paid -> pending -> paid flip on the SAME purchase row re-applied a
-- fresh 24h/72h boost with no new payment. (Milestone 24 already
-- refuses cancelled -> paid; this closes the remaining flip paths.)
-- The guard is now keyed to "this purchase": boost_purchases gains a
-- boost_applied_at timestamp, set when the boost applies and checked
-- before any apply. A genuinely new purchase (marker null) still
-- applies. No existing applied flag/timestamp column existed on
-- boost_purchases (M20 definition has only id, listing_id,
-- seller_id, tier, status, created_at, updated_at), so the column
-- is added below.
--
-- M15 (pm_apply_paid_boost()): the check-then-update ran with NO row
-- lock on the listing, so two concurrent team confirmations of two
-- different purchase rows for the same listing could both pass the
-- "no live boost" check and both apply; the seller paid twice for
-- one boost window. A SELECT ... FOR UPDATE on the listing row
-- FIRST makes the second confirmation block until the first commits
-- and then see the live boost.
--
-- TIER: left alone, deliberately. NEW.tier is already constrained by
-- the table CHECK (tier in (500, 1000)) in milestone-20.sql, and
-- purchase_boost() validates p_tier in (500, 1000), and the app
-- (src/lib/listings.js BOOST_TIERS) only ever sends 500 or 1000 --
-- so the ELSE 72h branch can only ever fire for tier 1000. No
-- further validation is possible or needed.
-- ===========================================================================

-- (M26 section 7, M14) Applied marker on the purchase row itself.
-- Timestamptz (not a boolean) so the audit trail keeps WHEN the
-- boost was applied. Nullable: every existing row predates the
-- marker and must stay applicable exactly as before.
alter table public.boost_purchases
  add column if not exists boost_applied_at timestamptz;

create or replace function public.pm_apply_paid_boost()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if NEW.status = 'paid' and OLD.status is distinct from 'paid' then
    -- (Milestone 26, M15) Verify: lock the listing row FIRST, before
    -- any of the checks below. Two concurrent team confirmations
    -- (two different purchase rows for the same listing) used to
    -- both pass the "no live boost" check and both apply, so the
    -- seller paid twice for one boost window. The second
    -- confirmation now blocks here until the first commits, then
    -- re-reads the row and sees the live boost below.
    perform 1 from public.listings where id = NEW.listing_id for update;
    -- (Milestone 24) A cancelled purchase can never be marked paid
    -- again: after the boost expired, a cancelled -> paid flip
    -- used to re-apply a fresh 24h/72h boost for free. Create a
    -- new purchase instead.
    if OLD.status = 'cancelled' then
      raise exception 'A cancelled boost purchase cannot be marked paid again — create a new purchase instead.';
    end if;
    -- (Milestone 26, M14) Verify: a purchase row that has already
    -- applied its boost once must never apply again -- whether the
    -- old boost is still live or has since expired. The old guard
    -- (the UPDATE's boosted_until condition below) only blocked
    -- re-apply while the boost was live, so a paid -> pending ->
    -- paid flip after expiry granted a fresh 24h/72h boost with no
    -- new payment. (Milestone 24 already refuses cancelled ->
    -- paid; this closes the remaining flip paths.) A genuinely new
    -- purchase has boost_applied_at null and passes.
    if NEW.boost_applied_at is not null then
      raise exception 'This boost purchase has already applied its boost -- create a new purchase instead.';
    end if;
    -- (Milestone 24) A paid purchase that cannot be applied must
    -- FAIL LOUDLY, not silently skip: the old code updated 0 rows
    -- when the listing was reserved/sold or already had a live
    -- boost, and the team saw a success while the seller's money
    -- sat marked paid with no boost. Now the team sees the failure
    -- and can refund, or confirm again after the order closes.
    -- (purchase_boost already refuses a new purchase while a boost
    -- is live and requires an active listing — but confirmation is
    -- manual, hours or days later, so the listing may have moved
    -- on by then. That is exactly the case this raises for.)
    if not exists (select 1 from public.listings where id = NEW.listing_id) then
      raise exception 'This listing no longer exists — the boost cannot be applied. Refund the buyer if they paid.';
    end if;
    if exists (
      select 1 from public.listings
      where id = NEW.listing_id and status <> 'active'
    ) then
      raise exception 'This listing is not active right now — the boost cannot be applied. Refund the buyer, or confirm again after the order closes.';
    end if;
    if exists (
      select 1 from public.listings
      where id = NEW.listing_id
        and boosted_until is not null and boosted_until > now()
    ) then
      raise exception 'This listing already has a live boost — confirming this purchase would take the money without applying a new boost. Refund the buyer instead.';
    end if;
    update public.listings
      set boost_tier = NEW.tier,
          boosted_until = case
            when NEW.tier = 500 then now() + interval '24 hours'
            else now() + interval '72 hours'
          end
      where id = NEW.listing_id
        and status = 'active'
        and (boosted_until is null or boosted_until <= now());
    -- (Milestone 26, M14) Verify: record that THIS purchase row has
    -- applied its boost, so it can never apply again (see the
    -- guard above). Only set the marker when the listing update
    -- actually applied -- otherwise a failed apply would be marked
    -- as done and could never be retried. If the update matched
    -- nothing (unreachable after the lock + checks above), fail
    -- loudly so the mark-paid rolls back instead of silently
    -- taking the money with no boost. (The inner update re-fires
    -- this trigger, but with OLD.status = 'paid' it returns
    -- immediately; pm_touch_boost_purchase_trg refreshes
    -- updated_at.)
    if found then
      update public.boost_purchases
        set boost_applied_at = now()
        where id = NEW.id;
    else
      raise exception 'The boost could not be applied to this listing -- the purchase was not marked paid. Try again or refund the buyer.';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_apply_paid_boost_trg on public.boost_purchases;
create trigger pm_apply_paid_boost_trg
  after update on public.boost_purchases
  for each row execute function public.pm_apply_paid_boost();

drop trigger if exists pm_apply_paid_boost_insert_trg on public.boost_purchases;
create trigger pm_apply_paid_boost_insert_trg
  after insert on public.boost_purchases
  for each row execute function public.pm_apply_paid_boost();

-- ===========================================================================
-- Milestone 26, section 8 -- Currency seed + rate (M16 + L12)
-- ---------------------------------------------------------------------------
-- M16 (currency_rates seed, milestone-25.sql lines 194-237): FIVE app
-- currencies were missing from the M25 seed -- CDF, GYD, KGS, XCD, ZWL --
-- plus a SIXTH found by the full coverage comparison below: KYD
-- (Cayman Islands). All six are added here with the rates and symbols
-- the app itself uses in src/lib/data.js COUNTRIES (ngnRateFor /
-- currencyForCountry, lines 1479-1495), quoted verbatim:
--   CDF  DR Congo        symbol "FC"  ngnRate 0.5   (data.js lines 403-407)
--   GYD  Guyana          symbol "G$"  ngnRate 7     (data.js lines 578-582)
--   KGS  Kyrgyzstan      symbol "с"   ngnRate 17    (data.js lines 725-729)
--   KYD  Cayman Islands  symbol "$"   ngnRate 1740  (data.js lines 305-309)
--   XCD  E. Caribbean    symbol "$"   ngnRate 535   (data.js lines 109-113;
--                                              same 535 on every XCD row:
--                                              DM 426-428, GD 559-561,
--                                              MS/VC/KN/LC 1105-1121)
--   ZWL  Zimbabwe        symbol "Z$"  ngnRate 0.06  (data.js lines 1460-1464)
-- Each rate was sanity-checked against the USD 1450 anchor (e.g. XCD
-- ~2.7 per USD -> 1450/2.7 = 537, app says 535; KYD ~0.83 per USD ->
-- 1450/0.83 = 1747, app says 1740; CDF ~2900 per USD -> 0.5).
--
-- ZWL vs ZWG (Zimbabwe): the app uses ZWL (data.js line 1462) while
-- the M25 seed carries ZWG, Zimbabwe Gold (seed line 236, rate 56).
-- ZWL is added here; the existing ZWG row is KEPT untouched -- the
-- two codes are different currencies, and deleting ZWG could break
-- any row that already stores it. Do not "fix" one into the other.
--
-- The insert uses ON CONFLICT (currency) DO UPDATE (currency is the
-- table's PRIMARY KEY, milestone-25.sql line 181), so re-running this
-- section converges the six rows to the app rates. Deliberate
-- difference from M25's ON CONFLICT DO NOTHING: these six rows did
-- not exist before, so there is no team-corrected rate to preserve
-- yet; re-runs stay idempotent instead of silently keeping a stale
-- first-write rate. (Existing 147 seed rows are NOT touched here.)
--
-- L12 (free-text currency + silent USD fallback): coverage comparison
-- (scripted, not eyeballed) -- src/lib/data.js COUNTRIES holds 199
-- country rows using 146 DISTINCT currency codes; the M25 seed held
-- 147 codes. Missing from the seed were exactly CDF, GYD, KGS, KYD,
-- XCD, ZWL. After the insert above, the seed holds 153 codes and
-- covers EVERY app currency: remaining gaps NONE. (Seed-only codes
-- with no app country -- ANG, BMD, GTQ, KPW, SHP, SLL, ZWG -- are
-- kept in the seed and in the CHECK list below; they are harmless
-- extras, not gaps.) Coverage is therefore COMPLETE, so both halves
-- of L12 are implemented: (a) CHECK constraints on all four currency
-- columns, (b) pm_currency_rate() now RAISES on unknown currency.
--
-- Currency columns found by grepping every milestone-*.sql for
-- currency columns (the task brief listed three -- there are FOUR):
--   public.verifications.currency  (milestone-25.sql line 89)
--   public.listings.currency      (milestone-25.sql line 124)
--   public.orders.currency        (milestone-25.sql line 150)
--   public.wallet_ledger.currency (milestone-25.sql line 164)
-- All four are text NOT NULL DEFAULT 'NGN'. The CHECK list is the
-- full seeded set (153 codes, generated from the seed + the six
-- additions above), because a CHECK cannot subquery currency_rates.
-- If a new currency is ever added to the app, add its seed row AND
-- extend these four CHECK lists in the same change, or the app's new
-- currency will be refused at write time.
--
-- CAUTION on the CHECK add: it validates existing rows. Every row
-- written by the app so far carries 'NGN' or a data.js currency
-- (all 146 now seeded), and production has no orders yet, so the
-- add is expected to pass. If it ever fails, a legacy row holds a
-- currency outside the seeded set -- fix that row first, do not
-- weaken the CHECK. Pre-check (read-only, run before this section):
--   select distinct currency from public.verifications
--     where currency not in (select currency from public.currency_rates);
--   -- repeat for listings, orders, wallet_ledger.
--
-- OUT OF SCOPE, flagged not fixed: ~50 pre-existing M25 seed rates
-- differ from the app's data.js rates (e.g. COP seed 0.38 vs app
-- 380, LYD seed 26 vs app 290, BYN seed 490 vs app 420, ZMW seed 65
-- vs app 60, VES seed 6.6 vs app 8.5). Some look like app errors
-- (COP: ~3800 per USD, so 0.38 NGN is right and the app's 380 is
-- 1000x out), others look like seed errors (LYD: ~5 per USD, so
-- 290 NGN is right and the seed's 26 is ~11x out). M25's stated
-- policy is that re-runs never overwrite a team-corrected rate, and
-- this section was not asked to re-rate the seed, so NO existing
-- seed rate is changed here. A separate rate-reconciliation pass
-- should decide each one against a live reference before touching
-- them -- do not bulk-copy data.js rates into the seed.
--
-- pm_currency_rate() (milestone-25.sql lines 239-254) used to fall
-- back silently to the USD row, then to the 1450 anchor, so a typo
-- or an unseeded currency priced fees at the USD rate with no
-- error. It now RAISES on any currency with no row in
-- currency_rates. Signature is IDENTICAL (text -> numeric), so
-- existing callers are unaffected: the only in-repo caller is
-- pm_fee_breakdown() (milestone-25.sql line 312), which receives
-- orders.currency (now CHECK-constrained) or a direct p_currency,
-- and no test or app code relies on the fallback (validate-m25-
-- tests.sql only calls pm_fee_breakdown with NGN, USD, GBP, GHS --
-- all seeded). Cash / price-0 orders still return (0, 0) before
-- the rate is ever looked up, unchanged.
-- ===========================================================================

-- (M26 section 8, M16) Seed the six app currencies missing from M25.
-- Rates and symbols match src/lib/data.js COUNTRIES exactly (see the
-- anchors in the header). ZWL is the app's Zimbabwe code; the existing
-- ZWG (Zimbabwe Gold) row is kept as-is -- the two codes differ.
insert into public.currency_rates (currency, symbol, ngn_per_unit)
values
  ('CDF', 'FC', 0.5), ('GYD', 'G$', 7), ('KGS', 'с', 17),
  ('KYD', '$', 1740), ('XCD', '$', 535), ('ZWL', 'Z$', 0.06)
on conflict (currency) do update set
  symbol = excluded.symbol,
  ngn_per_unit = excluded.ngn_per_unit,
  updated_at = now();

-- (M26 section 8, L12a) verifications.currency: refuse any currency with
-- no seed row. Guarded by a pg_constraint check, so re-runs are a no-op.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'verifications_currency_check'
      and conrelid = 'public.verifications'::regclass
  ) then
    alter table public.verifications
      add constraint verifications_currency_check
      check (currency in (
        'AED', 'AFN', 'ALL', 'AMD', 'ANG', 'AOA', 'ARS', 'AUD', 'AWG', 'AZN',
        'BAM', 'BBD', 'BDT', 'BGN', 'BHD', 'BIF', 'BMD', 'BND', 'BOB', 'BRL',
        'BSD', 'BTN', 'BWP', 'BYN', 'BZD', 'CAD', 'CDF', 'CHF', 'CLP', 'CNY',
        'COP', 'CRC', 'CUP', 'CVE', 'CZK', 'DJF', 'DKK', 'DOP', 'DZD', 'EGP',
        'ERN', 'ETB', 'EUR', 'FJD', 'GBP', 'GEL', 'GHS', 'GMD', 'GNF', 'GTQ',
        'GYD', 'HKD', 'HNL', 'HTG', 'HUF', 'IDR', 'ILS', 'INR', 'IQD', 'IRR',
        'ISK', 'JMD', 'JOD', 'JPY', 'KES', 'KGS', 'KHR', 'KMF', 'KPW', 'KRW',
        'KWD', 'KYD', 'KZT', 'LAK', 'LBP', 'LKR', 'LRD', 'LSL', 'LYD', 'MAD',
        'MDL', 'MGA', 'MKD', 'MMK', 'MNT', 'MOP', 'MRU', 'MUR', 'MVR', 'MWK',
        'MXN', 'MYR', 'MZN', 'NAD', 'NGN', 'NIO', 'NOK', 'NPR', 'NZD', 'OMR',
        'PAB', 'PEN', 'PGK', 'PHP', 'PKR', 'PLN', 'PYG', 'QAR', 'RON', 'RSD',
        'RUB', 'RWF', 'SAR', 'SBD', 'SCR', 'SDG', 'SEK', 'SGD', 'SHP', 'SLE',
        'SLL', 'SOS', 'SRD', 'SSP', 'STN', 'SYP', 'SZL', 'THB', 'TJS', 'TMT',
        'TND', 'TOP', 'TRY', 'TTD', 'TWD', 'TZS', 'UAH', 'UGX', 'USD', 'UYU',
        'UZS', 'VES', 'VND', 'VUV', 'WST', 'XAF', 'XCD', 'XOF', 'YER', 'ZAR',
        'ZMW', 'ZWG', 'ZWL'
      ));
  end if;
end $$;

-- (M26 section 8, L12a) listings.currency: refuse any currency with
-- no seed row. Guarded by a pg_constraint check, so re-runs are a no-op.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'listings_currency_check'
      and conrelid = 'public.listings'::regclass
  ) then
    alter table public.listings
      add constraint listings_currency_check
      check (currency in (
        'AED', 'AFN', 'ALL', 'AMD', 'ANG', 'AOA', 'ARS', 'AUD', 'AWG', 'AZN',
        'BAM', 'BBD', 'BDT', 'BGN', 'BHD', 'BIF', 'BMD', 'BND', 'BOB', 'BRL',
        'BSD', 'BTN', 'BWP', 'BYN', 'BZD', 'CAD', 'CDF', 'CHF', 'CLP', 'CNY',
        'COP', 'CRC', 'CUP', 'CVE', 'CZK', 'DJF', 'DKK', 'DOP', 'DZD', 'EGP',
        'ERN', 'ETB', 'EUR', 'FJD', 'GBP', 'GEL', 'GHS', 'GMD', 'GNF', 'GTQ',
        'GYD', 'HKD', 'HNL', 'HTG', 'HUF', 'IDR', 'ILS', 'INR', 'IQD', 'IRR',
        'ISK', 'JMD', 'JOD', 'JPY', 'KES', 'KGS', 'KHR', 'KMF', 'KPW', 'KRW',
        'KWD', 'KYD', 'KZT', 'LAK', 'LBP', 'LKR', 'LRD', 'LSL', 'LYD', 'MAD',
        'MDL', 'MGA', 'MKD', 'MMK', 'MNT', 'MOP', 'MRU', 'MUR', 'MVR', 'MWK',
        'MXN', 'MYR', 'MZN', 'NAD', 'NGN', 'NIO', 'NOK', 'NPR', 'NZD', 'OMR',
        'PAB', 'PEN', 'PGK', 'PHP', 'PKR', 'PLN', 'PYG', 'QAR', 'RON', 'RSD',
        'RUB', 'RWF', 'SAR', 'SBD', 'SCR', 'SDG', 'SEK', 'SGD', 'SHP', 'SLE',
        'SLL', 'SOS', 'SRD', 'SSP', 'STN', 'SYP', 'SZL', 'THB', 'TJS', 'TMT',
        'TND', 'TOP', 'TRY', 'TTD', 'TWD', 'TZS', 'UAH', 'UGX', 'USD', 'UYU',
        'UZS', 'VES', 'VND', 'VUV', 'WST', 'XAF', 'XCD', 'XOF', 'YER', 'ZAR',
        'ZMW', 'ZWG', 'ZWL'
      ));
  end if;
end $$;

-- (M26 section 8, L12a) orders.currency: refuse any currency with
-- no seed row. Guarded by a pg_constraint check, so re-runs are a no-op.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'orders_currency_check'
      and conrelid = 'public.orders'::regclass
  ) then
    alter table public.orders
      add constraint orders_currency_check
      check (currency in (
        'AED', 'AFN', 'ALL', 'AMD', 'ANG', 'AOA', 'ARS', 'AUD', 'AWG', 'AZN',
        'BAM', 'BBD', 'BDT', 'BGN', 'BHD', 'BIF', 'BMD', 'BND', 'BOB', 'BRL',
        'BSD', 'BTN', 'BWP', 'BYN', 'BZD', 'CAD', 'CDF', 'CHF', 'CLP', 'CNY',
        'COP', 'CRC', 'CUP', 'CVE', 'CZK', 'DJF', 'DKK', 'DOP', 'DZD', 'EGP',
        'ERN', 'ETB', 'EUR', 'FJD', 'GBP', 'GEL', 'GHS', 'GMD', 'GNF', 'GTQ',
        'GYD', 'HKD', 'HNL', 'HTG', 'HUF', 'IDR', 'ILS', 'INR', 'IQD', 'IRR',
        'ISK', 'JMD', 'JOD', 'JPY', 'KES', 'KGS', 'KHR', 'KMF', 'KPW', 'KRW',
        'KWD', 'KYD', 'KZT', 'LAK', 'LBP', 'LKR', 'LRD', 'LSL', 'LYD', 'MAD',
        'MDL', 'MGA', 'MKD', 'MMK', 'MNT', 'MOP', 'MRU', 'MUR', 'MVR', 'MWK',
        'MXN', 'MYR', 'MZN', 'NAD', 'NGN', 'NIO', 'NOK', 'NPR', 'NZD', 'OMR',
        'PAB', 'PEN', 'PGK', 'PHP', 'PKR', 'PLN', 'PYG', 'QAR', 'RON', 'RSD',
        'RUB', 'RWF', 'SAR', 'SBD', 'SCR', 'SDG', 'SEK', 'SGD', 'SHP', 'SLE',
        'SLL', 'SOS', 'SRD', 'SSP', 'STN', 'SYP', 'SZL', 'THB', 'TJS', 'TMT',
        'TND', 'TOP', 'TRY', 'TTD', 'TWD', 'TZS', 'UAH', 'UGX', 'USD', 'UYU',
        'UZS', 'VES', 'VND', 'VUV', 'WST', 'XAF', 'XCD', 'XOF', 'YER', 'ZAR',
        'ZMW', 'ZWG', 'ZWL'
      ));
  end if;
end $$;

-- (M26 section 8, L12a) wallet_ledger.currency: refuse any currency with
-- no seed row. Guarded by a pg_constraint check, so re-runs are a no-op.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'wallet_ledger_currency_check'
      and conrelid = 'public.wallet_ledger'::regclass
  ) then
    alter table public.wallet_ledger
      add constraint wallet_ledger_currency_check
      check (currency in (
        'AED', 'AFN', 'ALL', 'AMD', 'ANG', 'AOA', 'ARS', 'AUD', 'AWG', 'AZN',
        'BAM', 'BBD', 'BDT', 'BGN', 'BHD', 'BIF', 'BMD', 'BND', 'BOB', 'BRL',
        'BSD', 'BTN', 'BWP', 'BYN', 'BZD', 'CAD', 'CDF', 'CHF', 'CLP', 'CNY',
        'COP', 'CRC', 'CUP', 'CVE', 'CZK', 'DJF', 'DKK', 'DOP', 'DZD', 'EGP',
        'ERN', 'ETB', 'EUR', 'FJD', 'GBP', 'GEL', 'GHS', 'GMD', 'GNF', 'GTQ',
        'GYD', 'HKD', 'HNL', 'HTG', 'HUF', 'IDR', 'ILS', 'INR', 'IQD', 'IRR',
        'ISK', 'JMD', 'JOD', 'JPY', 'KES', 'KGS', 'KHR', 'KMF', 'KPW', 'KRW',
        'KWD', 'KYD', 'KZT', 'LAK', 'LBP', 'LKR', 'LRD', 'LSL', 'LYD', 'MAD',
        'MDL', 'MGA', 'MKD', 'MMK', 'MNT', 'MOP', 'MRU', 'MUR', 'MVR', 'MWK',
        'MXN', 'MYR', 'MZN', 'NAD', 'NGN', 'NIO', 'NOK', 'NPR', 'NZD', 'OMR',
        'PAB', 'PEN', 'PGK', 'PHP', 'PKR', 'PLN', 'PYG', 'QAR', 'RON', 'RSD',
        'RUB', 'RWF', 'SAR', 'SBD', 'SCR', 'SDG', 'SEK', 'SGD', 'SHP', 'SLE',
        'SLL', 'SOS', 'SRD', 'SSP', 'STN', 'SYP', 'SZL', 'THB', 'TJS', 'TMT',
        'TND', 'TOP', 'TRY', 'TTD', 'TWD', 'TZS', 'UAH', 'UGX', 'USD', 'UYU',
        'UZS', 'VES', 'VND', 'VUV', 'WST', 'XAF', 'XCD', 'XOF', 'YER', 'ZAR',
        'ZMW', 'ZWG', 'ZWL'
      ));
  end if;
end $$;

-- (M26 section 8, L12b) pm_currency_rate(): FAIL LOUDLY on an unknown
-- currency instead of silently pricing at the USD rate. Signature
-- unchanged (text -> numeric); security definer, search_path and
-- STABLE kept from M25. NULL / blank input also raises -- every
-- caller passes a real currency (pm_fee_breakdown receives
-- orders.currency, coalesced to 'NGN' at the call site).
create or replace function public.pm_currency_rate(p_currency text)
returns numeric
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_rate numeric;
begin
  v_rate := (
    select ngn_per_unit from public.currency_rates
    where currency = upper(btrim(coalesce(p_currency, '')))
  );
  if v_rate is null then
    raise exception 'Unknown currency % -- no rate in public.currency_rates. Add the currency to currency_rates first (Milestone 26 section 8), or fix the currency on the row.', coalesce(p_currency, '(null)');
  end if;
  return v_rate;
end;
$$;

revoke execute on function public.pm_currency_rate(text) from public;
grant execute on function public.pm_currency_rate(text) to authenticated;

-- Verify:
--   select public.pm_currency_rate('CDF');   -- expect 0.5 (was USD 1450 before M16)
--   select public.pm_currency_rate('XCD');   -- expect 535
--   select public.pm_currency_rate('ZWL');   -- expect 0.06 (ZWG row untouched: 56)
--   select public.pm_currency_rate('XXX');   -- expect ERROR (unknown currency)
--   insert into public.orders (currency) values ('XXX');  -- expect CHECK refusal
--   (Orders insert needs the table's other NOT NULL columns filled in;
--   the point is the currency CHECK fires, not the insert shape.)

-- =====================================================================
-- Milestone 26, §9: miscellaneous triggers (M13, L6, L11, L17, L18).
--   Night deep check 2026-11-28. Code first, then SQL; push + live
--   run only with Richard's approval. Do NOT run milestone-14..19
--   or milestone-23..25 again — all already live.
--   Idempotent: CREATE OR REPLACE functions (safe to repeat) and
--   pg_constraint-guarded ADD CONSTRAINT blocks (a second run
--   changes nothing). CREATE OR REPLACE only for the functions —
--   the triggers already exist (pm_rate_limit_security_log_trg
--   from milestone-23 §8; pm_validate_pickup_insert_trg from
--   milestone-23 §7), so no trigger statements are needed, the
--   same pattern milestone-24 §12 and milestone-25 §8 use.
--
--   What this section does:
--   * M13 — pm_rate_limit_security_log(): NULL-user_id rows get
--     their own per-order bucket instead of counting against
--     every attributed caller's 20/minute limit.
--   * L6 — NO code change. pickup_tickets.status already has a
--     table CHECK (see the L6 note below); the status-only early
--     return has nothing left to validate.
--   * L11 — length CHECKs on orders.courier (<= 120),
--     orders.transport_ref (<= 120) and orders.waybill_number
--     (<= 64), matching the caps the app already enforces.
--   * L17 — NO code change. The notifications table has no
--     order_id / conversation_id columns for the IDs to live in
--     (see the L17 note below); the function is left unchanged.
--   * L18 — pm_validate_pickup_insert(): a ticket cannot point
--     at a cancelled / refunded / released order.
--
--   NOT patched here, deliberately (L7 — known accepted
--   trade-off, for Richard to decide): milestone-23 §1
--   (pm_validate_listing_update(), lines 229-232) deliberately
--   allows description / condition edits while an order is open
--   on the listing — "Status flips and description / condition
--   edits stay allowed" — while photos, title, price and
--   delivery details are frozen. That is a documented design
--   choice, not an oversight, so no DB change is made here. The
--   consequence stands: the dispute team reads the listing as
--   it stands, so a mid-order description edit changes what
--   they see. If Richard wants it frozen too, that is a
--   follow-up change to pm_validate_listing_update(), not part
--   of this section.
-- =====================================================================


-- ---------------------------------------------------------------------------
-- M13) pm_rate_limit_security_log() — NULL rows out of the shared
-- counter. Newest live copy: milestone-24 §12 (lines 1626-1658).
-- Milestone-23 §8 (lines 1658-1690) is superseded by it, and
-- milestone-25 does NOT redefine this function (verified: no
-- "pm_rate_limit_security_log" in milestone-25.sql). Copied
-- verbatim from milestone-24 except for the change marked
-- (Milestone 26, M13) below.
-- Verify: a NULL flood for one order can now only block NULL
-- logging for that order — an attributed caller's own 20/minute
-- bucket is untouched by NULL rows. wrong_code / handoff_locked
-- stay exempt, exactly as before (milestone-23 lines 1669-1671
-- in the old numbering; same lines in the milestone-24 copy).
-- ---------------------------------------------------------------------------
create or replace function public.pm_rate_limit_security_log()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count integer;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.action in ('wrong_code', 'handoff_locked') then
    return NEW;
  end if;
  -- (Milestone 26, M13) NULL-user_id rows have their OWN bucket
  -- now — they no longer count against any attributed caller's
  -- 20/minute limit. Milestone 24 scoped the NULL rows per
  -- order, but a NULL flood for one order still denied audit
  -- logging to that order's buyer and seller (shared fate within
  -- the order). A NULL row now counts only against the NULL
  -- bucket for its own order (20/minute, same cap), and an
  -- attributed row counts only against its own caller's bucket
  -- (user_id = auth.uid(), 20/minute). A NULL flood can still
  -- only block NULL logging for that order — never an attributed
  -- caller's logging. The `>= 20` cap from Milestone 24 is
  -- unchanged: the cap is enforced at 20, not 21.
  if NEW.user_id is null then
    select count(*) into v_count
      from public.security_log
      where user_id is null
        and order_id is not distinct from NEW.order_id
        and created_at >= now() - interval '1 minute';
  else
    select count(*) into v_count
      from public.security_log
      where user_id = auth.uid()
        and created_at >= now() - interval '1 minute';
  end if;
  if v_count >= 20 then
    raise exception 'Too many security events — wait a minute before logging another.';
  end if;
  return NEW;
end;
$$;


-- ---------------------------------------------------------------------------
-- L6) NO CODE CHANGE — pickup status-only changes are already
-- covered by a table CHECK. Verified 2026-11-28:
--   * Newest live copy of pm_validate_pickup_update() is
--     milestone-23 §7 (lines 1563-1650). Milestone-24 does NOT
--     redefine it (it redefines only pm_validate_pickup_insert,
--     §11) and milestone-25 does NOT redefine it either
--     (verified: no "pm_validate_pickup_update" in
--     milestone-24.sql or milestone-25.sql).
--   * The status-only early return is milestone-23 lines
--     1598-1602: when meetup_spot, date and time are all
--     unchanged it returns NEW, skipping the spot/date/time
--     validation below it. The participation check already runs
--     BEFORE that return (milestone-23 fixed that ordering), so
--     a stranger still cannot flip a ticket's status.
--   * The only validation a status-only change could skip is
--     the status value itself — and that is enforced by the
--     table CHECK on pickup_tickets.status, milestone-5.sql
--     lines 142-143:
--       status text not null default 'scheduled'
--         check (status in ('scheduled', 'done', 'rescheduled',
--                           'cancelled')),
--     which rejects any other value at the table level no
--     matter which code path writes it. There is no other
--     status validation for this function to skip, so no
--     function change is needed. This note is the fix.
-- ---------------------------------------------------------------------------


-- ---------------------------------------------------------------------------
-- L11) Free-text transport length limits on orders. The columns
-- exist with these names (verified 2026-11-28):
--   * orders.courier — text, milestone-6.sql line 59 (orders
--     table definition; no length limit there).
--   * orders.waybill_number — text, milestone-8.sql line 67
--     (added by ALTER TABLE; no length limit there).
--   * orders.transport_ref — text, milestone-25.sql §1 line 161
--     (added by ALTER TABLE; no length limit there).
--   No length CHECK exists on any of the three today (verified:
--   no courier / transport_ref / waybill length CHECK in any
--   milestone file). Milestone-25 §4 (lines 520-528) accepts any
--   non-empty transport name and never checks transport_ref.
--   The caps below match the caps the app already enforces, so
--   no honest value the app can write is refused:
--   * courier <= 120 — src/lib/shipping.js lines 352-353 and
--     src/pages/Tracking.jsx lines 281-282 ("Keep the transport
--     name under 120 characters"); src/lib/listings.js line 117
--     caps the listing's transport name at 120 the same way.
--   * transport_ref <= 120 — src/lib/shipping.js lines 356-357
--     and src/pages/Tracking.jsx lines 285-286 ("Keep the plate
--     / flight number under 120 characters").
--   * waybill_number <= 64 — src/lib/shipping.js lines 366-367
--     and src/pages/Tracking.jsx lines 293-294 ("Keep the
--     waybill number under 64 characters").
--   No format rule is added: the transport name is free text by
--   Richard's 2026-11-28 decision (milestone-25 §8), and a
--   plate / flight number has no single honest format.
--   CAVEAT — check live before running: ADD CONSTRAINT fails if
--   any live orders row already holds an over-length value, and
--   the whole statement (not just that row) is refused until
--   the value is trimmed. Per the project record no production
--   orders exist yet, but verify live in the Supabase SQL
--   Editor first (e.g. select max(char_length(...)) for each
--   column) before running this section.
--   Idempotent: each block is guarded by a pg_constraint check
--   in the milestone-25 §1 style, so a second run is a no-op.
-- Verify: after running, an over-length courier /
-- transport_ref / waybill_number write is refused by the
-- CHECK even on a direct call that bypasses the app.
-- ---------------------------------------------------------------------------
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'orders_courier_length_check'
      and conrelid = 'public.orders'::regclass
  ) then
    alter table public.orders
      add constraint orders_courier_length_check
      check (courier is null or char_length(courier) <= 120);
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'orders_transport_ref_length_check'
      and conrelid = 'public.orders'::regclass
  ) then
    alter table public.orders
      add constraint orders_transport_ref_length_check
      check (transport_ref is null or char_length(transport_ref) <= 120);
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'orders_waybill_number_length_check'
      and conrelid = 'public.orders'::regclass
  ) then
    alter table public.orders
      add constraint orders_waybill_number_length_check
      check (waybill_number is null or char_length(waybill_number) <= 64);
  end if;
end $$;


-- ---------------------------------------------------------------------------
-- L17) NO CODE CHANGE — insert_notification() does not store
-- p_order_id / p_conversation_id because the notifications
-- table has nowhere to put them. Verified 2026-11-28:
--   * Newest live copy of insert_notification() is
--     milestone-24 §14 (lines 1902 onwards). Milestone-23 §3
--     (lines 393 onwards) is superseded by it, and
--     milestone-25 does NOT redefine it (verified: no
--     "insert_notification" in milestone-25.sql).
--   * The notifications table, milestone-10.sql lines 96-106,
--     has exactly these columns: id, user_id, kind, title,
--     body, link, is_read, created_at. There is NO order_id
--     column and NO conversation_id column, and no later
--     milestone adds either one (verified: no ALTER TABLE on
--     notifications adding those columns anywhere).
--     Milestone-16 already records this in its header
--     (lines 1515-1518): the RPC takes p_order_id /
--     p_conversation_id only to check who may be notified.
--   * The IDs are NOT dropped silently: they are used inside
--     the function for the authorisation checks (branches (b)
--     and (c): only an order/conversation participant may
--     notify the other party) and for the 'release' and
--     'dispute' gates. Only the final INSERT omits them,
--     because there is no column to store them in. The link
--     ('/order/<uuid>' / '/chat/<uuid>') already carries the
--     order / conversation to the Notifications page.
--   Adding the columns is deliberately NOT done in this
--   section: that would be a schema change to a table every
--   notification read touches, for data the link already
--   carries. If Richard wants the IDs stored, add the two
--   columns plus the INSERT in a follow-up — this note is the
--   fix for L17, and the function is left unchanged.
-- ---------------------------------------------------------------------------


-- ---------------------------------------------------------------------------
-- L18) pm_validate_pickup_insert() — a pickup ticket cannot point
-- at a dead order. Newest live copy: milestone-24 §11 (lines
-- 1530-1621). Milestone-23 §7 (lines 1468-1554) is superseded
-- by it, and milestone-25 does NOT redefine this function
-- (verified: no "pm_validate_pickup_insert" in
-- milestone-25.sql). Copied verbatim from milestone-24 except
-- for the change marked (Milestone 26, L18) below. The existing
-- milestone-24 check that the ticket's order matches the
-- conversation's buyer and seller is kept exactly as-is.
-- Verify: creating a ticket on a cancelled / refunded /
-- released order is refused; a ticket with no order (NULL
-- order_id) still works, and a ticket on a disputed order
-- still works (a dispute is live, not dead). Orders statuses
-- are the milestone-6.sql lines 55-56 CHECK: reserved, paid,
-- held, shipped, delivered, released, cancelled, refunded,
-- disputed.
-- ---------------------------------------------------------------------------
create or replace function public.pm_validate_pickup_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_other uuid;
  v_buyer uuid;
  v_seller uuid;
  v_d date;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  -- (Milestone 23) The old check never fired for a stranger: when
  -- the caller is neither buyer nor seller, the CASE falls through
  -- to the buyer, so v_other was non-null and no error was raised
  -- — the exact bug M22 §5/§6 fixed in the message-insert and
  -- pickup-update triggers. Check membership directly (RLS
  -- backstops it live, but the trigger must not depend on that).
  -- v_other is still computed below for the blocked check.
  if not exists (
    select 1 from public.conversations
    where id = NEW.conversation_id
      and (buyer_id = auth.uid() or seller_id = auth.uid())
  ) then
    raise exception 'You are not part of this conversation.';
  end if;
  select case when buyer_id = auth.uid() then seller_id else buyer_id end
    into v_other
    from public.conversations
    where id = NEW.conversation_id;
  if exists (
    select 1 from public.blocked_users
    where (blocker_id = auth.uid() and blocked_id = v_other)
       or (blocker_id = v_other and blocked_id = auth.uid())
  ) then
    raise exception 'You cannot plan a meetup with this student.';
  end if;
  -- (M19) Later-rejected / flagged: no new meetup plans in a chat
  -- where either side is no longer an approved, unflagged student.
  select c.buyer_id, c.seller_id into v_buyer, v_seller
    from public.conversations c
    where c.id = NEW.conversation_id;
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'You cannot plan a meetup with this student — one of the students in this chat is no longer verified.';
  end if;
  -- (Milestone 23) A ticket must point at an order of this
  -- conversation's listing (or at no order at all) — it used to be
  -- able to point at any order, or none, with no check.
  if NEW.order_id is not null
    and not exists (
      select 1 from public.orders o
      join public.conversations c on c.listing_id = o.listing_id
      where o.id = NEW.order_id
        and c.id = NEW.conversation_id
        -- (Milestone 24) The same listing is not enough: the
        -- order's buyer and seller must be this conversation's
        -- buyer and seller, or a ticket could point at a different
        -- buyer's order for the same listing.
        and o.buyer_id = c.buyer_id
        and o.seller_id = c.seller_id
    ) then
    raise exception 'A pickup ticket must point at an order for this conversation.';
  end if;
  -- (Milestone 26, L18) A ticket cannot point at a dead order.
  -- The check above only proves the order belongs to this
  -- conversation — a cancelled, refunded or released order
  -- still passed it, so a meetup could be planned for an order
  -- that is already over. A NULL order_id (a ticket with no
  -- order yet) stays allowed, and a disputed order is still
  -- live, so it stays allowed too.
  if NEW.order_id is not null
    and exists (
      select 1 from public.orders
      where id = NEW.order_id
        and status in ('cancelled', 'refunded', 'released')
    ) then
    raise exception 'That order is already cancelled, refunded or released — a pickup cannot be planned for it.';
  end if;
  if NEW.meetup_spot not in (
    'University main gate',
    'Student centre / SUG building',
    'Campus library entrance',
    'Faculty building lobby',
    'Hostel common area (daytime)'
  ) then
    raise exception 'Choose a safe meetup spot from the list.';
  end if;
  if NEW.date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise exception 'Pickup date must look like YYYY-MM-DD.';
  end if;
  begin
    v_d := NEW.date::date;
  exception when others then
    raise exception 'Pickup date must be a real calendar date.';
  end;
  if v_d < CURRENT_DATE or v_d > CURRENT_DATE + interval '90 days' then
    raise exception 'Pickup date must be today or within the next 90 days.';
  end if;
  if NEW.time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then
    raise exception 'Pickup time must look like HH:MM.';
  end if;
  return NEW;
end;
$$;

-- ---------------------------------------------------------------------------
-- §10) Free boost via direct insert-as-paid (night deep check
-- 2026-11-28, found during the M26 review — pre-existing since M24).
-- The "Sellers insert their own boost purchases" policy (M20) only
-- checked seller_id = auth.uid() — no status restriction — and the
-- M24 AFTER INSERT trigger pm_apply_paid_boost() applies the boost
-- whenever a new row arrives with status 'paid': on INSERT, OLD is
-- NULL, so the "OLD.status is distinct from 'paid'" guard passes.
-- A seller could insert a row with status='paid' straight through
-- the API and get a free boost with no team confirmation and no
-- payment. ("Sellers get NO update policy" in M20 stops a seller
-- flipping a pending row to paid — but the INSERT path was open.)
-- This closes the insert path: sellers may only insert non-'paid'
-- rows. Safe: the team has NO insert policy on this table at all
-- (they confirm by updating pending rows to paid), and
-- purchase_boost() inserts pending rows through its SECURITY
-- DEFINER RPC, which bypasses RLS — so no honest flow is affected.
-- (status is NOT NULL DEFAULT 'pending_payment', so the default
-- applies before the WITH CHECK runs; a seller inserting without a
-- status still gets a pending row.)
-- Verify: as a seller, insert into boost_purchases with
-- status='paid' must be refused by RLS; purchase_boost() must
-- still create a pending row.
-- ---------------------------------------------------------------------------
drop policy if exists "Sellers insert their own boost purchases" on public.boost_purchases;
create policy "Sellers insert their own boost purchases"
  on public.boost_purchases for insert
  with check (seller_id = auth.uid() and status is distinct from 'paid');
