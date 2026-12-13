-- =====================================================================
-- Milestone 66 — Agreed price cannot be resurrected
-- (audit run-2, conversations.update.unbound-agreed-price-set).
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M65.
-- NEVER re-run M31-M65 or pin-lock.sql after this.
--
-- Before: a participant could clear agreed_price (which also clears
-- agreed_terms), then directly set the old accepted amount again.
-- The conversation validator only checked that some accepted offer
-- with that amount existed, so the revived price had no snapshot,
-- no 48-hour expiry, and priced new orders indefinitely — even
-- after the deal expired or an order was cancelled.
--
-- Fix, smallest complete, no carried function bodies:
--   1. respond_offer owns every non-null agreed_price write. Direct
--      authenticated set/change is refused; clearing stays allowed
--      under the existing no-open-order rule.
--   2. A new order priced away from the listing price is honoured
--      only by a matching snapshot whose price matches and whose
--      accepted_at is valid and within 48 hours. Null, malformed,
--      future-dated, mismatched, or stale snapshots price nothing.
--   3. Existing null-snapshot agreed prices with no open order are
--      cleared, so an already-revived price cannot survive M66.
-- Fresh respond_offer accepts still write price + fresh snapshot in
-- one transaction and work exactly as before.
--
-- Verify after running:
--   select proname from pg_proc where proname in
--     ('pm_guard_agreed_price_rpc','pm_guard_fresh_agreed_order');
--   select tgname from pg_trigger where tgname in
--     ('pm_guard_agreed_price_rpc_trg','pm_guard_fresh_agreed_order_trg');
--   select count(*) from public.conversations c
--    where c.agreed_price is not null and c.agreed_terms is null
--      and not exists (select 1 from public.orders o
--        where o.listing_id = c.listing_id
--          and o.status in ('reserved','paid','held','shipped','delivered'));
--   -- expect 0
-- =====================================================================

-- §1) Clear already-revived / pre-snapshot prices that are not tied
-- to an open order. An open order keeps its already-priced deal;
-- its cancel/refund clear path removes both fields afterwards, and
-- §2/§3 stop that price ever being set or used again.
update public.conversations c
   set agreed_price = null,
       agreed_terms = null
 where c.agreed_price is not null
   and c.agreed_terms is null
   and not exists (
     select 1 from public.orders o
      where o.listing_id = c.listing_id
        and o.status in ('reserved','paid','held','shipped','delivered')
   );

-- §2) RPC-own agreed_price. The transaction-local flag is the same
-- one respond_offer already sets (M46) and pm_guard_agreed_terms
-- already trusts (M57). Service-role writes (auth.uid() null, team
-- repair/migrations) stay exempt, matching the existing guards;
-- §3 still binds every new order regardless of caller.
create or replace function public.pm_guard_agreed_price_rpc()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if NEW.agreed_price is not null
     and NEW.agreed_price is distinct from OLD.agreed_price
     and not coalesce(
       current_setting('pulsemarket.respond_offer_rpc', true) = 'true',
       false) then
    raise exception 'An agreed price can only be set by accepting a fresh offer.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_agreed_price_rpc_trg on public.conversations;
create trigger pm_guard_agreed_price_rpc_trg
  before update on public.conversations
  for each row execute function public.pm_guard_agreed_price_rpc();

-- §3) Honour only a fresh snapshot at order insert. This is an
-- independent choke-point guard, so the large M42 order validator
-- is not carried/redefined and cannot be downgraded. Orders at the
-- live listing price are untouched. Any other price must match the
-- conversation agreed_price AND a well-formed snapshot for the same
-- price accepted within the last 48 hours.
create or replace function public.pm_guard_fresh_agreed_order()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_listing_price numeric;
  v_terms jsonb;
  v_accepted_at timestamptz;
begin
  select price into v_listing_price
    from public.listings where id = NEW.listing_id;
  if not found or NEW.item_price is not distinct from v_listing_price then
    return NEW; -- missing listing is refused by the existing validator
  end if;

  select agreed_terms into v_terms
    from public.conversations
   where buyer_id = NEW.buyer_id
     and seller_id = NEW.seller_id
     and listing_id = NEW.listing_id
     and agreed_price = NEW.item_price
     and agreed_price > 0
     and agreed_price <= v_listing_price
   order by created_at desc
   limit 1;

  if v_terms is null
     or jsonb_typeof(v_terms) <> 'object'
     or coalesce(jsonb_typeof(v_terms->'price') <> 'number', true)
     or (case when jsonb_typeof(v_terms->'price') = 'number'
              then (v_terms->>'price')::numeric end)
        is distinct from NEW.item_price then
    raise exception 'That agreed price has expired — agree a fresh price in the chat.';
  end if;

  begin
    v_accepted_at := (v_terms->>'accepted_at')::timestamptz;
  exception when others then
    v_accepted_at := null;
  end;
  if v_accepted_at is null
     or v_accepted_at > now() + interval '5 minutes'
     or now() - v_accepted_at > interval '48 hours' then
    raise exception 'That agreed price has expired — agree a fresh price in the chat.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_fresh_agreed_order_trg on public.orders;
create trigger pm_guard_fresh_agreed_order_trg
  before insert on public.orders
  for each row execute function public.pm_guard_fresh_agreed_order();
