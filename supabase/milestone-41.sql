-- Milestone 41 — correct two wildly wrong currency rates (SOS, LBP).
-- (M41) 2026-12-06. Ran live 2026-12-06 08:01 WAT, before M40
-- (2026-12-06 ~08:50 WAT) — the run order in the old header below
-- ("M40 not yet pushed or run") is stale; both are live now.
-- M41 touches a different table (currency_rates) and does not
-- depend on M40, so the order was safe. Run history: M41, then M40.
-- Run ONCE. Idempotent: plain UPDATEs — a second run changes nothing.
--
-- WHAT WAS WRONG
--   The Nov 2026 seed (M25 §2) set SOS (Somali shilling) to ₦0.03 and
--   LBP (Lebanese pound) to ₦0.02 per unit. Both are wrong against the
--   live market, checked 2026-12-06 ~07:55 WAT (06:55 UTC):
--     SOS: live 1 USD = ~571 SOS (XE 571.475, Finnhub 571.5,
--       exchange-rates.org 570.08, thecurrencycalculator 571.03,
--       Central Bank of Somalia official ~571). With the app's USD
--       anchor of ₦1,450, 1 SOS = 1450 / 571 = ₦2.54. The old ₦0.03
--       was ~85x too low. A 10,000 SOS item paid a 5,000 SOS flat
--       service fee (50% of the price) and ₦1,500 same-state shipping
--       converted to 50,000 SOS.
--     LBP: live 1 USD = ~89,500 LBP (Finnhub 89,550, lirarate market
--       89,500, XE ~89,325–89,697, valuta 89,324.77, Banque du Liban
--       89,500). 1 LBP = 1450 / 89500 = ₦0.016. The old ₦0.02 was
--       ~23% too high (it implied 1 USD = 72,500 LBP).
--   The M1 fix (2026-12-06) made the app match the DB, so checkout is
--   no longer refused — but the prices themselves were wrong. This
--   milestone corrects the DB values. The matching app-side edits in
--   src/lib/data.js (SOS 0.03 → 2.54, LBP 0.02 → 0.016) must land in
--   the SAME push, or the M38 order-insert trigger will refuse orders
--   again (it enforces the DB values; JS and DB must agree exactly).
--   The matching data.js edits (SOS 0.03 → 2.54, LBP 0.02 → 0.016)
--   are applied in the local src/lib/data.js and land in the SAME
--   push as this file. The M1 push of data.js has already landed.
--
-- VERIFICATION (run after M41, read-only):
--   V1  select currency, symbol, ngn_per_unit
--       from public.currency_rates where currency in ('SOS','LBP');
--       Expect: SOS 2.54, LBP 0.016.
--   V2  select * from public.pm_fee_breakdown(10000, 'held', 'SOS');
--       Expect: service 500, secure 189.
--       (Old rate gave service 5000, secure 3483.)
--   V3  select * from public.pm_fee_breakdown(10000, 'held', 'LBP');
--       Expect: service 9375, secure 6400.
--       (Old rate gave service 7500, secure 5150. The LBP fee in LBP
--       terms RISES because each LBP is worth fewer naira than the old
--       rate claimed — the NGN fee is the same ₦150 flat in both cases.
--       That is the correction working, not a mistake.)
--   V4  App check: a 10,000 SOS held listing shows total 10,689 SOS
--       (service 500 + secure 189); shipping same/neighbouring/far =
--       591 / 984 / 1378 SOS.
--
-- ---------------------------------------------------------------------------
-- §1) Correct the two rates. The M25 seed used ON CONFLICT DO NOTHING,
-- so a re-run of M25 would never overwrite a team correction — and
-- these UPDATEs only touch the two rows, nothing else.
-- ---------------------------------------------------------------------------
update public.currency_rates
  set ngn_per_unit = 2.54, updated_at = now()
  where currency = 'SOS';

update public.currency_rates
  set ngn_per_unit = 0.016, updated_at = now()
  where currency = 'LBP';
