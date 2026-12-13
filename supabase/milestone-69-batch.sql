-- =====================================================================
-- Milestone 69 BATCH — audit run-2 remaining mediums + delivery PIN.
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M67.
-- This file REPLACES milestone-68.sql (never run both).
-- NEVER re-run M31-M68 or pin-lock.sql after this.
--
-- §A Delivery PIN buyer-only (was M68, verbatim below)
-- §B Reporter cannot delete an open dispute
-- §C Listing expiry enforced server-side
-- §D Listing delete cannot cascade orders/chats/swap offers
-- §E Listing label/spot/currency validated server-side
-- §F Shipping proof needs team approval before 50% advance
-- §G Storage bucket MIME/size limits
-- §H Listing photo bytes cannot be swapped
-- §I Verification approval bound to reviewed snapshot
-- (App-side, no SQL: implicit-flow session fixation -> PKCE in
--  src/lib/supabase.js.)
--
-- Already fixed before this batch: both Highs (M63/M64), swap
-- multiple-accepts + estimate badge (M65), agreed-price
-- resurrection (M66), evidence duration spoof (M67).
--
-- Verify after running:
--   select proname from pg_proc where proname in
--     ('get_delivery_pin','approve_shipping_proof',
--      'review_verification_snapshot','pm_refuse_dispute_delete');
--   -- expect 4 rows
--   select id, file_size_limit, allowed_mime_types
--     from storage.buckets order by id;
--   select count(*) from pg_policies
--    where policyname in ('Reporters retract their own open disputes',
--      'Students replace their own listing photos');
--   -- expect 0
--   select count(*) from public.delivery_pins where pin is not null;
--   -- expect 0
-- =====================================================================

-- =====================================================================
-- §A) Delivery PIN is buyer-only (milestone-68 verbatim)
-- =====================================================================
create table if not exists public.pm_pin_secret (
  id boolean primary key check (id),
  secret text not null
);
alter table public.pm_pin_secret enable row level security;
revoke all on public.pm_pin_secret from public, anon, authenticated;
insert into public.pm_pin_secret (id, secret)
values (true, gen_random_uuid()::text || gen_random_uuid()::text)
on conflict (id) do nothing;

alter table public.delivery_pins
  add column if not exists generation integer not null default 1,
  add column if not exists pin_salt text,
  add column if not exists pin_hash text;
alter table public.delivery_pins alter column pin drop not null;

-- Derive the PIN for an order generation. Internal only.
create or replace function public.pm_delivery_pin_value(
  p_order_id uuid, p_generation integer)
returns text
language sql security definer set search_path = public as $$
  select lpad((
    ('x' || substr(encode(sha256(convert_to(
      (select secret from public.pm_pin_secret where id)
      || ':' || p_order_id::text || ':' || p_generation::text,
      'utf8')), 'hex'), 1, 7))::bit(28)::bigint % 1000000
  )::text, 6, '0');
$$;
revoke execute on function public.pm_delivery_pin_value(uuid, integer)
  from public, anon, authenticated;

-- Rotate/set the PIN row for a generation: fresh salt + hash, count
-- and lock reset, plaintext always null. Internal only.
create or replace function public.pm_set_delivery_pin(
  p_order_id uuid, p_generation integer)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_salt text := gen_random_uuid()::text;
begin
  insert into public.delivery_pins
    (order_id, pin, generation, pin_salt, pin_hash, attempts, locked, verified_at)
  values (
    p_order_id, null, p_generation, v_salt,
    encode(sha256(convert_to(
      v_salt || ':' || public.pm_delivery_pin_value(p_order_id, p_generation),
      'utf8')), 'hex'),
    0, false, null)
  on conflict (order_id) do update
    set pin = null,
        generation = excluded.generation,
        pin_salt = excluded.pin_salt,
        pin_hash = excluded.pin_hash,
        attempts = 0,
        locked = false,
        verified_at = null;
end $$;
revoke execute on function public.pm_set_delivery_pin(uuid, integer)
  from public, anon, authenticated;

-- Create the row only if missing (buyer reveal on an order whose row
-- was lost); never rotates a PIN the buyer may already have seen.
create or replace function public.pm_ensure_delivery_pin(p_order_id uuid)
returns integer
language plpgsql security definer set search_path = public as $$
declare
  v_generation integer;
  v_salt text := gen_random_uuid()::text;
begin
  insert into public.delivery_pins
    (order_id, pin, generation, pin_salt, pin_hash, attempts, locked, verified_at)
  values (
    p_order_id, null, 1, v_salt,
    encode(sha256(convert_to(
      v_salt || ':' || public.pm_delivery_pin_value(p_order_id, 1),
      'utf8')), 'hex'),
    0, false, null)
  on conflict (order_id) do nothing;
  select generation into v_generation
    from public.delivery_pins where order_id = p_order_id;
  return v_generation;
end $$;
revoke execute on function public.pm_ensure_delivery_pin(uuid)
  from public, anon, authenticated;

-- §2) Rotate existing shipped orders (old PIN was seller-known),
-- erase plaintext everywhere else, sentinel on shipped orders.
do $$
declare
  v_order record;
begin
  for v_order in
    select o.id,
           coalesce((select d.generation from public.delivery_pins d
                      where d.order_id = o.id), 0) + 1 as next_generation
      from public.orders o
     where o.status = 'shipped' and o.delivery_method = 'shipping'
  loop
    perform public.pm_set_delivery_pin(v_order.id, v_order.next_generation);
  end loop;
end $$;
delete from public.delivery_pins d
 using public.orders o
 where o.id = d.order_id
   and not (o.status = 'shipped' and o.delivery_method = 'shipping');
update public.delivery_pins set pin = null where pin is not null;
update public.orders set delivery_pin = '000000'
 where status = 'shipped' and delivery_method = 'shipping'
   and coalesce(delivery_pin, '') <> '000000';
update public.orders set delivery_pin = null
 where delivery_pin is not null
   and not (status = 'shipped' and delivery_method = 'shipping');
do $$
begin
  alter table public.delivery_pins
    add constraint delivery_pins_no_plaintext check (pin is null);
exception when duplicate_object then
  null;
end $$;

-- Direct reads: buyer/team policy stays, but only state columns are
-- selectable — pin, pin_hash and pin_salt are not readable by anyone
-- through the API. No direct writes at all.
revoke all on public.delivery_pins from public, anon, authenticated;
grant select (order_id, attempts, locked, created_at, verified_at, generation)
  on public.delivery_pins to authenticated;

-- §3) Server generation at ship time. Trigger name sorts before
-- pm_validate_order_update_trg, so the sentinel satisfies the
-- validator's 6-digit requirement while the real PIN never touches
-- the orders row. Any other delivery_pin write is silently restored:
-- neither seller nor team can set/correct the PIN any more (team
-- unlock below is the recovery path, and it reveals nothing).
create or replace function public.pm_a_generate_delivery_pin()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_generation integer;
begin
  if auth.uid() is null then return NEW; end if;
  if OLD.status = 'held' and NEW.status = 'shipped'
     and OLD.delivery_method = 'shipping' then
    select coalesce(max(generation), 0) + 1 into v_generation
      from public.delivery_pins where order_id = OLD.id;
    perform public.pm_set_delivery_pin(OLD.id, v_generation);
    NEW.delivery_pin := '000000';
  elsif NEW.delivery_pin is distinct from OLD.delivery_pin then
    NEW.delivery_pin := OLD.delivery_pin;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_a_generate_delivery_pin_trg on public.orders;
create trigger pm_a_generate_delivery_pin_trg before update on public.orders
  for each row execute function public.pm_a_generate_delivery_pin();

-- §4) Buyer-only reveal. Seller and team are refused; the PIN is
-- derived, never read from storage.
create or replace function public.get_delivery_pin(p_order_id uuid)
returns text
language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders%rowtype;
  v_generation integer;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to see the delivery PIN.';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then raise exception 'Order not found.'; end if;
  if v_order.buyer_id <> auth.uid() then
    raise exception 'Only the buyer of this order can see its delivery PIN.';
  end if;
  if v_order.delivery_method <> 'shipping' or v_order.status <> 'shipped' then
    raise exception 'The delivery PIN is available once the parcel has shipped.';
  end if;
  v_generation := public.pm_ensure_delivery_pin(p_order_id);
  return public.pm_delivery_pin_value(p_order_id, v_generation);
end $$;
revoke execute on function public.get_delivery_pin(uuid) from public, anon;
grant execute on function public.get_delivery_pin(uuid) to authenticated;

-- §5) The seller can no longer record/set a PIN. Old cached app
-- versions call this after shipping and already swallow the error.
create or replace function public.record_delivery_pin(p_order_id uuid, p_pin text)
returns boolean
language plpgsql security definer set search_path = public as $$
begin
  raise exception 'The delivery PIN is generated by PulseMarket and shown only to the buyer.';
end $$;
revoke execute on function public.record_delivery_pin(uuid, text) from public, anon;
grant execute on function public.record_delivery_pin(uuid, text) to authenticated;

-- §6) Buyer-only verify against the salted hash. Same lock contract
-- as pin-lock/M57: malformed never counts, wrong counts atomically
-- and locks at 2, correct resets and stamps verified_at, locked
-- raises. No legacy seed from orders.delivery_pin (sentinel only).
create or replace function public.verify_delivery_pin(p_order_id uuid, p_pin text)
returns boolean
language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders%rowtype;
  v_row public.delivery_pins%rowtype;
  v_attempts integer;
  v_typed text;
begin
  if p_order_id is null then return false; end if;
  if auth.uid() is null then
    raise exception 'Sign in first to check the delivery PIN.';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then raise exception 'Order not found.'; end if;
  -- Buyer only: seller/team guesses are refused before any counting,
  -- so nobody else can guess the PIN or lock the buyer out.
  if v_order.buyer_id <> auth.uid() then
    raise exception 'Only the buyer of this order can check its delivery PIN.';
  end if;
  v_typed := btrim(coalesce(p_pin, ''));
  if v_typed !~ '^[0-9]{6}$' then return false; end if;
  if v_order.status in ('delivered', 'released', 'cancelled', 'refunded', 'returned') then
    raise exception 'This order is closed — there is no delivery to confirm.';
  end if;
  if v_order.status <> 'shipped' then
    raise exception 'The delivery PIN is checked once the parcel has shipped.';
  end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;
  select * into v_row from public.delivery_pins
   where order_id = p_order_id for update;
  if not found or v_row.pin_hash is null or v_row.pin_salt is null then
    return false;
  end if;
  if v_row.locked then
    raise exception 'This delivery PIN is locked after 2 wrong tries — ask the PulseMarket team to unlock it.';
  end if;
  perform set_config('pulsemarket.pin_rpc', 'true', true);
  if encode(sha256(convert_to(v_row.pin_salt || ':' || v_typed, 'utf8')), 'hex')
       = v_row.pin_hash then
    update public.delivery_pins
       set attempts = 0, verified_at = now()
     where order_id = p_order_id;
    return true;
  end if;
  update public.delivery_pins
     set attempts = attempts + 1, verified_at = null
   where order_id = p_order_id
   returning attempts into v_attempts;
  if v_attempts >= 2 then
    update public.delivery_pins set locked = true where order_id = p_order_id;
  end if;
  begin
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'wrong_pin',
            'Wrong delivery PIN attempt ' || v_attempts || ' of 2 for order ' || v_order.code || '.');
    if v_attempts >= 2 then
      insert into public.security_log (user_id, order_id, action, detail)
      values (auth.uid(), p_order_id, 'pin_locked',
              'Delivery PIN locked after ' || v_attempts || ' wrong PINs for order ' || v_order.code || '.');
    end if;
  exception when others then
    null;
  end;
  return false;
end $$;
revoke execute on function public.verify_delivery_pin(uuid, text) from public, anon;
grant execute on function public.verify_delivery_pin(uuid, text) to authenticated;

-- §7) Seller cannot confirm own delivery: shipped -> delivered on a
-- shipping order is the buyer's flip (team resolution exempt), and
-- still needs a fresh verified PIN stamp (M57).
create or replace function public.pm_require_pin_verified()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if OLD.status = 'shipped' and NEW.status = 'delivered'
     and OLD.delivery_method = 'shipping' then
    if auth.uid() <> OLD.buyer_id then
      raise exception 'Only the buyer can confirm delivery for this order.';
    end if;
    if not exists (
      select 1 from public.delivery_pins d
      where d.order_id = OLD.id and not coalesce(d.locked, false)
        and d.verified_at is not null
        and d.verified_at > now() - interval '1 hour'
    ) then
      raise exception 'Enter the delivery PIN first — delivery cannot be confirmed without it.';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_require_pin_verified_trg on public.orders;
create trigger pm_require_pin_verified_trg before update on public.orders
  for each row execute function public.pm_require_pin_verified();

-- =====================================================================
-- §B) Reporter cannot delete an open dispute
-- (disputes.reporter-delete-unfreezes-erases-open-dispute).
-- The M14 delete policy let the reporter erase the record and the
-- M23 trigger unfroze the money without the team. Drop the policy
-- and refuse authenticated deletes at the trigger too (service-role
-- maintenance with no auth.uid() still works). The dispute insert
-- already freezes the order in the same transaction (M21), so the
-- app no longer needs delete-cleanup on freeze failure.
-- =====================================================================
drop policy if exists "Reporters retract their own open disputes" on public.disputes;

create or replace function public.pm_refuse_dispute_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null then
    raise exception 'A dispute cannot be deleted — the PulseMarket team resolves it.';
  end if;
  return OLD;
end $$;
revoke execute on function public.pm_refuse_dispute_delete() from public, anon, authenticated;
drop trigger if exists pm_refuse_dispute_delete_trg on public.disputes;
create trigger pm_refuse_dispute_delete_trg
  before delete on public.disputes
  for each row execute function public.pm_refuse_dispute_delete();

-- =====================================================================
-- §C) Listing expiry enforced server-side (expiry.not-enforced-
-- server-side). An expired active listing cannot take a new order,
-- a new conversation, or a new swap offer via direct API.
-- =====================================================================
create or replace function public.pm_guard_listing_not_expired()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (
    select 1 from public.listings l
    where l.id = NEW.listing_id and l.status = 'active'
      and l.expires_at is not null and l.expires_at <= now()
  ) then
    raise exception 'This listing has expired — the seller must renew it first.';
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_guard_listing_not_expired() from public, anon, authenticated;
drop trigger if exists pm_guard_listing_not_expired_orders_trg on public.orders;
create trigger pm_guard_listing_not_expired_orders_trg
  before insert on public.orders
  for each row execute function public.pm_guard_listing_not_expired();
drop trigger if exists pm_guard_listing_not_expired_conversations_trg on public.conversations;
create trigger pm_guard_listing_not_expired_conversations_trg
  before insert on public.conversations
  for each row execute function public.pm_guard_listing_not_expired();
drop trigger if exists pm_guard_listing_not_expired_swap_offers_trg on public.swap_offers;
create trigger pm_guard_listing_not_expired_swap_offers_trg
  before insert on public.swap_offers
  for each row execute function public.pm_guard_listing_not_expired();

-- =====================================================================
-- §D) Listing delete cannot cascade away history
-- (listing.delete-cascades-swap-and-chat). Orders were already
-- app-blocked; now the server refuses delete while orders, chats
-- or swap offers exist. Mark sold / let it expire instead.
-- =====================================================================
create or replace function public.pm_refuse_listing_delete_with_history()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return OLD; end if;
  if exists (select 1 from public.orders where listing_id = OLD.id)
     or exists (select 1 from public.conversations where listing_id = OLD.id)
     or exists (select 1 from public.swap_offers where listing_id = OLD.id) then
    raise exception 'This listing has orders, chats or swap offers on it — mark it sold instead of deleting it, so the history stays.';
  end if;
  return OLD;
end $$;
revoke execute on function public.pm_refuse_listing_delete_with_history() from public, anon, authenticated;
drop trigger if exists pm_refuse_listing_delete_with_history_trg on public.listings;
create trigger pm_refuse_listing_delete_with_history_trg
  before delete on public.listings
  for each row execute function public.pm_refuse_listing_delete_with_history();

-- =====================================================================
-- §E) Listing label / meetup spot / country / currency validated
-- server-side (listing.fields-client-only-validation). Mirrors
-- checkListingValues in src/lib/listings.js: no "PulseMarket" seller
-- label, safe meetup spots only, currency = the seller's approved
-- verification currency. On update only changed fields are checked,
-- so legacy rows are never trapped.
-- =====================================================================
create or replace function public.pm_guard_listing_fields()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_currency text;
begin
  if auth.uid() is null then return NEW; end if;
  if tg_op = 'INSERT' or NEW.seller_label is distinct from OLD.seller_label then
    if NEW.seller_label is not null and (
      char_length(btrim(NEW.seller_label)) < 1
      or char_length(btrim(NEW.seller_label)) > 60
      or NEW.seller_label ilike '%pulsemarket%') then
      raise exception 'That seller name looks like PulseMarket itself — use your own name.';
    end if;
  end if;
  if tg_op = 'INSERT' or NEW.meetup_spot is distinct from OLD.meetup_spot then
    if NEW.meetup_spot is not null and NEW.meetup_spot not in (
      'University main gate', 'Student centre / SUG building',
      'Campus library entrance', 'Faculty building lobby',
      'Hostel common area (daytime)', 'Police station', 'Bank branch',
      'Shopping mall', 'Busy public place (daytime only)') then
      raise exception 'Choose a safe meetup spot from the list.';
    end if;
  end if;
  if tg_op = 'INSERT' or NEW.currency is distinct from OLD.currency
     or NEW.country is distinct from OLD.country then
    select coalesce(v.currency, 'NGN') into v_currency
      from public.verifications v
     where v.user_id = NEW.seller_id and v.status = 'approved'
     limit 1;
    if v_currency is not null
       and coalesce(NEW.currency, 'NGN') is distinct from v_currency then
      raise exception 'A listing must use your verified currency.';
    end if;
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_guard_listing_fields() from public, anon, authenticated;
drop trigger if exists pm_guard_listing_fields_trg on public.listings;
create trigger pm_guard_listing_fields_trg
  before insert or update on public.listings
  for each row execute function public.pm_guard_listing_fields();

-- =====================================================================
-- §F) Invented waybill earns no advance (shipping.fake-proof-
-- advance). Proof alone no longer pays the 50% advance: the team
-- checks the waybill/receipt photos in /admin and approves first.
-- Changing the proof resets approval. Advances already released
-- are grandfathered as approved.
-- =====================================================================
alter table public.orders
  add column if not exists shipping_proof_approved_at timestamptz,
  add column if not exists shipping_proof_approved_by uuid;
update public.orders
   set shipping_proof_approved_at = coalesce(shipping_proof_approved_at, now())
 where shipping_advance_released is true
   and shipping_proof_approved_at is null;

create or replace function public.pm_guard_shipping_proof_approval()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  -- New/changed proof needs a fresh team check.
  if NEW.waybill_number is distinct from OLD.waybill_number
     or NEW.waybill_photo is distinct from OLD.waybill_photo
     or NEW.receipt_photo is distinct from OLD.receipt_photo then
    NEW.shipping_proof_approved_at := null;
    NEW.shipping_proof_approved_by := null;
    return NEW;
  end if;
  if (NEW.shipping_proof_approved_at is distinct from OLD.shipping_proof_approved_at
      or NEW.shipping_proof_approved_by is distinct from OLD.shipping_proof_approved_by)
     and coalesce(current_setting('pulsemarket.proof_approval_rpc', true), '') <> 'true' then
    raise exception 'Only the PulseMarket team can approve shipping proof.';
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_guard_shipping_proof_approval() from public, anon, authenticated;
drop trigger if exists pm_guard_shipping_proof_approval_trg on public.orders;
create trigger pm_guard_shipping_proof_approval_trg
  before update on public.orders
  for each row execute function public.pm_guard_shipping_proof_approval();

create or replace function public.approve_shipping_proof(p_order_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_order public.orders%rowtype;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can approve shipping proof.';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'Order not found.'; end if;
  if v_order.status not in ('shipped', 'delivered')
     or nullif(btrim(coalesce(v_order.waybill_number, '')), '') is null
     or v_order.waybill_photo is null or v_order.receipt_photo is null then
    raise exception 'This order has no complete shipping proof to approve.';
  end if;
  perform set_config('pulsemarket.proof_approval_rpc', 'true', true);
  update public.orders
     set shipping_proof_approved_at = now(),
         shipping_proof_approved_by = auth.uid(),
         updated_at = now()
   where id = p_order_id;
end $$;
revoke execute on function public.approve_shipping_proof(uuid) from public, anon;
grant execute on function public.approve_shipping_proof(uuid) to authenticated;

create or replace function public.pm_guard_advance_needs_proof_approval()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.kind = 'shipping_advance' and NEW.order_id is not null
     and not exists (
       select 1 from public.orders o
       where o.id = NEW.order_id
         and o.shipping_proof_approved_at is not null) then
    raise exception 'The PulseMarket team must check the shipping proof before the 50%% advance is released.';
  end if;
  return NEW;
end $$;
revoke execute on function public.pm_guard_advance_needs_proof_approval() from public, anon, authenticated;
drop trigger if exists pm_zz_guard_advance_proof_approval_trg on public.wallet_ledger;
create trigger pm_zz_guard_advance_proof_approval_trg
  before insert on public.wallet_ledger
  for each row execute function public.pm_guard_advance_needs_proof_approval();

-- =====================================================================
-- §G) Storage buckets get server MIME/size limits
-- (storage.buckets-no-mime-or-size-limits), sized to what the app
-- really uploads: listing photos + swap video 50MB, evidence
-- photos/video 100MB, ID photos 10MB. No SVG anywhere.
-- =====================================================================
update storage.buckets
   set file_size_limit = 50 * 1024 * 1024,
       allowed_mime_types = array['image/jpeg','image/png','image/webp','video/mp4','video/webm','video/quicktime']
 where id = 'listing-photos';
update storage.buckets
   set file_size_limit = 100 * 1024 * 1024,
       allowed_mime_types = array['image/jpeg','image/png','image/webp','video/mp4','video/webm']
 where id = 'evidence-media';
update storage.buckets
   set file_size_limit = 10 * 1024 * 1024,
       allowed_mime_types = array['image/jpeg','image/png','image/webp']
 where id = 'verification-ids';

-- =====================================================================
-- §H) Listing photo bytes cannot be swapped after upload
-- (storage.listing-photos-update-byte-swap). The app always uploads
-- new paths with upsert:false, so dropping UPDATE breaks nothing;
-- a frozen photo URL now always shows the same picture.
-- =====================================================================
drop policy if exists "Students replace their own listing photos" on storage.objects;

-- =====================================================================
-- §I) Verification approval bound to the reviewed snapshot
-- (verification.approval-not-bound-to-reviewed-snapshot). The team
-- app sends the exact row it reviewed; this RPC locks the row,
-- refuses if anything changed since, then runs the existing
-- review_verification (M35) unchanged — no downgrade.
-- =====================================================================
create or replace function public.review_verification_snapshot(
  p_user_id uuid, p_status text, p_reason text, p_note text,
  p_expected_updated_at timestamptz, p_snapshot jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v public.verifications%rowtype;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can review verifications.';
  end if;
  select * into v from public.verifications where user_id = p_user_id for update;
  if not found then raise exception 'That student has no verification to review.'; end if;
  if p_expected_updated_at is null
     or v.updated_at is distinct from p_expected_updated_at
     or jsonb_build_object(
          'account_type', v.account_type, 'university', v.university,
          'student_id', v.student_id, 'student_email', v.student_email,
          'country', v.country, 'currency', v.currency,
          'full_name', v.full_name, 'face_photo_url', v.face_photo_url,
          'gov_id_front_url', v.gov_id_front_url,
          'id_front_url', v.id_front_url, 'id_back_url', v.id_back_url,
          'status', v.status) is distinct from p_snapshot then
    raise exception 'This verification changed since you opened it — reload and review the new submission.';
  end if;
  perform public.review_verification(p_user_id, p_status, p_reason, p_note);
end $$;
revoke execute on function public.review_verification_snapshot(uuid, text, text, text, timestamptz, jsonb) from public, anon;
grant execute on function public.review_verification_snapshot(uuid, text, text, text, timestamptz, jsonb) to authenticated;
