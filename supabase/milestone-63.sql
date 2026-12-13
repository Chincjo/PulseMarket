-- =====================================================================
-- Milestone 63 — Audit run-2 High 1 fix.
-- DO NOT RUN until Richard approves. Run ONCE. Idempotent.
-- NEVER re-run M31-M62 after this.
--
-- Finding: orders.release-legs-ignore-return-rejected-window
-- The ledger gate / release_order / auto_release used delivered_at
-- only, so after a return was rejected (which restarts the buyer's
-- 48h window, M57/M58) the seller could direct-insert release legs,
-- call release_order, or trigger auto-release inside the restarted
-- window and take the money before the buyer could dispute.
--
-- Fix (smallest complete): one guard trigger on wallet_ledger, the
-- single choke point every release path must write through (direct
-- insert, release_order RPC, auto_release_overdue_orders cron/app
-- sweep). No carried function bodies, so nothing can be downgraded.
-- A 'release' leg is refused while now() is inside 48h of the LATER
-- of delivered_at and return_rejected_at, unless the caller is the
-- buyer (explicit confirm — always allowed) or the PulseMarket
-- team (dispute resolution — always allowed).
-- partial_release / refund legs are untouched (paid during disputes
-- by design). After the window, every path works exactly as before.
--
-- Verify after running:
--   select proname from pg_proc where proname='pm_guard_release_window';
--   select tgname from pg_trigger where tgname='pm_guard_release_window_trg';
-- =====================================================================

create or replace function public.pm_guard_release_window()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_window_start timestamptz;
begin
  if NEW.kind <> 'release' or NEW.order_id is null then
    return NEW;
  end if;

  select * into v_order from public.orders where id = NEW.order_id;
  if not found then
    return NEW; -- the existing ledger validator refuses orphan legs
  end if;

  -- Buyer confirming receipt and team resolving a dispute are
  -- always allowed, even inside the window.
  if auth.uid() = v_order.buyer_id or public.pm_is_owner() then
    return NEW;
  end if;

  -- Everyone else (seller direct insert, seller release_order call,
  -- auto-release cron with no auth, app sweep under any other
  -- session) waits 48h from the later of delivery / rejected return.
  v_window_start := greatest(
    coalesce(v_order.delivered_at, v_order.return_rejected_at),
    coalesce(v_order.return_rejected_at, v_order.delivered_at)
  );
  if v_window_start is not null
     and v_window_start > now() - interval '48 hours' then
    raise exception 'The buyer still has their 48 hours to check the item.';
  end if;

  return NEW;
end;
$$;

drop trigger if exists pm_guard_release_window_trg on public.wallet_ledger;
create trigger pm_guard_release_window_trg
  before insert on public.wallet_ledger
  for each row execute function public.pm_guard_release_window();

-- End of milestone-63.sql
