-- =====================================================================
-- Milestone 68 — Delivery PIN is buyer-only (audit run-2,
-- shipping.pin-seller-generated-readable).
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M67.
-- NEVER re-run M31-M67 or pin-lock.sql after this.
--
-- Before: the seller's browser generated the PIN, saved it on the
-- participant-readable orders row, and recorded the same plaintext in
-- delivery_pins. The seller therefore knew the exact PIN that was
-- supposed to prove handover.
--
-- Fix:
--   1. The server generates the PIN when held -> shipped lands. The
--      orders row carries only the sentinel '000000' (the existing
--      validator requires a 6-digit value there); the sentinel is
--      never accepted by verify_delivery_pin.
--   2. No plaintext PIN is stored. delivery_pins keeps a salted hash
--      for checking; the buyer-only reveal RPC derives the PIN from
--      a private server secret + order + generation. Seller and team
--      reveal calls are refused. Direct table reads cannot select
--      pin / pin_hash / pin_salt.
--   3. verify_delivery_pin is buyer-only (team removed): a seller
--      guess is refused before counting, so the seller can neither
--      guess nor lock the buyer's PIN. 2 wrong buyer tries still
--      lock; malformed PINs still do not count; correct PIN still
--      stamps verified_at. unlock_delivery_pin is untouched, so the
--      team unlock still resets attempts/locked/verified_at.
--   4. shipped -> delivered on a shipping order is buyer-only (team
--      resolution exempt): even after the buyer verifies, the seller
--      cannot flip the order delivered themselves.
--   5. Existing shipped orders rotate to a fresh server PIN (the old
--      one was seller-known) with attempts/lock reset; plaintext PINs
--      elsewhere are erased.
--
-- Verify after running:
--   select proname from pg_proc where proname in
--     ('get_delivery_pin','pm_a_generate_delivery_pin');
--   select count(*) from public.delivery_pins where pin is not null;
--   -- expect 0
--   select count(*) from public.orders
--    where status = 'shipped' and delivery_method = 'shipping'
--      and coalesce(delivery_pin, '') <> '000000';
--   -- expect 0
-- =====================================================================

-- §1) Private derivation secret + hash columns. RLS on, no policies,
-- no grants: only the security-definer functions below touch these.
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
