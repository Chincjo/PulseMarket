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
-- with ships_to='nationwide' via direct API.
-- NOT in here (Richard's decisions, open): GIG top-up/refund-due
-- settlement, seller-fault GIG carrier debt, chat contact block,
-- admin PIN server enforcement, comments SQL.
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
    exists (select 1 from public.evidence e where e.url like '%/evidence-media/' || p_name)
    or exists (select 1 from public.shipping_checkpoints c where c.photo like '%/evidence-media/' || p_name)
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
begin
  if auth.uid() is not null then
    NEW.id := gen_random_uuid();
    NEW.ticket_id := 'PM-TKT-' || lpad(nextval('public.dispute_ticket_seq')::text, 4, '0');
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
-- it). NOT VALID so any old odd row cannot abort the file; new and
-- updated rows are checked. Validate later once old rows are clean:
--   alter table public.listings validate constraint listings_meetup_same_state;
do $$ begin
  if not exists (select 1 from pg_constraint where conname='listings_meetup_same_state') then
    alter table public.listings add constraint listings_meetup_same_state
      check (not ('meetup' = any(coalesce(delivery_methods,'{}'))) or ships_to = 'same_state') not valid;
  end if;
end $$;

-- 7) Handoff code from a CSPRNG (M70 carry, only the random source
-- changes: gen_random_bytes, rejection-free modulo on 32 chars).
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
        1 + (get_byte(gen_random_bytes(1),0) % length(v_chars)), 1);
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

commit;
