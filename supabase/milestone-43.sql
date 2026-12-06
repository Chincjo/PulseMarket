-- ===========================================================================
-- Milestone 43 — $2 foreign flat service fee (Richard, 2026-12-06).
--
--   The foreign flat service fee goes from $1 to $2. $2 is the
--   reasonable amount buyers will pay: on a $3 item the buyer
--   pays $3 + $2 service + $1 secure = $6, so the fees equal the
--   item — that is the limit. $3 would make the fees cost more
--   than the item on the cheapest listings, and buyers would walk
--   away. (eBay takes about 13% and Etsy about 6.5% plus payment
--   fees, so PulseMarket at 5% is already cheap — the flat only
--   matters on cheap items.)
--
--   The secure fee stays $1 flat + 1.5% — it pays the card/bank
--   company, it is not profit, so it is not the fee to raise.
--   NGN stays ₦150 flat (above the new minimum, unchanged).
--   The seller still keeps the full item price; both fees are
--   paid by the buyer on top. For USD the cap is $2, so with a
--   $2 flat every dollar item pays exactly $2 service fee.
--
--   §1 — pm_fee_breakdown (M42 §5, carried forward): the flat
--     minimum 1 -> 2. pm_validate_order_insert (M42 §6) is NOT
--     redefined here — it calls pm_fee_breakdown, so the new
--     flat flows through its fee-mismatch check automatically.
--     The grace waiver in it is untouched (a waived fee is
--     still $0).
--
-- HOW TO RUN (Richard approves first, in chat):
--   1) Push the app code first (code first is the rule).
--   2) Run this file ONCE in the Supabase SQL Editor, top to
--      bottom, AFTER milestone-42.sql is live (M42 went live
--      2026-12-06 ~09:45 WAT). It only replaces
--      pm_fee_breakdown, which already exists. NEVER re-run
--      M31–M42, and NEVER re-run milestone-7.sql or
--      milestone-10.sql … milestone-17.sql after later
--      milestones are live. NEVER re-run milestone-33.sql after
--      milestone-34.sql or milestone-36.sql have run (it would
--      downgrade pm_validate_ledger_insert). This file itself is
--      idempotent (create or replace — a re-run installs the
--      same body again), so a re-run is safe, but run it once
--      and check the verification steps.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   V1 is plain SELECTs — no signed-in user needed, run them
--   right after the run. The grace checks (M42 V3–V9) still
--   need the two-account test and stay DEFERRED.
--   V1  $2 flat (read-only):
--         select * from public.pm_fee_breakdown(3, 'held', 'USD');
--         expect service 2, secure 1 (was 1, 1).
--         select * from public.pm_fee_breakdown(9, 'held', 'USD');
--         expect service 2, secure 1.
--         select * from public.pm_fee_breakdown(100, 'held', 'USD');
--         expect service 2, secure 3 (unchanged — cap is 2).
--         select * from public.pm_fee_breakdown(5000, 'held', 'NGN');
--         expect service 250, secure 175 (unchanged).
--         select * from public.pm_fee_breakdown(3, 'held', 'GBP');
--         expect service 2, secure 1.
--         select * from public.pm_fee_breakdown(3, 'held', 'EUR');
--         expect service 2, secure 1.
-- ===========================================================================
-- ===========================================================================
-- §1) M42 §5 — pm_fee_breakdown(), carried forward from
--   supabase/milestone-42.sql §5 (the latest definition)
--   with ONE change, marked (M43) and verified by diff:
--   the flat fee minimum is 2, not 1.
-- ===========================================================================
create or replace function public.pm_fee_breakdown(
  p_price integer, p_method text, p_currency text
)
returns table (service_fee integer, secure_fee integer)
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_rate numeric;
  v_flat integer;
  v_threshold integer;
  v_cap integer;
  v_secure_flat integer;
  v_service integer;
  v_secure integer;
begin
  if coalesce(p_method, '') = 'cash' or coalesce(p_price, 0) = 0 then
    return query select 0, 0;
    return;
  end if;
  v_rate := public.pm_currency_rate(p_currency);
  -- (M43) The flat fee minimum is 2, not 1 (Richard,
  -- 2026-12-06): $2 is the reasonable amount buyers will
  -- pay. NGN is unchanged — its ₦150 flat is above the
  -- minimum. Threshold, cap and the secure flat stay
  -- max(1, ...). fees.js changes in the same way, so the
  -- two sides still agree exactly.
  v_flat := greatest(2, round(150 / v_rate)::integer);
  v_threshold := greatest(1, round(5000 / v_rate)::integer);
  v_cap := greatest(1, ceil(2000 / v_rate)::integer);
  v_secure_flat := greatest(1, round(100 / v_rate)::integer);
  if p_price < v_threshold then
    v_service := v_flat;
  else
    -- (M42) The percent branch never drops below the flat fee:
    -- $3–$9 foreign items paid a $0 service fee before this
    -- (round(price × 0.05) is 0 there) while the label promised
    -- 5%. NGN is unchanged: above its ₦5,000 threshold 5% is
    -- always ≥ ₦250, above the ₦150 flat. fees.js changes in the
    -- same way, so the two sides still agree exactly.
    v_service := greatest(v_flat, least(round(p_price * 0.05)::integer, v_cap));
  end if;
  v_secure := round(p_price * 0.015)::integer + v_secure_flat;
  return query select v_service, v_secure;
end;
$$;

revoke execute on function public.pm_fee_breakdown(integer, text, text) from public;
grant execute on function public.pm_fee_breakdown(integer, text, text) to authenticated;

-- End of milestone-43.sql. Verify with V1 in the header
-- right after the run (plain SELECTs, no user needed).
-- Then record the run (date + who ran it) in the
-- milestone log as usual.
