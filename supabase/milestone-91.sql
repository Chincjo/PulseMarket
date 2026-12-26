-- ===========================================================================
-- MILESTONE 91 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (night deep check 2026-12-25).
-- Fixes: evidence file bytes deletable by uploader after the row is
-- verified (proof gone, tick stays); seller clearing GIG direct-pay
-- after the team assigned a park (carrier could be paid twice);
-- manual_return_done_at presettable at order insert (cancelled-paid
-- order looks hand-refunded); dispute ticket_id caller-suppliable
-- (fake official ticket / future-ticket squat); rating created_at
-- caller-supplied (future-dated 5-star pins as "latest"); handoff
-- code from Postgres random() instead of a CSPRNG; meetup listing
-- (2026-12-26 additions: verification-photo same-path overwrite,
-- offer body stamp, seller-ID suffixes, swap accept on sold item)
-- with ships_to='nationwide' via direct API.
-- NOT in here (Richard's decisions, open): GIG top-up/refund-due
-- settlement, seller-fault GIG carrier debt, chat contact block,
-- admin PIN server enforcement, comments SQL.
-- REQUIRES M82-M90 already live (uses gig_dropoffs, manual_return_done_at,
-- dispute_ticket_seq, seller-handle rule). Running it early would succeed
-- (plpgsql bodies are not checked at CREATE) then break inserts at runtime.
-- Idempotent. Whole file one transaction. Never re-run M31-M90.
-- Run whole file once in Supabase SQL editor after Richard approves
-- the code push, then approves this SQL separately.
-- ===========================================================================
begin;

-- 1) Evidence bytes: own-folder DELETE only for unreferenced files
-- (failed-upload orphan cleanup). A file an evidence row or a
-- shipping checkpoint points at can no longer be wiped by its
-- uploader. Helper is definer so RLS on evidence cannot hide the
-- reference; it answers only about the caller's own folder.
create or replace function public.pm_m91_evidence_referenced(p_name text)
returns boolean language sql security definer set search_path=public stable as $$
  select (storage.foldername(p_name))[1] = auth.uid()::text and (
    exists (select 1 from public.evidence e
            where right(coalesce(e.url,''), length(p_name)) = p_name)
    or exists (select 1 from public.shipping_checkpoints c
               where right(coalesce(c.photo,''), length(p_name)) = p_name)
    -- 2026-12-26: order-row photos (handoff/waybill/receipt) too.
    -- position(), not LIKE: _ and % in a filename must not act as
    -- wildcards (night check 2026-12-26).
    or exists (select 1 from public.orders o
               where position(p_name in to_jsonb(o)::text) > 0)
  )
$$;
revoke all on function public.pm_m91_evidence_referenced(text) from public, anon;
grant execute on function public.pm_m91_evidence_referenced(text) to authenticated;
drop policy if exists "Students delete their own evidence media" on storage.objects;
create policy "Students delete their own evidence media"
  on storage.objects for delete
  using (
    bucket_id = 'evidence-media'
    and (storage.foldername(name))[1] = auth.uid()::text
    and not public.pm_m91_evidence_referenced(name)
  );

-- 2) Seller may undo GIG direct-pay only while still 'requested'.
-- Once the team assigned a park/booking, only the team can undo —
-- otherwise a seller clears after Richard paid GIG at the park but
-- before it is marked paid, ships elsewhere, and claims the carrier
-- money again at release. (M90 carry + status gate.)
create or replace function public.clear_gig_direct_pay(p_order_id uuid)
returns public.orders language plpgsql security definer set search_path=public as $$
declare o public.orders;
begin
  select * into o from public.orders where id=p_order_id for update;
  if o.id is null then raise exception 'Order not found.'; end if;
  if not (public.pm_is_owner() or o.seller_id = auth.uid()) then
    raise exception 'Only the seller or the PulseMarket team can undo a GIG drop-off.'; end if;
  if not coalesce(o.gig_direct_pay,false) then return o; end if;
  if o.status not in ('held','paid','reserved') then
    raise exception 'GIG direct-pay can only be undone before the parcel ships.'; end if;
  if exists (select 1 from public.gig_dropoffs g where g.order_id=o.id
             and (g.paid_at is not null or g.dropped_at is not null)) then
    raise exception 'GIG was already paid or the parcel dropped — this cannot be undone.'; end if;
  if not public.pm_is_owner() and exists (
       select 1 from public.gig_dropoffs g where g.order_id=o.id
        and g.status not in ('requested','cancelled')) then
    raise exception 'Your GIG park is already assigned — ask the PulseMarket team if this needs undoing.'; end if;
  update public.gig_dropoffs set status='cancelled', updated_at=now() where order_id=o.id;
  perform set_config('pulsemarket.gig_direct_rpc','1',true);
  update public.orders set gig_direct_pay=false, updated_at=now() where id=o.id returning * into o;
  return o;
end $$;
revoke all on function public.clear_gig_direct_pay(uuid) from public, anon;
grant execute on function public.clear_gig_direct_pay(uuid) to authenticated;

-- 3) manual_return_done_at can never arrive preset on a new order.
create or replace function public.pm_m91_manual_return_insert()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is not null then NEW.manual_return_done_at := null; end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_manual_return_insert on public.orders;
create trigger pm_m91_manual_return_insert
  before insert on public.orders
  for each row execute function public.pm_m91_manual_return_insert();
revoke all on function public.pm_m91_manual_return_insert() from public, anon, authenticated;

-- 4) Dispute ticket_id + id are always server-made. A caller-supplied
-- ticket could fake an official number or squat a future one so a
-- later honest dispute fails on the unique constraint.
create or replace function public.pm_m91_dispute_ticket()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_seq bigint;
begin
  if auth.uid() is not null then
    v_seq := nextval('public.dispute_ticket_seq');
    NEW.id := gen_random_uuid();
    -- lpad truncates past 4 chars: ticket 10000 would collide.
    NEW.ticket_id := 'PM-TKT-' || lpad(v_seq::text, greatest(4, length(v_seq::text)), '0');
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_dispute_ticket on public.disputes;
create trigger pm_m91_dispute_ticket
  before insert on public.disputes
  for each row execute function public.pm_m91_dispute_ticket();
revoke all on function public.pm_m91_dispute_ticket() from public, anon, authenticated;

-- 5) Rating time is server time (future-dated rating pinned "latest").
create or replace function public.pm_m91_rating_stamp()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is not null then NEW.created_at := now(); end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_rating_stamp on public.ratings;
create trigger pm_m91_rating_stamp
  before insert on public.ratings
  for each row execute function public.pm_m91_rating_stamp();
revoke all on function public.pm_m91_rating_stamp() from public, anon, authenticated;

-- 6) Meetup is same-state only, in the DB too (app already forces
-- it). Trigger (not a constraint): only inserts and rows whose
-- delivery/ships_to change are checked, so any old odd row stays
-- grandfathered and editable in other fields.
create or replace function public.pm_m91_meetup_same_state()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is not null
     and (TG_OP = 'INSERT' or NEW.delivery_methods is distinct from OLD.delivery_methods
          or NEW.ships_to is distinct from OLD.ships_to)
     and 'meetup' = any(coalesce(NEW.delivery_methods,'{}'))
     and NEW.ships_to is distinct from 'same_state' then
    raise exception 'Meetup listings are same-state only.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_meetup_same_state on public.listings;
create trigger pm_m91_meetup_same_state
  before insert or update on public.listings
  for each row execute function public.pm_m91_meetup_same_state();
revoke all on function public.pm_m91_meetup_same_state() from public, anon, authenticated;

-- 7) Handoff code from a CSPRNG (M70 carry, only the random source
-- changes: first byte of gen_random_uuid() per char, modulo 32).
create or replace function public.pm_guard_handoff_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v public.orders%rowtype;
  v_chars constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code text;
  i integer;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  select * into v from public.orders where id = NEW.order_id;
  if not found or v.seller_id <> auth.uid() then
    raise exception 'Only the seller can open the seller code for this order.';
  end if;
  if v.delivery_method <> 'meetup' then
    raise exception 'This handoff is only for meet-in-person orders.';
  end if;
  if v.frozen or coalesce(v.handoff_locked, false)
     or v.status in ('cancelled', 'refunded', 'released') then
    raise exception 'This handoff cannot be opened right now.';
  end if;
  if v.payment_method <> 'cash' and v.status <> 'held' then
    raise exception 'The money has not been held yet — the handoff code appears once the team confirms the transfer arrived.';
  end if;
  -- Server picks the code: PM- + 6 unambiguous chars, fresh random.
  loop
    v_code := 'PM-';
    for i in 1..6 loop
      v_code := v_code || substr(v_chars,
        1 + (get_byte(decode(replace(gen_random_uuid()::text,'-',''),'hex'),0) % length(v_chars)), 1);
    end loop;
    exit when not exists (
      select 1 from public.handoff_codes where code = v_code);
  end loop;
  NEW.code := v_code;
  NEW.created_at := now();
  return NEW;
end $$;
drop trigger if exists pm_guard_handoff_insert_trg on public.handoff_codes;
create trigger pm_guard_handoff_insert_trg before insert on public.handoff_codes
  for each row execute function public.pm_guard_handoff_insert();

revoke all on function public.pm_guard_handoff_insert() from public, anon, authenticated;


-- 8) Verification photos referenced by a pending/approved row are
-- immutable at the same path (2026-12-26): approval bound to the
-- path, so overwriting/deleting bytes after the team viewed them
-- left approved proof wrong/gone. Replacement = new paths via the
-- existing resubmit flow; unreferenced own files still deletable.
create or replace function public.pm_m91_verification_referenced(p_name text)
returns boolean language sql security definer set search_path=public stable as $$
  select (storage.foldername(p_name))[1] = auth.uid()::text and exists (
    select 1 from public.verifications v
    where v.user_id = auth.uid()
      and v.status in ('pending review','approved')
      and position(p_name in to_jsonb(v)::text) > 0)
$$;
revoke all on function public.pm_m91_verification_referenced(text) from public, anon;
grant execute on function public.pm_m91_verification_referenced(text) to authenticated;
drop policy if exists "Students replace their own ID photos" on storage.objects;
create policy "Students replace their own ID photos"
  on storage.objects for update
  using (bucket_id='verification-ids'
    and (storage.foldername(name))[1] = auth.uid()::text
    and not public.pm_m91_verification_referenced(name))
  with check (bucket_id='verification-ids'
    and (storage.foldername(name))[1] = auth.uid()::text
    and not public.pm_m91_verification_referenced(name));
drop policy if exists "Students delete their own ID photos" on storage.objects;
create policy "Students delete their own ID photos"
  on storage.objects for delete
  using (bucket_id='verification-ids'
    and (storage.foldername(name))[1] = auth.uid()::text
    and not public.pm_m91_verification_referenced(name));

-- 9) Offer message body must match its amount (2026-12-26): a
-- direct-API offer could carry body text claiming a different
-- agreed price in the chat-list preview. Validate, do NOT stamp:
-- the app marks bargains by the 'Bargain completed at' prefix and
-- shows the currency in the body (chat.js/ChatThread.jsx), so a
-- stamped body would break bargain detection (night check
-- 2026-12-26). Honest bodies are 'Offer: <money>' or
-- 'Bargain completed at <money>' with the amount's digits.
create or replace function public.pm_m91_offer_body()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_digits text;
begin
  if NEW.kind = 'offer' and auth.uid() is not null then
    v_digits := regexp_replace(coalesce(NEW.body,''), '[^0-9]', '', 'g');
    if NEW.offer_amount is null
       or NEW.body !~ '^(Offer:|Bargain completed at) '
       or v_digits = ''
       or v_digits::numeric <> round(NEW.offer_amount) then
      NEW.body := (case when coalesce(NEW.body,'') like 'Bargain completed at%'
                        then 'Bargain completed at ' else 'Offer: ' end)
                  || coalesce(round(NEW.offer_amount)::text, '?');
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_offer_body on public.messages;
create trigger pm_m91_offer_body before insert on public.messages
  for each row execute function public.pm_m91_offer_body();
revoke all on function public.pm_m91_offer_body() from public, anon, authenticated;

-- 10) Seller-ID impersonation suffixes (2026-12-26): @escrowng,
-- @admins etc. walked past the anchored rule. Client twin updated
-- in sellerHandle.js the same day; this is the DB mirror.
-- (Function body = M90 pm_seller_handle_problem + suffix group.)
create or replace function public.pm_seller_handle_problem(p_handle text)
returns text language plpgsql immutable set search_path = public as $$
declare
  v_handle text;
  v_squashed text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if v_handle !~ '^[a-z0-9_]{3,24}$' then
    return 'Use 3 to 24 letters, numbers or _ only.';
  end if;
  if v_handle ~ '^[0-9_]+$'
     or v_handle ~ '(^|_)(0|234)[789][01][0-9]{8}($|_)' then
    return 'Seller ID cannot look like a phone number.';
  end if;
  v_squashed := replace(v_handle, '_', '');
  if v_handle in (
      'admin','administrator','support','official','pulsemarket','pulsehub',
      'pulse_market','pulse_hub','team','staff','moderator','mod','help',
      'verified','trusted','topseller','top_seller','seller','buyer','system',
      'security','payments','payment','wallet','escrow','refund','whatsapp',
      'telegram','instagram','tiktok','facebook','gmail','yahoo','outlook',
      'hotmail','root','owner','rio','richard')
     or v_squashed in ('admin','team','staff','owner','system','security','escrow','wallet','payment','payments','refund','help','mod','rio','richard','facebook')
     or v_squashed ~ 'pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|facebook|gmail|yahoo|outlook|hotmail'
     or v_squashed ~ '^(theadmin|admin[0-9]+|theteam|thestaff|theowner)$'
     or v_handle ~ '(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|rio|richard)(ng|s|official|team|support)?[0-9]*($|_)' then
    return 'That Seller ID is reserved or looks like PulseMarket.';
  end if;
  return null;
end $$;

-- 11) Swap accept only while the listing is still active
-- (2026-12-26): a sold/reserved item could still get an accepted
-- swap = two deals on one item. Client gate added same day.
create or replace function public.pm_m91_swap_accept_active()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if NEW.status = 'accepted' and OLD.status is distinct from 'accepted'
     and auth.uid() is not null then
    if OLD.expires_at is not null and OLD.expires_at <= now() then
      raise exception 'This swap offer has expired.';
    end if;
    -- Active alone is not enough (night check 2026-12-26): a
    -- direct-API order may not have flipped the listing yet.
    if not exists (select 1 from public.listings l
                   where l.id = NEW.listing_id and l.status = 'active')
       or exists (select 1 from public.orders o
                  where o.listing_id = NEW.listing_id
                    and o.status in ('reserved','paid','held','shipped','delivered')) then
      raise exception 'This item is no longer available for a swap.';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists pm_m91_swap_accept_active on public.swap_offers;
create trigger pm_m91_swap_accept_active before update on public.swap_offers
  for each row execute function public.pm_m91_swap_accept_active();
revoke all on function public.pm_m91_swap_accept_active() from public, anon, authenticated;

commit;
