-- ===========================================================================
-- PulseMarket — Milestone 55 (morning deep check, Fri 2026-12-11)
-- STATUS: UNRUN. Run ONCE in the Supabase SQL Editor, top to bottom,
-- AFTER M49, M50, M51, M52, M53 and M54 have all run in that order.
-- NEVER re-run M31–M54 after this runs — the carried functions below
-- would be downgraded. Idempotent: CREATE OR REPLACE, DROP TRIGGER IF
-- EXISTS, DROP POLICY IF EXISTS, and guarded DO blocks, so a re-run
-- is harmless (but do not re-run it on purpose).
--
-- What this milestone fixes (all found by the 2026-12-11 morning
-- deep check):
--   §0  pm_claim_words (NEW helper): word-skeleton claim test — the
--       claim words in order, at most 2 other words between any two.
--       Replaces substring tests in §1: 'Money is now held',
--       'Money has been held', 'Money-held' and "Money's held" are
--       refused, and a verbatim copy of the team's own buyer body
--       ('the money is now held') is refused too. I/l/1 confusables
--       fold to 'l' inside the skeleton only — the H3 markPaid
--       exact-template check still runs on v_body_test directly.
--   §1  insert_notification (from M54 §1):
--     H1 — claim tests are word skeletons now (see §0): title
--         'money held' / 'payment confirmed', body 'money is held'
--         (with the H3 markPaid exemption untouched), 'delivered' /
--         'delivery confirmed' / 'confirmed delivery', 'order
--         cancelled', 'payment confirmed', 'released', 'cancelled'.
--     H2 — a strip-to-EMPTY pass runs first for combining marks
--         U+0300–U+036F, U+034F, variation selectors U+FE00–
--         U+FE0F and every invisible zero-width character (ZWSP /
--         ZWNJ / ZWJ, bidi controls, BOM, word joiner, soft hyphen,
--         tags U+E0000–U+E007F and the rest); only visible
--         space-like characters strip to a space. The fold gains
--         the mathematical alphanumeric symbols U+1D400–U+1D7FF,
--         dotless ı U+0131 → i and long-s ſ U+017F → s (generated
--         from ranges in the build script), with a trailing
--         lower() — Postgres lower() does not map math bold
--         capitals, so the fold alone would leave an uppercase
--         'M' the skeleton misses.
--   §2  pm_validate_ledger_insert (from M54 §2): carried verbatim.
--   §3  pm_grace_period_set_window (from M54 §3): carried verbatim.
--   §4  DROP POLICY "Students replace their own ID photos"
--       (verbatim, from M54 §4).
--   §5  pm_rate_limit_security_log (from M54 §5): L1 — the
--       'wrong_code' / 'handoff_locked' RPC exemption is capped
--       per caller per minute (60); past that the normal 20/minute
--       bucket refuses. A buyer on N meetup orders can no longer
--       write ~6N exempt rows.
--   §6  pm_validate_order_update (from M54 §6): M2 — the team
--       re-price step: set_confirmed_shipping_fee sets the
--       transaction-local 'pulsemarket.shipping_fee_rpc' flag and
--       changes ONLY shipping_fee + total (total = old total - old
--       fee + new fee); any other §1 field change still refuses.
--   §7  M52 §7 return_shipping CHECK guards (verbatim, from M54 §7).
--   §8  pm_validate_return_shipping_update (from M54 §8): verbatim.
--   §9a pm_validate_listing_values (from M54 §9a): L3 — listing
--       photos must live under listing-photos/<seller-id>/ and
--       name an object that actually exists in the bucket.
--   §9b pm_validate_message_insert (from M54 §9b): verbatim.
--   §10 pm_validate_dispute_insert (from M54 §10): verbatim.
--   §11 REVOKE pm_evidence_object_readable (verbatim, from M54 §11).
--   §12 Revoke EXECUTE on all `returns trigger` SECURITY DEFINER
--       functions from public (verbatim, from M54 §12; runs LAST so
--       the loop also covers the NEW §16 function).
--   §13 pm_validate_listing_update (from M54 §13) + bump_listing_view
--       (from M54 §13): carried verbatim.
--   §14 storage.objects BEFORE DELETE trigger (from M54 §14): L2 —
--       the guard now also covers the 'verification-ids' bucket
--       (id_front_url / id_back_url / face_photo_url /
--       gov_id_front_url) and the 'listing-photos' bucket
--       (listings.photos). Orphan cleanup still works (failed
--       upload / failed row save, before any row references the
--       file); deleteListing never removes photo files.
--   §15 pickup_tickets server date check (from M54 §15a/§15b):
--       carried verbatim.
--   §16 pm_refuse_forged_notify_markers (NEW trigger, M1): only the
--       team may insert a '*_notified' security_log marker — any
--       order participant could plant one and make the team skip
--       the genuine notice (hasConfirmNotice / hasReleaseNotice /
--       dispute read). Genuine markers are team-written or
--       best-effort try/catch, so a refused marker only risks a
--       duplicate notice.
--   §17 set_confirmed_shipping_fee (NEW RPC, M2): team-only; sets
--       the confirmed shipping fee + re-priced total on a
--       'reserved'/'paid' shipping order and returns the new total.
--       The Admin page notifies the buyer to top up after it.
--   §18 security_log whitelist widening (NEW DO block, M1): carries
--       the M51 §3 list and adds 'confirm_notified',
--       'paid_notified', 'delivery_notified' (the M36 live
--       whitelist listed NO marker action, so every marker insert
--       failed the CHECK and was silently swallowed — the dedup
--       reads never saw a marker) plus 'shipping_fee_set' for §17.
--       The §16 trigger is what stops a participant forging a
--       marker — widening alone would have opened that forgery.
--
--   App fixes in this milestone (not in this file):
--     M1 — OrderDetail released notice uses item + shipping - advance
--         - partial (the total also holds the fees, which stay with
--         PulseMarket); a failed partial read says the amount could
--         not be checked instead of falling back to the full total.
--     M2 — Checkout wording no longer promises a fee "to add after";
--         Admin gains a "Confirm the shipping fee" step (lib
--         setConfirmedShippingFee) that calls the §17 RPC and tells
--         the buyer to top up the difference.
--     M3 — Tracking buyer-fault confirm + explainer now match lib
--         resolveReturn: the partial release only reduces the refund
--         once it and the shipping advance together are more than
--         the shipping fee.
--     M4 — OrderDetail "Release to seller" asks first, naming the
--         order and the amount the seller will receive.
--     S4 — computeReturnSplit allows discount == cost (net-0 return,
--         two ₦0 shares); only a discount ABOVE the cost is refused.
--     L1 — Handoff timeout branch accepts "Network timed out" too.
--     L2 — Handoff money-in check counts 'held' only, like lib.
--     L3 — Bargain notification says "proposed", not "completed".
--     L4 — Home says money releases after the buyer confirms
--         delivery, not "after approval".
--     L5 — OrderDetail "Report a problem" hides while a return is
--         open (filing then refuses).
--     L6 — Tracking meetup orders explain returns go through the
--         seller / report link (openReturn refuses meetup orders).
--     L7 — Tracking progress bar shows "On its way" on a shipped
--         order with no checkpoints yet.
--     L8 — Admin "Already sent" partial total is re-read after a
--         send instead of added optimistically.
--
--   Checked and NOT changed (verified in code this morning):
--     - SQL sweep S5 (total 0 at insert): not reproducible — the
--       insert trigger requires total = item + service + secure +
--       shipping with item >= listing price >= 1; updates freeze
--       the total. No change.
--     - SQL sweep S6 (markPaid stamps 'paid' on a delivered order):
--       not reproducible — the app requires status 'reserved' and
--       the update trigger refuses delivered → paid. No change.
--     - SQL sweep S10 (listing DELETE trigger function not revoked):
--       already handled — the M54 §12 pg_proc loop revokes every
--       trigger SECURITY DEFINER function from public, including
--       pm_validate_listing_delete. No change.
--     - SQL sweep S1 premise (shipping_fee not in the §1 list):
--       wrong — §1 DOES list shipping_fee (M54 §6 line ~1750), so
--       the team could not change it by direct UPDATE either; the
--       RPC + flag fix in §6/§17 is still the right fix.
--     - SQL sweep S4 (return-shipping CHECK breaks free returns):
--       the database side was already fixed by M54 §7/§8 — the
--       live block was the app's computeReturnSplit refusing
--       discount >= cost. Fixed in the app (S4 above), no SQL.
--
--   NOT fixed (deliberate, recorded): media attestation for
--   evidence (a fake video file with a video/mp4 Content-Type still
--   earns verified=true — needs a queued Edge Function measuring
--   real duration/codec; already an open decision); server-side
--   delivery-PIN check on shipped→delivered (PIN is app-only;
--   needs the open PIN decision — buyer-only PIN table or server
--   right/wrong check — do NOT build a PIN table).
-- ===========================================================================

-- ===========================================================================
-- §0) pm_claim_words() (NEW, M55 H1) — word-skeleton claim test.
-- ===========================================================================
-- ===========================================================================
-- §0) pm_claim_words() (NEW, M55 H1) — word-skeleton claim test for
-- insert_notification() §1. Substring tests ('money is held') miss
-- inserted words ('Money is now held', 'Money has been held'),
-- inserted punctuation ('Money-held', "Money's held") — and the
-- team's own buyer body ('the money is now held') contains no
-- 'money is held' substring at all, so a verbatim copy of it sailed
-- through. This tests the claim WORDS in order, with at most 2
-- other words between any two: 'money is now held' and 'money has
-- been held' are caught, 'money is held' too. Every occurrence of
-- the first claim word is tried as the start, so 'money x x x
-- money held' still matches at the second 'money'. Inside each
-- word the I/l/1 confusables fold to 'l' ('canceIled', 'cance11ed'
-- read as 'cancelled') — and the claim words are folded the same
-- way, so the comparison is fold-to-fold. That fold lives ONLY
-- here: the H3 markPaid exact-template check compares v_body_test
-- directly, and folding 'i' there would corrupt its templates and
-- the amount token ('₦1,750' must keep its '1').
-- ===========================================================================
create or replace function public.pm_claim_words(p_text text, p_claim text[])
returns boolean
language plpgsql
immutable
as $$
declare
  v_words text[];
  v_claim text[];
  v_i integer;
  v_j integer;
  v_k integer;
  v_pos integer;
begin
  select array_agg(translate(w[1], 'i1', 'll')) into v_words
    from regexp_matches(p_text, '[a-z0-9]+', 'g') as t(w);
  select array_agg(translate(c, 'i1', 'll')) into v_claim
    from unnest(p_claim) as c;
  if v_words is null or v_claim is null or array_length(v_claim, 1) = 0 then
    return false;
  end if;
  for v_i in 1..array_length(v_words, 1) loop
    if v_words[v_i] <> v_claim[1] then continue; end if;
    v_pos := v_i;
    v_j := 2;
    while v_j <= array_length(v_claim, 1) loop
      v_k := v_pos + 1;
      while v_k <= array_length(v_words, 1)
        and v_k <= v_pos + 3
        and v_words[v_k] <> v_claim[v_j] loop
        v_k := v_k + 1;
      end loop;
      if v_k > array_length(v_words, 1) or v_k > v_pos + 3
        or v_words[v_k] <> v_claim[v_j] then
        exit;
      end if;
      v_pos := v_k;
      v_j := v_j + 1;
    end loop;
    if v_j > array_length(v_claim, 1) then
      return true;
    end if;
  end loop;
  return false;
end;
$$;


-- ===========================================================================
-- §1) M54 §1 — insert_notification(), carried forward from
--   supabase/milestone-54.sql §1 (the latest definition) with ONLY
--   the (M55) changes — see the (M55) marks inside.
-- ===========================================================================
create or replace function public.insert_notification(
  p_user_id uuid,
  p_kind text,
  p_title text,
  p_body text default null,
  p_link text default null,
  p_order_id uuid default null,
  p_conversation_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_allowed boolean := false;
  v_kind_on boolean;
  v_link_order_id uuid;
  v_release_order_id uuid;
  -- (M47) v_link_uuid is the uuid parsed out of p_link for the
  -- binding section; v_via_team is set once, after the dispute
  -- gate, from pm_is_owner().
  v_link_uuid uuid;
  v_via_team boolean;
  v_party_order_id uuid; -- (M47) order the dispute/release party check tests
  -- (M53) H2 / (M54): normalised title/body, computed once after
  -- the length checks and used by EVERY claim test below. _test is
  -- lowercased with Cyrillic/Greek lookalikes folded to Latin;
  -- _store keeps the caller's case but strips the same invisible
  -- characters and collapses whitespace. (M54) (f): the row stores
  -- the RAW caller text (btrim(p_title) / btrim(p_body)) — the
  -- _store versions are test-only copies, so a refused forgery
  -- never lands and an honest notice keeps the sender's words.
  -- v_gate_code is the gate order's code, for the M4 template test.
  -- (M55) H1: claim tests use pm_claim_words (§0) — the claim
  -- words in order, at most 2 other words between any two — so
  -- inserted words and punctuation no longer hide a claim. The
  -- H3 markPaid exact-template check still runs on v_body_test
  -- directly (current normalisation), never on the skeleton form.
  v_title_test text;
  v_body_test text;
  v_title_store text;
  v_body_store text;
  v_gate_code text;
begin
  if p_user_id is null then
    raise exception 'notification needs a recipient';
  end if;
  if p_kind not in ('order', 'message', 'checkpoint', 'dispute', 'rating', 'boost', 'release', 'system') then
    raise exception 'unknown notification kind %', p_kind;
  end if;
  if p_title is null or btrim(p_title) = '' then
    raise exception 'notification needs a title';
  end if;
  if char_length(btrim(p_title)) > 200 then
    raise exception 'notification title too long';
  end if;
  if p_body is not null and char_length(p_body) > 500 then
    raise exception 'notification body too long';
  end if;
  if p_link is not null and char_length(p_link) > 500 then
    raise exception 'notification link too long';
  end if;

  -- (M55) (b): strip class and fold, extended. A strip-to-EMPTY
  -- pass runs FIRST for the characters that attach inside a word
  -- — combining marks U+0300–U+036F, U+034F, variation selectors
  -- U+FE00–U+FE0F, and every invisible zero-width character
  -- (ZWSP/ZWNJ/ZWJ, bidi controls, BOM, word joiner, soft hyphen,
  -- tags U+E0000–U+E007F, and the rest) — 'mone<U+0301>y' must
  -- become 'money', not 'mone y'; stripping those to a space would
  -- split the word and no test would match (the scratch test
  -- caught exactly that for a tag char and a ZWSP inside 'Money').
  -- Only VISIBLE space-like characters go to a space (NBSP,
  -- figure space, narrow NBSP, Hangul filler, braille blank):
  -- a reader sees a gap there, so the filter must see a word
  -- break too. The fold gains the mathematical alphanumeric
  -- symbols U+1D400–U+1D7FF (bold / italic / script / fraktur /
  -- double-struck / sans / monospace letters and digits, plus the
  -- letter-like symbols), dotless ı U+0131 → i and long-s ſ
  -- U+017F → s — generated from ranges in build-milestone-55.py
  -- (Postgres E'' strings need \U0001D400 8-digit escapes for
  -- astral characters). A trailing lower() follows the math fold:
  -- Postgres lower() does NOT map mathematical bold capitals
  -- (𝐌 stays 𝐌), so the fold would leave an uppercase 'M' and
  -- the lowercase-only skeleton would miss 'Money' — the scratch
  -- test caught it. The collapse class keeps the doubled
  -- backslash (E'[\\s...]'): in an E'' string a lone \s
  -- collapses to the letter 's' (caught by the M54 scratch
  -- test). The strip class has no \s, only \u escapes, so a single
  -- backslash is right there.
  v_title_store := regexp_replace(
    regexp_replace(
      regexp_replace(btrim(coalesce(p_title, '')), E'[\u0300-\u036F\u034F\uFE00-\uFE0F\u200B-\u200F\u202A-\u202E\uFEFF\u2060\u00AD\u180E\u061C\u2061-\u2064\uFFF9-\uFFFB\U000E0000-\U000E007F]', '', 'g'),
      E'[\u00A0\u2007\u202F\u3164\u2800]', ' ', 'g'),
    E'[\\s\u2007\u202F\u3164\u2800]+', ' ', 'g');
  v_body_store := regexp_replace(
    regexp_replace(
      regexp_replace(btrim(coalesce(p_body, '')), E'[\u0300-\u036F\u034F\uFE00-\uFE0F\u200B-\u200F\u202A-\u202E\uFEFF\u2060\u00AD\u180E\u061C\u2061-\u2064\uFFF9-\uFFFB\U000E0000-\U000E007F]', '', 'g'),
      E'[\u00A0\u2007\u202F\u3164\u2800]', ' ', 'g'),
    E'[\\s\u2007\u202F\u3164\u2800]+', ' ', 'g');
  v_title_test := translate(lower(v_title_store), E'\u0430\u0435\u043e\u0440\u0441\u0445\u0443\u0456\u0458\u0455\u0410\u0415\u041e\u0420\u0421\u0425\u0423\u0406\u0408\u0405\u03bf\u03b1\u03b5\u03c1\u039f\u0391\u0395\u03a1\u043d\u0442\u043f\u043a\u0432\u0433\u043c\u04bb\u04cf\u03b9\u03f2\u03b7\u03c4\u03bd\u03ba\u03bc\u03c7\uff21\uff22\uff23\uff24\uff25\uff26\uff27\uff28\uff29\uff2a\uff2b\uff2c\uff2d\uff2e\uff2f\uff30\uff31\uff32\uff33\uff34\uff35\uff36\uff37\uff38\uff39\uff3a\uff41\uff42\uff43\uff44\uff45\uff46\uff47\uff48\uff49\uff4a\uff4b\uff4c\uff4d\uff4e\uff4f\uff50\uff51\uff52\uff53\uff54\uff55\uff56\uff57\uff58\uff59\uff5a', 'aeopcxyijsAEOPCXYIJSoaepOAEPhmnkbrmhlicntvkuxABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz');
  v_body_test := translate(lower(v_body_store), E'\u0430\u0435\u043e\u0440\u0441\u0445\u0443\u0456\u0458\u0455\u0410\u0415\u041e\u0420\u0421\u0425\u0423\u0406\u0408\u0405\u03bf\u03b1\u03b5\u03c1\u039f\u0391\u0395\u03a1\u043d\u0442\u043f\u043a\u0432\u0433\u043c\u04bb\u04cf\u03b9\u03f2\u03b7\u03c4\u03bd\u03ba\u03bc\u03c7\uff21\uff22\uff23\uff24\uff25\uff26\uff27\uff28\uff29\uff2a\uff2b\uff2c\uff2d\uff2e\uff2f\uff30\uff31\uff32\uff33\uff34\uff35\uff36\uff37\uff38\uff39\uff3a\uff41\uff42\uff43\uff44\uff45\uff46\uff47\uff48\uff49\uff4a\uff4b\uff4c\uff4d\uff4e\uff4f\uff50\uff51\uff52\uff53\uff54\uff55\uff56\uff57\uff58\uff59\uff5a', 'aeopcxyijsAEOPCXYIJSoaepOAEPhmnkbrmhlicntvkuxABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz');
  v_title_test := lower(translate(v_title_test, E'\U0001D400\U0001D401\U0001D402\U0001D403\U0001D404\U0001D405\U0001D406\U0001D407\U0001D408\U0001D409\U0001D40A\U0001D40B\U0001D40C\U0001D40D\U0001D40E\U0001D40F\U0001D410\U0001D411\U0001D412\U0001D413\U0001D414\U0001D415\U0001D416\U0001D417\U0001D418\U0001D419\U0001D41A\U0001D41B\U0001D41C\U0001D41D\U0001D41E\U0001D41F\U0001D420\U0001D421\U0001D422\U0001D423\U0001D424\U0001D425\U0001D426\U0001D427\U0001D428\U0001D429\U0001D42A\U0001D42B\U0001D42C\U0001D42D\U0001D42E\U0001D42F\U0001D430\U0001D431\U0001D432\U0001D433\U0001D434\U0001D435\U0001D436\U0001D437\U0001D438\U0001D439\U0001D43A\U0001D43B\U0001D43C\U0001D43D\U0001D43E\U0001D43F\U0001D440\U0001D441\U0001D442\U0001D443\U0001D444\U0001D445\U0001D446\U0001D447\U0001D448\U0001D449\U0001D44A\U0001D44B\U0001D44C\U0001D44D\U0001D44E\U0001D44F\U0001D450\U0001D451\U0001D452\U0001D453\U0001D454\U0001D455\U0001D456\U0001D457\U0001D458\U0001D459\U0001D45A\U0001D45B\U0001D45C\U0001D45D\U0001D45E\U0001D45F\U0001D460\U0001D461\U0001D462\U0001D463\U0001D464\U0001D465\U0001D466\U0001D467\U0001D468\U0001D469\U0001D46A\U0001D46B\U0001D46C\U0001D46D\U0001D46E\U0001D46F\U0001D470\U0001D471\U0001D472\U0001D473\U0001D474\U0001D475\U0001D476\U0001D477\U0001D478\U0001D479\U0001D47A\U0001D47B\U0001D47C\U0001D47D\U0001D47E\U0001D47F\U0001D480\U0001D481\U0001D482\U0001D483\U0001D484\U0001D485\U0001D486\U0001D487\U0001D488\U0001D489\U0001D48A\U0001D48B\U0001D48C\U0001D48D\U0001D48E\U0001D48F\U0001D490\U0001D491\U0001D492\U0001D493\U0001D494\U0001D495\U0001D496\U0001D497\U0001D498\U0001D499\U0001D49A\U0001D49B\U0001D49E\U0001D49F\U0001D4A0\U0001D4A1\U0001D4A2\U0001D4A3\U0001D4A4\U0001D4A5\U0001D4A6\U0001D4A7\U0001D4A8\U0001D4A9\U0001D4AA\U0001D4AB\U0001D4AC\U0001D4AD\U0001D4AE\U0001D4AF\U0001D4B0\U0001D4B1\U0001D4B2\U0001D4B3\U0001D4B4\U0001D4B5\U0001D4B6\U0001D4B7\U0001D4B8\U0001D4B9\U0001D4BA\U0001D4BB\U0001D4BC\U0001D4BD\U0001D4BE\U0001D4BF\U0001D4C0\U0001D4C1\U0001D4C2\U0001D4C3\U0001D4C4\U0001D4C5\U0001D4C6\U0001D4C7\U0001D4C8\U0001D4C9\U0001D4CA\U0001D4CB\U0001D4CC\U0001D4CD\U0001D4CE\U0001D4CF\U0001D4D0\U0001D504\U0001D505\U0001D506\U0001D507\U0001D508\U0001D509\U0001D50A\U0001D50B\U0001D50C\U0001D50D\U0001D50E\U0001D50F\U0001D510\U0001D511\U0001D512\U0001D513\U0001D514\U0001D515\U0001D516\U0001D517\U0001D518\U0001D519\U0001D51A\U0001D51B\U0001D51C\U0001D51D\U0001D51E\U0001D51F\U0001D520\U0001D521\U0001D522\U0001D523\U0001D524\U0001D525\U0001D526\U0001D527\U0001D528\U0001D529\U0001D52A\U0001D52B\U0001D52C\U0001D52D\U0001D52E\U0001D52F\U0001D530\U0001D531\U0001D532\U0001D533\U0001D534\U0001D535\U0001D536\U0001D537\U0001D538\U0001D539\U0001D53A\U0001D53B\U0001D53C\U0001D53D\U0001D53E\U0001D53F\U0001D540\U0001D541\U0001D542\U0001D543\U0001D544\U0001D545\U0001D546\U0001D547\U0001D548\U0001D549\U0001D54A\U0001D54B\U0001D54C\U0001D54D\U0001D54E\U0001D54F\U0001D550\U0001D551\U0001D552\U0001D553\U0001D554\U0001D555\U0001D556\U0001D557\U0001D558\U0001D559\U0001D55A\U0001D55B\U0001D55C\U0001D55D\U0001D55E\U0001D55F\U0001D560\U0001D561\U0001D562\U0001D563\U0001D564\U0001D565\U0001D566\U0001D567\U0001D568\U0001D569\U0001D56A\U0001D56B\U0001D5A0\U0001D5A1\U0001D5A2\U0001D5A3\U0001D5A4\U0001D5A5\U0001D5A6\U0001D5A7\U0001D5A8\U0001D5A9\U0001D5AA\U0001D5AB\U0001D5AC\U0001D5AD\U0001D5AE\U0001D5AF\U0001D5B0\U0001D5B1\U0001D5B2\U0001D5B3\U0001D5B4\U0001D5B5\U0001D5B6\U0001D5B7\U0001D5B8\U0001D5B9\U0001D5BA\U0001D5BB\U0001D5BC\U0001D5BD\U0001D5BE\U0001D5BF\U0001D5C0\U0001D5C1\U0001D5C2\U0001D5C3\U0001D5C4\U0001D5C5\U0001D5C6\U0001D5C7\U0001D5C8\U0001D5C9\U0001D5CA\U0001D5CB\U0001D5CC\U0001D5CD\U0001D5CE\U0001D5CF\U0001D5D0\U0001D5D1\U0001D5D2\U0001D5D3\U0001D5D4\U0001D5D5\U0001D5D6\U0001D5D7\U0001D5D8\U0001D5D9\U0001D5DA\U0001D5DB\U0001D5DC\U0001D5DD\U0001D5DE\U0001D5DF\U0001D5E0\U0001D5E1\U0001D5E2\U0001D5E3\U0001D5E4\U0001D5E5\U0001D5E6\U0001D5E7\U0001D5E8\U0001D5E9\U0001D5EA\U0001D5EB\U0001D5EC\U0001D5ED\U0001D5EE\U0001D5EF\U0001D5F0\U0001D5F1\U0001D5F2\U0001D5F3\U0001D5F4\U0001D5F5\U0001D5F6\U0001D5F7\U0001D5F8\U0001D5F9\U0001D5FA\U0001D5FB\U0001D5FC\U0001D5FD\U0001D5FE\U0001D5FF\U0001D600\U0001D601\U0001D602\U0001D603\U0001D604\U0001D605\U0001D606\U0001D607\U0001D608\U0001D609\U0001D60A\U0001D60B\U0001D60C\U0001D60D\U0001D60E\U0001D60F\U0001D610\U0001D611\U0001D612\U0001D613\U0001D614\U0001D615\U0001D616\U0001D617\U0001D618\U0001D619\U0001D61A\U0001D61B\U0001D61C\U0001D61D\U0001D61E\U0001D61F\U0001D620\U0001D621\U0001D622\U0001D623\U0001D624\U0001D625\U0001D626\U0001D627\U0001D628\U0001D629\U0001D62A\U0001D62B\U0001D62C\U0001D62D\U0001D62E\U0001D62F\U0001D630\U0001D631\U0001D632\U0001D633\U0001D634\U0001D635\U0001D636\U0001D637\U0001D638\U0001D639\U0001D63A\U0001D63B\U0001D63C\U0001D63D\U0001D63E\U0001D63F\U0001D640\U0001D641\U0001D642\U0001D643\U0001D644\U0001D645\U0001D646\U0001D647\U0001D648\U0001D649\U0001D64A\U0001D64B\U0001D64C\U0001D64D\U0001D64E\U0001D64F\U0001D650\U0001D651\U0001D652\U0001D653\U0001D654\U0001D655\U0001D656\U0001D657\U0001D658\U0001D659\U0001D65A\U0001D65B\U0001D65C\U0001D65D\U0001D65E\U0001D65F\U0001D660\U0001D661\U0001D662\U0001D663\U0001D664\U0001D665\U0001D666\U0001D667\U0001D668\U0001D669\U0001D66A\U0001D66B\U0001D66C\U0001D66D\U0001D66E\U0001D66F\U0001D670\U0001D671\U0001D672\U0001D673\U0001D674\U0001D675\U0001D676\U0001D677\U0001D678\U0001D679\U0001D67A\U0001D67B\U0001D67C\U0001D67D\U0001D67E\U0001D67F\U0001D680\U0001D681\U0001D682\U0001D683\U0001D684\U0001D685\U0001D686\U0001D687\U0001D688\U0001D689\U0001D68A\U0001D68B\U0001D68C\U0001D68D\U0001D68E\U0001D68F\U0001D690\U0001D691\U0001D692\U0001D693\U0001D694\U0001D695\U0001D696\U0001D697\U0001D698\U0001D699\U0001D69A\U0001D69B\U0001D69C\U0001D69D\U0001D69E\U0001D69F\U0001D6A0\U0001D6A1\U0001D6A2\U0001D6A3\U0001D7CE\U0001D7CF\U0001D7D0\U0001D7D1\U0001D7D2\U0001D7D3\U0001D7D4\U0001D7D5\U0001D7D6\U0001D7D7\U0001D7D8\U0001D7D9\U0001D7DA\U0001D7DB\U0001D7DC\U0001D7DD\U0001D7DE\U0001D7DF\U0001D7E0\U0001D7E1\U0001D7E2\U0001D7E3\U0001D7E4\U0001D7E5\U0001D7E6\U0001D7E7\U0001D7E8\U0001D7E9\U0001D7EA\U0001D7EB\U0001D7EC\U0001D7ED\U0001D7EE\U0001D7EF\U0001D7F0\U0001D7F1\U0001D7F2\U0001D7F3\U0001D7F4\U0001D7F5\U0001D7F6\U0001D7F7\U0001D7F8\U0001D7F9\U0001D7FA\U0001D7FB\U0001D7FC\U0001D7FD\U0001D7FE\U0001D7FF\U0001D49C\u0131\u017f\u2102\u210d\u2115\u2119\u211a\u211d\u2124\u212c\u2130\u2131\u210b\u2110\u2112\u2133\u211b\u212f\u210a\u2134\u212d\u210c\u2111\u211c\u2128', 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzBCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz01234567890123456789012345678901234567890123456789AisCHNPQRZBEFHILMRegoCHIRZ'));
  v_body_test := lower(translate(v_body_test, E'\U0001D400\U0001D401\U0001D402\U0001D403\U0001D404\U0001D405\U0001D406\U0001D407\U0001D408\U0001D409\U0001D40A\U0001D40B\U0001D40C\U0001D40D\U0001D40E\U0001D40F\U0001D410\U0001D411\U0001D412\U0001D413\U0001D414\U0001D415\U0001D416\U0001D417\U0001D418\U0001D419\U0001D41A\U0001D41B\U0001D41C\U0001D41D\U0001D41E\U0001D41F\U0001D420\U0001D421\U0001D422\U0001D423\U0001D424\U0001D425\U0001D426\U0001D427\U0001D428\U0001D429\U0001D42A\U0001D42B\U0001D42C\U0001D42D\U0001D42E\U0001D42F\U0001D430\U0001D431\U0001D432\U0001D433\U0001D434\U0001D435\U0001D436\U0001D437\U0001D438\U0001D439\U0001D43A\U0001D43B\U0001D43C\U0001D43D\U0001D43E\U0001D43F\U0001D440\U0001D441\U0001D442\U0001D443\U0001D444\U0001D445\U0001D446\U0001D447\U0001D448\U0001D449\U0001D44A\U0001D44B\U0001D44C\U0001D44D\U0001D44E\U0001D44F\U0001D450\U0001D451\U0001D452\U0001D453\U0001D454\U0001D455\U0001D456\U0001D457\U0001D458\U0001D459\U0001D45A\U0001D45B\U0001D45C\U0001D45D\U0001D45E\U0001D45F\U0001D460\U0001D461\U0001D462\U0001D463\U0001D464\U0001D465\U0001D466\U0001D467\U0001D468\U0001D469\U0001D46A\U0001D46B\U0001D46C\U0001D46D\U0001D46E\U0001D46F\U0001D470\U0001D471\U0001D472\U0001D473\U0001D474\U0001D475\U0001D476\U0001D477\U0001D478\U0001D479\U0001D47A\U0001D47B\U0001D47C\U0001D47D\U0001D47E\U0001D47F\U0001D480\U0001D481\U0001D482\U0001D483\U0001D484\U0001D485\U0001D486\U0001D487\U0001D488\U0001D489\U0001D48A\U0001D48B\U0001D48C\U0001D48D\U0001D48E\U0001D48F\U0001D490\U0001D491\U0001D492\U0001D493\U0001D494\U0001D495\U0001D496\U0001D497\U0001D498\U0001D499\U0001D49A\U0001D49B\U0001D49E\U0001D49F\U0001D4A0\U0001D4A1\U0001D4A2\U0001D4A3\U0001D4A4\U0001D4A5\U0001D4A6\U0001D4A7\U0001D4A8\U0001D4A9\U0001D4AA\U0001D4AB\U0001D4AC\U0001D4AD\U0001D4AE\U0001D4AF\U0001D4B0\U0001D4B1\U0001D4B2\U0001D4B3\U0001D4B4\U0001D4B5\U0001D4B6\U0001D4B7\U0001D4B8\U0001D4B9\U0001D4BA\U0001D4BB\U0001D4BC\U0001D4BD\U0001D4BE\U0001D4BF\U0001D4C0\U0001D4C1\U0001D4C2\U0001D4C3\U0001D4C4\U0001D4C5\U0001D4C6\U0001D4C7\U0001D4C8\U0001D4C9\U0001D4CA\U0001D4CB\U0001D4CC\U0001D4CD\U0001D4CE\U0001D4CF\U0001D4D0\U0001D504\U0001D505\U0001D506\U0001D507\U0001D508\U0001D509\U0001D50A\U0001D50B\U0001D50C\U0001D50D\U0001D50E\U0001D50F\U0001D510\U0001D511\U0001D512\U0001D513\U0001D514\U0001D515\U0001D516\U0001D517\U0001D518\U0001D519\U0001D51A\U0001D51B\U0001D51C\U0001D51D\U0001D51E\U0001D51F\U0001D520\U0001D521\U0001D522\U0001D523\U0001D524\U0001D525\U0001D526\U0001D527\U0001D528\U0001D529\U0001D52A\U0001D52B\U0001D52C\U0001D52D\U0001D52E\U0001D52F\U0001D530\U0001D531\U0001D532\U0001D533\U0001D534\U0001D535\U0001D536\U0001D537\U0001D538\U0001D539\U0001D53A\U0001D53B\U0001D53C\U0001D53D\U0001D53E\U0001D53F\U0001D540\U0001D541\U0001D542\U0001D543\U0001D544\U0001D545\U0001D546\U0001D547\U0001D548\U0001D549\U0001D54A\U0001D54B\U0001D54C\U0001D54D\U0001D54E\U0001D54F\U0001D550\U0001D551\U0001D552\U0001D553\U0001D554\U0001D555\U0001D556\U0001D557\U0001D558\U0001D559\U0001D55A\U0001D55B\U0001D55C\U0001D55D\U0001D55E\U0001D55F\U0001D560\U0001D561\U0001D562\U0001D563\U0001D564\U0001D565\U0001D566\U0001D567\U0001D568\U0001D569\U0001D56A\U0001D56B\U0001D5A0\U0001D5A1\U0001D5A2\U0001D5A3\U0001D5A4\U0001D5A5\U0001D5A6\U0001D5A7\U0001D5A8\U0001D5A9\U0001D5AA\U0001D5AB\U0001D5AC\U0001D5AD\U0001D5AE\U0001D5AF\U0001D5B0\U0001D5B1\U0001D5B2\U0001D5B3\U0001D5B4\U0001D5B5\U0001D5B6\U0001D5B7\U0001D5B8\U0001D5B9\U0001D5BA\U0001D5BB\U0001D5BC\U0001D5BD\U0001D5BE\U0001D5BF\U0001D5C0\U0001D5C1\U0001D5C2\U0001D5C3\U0001D5C4\U0001D5C5\U0001D5C6\U0001D5C7\U0001D5C8\U0001D5C9\U0001D5CA\U0001D5CB\U0001D5CC\U0001D5CD\U0001D5CE\U0001D5CF\U0001D5D0\U0001D5D1\U0001D5D2\U0001D5D3\U0001D5D4\U0001D5D5\U0001D5D6\U0001D5D7\U0001D5D8\U0001D5D9\U0001D5DA\U0001D5DB\U0001D5DC\U0001D5DD\U0001D5DE\U0001D5DF\U0001D5E0\U0001D5E1\U0001D5E2\U0001D5E3\U0001D5E4\U0001D5E5\U0001D5E6\U0001D5E7\U0001D5E8\U0001D5E9\U0001D5EA\U0001D5EB\U0001D5EC\U0001D5ED\U0001D5EE\U0001D5EF\U0001D5F0\U0001D5F1\U0001D5F2\U0001D5F3\U0001D5F4\U0001D5F5\U0001D5F6\U0001D5F7\U0001D5F8\U0001D5F9\U0001D5FA\U0001D5FB\U0001D5FC\U0001D5FD\U0001D5FE\U0001D5FF\U0001D600\U0001D601\U0001D602\U0001D603\U0001D604\U0001D605\U0001D606\U0001D607\U0001D608\U0001D609\U0001D60A\U0001D60B\U0001D60C\U0001D60D\U0001D60E\U0001D60F\U0001D610\U0001D611\U0001D612\U0001D613\U0001D614\U0001D615\U0001D616\U0001D617\U0001D618\U0001D619\U0001D61A\U0001D61B\U0001D61C\U0001D61D\U0001D61E\U0001D61F\U0001D620\U0001D621\U0001D622\U0001D623\U0001D624\U0001D625\U0001D626\U0001D627\U0001D628\U0001D629\U0001D62A\U0001D62B\U0001D62C\U0001D62D\U0001D62E\U0001D62F\U0001D630\U0001D631\U0001D632\U0001D633\U0001D634\U0001D635\U0001D636\U0001D637\U0001D638\U0001D639\U0001D63A\U0001D63B\U0001D63C\U0001D63D\U0001D63E\U0001D63F\U0001D640\U0001D641\U0001D642\U0001D643\U0001D644\U0001D645\U0001D646\U0001D647\U0001D648\U0001D649\U0001D64A\U0001D64B\U0001D64C\U0001D64D\U0001D64E\U0001D64F\U0001D650\U0001D651\U0001D652\U0001D653\U0001D654\U0001D655\U0001D656\U0001D657\U0001D658\U0001D659\U0001D65A\U0001D65B\U0001D65C\U0001D65D\U0001D65E\U0001D65F\U0001D660\U0001D661\U0001D662\U0001D663\U0001D664\U0001D665\U0001D666\U0001D667\U0001D668\U0001D669\U0001D66A\U0001D66B\U0001D66C\U0001D66D\U0001D66E\U0001D66F\U0001D670\U0001D671\U0001D672\U0001D673\U0001D674\U0001D675\U0001D676\U0001D677\U0001D678\U0001D679\U0001D67A\U0001D67B\U0001D67C\U0001D67D\U0001D67E\U0001D67F\U0001D680\U0001D681\U0001D682\U0001D683\U0001D684\U0001D685\U0001D686\U0001D687\U0001D688\U0001D689\U0001D68A\U0001D68B\U0001D68C\U0001D68D\U0001D68E\U0001D68F\U0001D690\U0001D691\U0001D692\U0001D693\U0001D694\U0001D695\U0001D696\U0001D697\U0001D698\U0001D699\U0001D69A\U0001D69B\U0001D69C\U0001D69D\U0001D69E\U0001D69F\U0001D6A0\U0001D6A1\U0001D6A2\U0001D6A3\U0001D7CE\U0001D7CF\U0001D7D0\U0001D7D1\U0001D7D2\U0001D7D3\U0001D7D4\U0001D7D5\U0001D7D6\U0001D7D7\U0001D7D8\U0001D7D9\U0001D7DA\U0001D7DB\U0001D7DC\U0001D7DD\U0001D7DE\U0001D7DF\U0001D7E0\U0001D7E1\U0001D7E2\U0001D7E3\U0001D7E4\U0001D7E5\U0001D7E6\U0001D7E7\U0001D7E8\U0001D7E9\U0001D7EA\U0001D7EB\U0001D7EC\U0001D7ED\U0001D7EE\U0001D7EF\U0001D7F0\U0001D7F1\U0001D7F2\U0001D7F3\U0001D7F4\U0001D7F5\U0001D7F6\U0001D7F7\U0001D7F8\U0001D7F9\U0001D7FA\U0001D7FB\U0001D7FC\U0001D7FD\U0001D7FE\U0001D7FF\U0001D49C\u0131\u017f\u2102\u210d\u2115\u2119\u211a\u211d\u2124\u212c\u2130\u2131\u210b\u2110\u2112\u2133\u211b\u212f\u210a\u2134\u212d\u210c\u2111\u211c\u2128', 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzBCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz01234567890123456789012345678901234567890123456789AisCHNPQRZBEFHILMRegoCHIRZ'));




  -- (M36) Links stay in-app only. The Notifications page
  -- navigates to item.link, so an external URL stored here
  -- would be followed as if PulseMarket sent it. Only real
  -- app routes are allowed, with a strict UUID where the route
  -- takes one (case-insensitive hex, the same shape as the
  -- /order/ check below). The app only ever sends
  -- /order/<uuid>, /chat/<uuid> and /tracking/<uuid>
  -- (src/lib/notifications.js); /wallet, /dispute/<uuid> and
  -- /listing/<uuid> are real routes too, so they are allowed
  -- as well. (M49) /verify is a real route too — the team
  -- sends verification decisions to it (listings.js) — and
  -- /handoff/<uuid> is one as well — handoff-code notices
  -- link it (handoff.js). M49 already allowed both (the old
  -- comment here claiming they were refused until M53 was
  -- stale). (M54) /dashboard is a real route too — the team's
  -- account-paused notice links there (setVerificationFlagged,
  -- listings.js) — and without it that notice was refused.
  -- Anything else —
  -- an external URL, a // host, a made-up path, a malformed
  -- UUID — is refused. With this check in place the release
  -- branch's substring(p_link from 8)::uuid cast can no
  -- longer fail on a bad link, so it needs no wrapping.
  if p_link is not null and btrim(p_link) <> '' then
    if btrim(p_link) ~* '^/(order|chat|tracking|dispute|listing|handoff)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      or btrim(p_link) ~* '^/chat$'
      or btrim(p_link) ~* '^/wallet$'
      or btrim(p_link) ~* '^/verify$'
      or btrim(p_link) ~* '^/dashboard$' then
      null;
    else
      raise exception 'A notification can only link to a page inside this app.';
    end if;
  end if;

  -- (M53) M3: a kind-'order' notice with no order names nothing
  -- verifiable — authorisation could come from a conversation
  -- alone, and the M47 gates below would have nothing to test
  -- against. Every genuine order notice names its order (the
  -- payout notice that had none is kind 'system' now).
  if p_kind = 'order' and p_order_id is null then
    raise exception 'An order notification needs an order.';
  end if;


  -- (M20 M-16) Fake 'system' / 'release' notices: only the team
  -- may send kind 'system'. kind 'release' may be sent by the
  -- team, or by a caller when the order already has a release
  -- leg — the app sends the release notice through notifyUser()
  -- AFTER release_order returns (src/lib/orders.js
  -- finishRelease), so the legs exist by then; auto-release
  -- writes its notices straight to the table and never calls
  -- this function, and release_order itself sends no
  -- notification at all. A matching leg is looked up from
  -- p_order_id first, else from a '/order/<uuid>' link.
  if p_kind = 'system' and not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can send a system notification.';
  end if;
  if p_kind = 'release' and not public.pm_is_owner() then
    -- (M37) Trim the link here too: the gate above checks
    -- btrim(p_link), so a link with a stray space passed the gate
    -- but failed this regex, and a release notice with a padded
    -- link and no p_order_id was refused even though the release
    -- had happened.
    -- (M38) The regex is case-insensitive now, like the gate
    -- above: '/ORDER/<uuid>' passed the gate but the release
    -- branch could not read the order out of it, so a link-only
    -- release notice was refused even though the release had
    -- happened — the same class of bug §3 just fixed, for
    -- uppercase links. The app only ever sends lowercase links,
    -- so only a direct-API caller could hit it.
    -- (M39) The (M38) change dropped the hyphen from the class
    -- ([0-9a-f]{36} instead of [0-9a-f-]{36}), so the regex
    -- matched NO real link — a UUID is 36 characters including
    -- 4 hyphens. Every link-only release notice was refused, the
    -- exact fix §2 claimed to make (M38 was never run, so no
    -- live notice was affected). The hyphen is back; ~* still
    -- covers A–F.
    if p_link is not null and btrim(p_link) ~* '^/order/[0-9a-f-]{36}$' then
      v_link_order_id := substring(btrim(p_link) from 8)::uuid;
    end if;
    -- (Milestone 24) Both legs, not just the held one: a
    -- half-written release (held leg only) is not a completed
    -- release. And when both an order id and a link name an order,
    -- they must agree — silently preferring one used to let a
    -- notice about order A ride on order B's release.
    if p_order_id is not null and v_link_order_id is not null
      and p_order_id <> v_link_order_id then
      raise exception 'A release notification cannot name two different orders.';
    end if;
    v_release_order_id := coalesce(p_order_id, v_link_order_id);
    if v_release_order_id is null
      or not exists (
        select 1 from public.wallet_ledger
        where order_id = v_release_order_id
          and kind = 'release'
          and bucket = 'held'
      ) or not exists (
        select 1 from public.wallet_ledger
        where order_id = v_release_order_id
          and kind = 'release'
          and bucket = 'available'
      ) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
  end if;

  -- (M53) M4: a kind-'release' notice could claim any amount
  -- once a real (even small) release existed — 'Money released:
  -- ₦500,000' on a ₦2,000 release. Non-team release notices are
  -- only the two fixed templates, naming the gate order's code.
  if p_kind = 'release' and not public.pm_is_owner() then
    select lower(code) into v_gate_code
      from public.orders where id = v_release_order_id;
    if v_gate_code is null
      or v_title_test <> 'money released'
      or (v_body_test <> 'the held money for order ' || v_gate_code || ' was released to the seller.'
          and v_body_test <> 'the held money for order ' || v_gate_code || ' is now in your available balance.') then
      raise exception 'A release notification must use the genuine release wording.';
    end if;
  end if;


  -- (Milestone 23) Fake 'dispute' notices: kind 'dispute' used to
  -- need no order state at all — any order/chat participant could
  -- send a 'dispute' notification with arbitrary title/body to the
  -- other party, and the D-2 prefs bypass below meant it landed
  -- even when the recipient turned dispute notices off. A buyer or
  -- seller could send "Your money is frozen" notices that are
  -- indistinguishable from real ones. A non-team caller must now
  -- point at an order with a genuinely open dispute or an open
  -- return. The team stays exempt (refund / resolve notices).
  -- Legit non-team sends, both checked: the buyer's "Return
  -- opened" notice (shipping.js openReturn, sent after the return
  -- opens) and any 'dispute' notice sent with an open dispute on
  -- the order. A notification with no order at all is refused.
  if p_kind = 'dispute' and not public.pm_is_owner() then
    if p_order_id is null
      or not exists (
        select 1 from public.orders o
        where o.id = p_order_id
          and (coalesce(o.return_status, '') = 'opened'
               or exists (
                 select 1 from public.disputes d
                 where d.order_id = o.id
                   and d.status in ('open', 'under_review')
               ))
      ) then
      raise exception 'A dispute notification needs an open dispute or an open return on that order.';
    end if;
  end if;

  -- (M53) M4: during a genuinely open dispute either party could
  -- send kind 'dispute' with ANY title/body — 'Dispute resolved
  -- in your favour — refund sent' — and it bypasses the
  -- recipient's prefs. Non-team dispute notices are only the two
  -- genuine ones: the buyer's 'Return opened' and 'A problem was
  -- reported', both naming the order code.
  -- (M54) (d): the M53 pin was loose — the body only had to name
  -- the order code, so a forged 'Return opened' could carry any
  -- reason and a forged report any category. Both genuine bodies
  -- are exact templates (openReturn in shipping.js, fileDispute
  -- in disputes.js), so the body must EQUAL the template built
  -- from this order's code and a reason / category from the
  -- app's own lists. The team stays exempt (resolve / refund /
  -- return-resolved notices).
  if p_kind = 'dispute' and not public.pm_is_owner() then
    if v_title_test not in ('return opened', 'a problem was reported') then
      raise exception 'A dispute notification must be a genuine report or return notice.';
    end if;
    select lower(code) into v_gate_code
      from public.orders where id = p_order_id;
    if v_gate_code is null then
      raise exception 'A dispute notification must name the order it is about.';
    end if;
    if v_title_test = 'return opened' then
      if not exists (
        select 1 from unnest(array['Wrong item sent', 'Item damaged', 'Item not as described', 'Item looks fake', 'I changed my mind', 'Item arrived too late', 'Other']) as r
        where v_body_test = 'a return was opened for order ' || v_gate_code || ': ' || lower(r) || '.'
      ) then
        raise exception 'A dispute notification must use the genuine return wording.';
      end if;
    else
      if not exists (
        select 1 from unnest(array['Item not as described', 'Item never arrived', 'Item damaged', 'Wrong item', 'Seller unresponsive', 'Payment problem', 'Other']) as c
        where v_body_test = 'the buyer reported a problem with order ' || v_gate_code || ' (' || lower(c) || E') \u2014 the money is frozen while the pulsemarket team reviews it.'
      ) then
        raise exception 'A dispute notification must use the genuine report wording.';
      end if;
    end if;
  end if;


  -- (M47) HIGH 1 — bind the notice to the event it claims.
  -- insert_notification() authorised on participation alone and
  -- never checked the claimed event: a buyer with only a reserved
  -- (unpaid) order could send the seller kind 'order', title
  -- 'Money held', body 'The buyer paid … the money is held until
  -- delivery', and the Notifications page rendered it with no
  -- sender — indistinguishable from the team's confirmReceipt
  -- notice. The gates below verify the claimed state against the
  -- order the caller is party to; the binding section after the
  -- authorisation check requires the gate order and the
  -- authorising order to be the same order.
  v_via_team := public.pm_is_owner();

  -- (M47-a) Payment-held claims are team-only. The genuine
  -- 'Payment confirmed' / 'Money held' notices are sent only by
  -- the team (confirmReceipt, orders.js) after the order is
  -- marked held. A counterparty may still send other kind
  -- 'order' notices ('New order', 'Buyer marked this order as
  -- paid', 'Delivery confirmed', 'Order cancelled', 'Rider
  -- assigned') — those titles never claim the money is held.
  -- (M53) H2: every test here now runs on v_title_test /
  -- v_body_test — lowercased, invisible characters stripped,
  -- Cyrillic/Greek lookalikes folded — so 'Money<U+200B>held',
  -- 'Money<U+00A0>held' and 'M<U+043E>ney held' are refused exactly
  -- like 'Money held'.
  -- (M55) H1: the claim tests below are word skeletons now
  -- (pm_claim_words, §0), not substrings — see the title test.
  -- (M53) H3: the markPaid sentence is no longer removed and
  -- forgotten — a body carrying it must BE the genuine markPaid
  -- notice. The sentence alone proves nothing (a forgery can
  -- quote it verbatim), so the order must actually be 'paid'
  -- (markPaid notifies AFTER the flip) and the body must name
  -- that order's code and total. A reserved (unpaid) order can
  -- no longer wear the team's confirmation sentence.
  -- (M54) (c): the M53 amount test concatenated ALL digits in the
  -- body, so '₦5,425' next to code 'PM-5425' (or a forged
  -- '₦54,250' on a ₦5,425 order) still contained the total as a
  -- substring. The amount is now the token right after the fixed
  -- word 'transferred', digits only, and must EQUAL the total.
  -- The body test stays kind-'order'-only: a kind-'message' body
  -- IS the user's own chat text, which may legitimately contain
  -- the words "money is held" — refusing it would silence a real
  -- chat notice.
  if not v_via_team then
    -- Title claim: any kind (H2 — v_title_test is normalised).
    -- (M55) H1: substring tests miss inserted words ('Money is
    -- now held', 'Money has been held') and punctuation
    -- ('Money-held') — and the team's own buyer body ('the money
    -- is now held') contains no 'money is held' substring at all,
    -- so a verbatim copy of it sailed through. Word-skeleton
    -- tests (pm_claim_words, §0): the claim words in order, with
    -- at most 2 other words between any two.
    if public.pm_claim_words(v_title_test, array['money', 'held']) -- (M55) H1
      or public.pm_claim_words(v_title_test, array['payment', 'confirmed']) then
      raise exception 'Only the PulseMarket team can say the money is held.';
    end if;
    -- Body claim, kind 'order' only.
    if p_kind = 'order' and public.pm_claim_words(v_body_test, array['money', 'held']) then -- (M55) H1
      if v_body_test like '%the pulsemarket team confirms the transfer arrived before the money is held%' then
        if p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id
              and o.status = 'paid'
              and v_body_test like '%' || lower(o.code) || '%'
              and coalesce(regexp_replace(substring(v_body_test from 'transferred [^ ]+'), '[^0-9]', '', 'g'), '') = o.total::text
          ) then
          raise exception 'Only the PulseMarket team can say the money is held.';
        end if;
        -- The sentence is genuine, but the body must not ALSO
        -- claim the money is held anywhere else in the body
        -- ("...the money is held. Good news — the money is held!")
        -- or the sentence becomes a fig leaf for the same forgery.
        if public.pm_claim_words(replace(v_body_test, 'the pulsemarket team confirms the transfer arrived before the money is held', ''), array['money', 'held']) then -- (M55) H1
          raise exception 'Only the PulseMarket team can say the money is held.';
        end if;
      else
        raise exception 'Only the PulseMarket team can say the money is held.';
      end if;
    end if;
  end if;

  -- (M47-b) A delivery update needs a parcel that has shipped.
  -- The genuine sends are addCheckpoint (shipping.js, after the
  -- checkpoint row is inserted) and submitShippingProof's 'Your
  -- parcel shipped' (shipping.js, after the order is marked
  -- shipped — no checkpoint row exists yet, so the shipped
  -- status is the second leg). A 'Delivered' claim needs a
  -- delivered checkpoint row or a delivered order, so a seller
  -- cannot show 'Delivered' on the tracking page while the
  -- parcel is only shipped.
  if p_kind = 'checkpoint' and not v_via_team then
    if p_order_id is null
      or (not exists (
            select 1 from public.orders o
            where o.id = p_order_id
              and o.status in ('shipped', 'delivered', 'released')
          )
          and not exists (
            select 1 from public.shipping_checkpoints c
            where c.order_id = p_order_id
          )) then
      raise exception 'A delivery update needs a parcel that has shipped.';
    end if;
    if (public.pm_claim_words(v_title_test, array['delivered']) -- (M55) H1
        or public.pm_claim_words(v_body_test, array['delivered']))
      and not exists (
        select 1 from public.orders o
        where o.id = p_order_id and o.status = 'delivered'
      )
      and not exists (
        select 1 from public.shipping_checkpoints c
        where c.order_id = p_order_id and c.status = 'delivered'
      ) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
  end if;

  -- (M52) The delivered-claim test for kind 'order' (see M47-b
  -- above): a seller could send title 'Delivery confirmed' to a
  -- buyer while the parcel is only shipped. A claim with no order
  -- id names nothing verifiable, so it is refused outright. An
  -- 'Order cancelled' title is likewise restricted to orders that
  -- ARE cancelled — the genuine sends (cancelOrder) notify after
  -- the flip, so they pass.
  -- (M53) M1: a kind-'order' BODY could claim anything the title
  -- test does not cover — 'Payment confirmed', 'The money has
  -- been released', 'This order has been cancelled' all passed
  -- with an innocuous title. 'payment confirmed' is never a
  -- genuine non-team body (the team's confirm is team-sent, and
  -- the markPaid body says 'confirms the transfer', not
  -- 'payment confirmed'); 'released' / 'cancelled' need the
  -- order to actually be so. The genuine 'Order cancelled' body
  -- ('The buyer cancelled order PM-X — the item is listed
  -- again.') passes because the order IS cancelled by then.
  if p_kind = 'order' and not v_via_team then
    if (public.pm_claim_words(v_title_test, array['delivered']) -- (M55) H1
        or public.pm_claim_words(v_title_test, array['delivery', 'confirmed'])
        or public.pm_claim_words(v_title_test, array['confirmed', 'delivery'])
        or public.pm_claim_words(v_body_test, array['delivered'])
        or public.pm_claim_words(v_body_test, array['delivery', 'confirmed'])
        or public.pm_claim_words(v_body_test, array['confirmed', 'delivery']))
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status in ('delivered', 'released')
        )) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
    if public.pm_claim_words(v_title_test, array['order', 'cancelled']) -- (M55) H1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
    if public.pm_claim_words(v_body_test, array['payment', 'confirmed']) then -- (M55) H1
      raise exception 'Only the PulseMarket team can confirm a payment.';
    end if;
    if public.pm_claim_words(v_body_test, array['released']) -- (M55) H1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if public.pm_claim_words(v_body_test, array['cancelled']) -- (M55) H1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
  end if;

  -- (M53) M2: the delivered / order-cancelled tests were kind
  -- 'order' / 'checkpoint' only — a counterparty could send kind
  -- 'message', 'rating' or 'boost' with title 'Delivery
  -- confirmed' / 'Order cancelled' and it sailed through on
  -- participation alone. The TITLE test now covers every
  -- non-team kind; the BODY test covers every kind except
  -- 'message' (a chat body is the user's own words) and
  -- 'dispute' (a return reason is the buyer's own words, and a
  -- return can open on a merely shipped order), and 'boost'
  -- (M54 — its body embeds the user-controlled listing title, so
  -- a title containing 'Delivered' is not a delivery claim).
  -- The genuine titles/bodies of those kinds never carry these
  -- claims, so nothing honest is refused.
  if p_kind not in ('order', 'checkpoint') and not v_via_team then
    if (public.pm_claim_words(v_title_test, array['delivered']) -- (M55) H1
        or public.pm_claim_words(v_title_test, array['delivery', 'confirmed'])
        or public.pm_claim_words(v_title_test, array['confirmed', 'delivery']))
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status in ('delivered', 'released')
        )) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
    if public.pm_claim_words(v_title_test, array['order', 'cancelled']) -- (M55) H1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
    if p_kind not in ('message', 'dispute', 'boost') then
      if (public.pm_claim_words(v_body_test, array['delivered']) -- (M55) H1
          or public.pm_claim_words(v_body_test, array['delivery', 'confirmed'])
          or public.pm_claim_words(v_body_test, array['confirmed', 'delivery']))
        and (p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id and o.status in ('delivered', 'released')
          )) then
        raise exception 'A delivery update can only say delivered once the parcel is delivered.';
      end if;
      if public.pm_claim_words(v_body_test, array['order', 'cancelled']) -- (M55) H1
        and (p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id and o.status = 'cancelled'
          )) then
        raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
      end if;
    end if;
  end if;


  -- (M47-c) A rating notice needs the rating: the buyer rates
  -- first (ratings.js inserts the row), then notifies the seller.
  if p_kind = 'rating' and not v_via_team then
    if p_order_id is null
      or not exists (
        select 1 from public.ratings r
        where r.order_id = p_order_id and r.rater_id = auth.uid()
      ) then
      raise exception 'A rating notification needs a rating you already left on that order.';
    end if;
  end if;

  -- (M47-d) A boost notice needs a live boost. The genuine send
  -- is the team confirming a paid boost (confirmBoostPurchase,
  -- listings.js) and notifying the listing's seller, so the check
  -- is on the listing named in the link — live boost, seller is
  -- the recipient — not on the caller owning it (the caller is
  -- the team, who owns no listing). This gate applies to the team
  -- too: the team's own send passes it, because the boost is live
  -- by the time the team notifies.
  if p_kind = 'boost' then
    if p_link is null
      or btrim(p_link) !~* '^/listing/[0-9a-f-]{36}$'
      or not exists (
        select 1 from public.listings l
        where l.id = substring(btrim(p_link) from 10)::uuid
          and l.seller_id = p_user_id
          and l.boosted_until is not null
          and l.boosted_until > now()
      ) then
      raise exception 'A boost notification needs a live boost on that listing.';
    end if;
  end if;

  -- (a) notifying yourself is always allowed.
  if auth.uid() = p_user_id then
    v_allowed := true;
  end if;

  -- (b) a participant of the order may notify ONLY the other party
  -- to that order — not any user they pick.
  if not v_allowed and p_order_id is not null then
    select exists (
      select 1 from public.orders
      where id = p_order_id
        and ((buyer_id = auth.uid() and seller_id = p_user_id)
             or (seller_id = auth.uid() and buyer_id = p_user_id))
    ) into v_allowed;
  end if;

  -- (c) a participant of the conversation may notify ONLY the other
  -- party to that conversation.
  if not v_allowed and p_conversation_id is not null then
    select exists (
      select 1 from public.conversations
      where id = p_conversation_id
        and ((buyer_id = auth.uid() and seller_id = p_user_id)
             or (seller_id = auth.uid() and buyer_id = p_user_id))
    ) into v_allowed;
  end if;

  -- (d) the PulseMarket team account may notify anyone.
  -- (M44) The email is normalised first (see §0), so the
  -- dotted spelling of the team mailbox matches here too.
  -- The pm_is_owner() calls elsewhere in this function need
  -- no change — they inherit the fix through §1.
  if not v_allowed and public.pm_normalize_email(auth.jwt() ->> 'email') = 'pulsemarketsupport@gmail.com' then
    v_allowed := true;
  end if;

  if not v_allowed then
    raise exception 'not allowed to notify this user';
  end if;

  -- (M47) Bind the notice to the order it is about. The kind
  -- gates above check the state of p_order_id, but the
  -- authorisation may have come from a DIFFERENT order or
  -- conversation — a chat counterparty could otherwise send a
  -- 'dispute' notice about the victim's genuinely open dispute
  -- with a third party, or a 'release' notice about the victim's
  -- released order with a third party. For a non-team caller, a
  -- 'dispute' or 'release' notice is only allowed about an order
  -- the caller AND the recipient are both parties to (a
  -- self-notice counts: caller and recipient are the same party),
  -- and a link must name that same order, conversation or listing.
  -- The team stays exempt: the team notifies anyone about any
  -- order, so the dispute prefs bypass below only ever fires for
  -- the caller's own order.
  if not v_via_team then
    -- Which order: p_order_id for a dispute, the release gate
    -- order for a release (its order may come from the link alone).
    if p_kind in ('dispute', 'release') then
      v_party_order_id := case p_kind when 'dispute' then p_order_id else v_release_order_id end;
      if v_party_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = v_party_order_id
            and (o.buyer_id = auth.uid() or o.seller_id = auth.uid())
            and (o.buyer_id = p_user_id or o.seller_id = p_user_id)
        ) then
        raise exception 'A % notification must be about an order you are part of.', p_kind;
      end if;
    end if;
    -- Link binding. The shape check above already proved the
    -- link is a real in-app route with a well-formed uuid, so
    -- these casts cannot fail. A release notice may name its
    -- order through the link alone (p_order_id null), so the
    -- /order/ and /tracking/ checks accept the release gate
    -- order as well as p_order_id.
    if p_link is not null and btrim(p_link) <> '' then
      -- /order/ and /tracking/ name an order the same way: the
      -- uuid is always the last 36 chars, so one branch serves both.
      if btrim(p_link) ~* '^/(order|tracking)/[0-9a-f-]{36}$' then
        v_link_uuid := substring(btrim(p_link) from char_length(btrim(p_link)) - 35)::uuid;
        -- (M47) IS DISTINCT FROM, not <>, because p_order_id
        -- may be null: 'uuid <> null' is null, not true, and the
        -- check would silently pass a link-only notice.
        if v_link_uuid is distinct from p_order_id
          and not (p_kind = 'release' and v_link_uuid is not distinct from v_release_order_id) then
          raise exception 'A notification link must name the order it is about.';
        end if;
      -- (M49) /handoff/ names an order the same way: the uuid
      -- is the last 36 chars. The handoff-code notices
      -- (handoff.js) always carry the order id too, so the
      -- link must name that same order — a link-only handoff
      -- notice names no order and is refused.
      -- (M50) /verify DOES need a branch after all: the only
      -- genuine /verify notice is the team's verification
      -- decision (kind 'system', listings.js), and the team is
      -- exempt from this whole block — so a non-team /verify
      -- link can only be a counterparty dressing a notice up
      -- as a verification decision. Refused below.
      elsif btrim(p_link) ~* '^/handoff/[0-9a-f-]{36}$' then
        v_link_uuid := substring(btrim(p_link) from char_length(btrim(p_link)) - 35)::uuid;
        if p_order_id is null or v_link_uuid <> p_order_id then
          raise exception 'A notification link must name the order it is about.';
        end if;
      elsif btrim(p_link) ~* '^/chat/[0-9a-f-]{36}$' then
        v_link_uuid := substring(btrim(p_link) from char_length(btrim(p_link)) - 35)::uuid;
        if p_conversation_id is null or v_link_uuid <> p_conversation_id then
          raise exception 'A notification link must name the conversation it is about.';
        end if;
      elsif btrim(p_link) ~* '^/dispute/[0-9a-f-]{36}$' then
        v_link_uuid := substring(btrim(p_link) from char_length(btrim(p_link)) - 35)::uuid;
        if p_order_id is null
          or not exists (
            select 1 from public.disputes d
            where d.id = v_link_uuid and d.order_id = p_order_id
          ) then
          raise exception 'A notification link must name the order it is about.';
        end if;
      elsif btrim(p_link) ~* '^/listing/[0-9a-f-]{36}$' then
        v_link_uuid := substring(btrim(p_link) from char_length(btrim(p_link)) - 35)::uuid;
        if not exists (
          select 1 from public.listings l
          where l.id = v_link_uuid
            and (l.seller_id = auth.uid() or l.seller_id = p_user_id)
        ) then
          raise exception 'A notification link must name a listing you sell or are buying.';
        end if;
      -- (M50) A non-team /verify link names no order,
      -- conversation or listing — the only genuine /verify
      -- notice is the team's verification decision (kind
      -- 'system', listings.js), and the team is exempt from
      -- this whole block.
      elsif btrim(p_link) ~* '^/verify$' then
        raise exception 'A notification link must name the order it is about.';
      -- (M54) A non-team /dashboard link names no order,
      -- conversation or listing — the only genuine /dashboard
      -- notice is the team's account-paused notice (kind
      -- 'system', listings.js), and the team is exempt from
      -- this whole block.
      elsif btrim(p_link) ~* '^/dashboard$' then
        raise exception 'A notification link must name the order it is about.';

      end if;
    end if;
  end if;

  -- (M19) RECIPIENT'S PREFS ARE THE REAL GATE. If the recipient
  -- turned this kind off, the notification is silently dropped:
  -- return null, raise nothing, write nothing. No prefs row means
  -- everything on (defaults), so students who never touched
  -- Settings keep getting every notification, exactly as today.
  -- (M20 D-2) Two kinds bypass the gate: 'dispute' always (a
  -- student who switched dispute notices off still hears about a
  -- frozen order), and 'system' when the caller is the team.
  -- Every other kind keeps the gate exactly as before.
  if p_kind <> 'dispute'
    and not (p_kind = 'system' and public.pm_is_owner()) then
    select case p_kind
      when 'order' then order_enabled
      when 'message' then message_enabled
      when 'checkpoint' then checkpoint_enabled
      when 'dispute' then dispute_enabled
      when 'rating' then rating_enabled
      when 'boost' then boost_enabled
      when 'release' then release_enabled
      when 'system' then system_enabled
    end into v_kind_on
    from public.notification_prefs
    where user_id = p_user_id;

    if found and coalesce(v_kind_on, true) = false then
      return null;
    end if;
  end if;

  -- (e) rate limit: at most 120 notifications per caller per hour.
  if (select count(*) from public.notifications
      where sender_id = auth.uid()
        and created_at > now() - interval '1 hour') >= 120 then
    raise exception 'Too many notifications — try again later.';
  end if;

  insert into public.notifications (user_id, kind, title, body, link, sender_id)
  values (p_user_id, p_kind, btrim(p_title), nullif(btrim(coalesce(p_body, '')), ''), nullif(btrim(coalesce(p_link, '')), ''), auth.uid())
  returning id into v_id;

  return v_id;
end;
$$;

-- ===========================================================================
-- §2) M54 §2 — pm_validate_ledger_insert(), carried forward from
--   supabase/milestone-54.sql §2 (the latest definition), verbatim.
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
  v_partial integer := 0;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'partial_release')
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
    -- (M36) A leg that names a currency must name the ORDER's
    -- currency (coalesce(NEW.currency, 'NGN') must equal
    -- coalesce(v_order.currency, 'NGN')). The M27 fill-in
    -- below silently re-labels a wrong currency, so without
    -- this a caller writing a USD leg on an NGN order would
    -- have it counted as naira. A leg that names NO currency
    -- (release_order, auto-release) still passes and is
    -- filled in below — refusing those would break the 48h
    -- auto-release on every non-NGN order, and the app always
    -- writes the order's currency (recordLedgerMove).
    if NEW.currency is not null
      and NEW.currency <> coalesce(v_order.currency, 'NGN') then
      raise exception 'A ledger entry for this order must be in the order''s currency.';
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
    -- (M51) Partial releases already paid to the seller on this
    -- order (kind 'partial_release', bucket 'available') — the
    -- seller's payout already taken. Every amount below that
    -- prices the seller's remaining payout subtracts it, so a
    -- later release or refund can never pay the same money twice.
    select coalesce(sum(amount), 0) into v_partial
    from public.wallet_ledger
    where order_id = NEW.order_id
      and kind = 'partial_release'
      and bucket = 'available';
  end if;

  -- Frozen money does not move: the team resolves the dispute first.
  -- (M51) 'partial_release' is deliberately NOT in this list: a
  -- partial release is paid WHILE the dispute is open, so the order
  -- is frozen by design. The partial_release branch below only ever
  -- lets the team write it, and only while a dispute is open.
  if NEW.kind in ('hold', 'release', 'shipping_advance', 'refund', 'debt')
    and NEW.order_id is not null
    and coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (M52) M50's dispute guard lives in release_order() only — but
  -- this trigger is the last line of defence for direct inserts,
  -- and it only checked the frozen flag, which the app flips in a
  -- SEPARATE update after the dispute insert (a direct dispute
  -- insert never sets it). With an open dispute and frozen=false,
  -- the seller (after 48h, on a delivered order) could insert the
  -- two release legs directly and get paid despite the dispute —
  -- and likewise claim the shipping advance. An open or
  -- under-review dispute now blocks release and shipping-advance
  -- legs here too, mirroring M50 §3. 'partial_release' stays
  -- exempt: it is paid DURING an open dispute by design. 'refund'
  -- and 'debt' are NOT covered here: the resolve flow writes them
  -- while unfreezing, and their own branches + the order-update
  -- trigger guard them.
  if NEW.kind in ('release', 'shipping_advance')
    and NEW.order_id is not null
    and exists (
      select 1 from public.disputes d
      where d.order_id = NEW.order_id
        and d.status in ('open', 'under_review')
    ) then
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
              and amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0)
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
      if NEW.amount <> -(v_order.total - v_advance - v_partial) then
        raise exception 'A release must take exactly what is still held (total minus any advance and any partial release already paid).';
      end if;
    elsif NEW.bucket = 'available' then
      -- The full release, or the remaining-shipping leg of a
      -- buyer-fault return (the buyer gets the item price back, the
      -- seller keeps the rest of the shipping fee).
      if NEW.amount = greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0)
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
                and amount = -(v_order.total - v_advance - v_partial)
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
        and NEW.amount = greatest(v_order.shipping_fee - v_advance - v_partial, 0) then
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
    -- (M36) No advance while a return is open — mirrors the
    -- release branch's return-open check below. Paying the
    -- seller half the shipping fee while the team is deciding
    -- the return would hand them money the refund may claw
    -- back.
    if coalesce(v_order.return_status, '') = 'opened' then
      raise exception 'A return is open — the shipping advance cannot be paid while the team resolves it.';
    end if;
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
        or NEW.amount <> -(v_order.total - v_advance - v_partial) then
        raise exception 'A refund must take exactly what is still held (total minus any advance and any partial release already paid).';
      end if;
      -- Either a return is open (the normal refund), or the order
      -- is still reserved/paid and the hold is being reversed on
      -- cancellation — or (F2) the team is refunding a held order
      -- the seller never shipped, with no return open — or
      -- (Milestone 34) the team is reversing a stranded hold on a
      -- cancelled order: reconcileOrder's "reverse-stranded-hold"
      -- (src/lib/orders.js) writes a refund held leg on an order
      -- that is already 'cancelled', and without 'cancelled' in
      -- the owner list below the trigger refused it, so the
      -- stranded hold could never be reversed.
      if coalesce(v_order.return_status, '') <> 'opened'
        and v_order.status not in ('reserved', 'paid')
        and not (public.pm_is_owner() and v_order.status in ('held', 'shipped', 'delivered', 'cancelled')) then
        raise exception 'A refund out of hold needs an open return, or a team refund of a held, shipped, delivered or cancelled order.';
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
          or NEW.amount <> v_order.item_price + v_order.shipping_fee - v_partial then
          raise exception 'A team refund pays the buyer the item price plus the shipping fee, less any partial release already paid to the seller — the fees stay with PulseMarket.';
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
          if NEW.amount <> v_order.total - v_partial then
            raise exception 'A seller-fault refund pays the buyer the order total in full, less any partial release already paid to the seller.';
          end if;
        elsif v_order.return_reason like 'Buyer fault%' then
          if NEW.amount <> v_order.item_price - greatest(v_partial + v_advance - v_order.shipping_fee, 0) then
            raise exception 'A buyer-fault refund pays the buyer the item price only, less any partial release that already ate into it.';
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
  elsif NEW.kind = 'partial_release' then
    -- (M51) Part of the held money paid to the seller early, by the
    -- team, while a dispute is open (the buyer is not cooperating).
    -- The partial comes out of the seller's payout — item price +
    -- shipping fee, minus the advance already paid — so every later
    -- release / refund above prices the remainder (v_partial).
    if not public.pm_is_owner() then
      raise exception 'Only the PulseMarket team can pay the seller part of the held money.';
    end if;
    if v_order.payment_method <> 'held' then
      raise exception 'Cash orders never release held money.';
    end if;
    if NEW.user_id <> v_order.seller_id then
      raise exception 'A partial release pays the seller of the order.';
    end if;
    if v_order.status not in ('shipped', 'delivered') then
      raise exception 'A partial release needs an order that has shipped.';
    end if;
    -- A partial release only ever happens while a dispute is open
    -- on this order — and never after the money already moved in
    -- full (release / refund legs) or while a return owns it.
    if not exists (
      select 1 from public.disputes d
      where d.order_id = NEW.order_id
        and d.status in ('open', 'under_review')
    ) then
      raise exception 'A partial release needs an open dispute on this order.';
    end if;
    if coalesce(v_order.return_status, '') = 'opened' then
      raise exception 'A return is open — the held money cannot be partly released.';
    end if;
    if exists (
      select 1 from public.wallet_ledger
      where order_id = NEW.order_id and kind in ('release', 'refund')
    ) then
      raise exception 'This order was already released or refunded — there is no held money left to partly release.';
    end if;
    if NEW.bucket = 'held' then
      if NEW.amount >= 0
        or NEW.amount < -greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0) then
        raise exception 'A partial release must take part of what the seller is still owed.';
      end if;
    elsif NEW.bucket = 'available' then
      if NEW.amount <= 0
        or NEW.amount > greatest(v_order.item_price + v_order.shipping_fee - v_advance - v_partial, 0) then
        raise exception 'A partial release must pay the seller part of what they are still owed.';
      end if;
      if not exists (
        select 1 from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'partial_release' and bucket = 'held'
      ) then
        raise exception 'A partial release to the seller needs its held leg first.';
      end if;
      -- (M54) H1: the two legs must be equal and opposite — the
      -- old check capped each leg separately, so a held leg of
      -- -1000 with an available leg of +600 passed, and the 400
      -- difference could be released twice (once here, once in
      -- the later full release, which prices the remainder off
      -- the available sum only). The available leg must pay
      -- exactly what the held legs took, less what the
      -- available legs already paid. Both sums are read before
      -- this insert (the order row is locked at the top of this
      -- function, so two concurrent legs queue here).
      select coalesce(sum(amount), 0) into v_held_sum
        from public.wallet_ledger
        where order_id = NEW.order_id and kind = 'partial_release' and bucket = 'held';
      if NEW.amount <> -v_held_sum - v_partial then
        raise exception 'A partial release to the seller must pay exactly what its held leg took, less any partial release already paid.';
      end if;
    else
      raise exception 'A partial release moves money between held and available only.';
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
    -- (M52) A debt is the shipping advance the seller kept after a
    -- seller-fault refund — it can never exceed the advance already
    -- paid on this order (less any debt already recorded). Without
    -- a cap a team typo (or a future caller) could record a debt
    -- larger than the advance, and the debt gate would block that
    -- seller from listing / withdrawing until an inflated "debt"
    -- is repaid. v_advance is the advance already paid (computed
    -- at the top of this function); v_owed is reused as scratch.
    select coalesce(sum(amount), 0) into v_owed
    from public.wallet_ledger
    where order_id = NEW.order_id and kind = 'debt';
    if -NEW.amount > greatest(v_advance + v_owed, 0) then
      raise exception 'A seller debt cannot exceed the shipping advance already paid on this order.';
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
      or (NEW.user_id <> auth.uid() and not public.pm_is_owner()) then
      raise exception 'A withdrawal takes money out of your own available balance.';
    end if;
    -- (F4) A withdrawal usually has no order to lock, so serialise
    -- per user instead: two concurrent withdrawals can no longer
    -- both read the same balance and both pass.
    perform pg_advisory_xact_lock(727001, hashtext(NEW.user_id::text));
    -- (M28) The balance check used to sum EVERY currency together:
    -- a user holding only NGN could pass the check for a USD
    -- withdrawal (and a user with a USD balance but NGN debt could
    -- be wrongly blocked). Balances are per currency (M27 §1 RPC),
    -- so only legs in the withdrawal's own currency count.
    select coalesce(sum(amount), 0) into v_avail_sum
    from public.wallet_ledger
    where user_id = NEW.user_id and bucket = 'available'
      and coalesce(currency, 'NGN') = coalesce(NEW.currency, 'NGN');
    if v_avail_sum + NEW.amount < 0 then
      raise exception 'A withdrawal cannot take more than the available balance.';
    end if;
  else
    -- Verify: (Milestone 26) defence in depth — the M6:121 CHECK
    -- already limits kind to ('hold', 'release', 'refund',
    -- 'shipping_advance', 'withdrawal', 'debt', 'repayment',
    -- 'partial_release') and all eight kinds have a branch above,
    -- so no honest insert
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
-- §3) M54 §3 — pm_grace_period_set_window(), carried forward from
--   supabase/milestone-54.sql §3 (the latest definition), verbatim.
-- ===========================================================================
create or replace function public.pm_grace_period_set_window()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- (M42b) The grace offer lives 24 hours from when the
  -- picker first appeared (grace_offers.offered_at,
  -- server clock). A pick after that is refused — the
  -- ball is gone and the offer is over. A pick with no
  -- offer row at all (direct API, never shown the picker)
  -- is refused too. The app records first appearance
  -- before the pick (ensureGraceOffer), so a normal pick
  -- always has a live offer row. A determined caller
  -- could insert a fresh offer row first — the 24h offer
  -- clock is a guardrail for the normal flow, not a vault.
  if not exists (
    select 1 from public.grace_offers o
    where o.user_id = NEW.user_id
      and o.offered_at > now() - interval '24 hours'
  ) then
    raise exception 'The grace offer has ended — it was only open for 24 hours from when it first appeared.';
  end if;
  NEW.chosen_at := now();
  if NEW.box = '2days' then
    NEW.starts_at := now();
    NEW.ends_at := now() + interval '2 days';
  elsif NEW.box = '3days' then
    NEW.starts_at := now();
    NEW.ends_at := now() + interval '3 days';
  end if;
  -- (M54) M1: the 'week' box has no branch above, so a caller
  -- could insert a grace row with starts_at / ends_at /
  -- qualifying_order_id already set and skip the activation gate
  -- entirely (pm_grace_activate_week only starts a week whose
  -- starts_at is null, on a step into 'paid' of a ₦15,000+
  -- order). Force the week to start empty, and null the
  -- qualifying order for every box — it is only ever set by
  -- pm_grace_activate_week (an orders trigger, not this
  -- insert-only trigger), never by the pick itself.
  if NEW.box = 'week' then
    NEW.starts_at := null;
    NEW.ends_at := null;
  end if;
  NEW.qualifying_order_id := null;
  return NEW;
end;
$$;

-- §4) Drop the verification-ids storage UPDATE policy.
-- "Students replace their own ID photos" (milestone-21.sql:282-310)
-- let a student overwrite the ID-photo bytes at the SAME path while
-- their verification was still pending review — a pending-review
-- student could swap in a different student's ID photos before the
-- team looked at them. No honest flow needs a same-path replace:
-- uploads use unique timestamped paths with upsert:false
-- (uploadVerificationIdPhotos / uploadFaceVerificationPhotos,
-- listings.js: '<user-id>/front-<timestamp>.jpg'), and a photo
-- change goes through a fresh upload + the saveVerificationRow /
-- resubmit_verification RPCs, which store the NEW path on the
-- verification row (verified in the app code before this drop).
-- The DELETE policy ("Students delete their own ID photos") is NOT
-- dropped here: a failed second upload removes the first file
-- again, and that cleanup needs the delete.
-- ===========================================================================
drop policy if exists "Students replace their own ID photos" on storage.objects;

-- ===========================================================================

-- ===========================================================================
-- §5) M54 §5 — pm_rate_limit_security_log(), carried forward from
--   supabase/milestone-54.sql §5 (the latest definition) with ONLY
--   the (M55) change — see the (M55) mark inside.
-- ===========================================================================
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
  -- (M54) M3: 'wrong_code' / 'handoff_locked' were FULLY exempt
  -- from the rate limit, so an order participant could flood
  -- security_log with those actions forever and drown the audit
  -- trail. Only rows written by the verify_seller_code RPC stay
  -- exempt: the RPC sets the transaction-local flag
  -- 'pulsemarket.handoff_rpc' = 'true' before it logs (M23 §10),
  -- and the flag cannot be set through the API. NOTE the value
  -- is 'true', not 'on' — the flag is set with set_config(...,
  -- 'true', true); gating on 'on' would never match and the
  -- rate limit would refuse the RPC's own logging, rolling back
  -- the attempt count and breaking the 5-attempt lock. A direct
  -- insert of these actions (no flag) now counts against the
  -- caller's 20/minute bucket like any other action.
  if NEW.action in ('wrong_code', 'handoff_locked')
    and coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false) then
    -- (M55) L1: the exemption was per-order, not per-caller — a
    -- buyer on N meetup orders could write ~6N exempt rows (5
    -- attempts + lock per order) and flood the audit trail. Cap
    -- exempt rows per caller per minute (60 — twelve orders'
    -- worth of full attempt runs); past that, fall through to
    -- the normal 20/minute bucket below, which refuses.
    select count(*) into v_count
      from public.security_log
      where user_id = auth.uid()
        and action in ('wrong_code', 'handoff_locked')
        and created_at >= now() - interval '1 minute';
    if v_count < 60 then
      return NEW;
    end if;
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

-- ===========================================================================
-- §6) M54 §6 — pm_validate_order_update(), carried forward from
--   supabase/milestone-54.sql §6 (the latest definition) with ONLY
--   the (M55) changes — see the (M55) marks inside.
-- ===========================================================================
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
  -- (M52) Partial release + shipping advance already paid, for
  -- the partial-aware §10 checks below.
  v_partial integer := 0;
  v_advance integer := 0;
  -- (M55) M2: true only while the team re-price RPC is running
  -- (see the assignment before §1 below).
  v_shipfee_ok boolean := false;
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

  -- (M55) M2: the team re-price step — set_confirmed_shipping_fee
  -- sets the transaction-local 'pulsemarket.shipping_fee_rpc'
  -- flag, then changes ONLY shipping_fee and total, with total =
  -- old total - old fee + new fee. v_shipfee_ok is true only when
  -- the flag is set, the arithmetic holds, and NO other §1 field
  -- changed — any other field change in the same update still hits
  -- the §1 refusal below. Same pattern as 'pulsemarket.handoff_rpc'.
  v_shipfee_ok := coalesce(current_setting('pulsemarket.shipping_fee_rpc', true) = 'true', false)
    and NEW.shipping_fee is distinct from OLD.shipping_fee
    and NEW.total = OLD.total - coalesce(OLD.shipping_fee, 0) + NEW.shipping_fee
    and NEW.id is not distinct from OLD.id
    and NEW.code is not distinct from OLD.code
    and NEW.listing_id is not distinct from OLD.listing_id
    and NEW.buyer_id is not distinct from OLD.buyer_id
    and NEW.seller_id is not distinct from OLD.seller_id
    and NEW.item_price is not distinct from OLD.item_price
    and NEW.service_fee is not distinct from OLD.service_fee
    and NEW.secure_fee is not distinct from OLD.secure_fee
    and NEW.payment_method is not distinct from OLD.payment_method
    and NEW.delivery_method is not distinct from OLD.delivery_method
    and NEW.created_at is not distinct from OLD.created_at
    and NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.ship_to_state is not distinct from OLD.ship_to_state
    and NEW.currency is not distinct from OLD.currency
    and NEW.ship_to_country is not distinct from OLD.ship_to_country;

  -- 1) Money and identity fields never change after the order is placed.
  if not v_shipfee_ok and (NEW.id is distinct from OLD.id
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
    -- (M28) The currency and the ship-to country were missing
    -- here: anyone allowed to update the order could re-denominate
    -- it after the buyer paid, and M27 §8 then priced later ledger
    -- legs in the NEW currency — legs in two currencies, money
    -- released / refunded in the wrong one. (transport_ref is NOT
    -- locked: the seller adds the plate / flight number at shipping
    -- proof time, see shipping.js submitShippingProof.)
    or NEW.currency is distinct from OLD.currency
    or NEW.ship_to_country is distinct from OLD.ship_to_country)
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
    -- (M45) It also stops any delivery confirmation: confirming
    -- would start the 48-hour clock under the team's feet,
    -- and if the return were then rejected the money could
    -- auto-release immediately, possibly before the buyer
    -- files a dispute. The app refuses it (confirmDelivery)
    -- but the three ->delivered branches below had no such
    -- check. No honest flow moves to delivered with a return
    -- open — resolveReturn only ever moves to refunded (with
    -- return_status resolved, together) and rejectReturn only
    -- flips return_status — so the guard needs no
    -- resolving-update exception, unlike the refund branches.
    -- (M46) The four guards below used to test
    -- OLD.return_status — the return as it stood BEFORE
    -- this update. One combined UPDATE could therefore
    -- move the order to delivered or released AND open a
    -- return at the same time, and every guard read the
    -- old (closed) return and let it through: delivered
    -- with an open return (the 48-hour clock running under
    -- the team) or released with an open return (the money
    -- gone, the team unable to refund). They now test
    -- NEW.return_status — the return as this update leaves
    -- it. No honest flow moves to delivered or released
    -- with a return open, so the guards still need no
    -- resolving-update exception. The refund branches keep
    -- their OLD test with the NEW = 'resolved' exception
    -- (the resolveReturn path) — untouched.
    if NEW.status = 'released' and coalesce(NEW.return_status, '') = 'opened' then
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
    elsif OLD.status = 'reserved' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'cash' and coalesce(NEW.return_status, '') <> 'opened' then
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
    elsif OLD.status = 'held' and NEW.status = 'shipped' and v_is_seller and OLD.payment_method = 'held'
      -- (M36) A meet-in-person order never ships: it goes
      -- held -> delivered directly. Shipping proof on a meetup
      -- order used to pass this branch.
      and OLD.delivery_method = 'shipping' then
      null;
    elsif OLD.status = 'held' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and OLD.delivery_method = 'meetup' and coalesce(NEW.return_status, '') <> 'opened' then
      -- (M21) held -> delivered is the meet-in-person path only. A
      -- shipping order must pass through 'shipped' (waybill + PIN +
      -- tracking) before it can be delivered.
      null;
    elsif OLD.status = 'held' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
      -- (F2) Team refund of an order the seller never shipped
      -- (refundHeldOrder, /admin). The refund legs must already
      -- exist — the (b) check below enforces that — and the app
      -- refuses it while a return is open or the order is frozen.
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'delivered' and v_is_buyer and OLD.payment_method = 'held' and coalesce(NEW.return_status, '') <> 'opened' then
      null;
    elsif OLD.status = 'shipped' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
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
    elsif OLD.status = 'delivered' and NEW.status = 'refunded' and v_owner and OLD.payment_method = 'held'
      -- (M36) No refund while a return is open — the refund
      -- must go through the return flow, not around it.
      -- EXCEPT the resolving update itself: resolveReturn
      -- flips status AND return_status together, so a
      -- literal 'return_status <> opened' check would
      -- refuse the one honest refund that ever happens
      -- with a return open.
      and (coalesce(OLD.return_status, '') <> 'opened' or NEW.return_status = 'resolved') then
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

  -- (M36) A locked handoff cannot be confirmed or re-photographed:
  -- confirmHandoff must check handoff_locked app-side, and this is
  -- the server backstop — either side confirming (or swapping a
  -- handoff photo) while the lock is on is refused, so a locked
  -- handoff can never complete and unblock release. The team
  -- unlock itself is exempt: an owner update that sets
  -- handoff_locked back to false passes (the §5 check above already
  -- lets only the owner / the code-check RPC write the lock).
  if coalesce(OLD.handoff_locked, false)
    and not (v_owner and NEW.handoff_locked = false)
    and (NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller) then
    raise exception 'This handoff is locked after too many wrong codes — ask the PulseMarket team to unlock it before confirming.';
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
  -- NOTE (M49 §6, fixed here — see §6 below): pm_freeze_handoff_fields()
  -- itself now checks NEW.frozen too, so the bypass is closed in both
  -- triggers, not only in this one.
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
    -- (M49) HIGH 2, same hole as the waybill/receipt photos in §9
    -- below: the folder check alone let a buyer complete a meetup
    -- handoff with a photo from ANOTHER order (or the same photo
    -- for both sides) — the photo is the meetup proof, and a
    -- recycled one says nothing about this handover. The app
    -- uploads handoff photos to
    -- '<user>/handoff-<orderId>-buyer-<timestamp>.jpg'
    -- (handoff.js uploadHandoffPhoto), so the bound pattern below
    -- is the check — the same shape as the M47 §9 binding, and a
    -- URL in the right shape with no file behind it does not pass.
    -- Only a photo that actually changed is re-checked.
    if NEW.handoff_photo_buyer is not null
      and (
        NEW.handoff_photo_buyer not like '%/storage/v1/object/public/evidence-media/' || OLD.buyer_id::text || '/handoff-' || OLD.id::text || '-buyer-%'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id = 'evidence-media'
            and o.name = split_part(NEW.handoff_photo_buyer, '/evidence-media/', 2)
        )
      ) then
      raise exception 'The handoff photo must be a photo uploaded from this app for this order.';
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
    -- (M49) Same binding as the buyer photo above, for the seller
    -- side: '<user>/handoff-<orderId>-seller-<timestamp>.jpg'.
    if NEW.handoff_photo_seller is not null
      and (
        NEW.handoff_photo_seller not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/handoff-' || OLD.id::text || '-seller-%'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id = 'evidence-media'
            and o.name = split_part(NEW.handoff_photo_seller, '/evidence-media/', 2)
        )
      ) then
      raise exception 'The handoff photo must be a photo uploaded from this app for this order.';
    end if;
  end if;
  -- (M49) The two handoff photos must differ: one recycled photo
  -- cannot stand in for both sides of the handover — the same
  -- backstop M47 §9 put on the waybill/receipt pair. Only
  -- checked when a photo changed, so a team correction of an
  -- unrelated field on an already-photographed order never trips it.
  if (NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
      or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller)
    and NEW.handoff_photo_buyer is not null
    and NEW.handoff_photo_seller is not null
    and NEW.handoff_photo_buyer = NEW.handoff_photo_seller then
    raise exception 'The buyer and seller handoff photos must be different photos.';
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

  -- (M52) A spent PIN is cleared by the server the moment delivery
  -- confirms: a PIN that stays on the row for ever could be reused
  -- if any path re-opens a confirmable state later. The §9 proof
  -- block below would refuse the change (a PIN change outside
  -- held -> shipped), so its condition exempts exactly this change.
  if OLD.status = 'shipped' and NEW.status = 'delivered'
    and OLD.delivery_method = 'shipping'
    and OLD.delivery_pin is not null then
    NEW.delivery_pin := null;
  end if;


  -- 9) Shipping proof: seller only, only with the held -> shipped move.
  -- (f) One exception: setting ONLY the shipping_advance_released
  -- flag, on a shipped/delivered order whose proof is complete and
  -- whose advance is already in the ledger — the retry step in
  -- submitShippingProof, after the advance was paid but the flag
  -- update was lost.
  -- (M52) The PIN-clear on delivery (just above) is exempted
  -- here: the PIN goes null in the same update that flips the
  -- order to 'delivered', with every other proof field unchanged.
  if (NEW.delivery_pin is distinct from OLD.delivery_pin
    or NEW.waybill_number is distinct from OLD.waybill_number
    or NEW.waybill_photo is distinct from OLD.waybill_photo
    or NEW.receipt_photo is distinct from OLD.receipt_photo
    or NEW.driver_phone is distinct from OLD.driver_phone
    or NEW.shipping_proof_at is distinct from OLD.shipping_proof_at
    or NEW.shipping_advance_released is distinct from OLD.shipping_advance_released)
    and not (OLD.status = 'shipped' and NEW.status = 'delivered'
      and OLD.delivery_method = 'shipping'
      and OLD.delivery_pin is not null and NEW.delivery_pin is null
      and NEW.waybill_number is not distinct from OLD.waybill_number
      and NEW.waybill_photo is not distinct from OLD.waybill_photo
      and NEW.receipt_photo is not distinct from OLD.receipt_photo
      and NEW.driver_phone is not distinct from OLD.driver_phone
      and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
      and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released)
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
      -- (M36) The team correction must leave the order with a
      -- valid PIN and waybill number: without this the team
      -- could 'correct' a PIN to garbage (or blank the waybill)
      -- after shipping, and the buyer could never complete the
      -- handover.
      if v_owner and NEW.status = OLD.status and OLD.status in ('shipped', 'delivered')
        and NEW.waybill_photo is not distinct from OLD.waybill_photo
        and NEW.receipt_photo is not distinct from OLD.receipt_photo
        and NEW.shipping_proof_at is not distinct from OLD.shipping_proof_at
        and NEW.shipping_advance_released is not distinct from OLD.shipping_advance_released
        and (NEW.delivery_pin ~ '^[0-9]{6}$'
          or (OLD.status = 'delivered' and NEW.delivery_pin is null)) -- (M54) (a)
        and NEW.waybill_number is not null and btrim(NEW.waybill_number) <> '' then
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
      -- (M47) HIGH 2 — the waybill photo must be THIS order's
      -- waybill photo, and the receipt photo THIS order's receipt
      -- photo. The app uploads shipping proof to
      -- '<seller>/shipping/<orderId>-waybill-<timestamp>.jpg' and
      -- '...-<orderId>-receipt-<timestamp>.jpg'
      -- (shipping.js uploadEvidencePhoto), so the bound pattern
      -- below is the check — the old seller-folder substring let
      -- a seller ship order B with order A's photos and collect
      -- the 50% advance for a parcel never sent. No legacy
      -- folder-only fallback is kept: there are no pre-existing
      -- orders in production (orders 0 when M47 was built), so no
      -- old-pattern photo needs grandfathering. Only a photo that
      -- actually changed is re-checked (a team PIN/waybill
      -- correction must not trip on the seller's existing photo),
      -- and the object must exist in storage — a URL string in
      -- the right shape with no file behind it does not pass.
      if NEW.waybill_photo is distinct from OLD.waybill_photo
        and NEW.waybill_photo is not null
        and (
          NEW.waybill_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/shipping/' || OLD.id::text || '-waybill-%'
          or not exists (
            select 1 from storage.objects o
            where o.bucket_id = 'evidence-media'
              and o.name = split_part(NEW.waybill_photo, '/evidence-media/', 2)
          )
        ) then
        raise exception 'The waybill photo must be a photo uploaded from this app for this order.';
      end if;
      if NEW.receipt_photo is distinct from OLD.receipt_photo
        and NEW.receipt_photo is not null
        and (
          NEW.receipt_photo not like '%/storage/v1/object/public/evidence-media/' || OLD.seller_id::text || '/shipping/' || OLD.id::text || '-receipt-%'
          or not exists (
            select 1 from storage.objects o
            where o.bucket_id = 'evidence-media'
              and o.name = split_part(NEW.receipt_photo, '/evidence-media/', 2)
          )
        ) then
        raise exception 'The receipt photo must be a photo uploaded from this app for this order.';
      end if;
      -- (M47) The two photos must differ: one recycled photo
      -- cannot stand in for both the waybill and the receipt.
      -- The app already refuses identical bytes
      -- (submitShippingProof, shipping.js); this is the server
      -- backstop for a direct API call. Only checked when a photo
      -- changed, so a team PIN/waybill correction on an
      -- already-proofed order never trips it.
      if (NEW.waybill_photo is distinct from OLD.waybill_photo
          or NEW.receipt_photo is distinct from OLD.receipt_photo)
        and NEW.waybill_photo is not null
        and NEW.receipt_photo is not null
        and NEW.waybill_photo = NEW.receipt_photo then
        raise exception 'The receipt photo must be a photo of the receipt itself, not the waybill photo again.';
      end if;
    end if;
  end if;

  -- 10) Returns: the buyer opens (after shipping), the team resolves.
  if NEW.return_status is distinct from OLD.return_status then
    if NEW.return_status = 'opened' then
      if not v_is_buyer or OLD.status not in ('shipped', 'delivered') then
        raise exception 'A return can only be opened by the buyer after the item has shipped.';
      end if;
      -- (M36) Cash and meet-in-person orders hold no money, so
      -- there is no held refund to resolve — a return is
      -- sorted out face to face. Refuse the opening here, not
      -- at resolve time, so the order never sits with an open
      -- return the team cannot resolve through the ledger. The
      -- app already refuses both (shipping.js openReturn);
      -- this is the server backstop.
      if OLD.payment_method = 'cash' or OLD.delivery_method = 'meetup' then
        raise exception 'A return can only be opened on a held payment for a shipped order — cash and meet-in-person orders are sorted out face to face.';
      end if;
      -- (M53) L9: a return could open while a dispute was open —
      -- the branch only checked the frozen flag, and frozen can
      -- be false with a dispute open (the ledger trigger's
      -- dispute guard only bites when frozen). The dispute
      -- resolves first; a return after that is filed fresh.
      if exists (
        select 1 from public.disputes d
        where d.order_id = OLD.id
          and d.status in ('open', 'under_review')
      ) then
        raise exception 'This order has an open dispute — the PulseMarket team resolves it first.';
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
      if not v_owner or OLD.return_status <> 'opened' or NEW.status <> 'refunded' then -- (M54) (b)
        raise exception 'Only the PulseMarket team can resolve an open return, and only together with the refund.';
      end if;
      -- (M28) Resolving must follow the money: the refund legs must
      -- already be written (resolveReturn writes them first, then
      -- flips status + return_status together). A return resolved
      -- with no refund unblocks release, and refund legs can never
      -- be written afterwards (they need return_status = 'opened')
      -- so the buyer would lose the refund and the seller could
      -- take a full release. Buyer-fault also needs the
      -- remaining-shipping release leg when anything is owed
      -- (resolveReturn writes it in the same call as the refund
      -- legs). Cash orders hold no money, so they resolve with no
      -- legs (sorted out face to face) and are exempt here.
      if OLD.payment_method = 'held' then
        -- (M52) A partial release already paid to the seller comes
        -- out of every refund amount below. M51 taught the ledger
        -- trigger and resolveReturn, but this order trigger still
        -- demanded the FULL total / item price — so resolving a
        -- return after any partial release was refused AFTER the
        -- refund legs were written, and the order could never
        -- close (no app path can finish it; only direct SQL).
        select coalesce(sum(amount), 0) into v_partial
        from public.wallet_ledger
        where order_id = OLD.id and kind = 'partial_release' and bucket = 'available';
        select coalesce(sum(amount), 0) into v_advance
        from public.wallet_ledger
        where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available';
        if not exists (
          select 1 from public.wallet_ledger
          where order_id = OLD.id and kind = 'refund' and bucket = 'held'
        ) or not exists (
          select 1 from public.wallet_ledger
          where order_id = OLD.id and kind = 'refund' and bucket = 'available'
        ) then
          raise exception 'A return can only be resolved after the refund is recorded — resolve it through the return flow, not by hand.';
        end if;
        -- (M36) The refund amount is re-validated against the
        -- CURRENT reason, not the one the return was opened
        -- under: the team may correct the fault label while
        -- the return is open, and the legs are priced from the
        -- stored reason — so a seller-fault-priced refund
        -- resolving under a buyer-fault label (or the reverse)
        -- is refused here. Seller fault pays the buyer the
        -- FULL total; buyer fault pays the item price only
        -- (resolveReturn, src/lib/shipping.js). The
        -- remaining-shipping release leg for buyer fault is
        -- checked just below, as M28 already does. A return
        -- with no fault prefix (opened before M20) is left
        -- unvalidated rather than stranded.
        if OLD.return_reason like 'Seller fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.total - v_partial then
            raise exception 'A seller-fault return refunds the buyer the order total in full — the recorded refund does not match.';
          end if;
        elsif OLD.return_reason like 'Buyer fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> greatest(OLD.item_price - greatest(v_partial + v_advance - OLD.shipping_fee, 0), 0) then
            raise exception 'A buyer-fault return refunds the buyer the item price only — the recorded refund does not match.';
          end if;
        end if;
        if OLD.return_reason like 'Buyer fault%'
          and greatest(OLD.shipping_fee - v_advance - v_partial, 0) > 0
          and not exists (
            select 1 from public.wallet_ledger
            where order_id = OLD.id and kind = 'release' and bucket = 'available'
              and amount = greatest(OLD.shipping_fee - v_advance - v_partial, 0)
          ) then
          raise exception 'A buyer-fault return can only be resolved after the seller''s remaining shipping fee is recorded.';
        end if;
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
    -- (M36) The team correction arm now requires a fault
    -- prefix on the NEW reason and no longer allows 'resolved'
    -- as the new status: a correction that lands with the
    -- resolving update would arrive after the refund legs were
    -- priced from the old reason (the legs are written before
    -- the resolving update), so the correction must be its own
    -- update while the return is still open — exactly what
    -- resolveReturn already does.
    if v_owner and OLD.return_status = 'opened'
      and NEW.return_status = 'opened'
      and (NEW.return_reason like 'Seller fault%' or NEW.return_reason like 'Buyer fault%') then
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
      -- (M38) Regions are free text for ordinary sellers, so
      -- the same-city check compares trimmed and lowercased, like
      -- the app's rider check (shipping.js updateRiderDetails) —
      -- the exact comparison refused a same-city rider edit
      -- whenever the buyer typed the region with different case
      -- or spaces, and the app had already passed it.
      and lower(btrim(coalesce(OLD.ship_to_state, ''))) = lower(btrim(coalesce(v_listing_state, '')))
      and lower(btrim(coalesce(OLD.ship_to_country, v_listing_country))) = lower(btrim(coalesce(v_listing_country, '')))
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

-- §7) M52 §7 idempotency — the DO block that adds the two
-- return_shipping CHECK constraints is not re-runnable (no ADD
-- CONSTRAINT IF EXISTS; a second run errors 'constraint already
-- exists'). Each ADD is now guarded by a DO block that checks
-- pg_constraint for the name first. Only the guards change; the
-- constraints themselves (cost >= 0, gig_discount <= cost) and
-- the drop block above them are byte-identical to M52 §7.
-- ===========================================================================
do $$
declare
  r record;
begin
  for r in
    select conname from pg_constraint
    where conrelid = 'public.return_shipping'::regclass
      and contype = 'c'
      and (pg_get_constraintdef(oid) like '%CHECK ((cost > 0))%'
           or pg_get_constraintdef(oid) like '%CHECK ((gig_discount < cost))%')
  loop
    execute 'alter table public.return_shipping drop constraint ' || quote_ident(r.conname);
  end loop;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_constraint c
    join pg_class t on t.oid = c.conrelid
    where c.conname = 'return_shipping_cost_nonneg'
      and t.relname = 'return_shipping'
      and t.relnamespace = 'public'::regnamespace
  ) then
    alter table public.return_shipping
      add constraint return_shipping_cost_nonneg check (cost >= 0);
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_constraint c
    join pg_class t on t.oid = c.conrelid
    where c.conname = 'return_shipping_discount_le_cost'
      and t.relname = 'return_shipping'
      and t.relnamespace = 'public'::regnamespace
  ) then
    alter table public.return_shipping
      add constraint return_shipping_discount_le_cost check (gig_discount <= cost);
  end if;
end $$;

-- ===========================================================================

-- ===========================================================================
-- §8) M54 §8 — pm_validate_return_shipping_update(), carried forward
--   from supabase/milestone-54.sql §8 (the latest definition), verbatim.
-- ===========================================================================
create or replace function public.pm_validate_return_shipping_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  -- Once booked, or once either share is marked paid, the money
  -- record is frozen: cost, discount and shares cannot change.
  if OLD.booked_at is not null
    or OLD.buyer_paid_at is not null
    or OLD.seller_paid_at is not null then
    if NEW.cost is distinct from OLD.cost
      or NEW.gig_discount is distinct from OLD.gig_discount
      or NEW.buyer_share is distinct from OLD.buyer_share
      or NEW.seller_share is distinct from OLD.seller_share then
      raise exception 'This return is already booked or a share is paid — the split can no longer be changed.';
    end if;
  end if;
  -- (M53) A paid share's stamp is the payment-time record: once
  -- set it cannot be cleared or rewritten (the app's
  -- markReturnSharePaid is a no-op on a paid share since the
  -- morning deep check 2026-12-10; this is the server backstop
  -- for a direct API call). Setting a stamp from null is fine.
  if (OLD.buyer_paid_at is not null and NEW.buyer_paid_at is distinct from OLD.buyer_paid_at)
    or (OLD.seller_paid_at is not null and NEW.seller_paid_at is distinct from OLD.seller_paid_at) then
    raise exception 'This share is already marked paid — the payment time cannot be changed.';
  end if;

  -- Booking needs both shares in first, and a booked return stays
  -- booked (neither the stamp nor the reference can be cleared or
  -- rewritten afterwards).
  if NEW.booked_at is distinct from OLD.booked_at then
    if OLD.booked_at is not null then
      raise exception 'This return is already booked.';
    end if;
    if NEW.booked_at is not null
      -- (M54) (b) L3: a net-0 return (cost - gig_discount = 0)
      -- has two ₦0 shares — there is nothing to pay, so booking
      -- it must not need two 'paid' stamps for ₦0. The shares
      -- are 0/0 by the M53 equal-split CHECK.
      and (NEW.cost - NEW.gig_discount) <> 0
      and (NEW.buyer_paid_at is null or NEW.seller_paid_at is null) then
      raise exception 'Both shares must be marked paid before the return can be booked.';
    end if;
  end if;
  if OLD.booked_at is not null and NEW.booking_ref is distinct from OLD.booking_ref then
    raise exception 'This return is already booked — the booking reference cannot be changed.';
  end if;
  return NEW;
end;
$$;

-- ===========================================================================
-- §9a) M54 §9a — pm_validate_listing_values(), carried forward from
--   supabase/milestone-54.sql §9a (the latest definition) with ONLY
--   the (M55) change — see the (M55) mark inside.
-- ===========================================================================
create or replace function public.pm_validate_listing_values()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_expected_state text;
  v_cap numeric; -- (M54) M7: an integer cap overflows for LBP
  v_sym text;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  if TG_OP = 'INSERT' or NEW.price is distinct from OLD.price then
    -- (M53) L4: the cap was a raw ₦50,000,000 — a $40,000,000 USD
    -- listing passed it. The cap is ₦50,000,000 converted into
    -- the listing's own currency (same formula as maxPriceFor in
    -- listings.js / maxOfferFor in chat.js). The message names
    -- the cap in that currency's own symbol; the NGN message is
    -- unchanged.
    -- (M54) M7: the cap was computed as integer — for LBP
    -- (rate 0.02) it is 2,500,000,000, past the integer max, so
    -- the cast errored and NO LBP listing could be created at
    -- all. The cap is numeric now and compared without a cast.
    v_cap := greatest(1, round(50000000 / public.pm_currency_rate(coalesce(NEW.currency, 'NGN'))));
    select symbol into v_sym from public.currency_rates
      where currency = upper(btrim(coalesce(NEW.currency, '')));
    v_sym := coalesce(v_sym, NEW.currency, '₦');
    if NEW.price is null or NEW.price < 1 or NEW.price > v_cap then
      raise exception 'Price must be between % and %.',
        v_sym || '1', v_sym || to_char(v_cap, 'FM999,999,999,999'); -- (M54) L5: IRR/SOS cap 1,666,666,667 printed as ##########
    end if;
  end if;

  -- (M25) A student listing must keep its university: an UPDATE
  -- that deliberately nulls it would otherwise slip past the
  -- NULL-skip branch below (and the section 1 check, since
  -- country defaults to 'Nigeria' and is NOT NULL). Only
  -- reachable by a direct API call -- the app never nulls a
  -- university on update.
  if TG_OP = 'UPDATE' and OLD.university is not null and NEW.university is null then
    raise exception 'A student listing must keep its university.';
  end if;

  -- (M25) Ordinary sellers always have university NULL (student
  -- listings always carry one -- enforced by the listing insert
  -- trigger and the section 1 check), so skip the university->state
  -- mapping for them entirely: their state is free-text region,
  -- and the NOT NULL column constraint already guarantees it is
  -- present. Without this, the CASE below maps NULL to no state
  -- and raises 'Choose your university from the list.', vetoing
  -- every ordinary listing insert. When NEW.university is NOT
  -- NULL the student path below is unchanged.
  if (TG_OP = 'INSERT'
    or NEW.university is distinct from OLD.university
    or NEW.state is distinct from OLD.state)
    and NEW.university is not null then
    -- University -> state, copied exactly from UNIVERSITIES in
    -- src/lib/data.js (universityState() is the app-side mirror).
    v_expected_state := case NEW.university
      when 'University of Port Harcourt' then 'Rivers'
      when 'University of Lagos' then 'Lagos'
      when 'University of Ibadan' then 'Oyo'
      when 'Obafemi Awolowo University' then 'Osun'
      when 'University of Nigeria, Nsukka' then 'Enugu'
      when 'Ahmadu Bello University' then 'Kaduna'
      when 'University of Benin' then 'Edo'
      when 'University of Ilorin' then 'Kwara'
      when 'Lagos State University' then 'Lagos'
      when 'Federal University of Technology, Akure' then 'Ondo'
      when 'Federal University of Technology, Owerri' then 'Imo'
      when 'Federal University of Technology, Minna' then 'Niger'
      when 'Nnamdi Azikiwe University' then 'Anambra'
      when 'University of Calabar' then 'Cross River'
      when 'University of Jos' then 'Plateau'
      when 'Bayero University Kano' then 'Kano'
      when 'Rivers State University' then 'Rivers'
      when 'Delta State University' then 'Delta'
      when 'Enugu State University of Science and Technology' then 'Enugu'
      when 'Covenant University' then 'Ogun'
      else null
    end;
    if v_expected_state is null then
      raise exception 'Choose your university from the list.';
    end if;
    if NEW.state is distinct from v_expected_state then
      raise exception 'The state does not match that university.';
    end if;
  end if;

  if TG_OP = 'INSERT' or NEW.photos is distinct from OLD.photos then
    if NEW.photos is null
      or array_length(NEW.photos, 1) is null
      or array_length(NEW.photos, 1) < 1
      or array_length(NEW.photos, 1) > 4 then
      raise exception 'A listing needs 1 to 4 photos.';
    end if;
    if exists (
      select 1 from unnest(NEW.photos) p where p is null or btrim(p) = ''
    ) then
      raise exception 'A listing needs 1 to 4 photos.';
    end if;
    -- (M55) L3: photos must be the seller's own uploaded files —
    -- a direct API call could otherwise point a listing at any URL
    -- (another seller's photo, an external image) and the listing
    -- would render it as the seller's own. Each URL must live
    -- under listing-photos/<seller-id>/ and name an object that
    -- actually exists in the bucket. The app uploads first
    -- (uploadListingPhotos, listings.js) and inserts after, so
    -- genuine listings always pass.
    if exists (
      select 1 from unnest(NEW.photos) p
      where split_part(p, '?', 1) not like '%/listing-photos/' || NEW.seller_id::text || '/%'
        and split_part(p, '?', 1) not like 'listing-photos/' || NEW.seller_id::text || '/%'
    ) then
      raise exception 'A listing photo must be one you uploaded.';
    end if;
    if exists (
      select 1 from unnest(NEW.photos) p
      where not exists (
        select 1 from storage.objects o
        where o.bucket_id = 'listing-photos'
          and o.name = substring(split_part(p, '?', 1) from 'listing-photos/(.*)$')
      )
    ) then
      raise exception 'A listing photo must be one you uploaded.';
    end if;
  end if;

  if TG_OP = 'INSERT' or NEW.delivery_methods is distinct from OLD.delivery_methods then
    if NEW.delivery_methods is distinct from array['meetup']::text[]
      and NEW.delivery_methods is distinct from array['shipping']::text[] then
      raise exception 'Choose how the buyer gets it: meet in person or shipping.';
    end if;
  end if;

  if TG_OP = 'INSERT' or NEW.category is distinct from OLD.category then
    if NEW.category is null or NEW.category not in (
      'Phones & gadgets', 'Fashion', 'Books & study', 'Electronics',
      'Home & hostel', 'Beauty & care', 'Sports & fitness',
      'Food & snacks', 'Services', 'Tickets', 'Vehicles', 'Other'
    ) then
      raise exception 'Choose a category from the list.';
    end if;
  end if;

  if TG_OP = 'INSERT' or NEW.condition is distinct from OLD.condition then
    if NEW.condition is null or NEW.condition not in (
      'New', 'Like New', 'Good', 'Fair', 'Spoilt'
    ) then
      raise exception 'Choose a condition from the list.';
    end if;
  end if;

  return NEW;
end;
$$;

-- ===========================================================================
-- §9b) M54 §9b — pm_validate_message_insert(), carried forward from
--   supabase/milestone-54.sql §9b (the latest definition), verbatim.
-- ===========================================================================
create or replace function public.pm_validate_message_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_other uuid;
  v_buyer uuid;
  v_seller uuid;
  v_listing_id uuid;
  v_offer_price numeric; -- (M54) M7: the listing price is compared
  -- against the offer — an integer overflows for an LBP listing priced
  -- over 2,147,483,647 (the numeric cap allows 2,500,000,000), so every
  -- offer on one errored 'integer out of range' instead of passing.
  v_offer_currency text;
begin
  -- (M45) A new offer is ALWAYS born pending. The app
  -- inserts offers as pending (chat.js insertMessage),
  -- but nothing server-side enforced it: a direct API
  -- call could insert kind='offer' with
  -- offer_status='accepted' and any tiny amount, and the
  -- other side's chat renders it as "Confirmed — this is
  -- now the agreed price" from the row alone, even though
  -- no price was ever agreed. Money paid through the app
  -- is safe (Checkout charges conversations.agreed_price,
  -- which only respond_offer writes), but the victim could
  -- be tricked into paying CASH face-to-face at the fake
  -- price. Force pending here, before any early return,
  -- so no caller can plant an accepted offer.
  -- respond_offer still flips pending offers to
  -- accepted/declined through UPDATE, which this trigger
  -- never sees.
  if NEW.kind = 'offer' then
    NEW.offer_status := 'pending';
  end if;
  if auth.uid() is null then
    return NEW;
  end if;
  -- (Milestone 22) The old check never fired for a stranger: when
  -- the caller is neither buyer nor seller, the CASE falls through
  -- to the buyer, so v_other was non-null and no error was raised.
  -- Check membership directly (RLS backstops it live, but the
  -- trigger must not depend on that). v_other is still computed
  -- below for the blocked check.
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
    raise exception 'You cannot message this student.';
  end if;
  -- (M20 M-13) Server-side send limits: at most 1 message per 2
  -- seconds and 30 per minute, per conversation per sender. The
  -- app throttles per device (src/lib/chat.js); a direct API
  -- caller could otherwise flood a chat. Only plain messages and
  -- offers can be inserted — kind 'system' is never a user
  -- message (the messages table CHECK still lists it, but no app
  -- or team path inserts one).
  if NEW.kind not in ('text', 'offer') then
    raise exception 'A message must be a plain message or an offer.';
  end if;
  -- (M53) L1: the amount on an offer was never checked — a
  -- direct insert could plant a pending ₦999,999,999 offer, and
  -- accepting it set that agreed price (the chat banner promised
  -- a price checkout would never charge; a cash face-to-face
  -- payment could even follow it). An offer needs a whole-number
  -- amount over 0, no more than the asking price and no more
  -- than the ₦50,000,000 cap in the listing's currency (same
  -- bounds as sendOffer in chat.js). A plain text message
  -- carries no amount at all.
  if NEW.kind = 'text' and NEW.offer_amount is not null then
    raise exception 'A plain message carries no offer amount.';
  end if;
  if NEW.kind = 'offer' then
    if NEW.offer_amount is null or NEW.offer_amount <= 0 then
      raise exception 'An offer needs an amount over 0.';
    end if;
    select l.price, l.currency into v_offer_price, v_offer_currency
      from public.conversations c
      join public.listings l on l.id = c.listing_id
      where c.id = NEW.conversation_id;
    if v_offer_price is null then
      raise exception 'This item is no longer available — you cannot make an offer on it.';
    end if;
    if NEW.offer_amount > v_offer_price then
      raise exception 'That is above the asking price — offer that amount or less.';
    end if;
    -- (M54) M7: same integer overflow as the listing cap — an LBP
    -- offer could never be created. Numeric comparison, no cast.
    if NEW.offer_amount > greatest(1, round(50000000 / public.pm_currency_rate(coalesce(v_offer_currency, 'NGN')))) then
      raise exception 'That offer is above the listing cap.';
    end if;
  end if;

  if exists (
    select 1 from public.messages
    where conversation_id = NEW.conversation_id
      and sender_id = auth.uid()
      and created_at > now() - interval '2 seconds'
  ) then
    raise exception 'You are sending messages too fast — wait a moment and try again.';
  end if;
  if (select count(*) from public.messages
      where conversation_id = NEW.conversation_id
        and sender_id = auth.uid()
        and created_at > now() - interval '1 minute') >= 30 then
    raise exception 'Too many messages in this chat — slow down and try again in a minute.';
  end if;
  -- (M19) Later-rejected / flagged: no new messages in a chat
  -- where either side is no longer an approved, unflagged
  -- student — EXCEPT (M20 D-1) a plain text message coordinating
  -- an order that is already open between these two students.
  -- The exemption is deliberately narrow: kind 'text' ONLY (an
  -- offer is never exempt), the order must be for this
  -- conversation's listing, between these two participants
  -- either way round, and still open (reserved, paid, held,
  -- shipped or delivered). Offers, offer answers, pickup tickets
  -- and agreed prices stay gated — a later-rejected student
  -- cannot start anything new, they can only finish what is
  -- already moving. The blocked check above still applies: a
  -- blocked student cannot message even about an open order.
  select c.buyer_id, c.seller_id, c.listing_id
    into v_buyer, v_seller, v_listing_id
    from public.conversations c
    where c.id = NEW.conversation_id;
  if NEW.kind = 'text'
    and exists (
      select 1 from public.orders o
      where o.listing_id = v_listing_id
        and ((o.buyer_id = v_buyer and o.seller_id = v_seller)
             or (o.buyer_id = v_seller and o.seller_id = v_buyer))
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
    return NEW;
  end if;
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'New messages are paused — one of the students in this chat is no longer verified.';
  end if;
  return NEW;
end;
$$;

-- ===========================================================================
-- §10) M54 §10 — pm_validate_dispute_insert(), carried forward from
--   supabase/milestone-54.sql §10 (the latest definition), verbatim.
-- ===========================================================================
create or replace function public.pm_validate_dispute_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.status is distinct from 'open' then
    raise exception 'A new report always starts as open.';
  end if;

  -- (M52) The M51 dispute flow requires the buyer to tap "I agree"
  -- on the agreement page before filing — the app writes
  -- agreement_accepted_at (fileDispute, disputes.js), but the
  -- database never required it, so a direct insert could file a
  -- dispute the buyer never agreed to. This trigger fires on
  -- INSERT only, so disputes filed before M51 are unaffected.
  if NEW.agreement_accepted_at is null then
    raise exception 'Read the agreement and tap "I agree" before reporting a problem.';
  end if;
  -- (M54) L1: agreement_accepted_at is caller-supplied and was
  -- only null-checked — a future timestamp, or one from before
  -- the order existed, passed. The agreement is tapped in the
  -- app just before filing (fileDispute, disputes.js), so a
  -- genuine value is always between the order's creation and now.
  if NEW.agreement_accepted_at > now() then
    raise exception 'The agreement time cannot be in the future — tap "I agree" again.';
  end if;
  if exists (
    select 1 from public.orders
    where id = NEW.order_id
      and created_at > NEW.agreement_accepted_at
  ) then
    raise exception 'The agreement time cannot be before this order was placed.';
  end if;
  if NEW.category not in (
    'Item not as described',
    'Item never arrived',
    'Item damaged',
    'Wrong item',
    'Seller unresponsive',
    'Payment problem',
    'Other'
  ) then
    raise exception 'Choose what went wrong from the list.';
  end if;
  if NEW.explanation is null
    or char_length(btrim(NEW.explanation)) < 20
    or char_length(btrim(NEW.explanation)) > 2000 then
    raise exception 'Explain what happened in at least 20 characters (under 2,000).';
  end if;
  if NEW.email is null
    or char_length(btrim(NEW.email)) > 120
    or btrim(NEW.email) !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then
    raise exception 'Enter a valid email address so the team can reach you.';
  end if;
  -- (M36) The contact email must be the reporter's own sign-in
  -- email (case-insensitive): a report filed with someone
  -- else's email would send the team's reply to a stranger.
  if lower(btrim(NEW.email)) <> lower(btrim(coalesce(auth.jwt() ->> 'email', ''))) then
    raise exception 'Use the email address you signed in with so the team can reach you.';
  end if;
  -- (M20) A report can only be filed on an order that has been paid,
  -- held, shipped or delivered. A 'reserved' order has no money in
  -- it — filing there only freezes an order the buyer should be free
  -- to cancel.
  if not exists (
    select 1 from public.orders
    where id = NEW.order_id
      and status in ('paid', 'held', 'shipped', 'delivered')
  ) then
    raise exception 'A report can only be filed on an order that has been paid, held, shipped or delivered.';
  end if;
  -- (M37) Cash orders are settled face to face — there is no held
  -- money to freeze, so there is nothing for a dispute to do. The
  -- app refuses these before the form (Dispute.jsx) and the lib
  -- refuses them too (disputes.js fileDispute); this is the
  -- database backstop, so a direct insert cannot freeze a
  -- delivered cash order.
  if exists (
    select 1 from public.orders
    where id = NEW.order_id
      and payment_method = 'cash'
  ) then
    raise exception 'Cash orders are settled face to face — there is no held money to freeze. Email pulsemarketsupport@gmail.com with the order code and the team will look into it.';
  end if;
  -- (M53) L9: a dispute could be filed while a return was open —
  -- the return resolves first (the mirror of the return-open
  -- guard in pm_validate_order_update). A dispute resolved as
  -- release_full could otherwise never pay out until the team
  -- noticed the open return and rejected it.
  if exists (
    select 1 from public.orders o
    where o.id = NEW.order_id
      and coalesce(o.return_status, '') = 'opened'
  ) then
    raise exception 'This order has an open return — the PulseMarket team resolves it first.';
  end if;

  -- (M38) The reporter must be the order's buyer. The app refuses
  -- anyone else in fileDispute, and only the buyer can ever satisfy
  -- the verified-video check below — but the trigger is the last
  -- line of defence and should state the rule itself, so a future
  -- evidence change cannot reopen it.
  if not exists (
    select 1 from public.orders
    where id = NEW.order_id
      and buyer_id = NEW.reporter_id
  ) then
    raise exception 'Only the buyer of this order can report a problem with it.';
  end if;
  -- (M39) The reporter must also BE the caller: the check above
  -- only compares reporter_id to the order's buyer, so a seller
  -- could insert a dispute naming the buyer as reporter and — if
  -- a fresh verified dispute video by the buyer exists — pass the
  -- video check below and freeze the order. The app always files
  -- as the caller (fileDispute), so requiring reporter =
  -- auth.uid() cannot break a legit flow.
  if NEW.reporter_id is distinct from auth.uid() then
    raise exception 'The reporter must be the signed-in user.';
  end if;
  -- (Milestone 24) The video must be the REPORTER's: the old
  -- check accepted any verified dispute video on the order, so a
  -- report could ride on the other party's evidence.
  -- (M36) The video must be FRESH: recorded after the latest
  -- resolved dispute on this order (if any). A video from
  -- before the last resolution cannot be reused for a new
  -- report — the problem it shows was already dealt with.
  -- With no resolved dispute the max is NULL and any verified
  -- video by the reporter passes, exactly as before.
  if not exists (
    select 1 from public.evidence
    where order_id = NEW.order_id
      and kind = 'dispute'
      and verified = true
      and user_id = NEW.reporter_id
      and evidence.created_at > coalesce((
        select max(resolved_at) from public.disputes
        where order_id = NEW.order_id
      ), '-infinity'::timestamptz)
  ) then
    raise exception 'Add evidence first — record a short video of the problem in the app (dispute evidence, 10–20 seconds) before reporting it.';
  end if;
  return NEW;
end;
$$;

-- §11) REVOKE pm_evidence_object_readable from public; GRANT to
-- authenticated (L8). The function is SECURITY DEFINER and was
-- callable by anon (no grant/revoke in M20 §2). Anon reads fail
-- the storage policy anyway, so this only closes the entry point:
-- the function itself must not be reachable without a sign-in.
-- The storage SELECT policy that calls it is unchanged.
-- ===========================================================================
revoke execute on function public.pm_evidence_object_readable(text) from public;
grant execute on function public.pm_evidence_object_readable(text) to authenticated;

-- ===========================================================================

-- ===========================================================================
-- §13) M54 §13 — pm_validate_listing_update(), carried forward from
--   supabase/milestone-54.sql §13 (the latest definition), verbatim.
--   The companion bump_listing_view() is carried from M54 §13 (the
--   LIVE text: owner views never count, plus the view_bump flag).
--   (Patched 2026-12-12 morning deep check: the first build carried
--   the old milestone-20 version — no flag, no owner exclusion —
--   which would have refused every view bump. §2/§3/§15 likewise
--   restored verbatim from M54 (N1/N2/N4); M56 carries the same
--   text in §2/§3/§13/§14, so M56 still runs cleanly after.)
-- ===========================================================================
create or replace function public.pm_validate_listing_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;

  -- (0) (M54) L10: a view count used to go up by exactly one, by
  -- anyone — any RLS-authorized updater could bump views with no
  -- rate limit. Views now move only through the bump_listing_view
  -- RPC (one counted view per user/listing/day): the RPC sets the
  -- transaction-local flag below before its UPDATE, and only a
  -- flagged update may take this branch. NOTE the branch is
  -- gated, not deleted outright — the trigger fires for SECURITY
  -- DEFINER updates too and auth.uid() is still the caller inside
  -- one, so deleting it would refuse the RPC's own update and
  -- freeze view counts. Same pattern as 'pulsemarket.handoff_rpc'.
  if coalesce(current_setting('pulsemarket.view_bump', true) = 'true', false)
    and NEW.views = OLD.views + 1
    and NEW.id is not distinct from OLD.id
    and NEW.seller_id is not distinct from OLD.seller_id
    and NEW.seller_label is not distinct from OLD.seller_label
    and NEW.title is not distinct from OLD.title
    and NEW.description is not distinct from OLD.description
    and NEW.price is not distinct from OLD.price
    and NEW.condition is not distinct from OLD.condition
    and NEW.category is not distinct from OLD.category
    and NEW.university is not distinct from OLD.university
    and NEW.state is not distinct from OLD.state
    and NEW.ships_to is not distinct from OLD.ships_to
    and NEW.delivery_methods is not distinct from OLD.delivery_methods
    and NEW.courier is not distinct from OLD.courier
    and NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.photos is not distinct from OLD.photos
    and NEW.boost_tier is not distinct from OLD.boost_tier
    and NEW.boosted_until is not distinct from OLD.boosted_until
    and NEW.created_at is not distinct from OLD.created_at
    and NEW.status is not distinct from OLD.status
    -- (M28) country and currency were missing here: a views+1
    -- update could smuggle a country / currency change with it.
    and NEW.country is not distinct from OLD.country
    and NEW.currency is not distinct from OLD.currency
  then
    return NEW;
  end if;

  if auth.uid() = OLD.seller_id or public.pm_is_owner() then
    if NEW.id is distinct from OLD.id
      or NEW.seller_id is distinct from OLD.seller_id
      or NEW.seller_label is distinct from OLD.seller_label
      or NEW.university is distinct from OLD.university
      or NEW.state is distinct from OLD.state
      or NEW.views is distinct from OLD.views
      or NEW.created_at is distinct from OLD.created_at
      -- (M28) country and currency were missing here too: the
      -- seller could rewrite them freely, including mid-order —
      -- breaking country filtering, the same-city rider rule and
      -- the currency of future orders (M26 anchors an order's
      -- currency to its listing's). The DB-13 open-order freeze
      -- list below does not mention them either, so this lock is
      -- the one that covers them.
      -- (M30) country and currency are NO LONGER in this list:
      -- they have their own check just below, which the team
      -- bypasses (see there). A seller still cannot change them.
    then
      raise exception 'A listing''s seller, university, state and view count cannot be changed.';
    end if;
    -- (M30) Country and currency are immutable for the seller, but
    -- the TEAM may correct a wrong value from the app (a listing
    -- created with the wrong country/currency could otherwise only
    -- be fixed via the SQL Editor). Same shape as the status
    -- allowlist and the DB-13 freeze below, which the team also
    -- bypasses so a bad state can always be fixed by hand.
    if not public.pm_is_owner()
      and (NEW.country is distinct from OLD.country
        or NEW.currency is distinct from OLD.currency)
    then
      raise exception 'A listing''s country and currency cannot be changed.';
    end if;
    if NEW.status not in ('active', 'reserved', 'sold') then
      raise exception 'A listing status can only be active, reserved or sold.';
    end if;
    -- (M20 SQL-13) Status moves follow the allowlist: 'sold' is
    -- terminal; an active listing can only be reserved; a reserved
    -- listing can only go back to active or be marked sold. The
    -- team bypasses this so a bad state can always be fixed by
    -- hand. ('delisted' is not a storable status — the listings
    -- table CHECK only allows active / reserved / sold — so no
    -- delisted transition is listed here.) This only fires when the
    -- status actually moves, so ordinary edits to a sold listing's
    -- description are unaffected.
    if NEW.status is distinct from OLD.status and not public.pm_is_owner() then
      if OLD.status = 'sold' then
        raise exception 'A sold listing cannot change status.';
      end if;
      if OLD.status = 'active' and NEW.status <> 'reserved' then
        raise exception 'An active listing can only be reserved.';
      end if;
      if OLD.status = 'reserved' and NEW.status not in ('active', 'sold') then
        raise exception 'A reserved listing can only go back to active or be marked sold.';
      end if;
    end if;
    -- (Milestone 23) A status move by the seller is refused while an
    -- order is open on the listing — the order flows move the status
    -- themselves. The app guards this in ListingDetail and Dashboard
    -- (Milestone 22), but this trigger's seller branch never
    -- checked it, so a direct call could mark a listing Sold while
    -- the buyer's order and held money were still live (and a later
    -- cancel would silently flip it back to active). The team
    -- bypasses this, so a bad state can always be fixed by hand.
    -- 'Open' is reserved/paid/held/shipped/delivered. A delivered
    -- order still has held money live (the release has not happened
    -- yet), so it counts as open here — release_order() flips the
    -- listing to 'sold' itself when the money moves. A released
    -- order is not open at all, so marking sold after a release
    -- still works.
    if not public.pm_is_owner()
      and NEW.status is distinct from OLD.status
      and exists (
        select 1 from public.orders o
        where o.listing_id = OLD.id
          and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
      ) then
      raise exception 'This listing has an open order — its status moves with the order, not by hand.';
    end if;
    -- (Milestone 23) These four checks used to run on EVERY seller
    -- or team update, not only when a boost changed — so 24h
    -- after a boost expired, the seller could not edit their own
    -- listing at all (every update hit "A boost can last at most
    -- 72 hours"). They now run only when a boost column actually
    -- changes. An expired boost left on the row is harmless: the
    -- app treats it as not-live, and buying a new boost overwrites
    -- it. (Same rule pm_validate_listing_values already uses: only
    -- validate a column that actually changed, so an old row with
    -- a stale value is never blocked from an unrelated edit.)
    if NEW.boost_tier is distinct from OLD.boost_tier
      or NEW.boosted_until is distinct from OLD.boosted_until then
      if NEW.boost_tier is not null and NEW.boost_tier not in (500, 1000) then
        raise exception 'Unknown boost tier.';
      end if;
      if NEW.boosted_until is not null
        and (NEW.boosted_until < now() or NEW.boosted_until > now() + interval '72 hours')
      then
        raise exception 'A boost can last at most 72 hours from now.';
      end if;
      -- (F6) A boost is a tier AND an expiry, together — and the
      -- expiry must match the tier that was paid for.
      if (NEW.boost_tier is null) <> (NEW.boosted_until is null) then
        raise exception 'A boost needs both a tier and an expiry.';
      end if;
      if NEW.boost_tier = 500 and NEW.boosted_until > now() + interval '25 hours' then
        raise exception 'A 500 naira boost lasts 24 hours.';
      end if;
      if NEW.boost_tier = 1000 and NEW.boosted_until > now() + interval '73 hours' then
        raise exception 'A 1,000 naira boost lasts 72 hours.';
      end if;
    end if;
    -- (DB-13) While an order is open on this listing, its photos,
    -- title, price and delivery details are frozen — the buyer
    -- bought on what they saw. Status flips and description /
    -- condition edits stay allowed.
    -- (M21) 'Open' means a live order. A released or refunded order
    -- used to freeze the listing for ever; it no longer does.
    -- (Milestone 24) The team bypasses this freeze: before this,
    -- the team could not fix a listing's photos, title or price
    -- while an order was open on it, so a bad state could only be
    -- fixed outside the app.
    if (NEW.photos is distinct from OLD.photos
        or NEW.title is distinct from OLD.title
        or NEW.price is distinct from OLD.price
        or NEW.delivery_methods is distinct from OLD.delivery_methods
        or NEW.courier is distinct from OLD.courier
        or NEW.meetup_spot is distinct from OLD.meetup_spot
        or NEW.ships_to is distinct from OLD.ships_to)
      and not public.pm_is_owner()
      and exists (
        select 1 from public.orders o
        where o.listing_id = OLD.id
          and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
      ) then
      raise exception 'This listing has an open order — its photos, title, price and delivery details cannot be changed.';
    end if;
    -- (M53) H4: a SOLD listing's deal is done — the DB-13 freeze
    -- above only fires while an order is open, so once the order
    -- is released the seller could rewrite the price / title /
    -- photos a dispute team would then read. A sold listing's
    -- deal fields are frozen for the seller for good (the team
    -- can still fix a bad state by hand).
    if (NEW.photos is distinct from OLD.photos
        or NEW.title is distinct from OLD.title
        or NEW.price is distinct from OLD.price
        or NEW.delivery_methods is distinct from OLD.delivery_methods
        or NEW.courier is distinct from OLD.courier
        or NEW.meetup_spot is distinct from OLD.meetup_spot
        or NEW.ships_to is distinct from OLD.ships_to)
      and not public.pm_is_owner()
      and OLD.status = 'sold' then
      raise exception 'A sold listing''s photos, title, price and delivery details cannot be changed.';
    end if;

    return NEW;
  end if;

  if NEW.id is distinct from OLD.id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.seller_label is distinct from OLD.seller_label
    or NEW.title is distinct from OLD.title
    or NEW.description is distinct from OLD.description
    or NEW.price is distinct from OLD.price
    or NEW.condition is distinct from OLD.condition
    or NEW.category is distinct from OLD.category
    or NEW.university is distinct from OLD.university
    or NEW.state is distinct from OLD.state
    or NEW.ships_to is distinct from OLD.ships_to
    or NEW.delivery_methods is distinct from OLD.delivery_methods
    or NEW.courier is distinct from OLD.courier
    or NEW.meetup_spot is distinct from OLD.meetup_spot
    or NEW.photos is distinct from OLD.photos
    or NEW.boost_tier is distinct from OLD.boost_tier
    or NEW.boosted_until is distinct from OLD.boosted_until
    or NEW.views is distinct from OLD.views
    or NEW.created_at is distinct from OLD.created_at
    -- (M29) country and currency were missing here: the seller
    -- branch and the views branch were locked in M28, but this
    -- non-seller branch was not — an order participant could
    -- smuggle either change along with a status flip.
    or NEW.country is distinct from OLD.country
    or NEW.currency is distinct from OLD.currency
  then
    raise exception 'Only the seller can edit this listing — an order participant may only change its status.';
  end if;
  if NEW.status not in ('active', 'reserved', 'sold') then
    raise exception 'A listing status can only be active, reserved or sold.';
  end if;
  -- (Milestone 22) A non-seller may only move the status as part of
  -- an order flow, and the move must match their own order's state:
  -- 'reserved' while their order is reserved/paid (placing it),
  -- 'sold' once it is delivered/released (delivery / release), and
  -- 'active' once it is cancelled/refunded and no other order is
  -- still open. The old check only asked for SOME order linking the
  -- caller to the listing — any status, any age — so a buyer from a
  -- cancelled order months ago could flip a live listing to 'sold'
  -- or free a reserved one mid-order. The app enforces the same
  -- mapping in updateListing().
  if NEW.status = 'reserved' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id and o.buyer_id = auth.uid()
        and o.status in ('reserved', 'paid')
    ) then
      raise exception 'Only the buyer of a reserved or paid order for this listing can mark it reserved.';
    end if;
  elsif NEW.status = 'sold' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id and o.buyer_id = auth.uid()
        and o.status in ('delivered', 'released')
    ) then
      raise exception 'Only the buyer of a delivered or released order for this listing can mark it sold.';
    end if;
  elsif NEW.status = 'active' then
    if not exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id and o.buyer_id = auth.uid()
        and o.status in ('cancelled', 'refunded')
    ) then
      raise exception 'Only the buyer of a cancelled or refunded order for this listing can put it back to active.';
    end if;
    if exists (
      select 1 from public.orders o
      where o.listing_id = OLD.id
        and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
    ) then
      raise exception 'This listing still has an open order — it cannot go back to active yet.';
    end if;
  end if;
  -- (M20 SQL-13) Same status allowlist for order participants.
  if NEW.status is distinct from OLD.status then
    if OLD.status = 'sold' then
      raise exception 'A sold listing cannot change status.';
    end if;
    if OLD.status = 'active' and NEW.status <> 'reserved' then
      raise exception 'An active listing can only be reserved.';
    end if;
    if OLD.status = 'reserved' and NEW.status not in ('active', 'sold') then
      raise exception 'A reserved listing can only go back to active or be marked sold.';
    end if;
  end if;
  return NEW;
end;
$$;

create or replace function public.bump_listing_view(p_listing_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_seller uuid;
begin
  if p_listing_id is null then
    raise exception 'A view needs a listing.';
  end if;
  if auth.uid() is null then
    raise exception 'Sign in to view a listing.';
  end if;
  select seller_id into v_seller
  from public.listings
  where id = p_listing_id;
  if not found then
    raise exception 'Listing not found.';
  end if;
  -- The owner's own views never count.
  if v_seller = auth.uid() then
    return;
  end if;
  insert into public.listing_views (listing_id, user_id, viewed_on)
  values (p_listing_id, auth.uid(), current_date)
  on conflict (listing_id, user_id, viewed_on) do nothing;
  if found then
    -- (M54) L10: tell pm_validate_listing_update() this bump comes
    -- from the RPC, not from a direct API update. Transaction-
    -- local, dies with the transaction, cannot be set via the API.
    perform set_config('pulsemarket.view_bump', 'true', true);
    update public.listings
    set views = views + 1
    where id = p_listing_id;
  end if;
end;
$$;

-- §14) storage.objects BEFORE DELETE trigger: refuse deleting a
-- file still referenced by a live row.
-- A direct storage-API remove() could delete a verified unboxing
-- video, packing video, waybill / receipt photo, handoff photo or
-- checkpoint photo AFTER the row guards were added (M14/M22/M53
-- guard the ROWS, not the files). Legitimate cleanup still works:
-- deleteEvidence (evidence.js) deletes the ROW first, then the
-- file, and every other remove() in the app is orphan cleanup for
-- a file no row points at yet (failed upload / failed row save in
-- evidence.js, handoff.js, shipping.js). The match is by URL
-- suffix, the same shape as pm_evidence_object_readable (M20 §2):
-- the stored URL is the public-URL form ending in the object path
-- (or a bare path), with an optional ?token= after it on signed
-- URLs. No terminal-state skip: a resolved dispute's video is
-- still the record of what was reported, so it stays too. Team
-- fixes via the SQL Editor (no JWT) stay exempt, like every other
-- trigger in this codebase.
-- ===========================================================================
create or replace function public.pm_refuse_referenced_evidence_delete()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_url text;
begin
  if auth.uid() is null then
    return OLD;
  end if;
  -- (M55) L2: the guard covered only 'evidence-media' — a direct
  -- storage-API remove() could delete a verification ID photo or
  -- a listing photo while the row still pointed at it. Verification
  -- columns hold bare paths ('<uid>/front-<ts>.jpg'), listing
  -- photos hold public URLs; the match is the same URL-suffix
  -- shape as the evidence check below. Legitimate cleanup still
  -- works: every app remove() on these buckets is orphan cleanup
  -- for a file no row points at yet (failed upload / failed row
  -- save in listings.js, Verify.jsx — with a row re-check before
  -- removing on timeout), and deleteListing never removes photo
  -- files at all.
  if OLD.bucket_id = 'verification-ids' then
    if exists (
      select 1 from public.verifications v
      where (v.id_front_url is not null
          and (split_part(v.id_front_url, '?', 1) = OLD.name
            or (position('/verification-ids/' || OLD.name in split_part(v.id_front_url, '?', 1)) > 0
              and right(split_part(v.id_front_url, '?', 1), length(OLD.name)) = OLD.name)))
        or (v.id_back_url is not null
          and (split_part(v.id_back_url, '?', 1) = OLD.name
            or (position('/verification-ids/' || OLD.name in split_part(v.id_back_url, '?', 1)) > 0
              and right(split_part(v.id_back_url, '?', 1), length(OLD.name)) = OLD.name)))
        or (v.face_photo_url is not null
          and (split_part(v.face_photo_url, '?', 1) = OLD.name
            or (position('/verification-ids/' || OLD.name in split_part(v.face_photo_url, '?', 1)) > 0
              and right(split_part(v.face_photo_url, '?', 1), length(OLD.name)) = OLD.name)))
        or (v.gov_id_front_url is not null
          and (split_part(v.gov_id_front_url, '?', 1) = OLD.name
            or (position('/verification-ids/' || OLD.name in split_part(v.gov_id_front_url, '?', 1)) > 0
              and right(split_part(v.gov_id_front_url, '?', 1), length(OLD.name)) = OLD.name)))
    ) then
      raise exception 'That file is still the ID photo for a verification — delete the verification record first.';
    end if;
    return OLD;
  end if;
  if OLD.bucket_id = 'listing-photos' then
    if exists (
      select 1 from public.listings l, unnest(l.photos) ph
      where ph is not null
        and (split_part(ph, '?', 1) = OLD.name
          or (position('/listing-photos/' || OLD.name in split_part(ph, '?', 1)) > 0
            and right(split_part(ph, '?', 1), length(OLD.name)) = OLD.name))
    ) then
      raise exception 'That file is still a photo for a listing — delete the listing first.';
    end if;
    return OLD;
  end if;
  if OLD.bucket_id is distinct from 'evidence-media' then
    return OLD;
  end if;
  -- v_url is the stored URL with any ?token= stripped, so a signed
  -- URL matches its object the same way a public URL does.
  if exists (
    select 1 from public.evidence e
    where e.url is not null
      and (split_part(e.url, '?', 1) = OLD.name
        or (position('/evidence-media/' || OLD.name in split_part(e.url, '?', 1)) > 0
          and right(split_part(e.url, '?', 1), length(OLD.name)) = OLD.name))
  ) or exists (
    select 1 from public.orders o
    where (o.handoff_photo_buyer is not null
        and (split_part(o.handoff_photo_buyer, '?', 1) = OLD.name
          or (position('/evidence-media/' || OLD.name in split_part(o.handoff_photo_buyer, '?', 1)) > 0
            and right(split_part(o.handoff_photo_buyer, '?', 1), length(OLD.name)) = OLD.name)))
      or (o.handoff_photo_seller is not null
        and (split_part(o.handoff_photo_seller, '?', 1) = OLD.name
          or (position('/evidence-media/' || OLD.name in split_part(o.handoff_photo_seller, '?', 1)) > 0
            and right(split_part(o.handoff_photo_seller, '?', 1), length(OLD.name)) = OLD.name)))
      or (o.waybill_photo is not null
        and (split_part(o.waybill_photo, '?', 1) = OLD.name
          or (position('/evidence-media/' || OLD.name in split_part(o.waybill_photo, '?', 1)) > 0
            and right(split_part(o.waybill_photo, '?', 1), length(OLD.name)) = OLD.name)))
      or (o.receipt_photo is not null
        and (split_part(o.receipt_photo, '?', 1) = OLD.name
          or (position('/evidence-media/' || OLD.name in split_part(o.receipt_photo, '?', 1)) > 0
            and right(split_part(o.receipt_photo, '?', 1), length(OLD.name)) = OLD.name)))
  ) or exists (
    select 1 from public.shipping_checkpoints c
    where c.photo is not null
      and (split_part(c.photo, '?', 1) = OLD.name
        or (position('/evidence-media/' || OLD.name in split_part(c.photo, '?', 1)) > 0
          and right(split_part(c.photo, '?', 1), length(OLD.name)) = OLD.name))
  ) then
    raise exception 'That file is still the evidence for an order — delete the evidence record first.';
  end if;
  return OLD;
end;
$$;
drop trigger if exists pm_refuse_referenced_evidence_delete_trg on storage.objects;
create trigger pm_refuse_referenced_evidence_delete_trg
  before delete on storage.objects
  for each row execute function public.pm_refuse_referenced_evidence_delete();

-- ===========================================================================

-- ===========================================================================
-- §15a) M54 §15a — pm_validate_pickup_insert(), carried forward from
--   supabase/milestone-54.sql §15a (the latest definition), verbatim.
-- ===========================================================================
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
  -- (M28) The spot list never grew past the 5 campus spots, while
  -- the M25 order insert allows 9 (incl. Police station, Bank
  -- branch, Shopping mall, Busy public place). An ordinary user who
  -- ordered with a generic spot got their pickup ticket refused —
  -- a false positive blocking an honest non-student flow. Same 9
  -- spots as the order insert (milestone-25.sql, order trigger).
  if NEW.meetup_spot not in (
    'University main gate',
    'Student centre / SUG building',
    'Campus library entrance',
    'Faculty building lobby',
    'Hostel common area (daytime)',
    'Police station',
    'Bank branch',
    'Shopping mall',
    'Busy public place (daytime only)'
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
  -- (M54) The date check above is only the DAY: at 15:00 a meetup
  -- could still be scheduled for today at 08:00 when the device
  -- clock is slow (the app checks this on the device clock,
  -- schedulePickup in chat.js). The server clock decides here.
  -- The entered time is read as UTC (the table stores text, no
  -- zone), so for a WAT user this is up to 1 hour lenient — a
  -- meetup less than an hour in the past can still pass; the
  -- app-side check is the precise one.
  if (NEW.date::date + NEW.time::time) <= now() then
    raise exception 'That time has already passed today — pick a later time or another day.';
  end if;
  return NEW;
end;
$$;

-- ===========================================================================
-- §15b) M54 §15b — pm_validate_pickup_update(), carried forward from
--   supabase/milestone-54.sql §15b (the latest definition), verbatim.
-- ===========================================================================
create or replace function public.pm_validate_pickup_update()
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
  -- (M20) A ticket belongs to its conversation and order — it can
  -- never be re-pointed at a different chat.
  if NEW.conversation_id is distinct from OLD.conversation_id
    or NEW.order_id is distinct from OLD.order_id then
    raise exception 'A pickup ticket cannot be moved to another conversation or order.';
  end if;
  -- (Milestone 23) The participation check runs BEFORE the
  -- status-only early return below: the old order let a
  -- status-only change (scheduled -> done/cancelled) skip the
  -- participation check entirely, so a stranger could flip a
  -- ticket's status. The M19 comment says status-only changes
  -- skip the *verification* gate; skipping the *participation*
  -- check as well was never the intent.
  if not exists (
    select 1 from public.conversations
    where id = NEW.conversation_id
      and (buyer_id = auth.uid() or seller_id = auth.uid())
  ) then
    raise exception 'You are not part of this conversation.';
  end if;
  if NEW.meetup_spot is not distinct from OLD.meetup_spot
    and NEW.date is not distinct from OLD.date
    and NEW.time is not distinct from OLD.time then
    return NEW;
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
  -- (M19) Later-rejected / flagged: a meetup cannot be re-planned
  -- in a chat where either side is no longer an approved,
  -- unflagged student.
  select c.buyer_id, c.seller_id into v_buyer, v_seller
    from public.conversations c
    where c.id = NEW.conversation_id;
  if not public.pm_chat_verification_ok(v_buyer, v_seller) then
    raise exception 'You cannot plan a meetup with this student — one of the students in this chat is no longer verified.';
  end if;
  -- (M36) Same 9 spots as the insert trigger (M28) and the
  -- order insert (M25): the 4 generic spots were missing here,
  -- so re-planning a pickup at a generic spot was refused.
  if NEW.meetup_spot not in (
    'University main gate',
    'Student centre / SUG building',
    'Campus library entrance',
    'Faculty building lobby',
    'Hostel common area (daytime)',
    'Police station',
    'Bank branch',
    'Shopping mall',
    'Busy public place (daytime only)'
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
  -- (M54) The date check above is only the DAY: at 15:00 a meetup
  -- could still be scheduled for today at 08:00 when the device
  -- clock is slow (the app checks this on the device clock,
  -- schedulePickup in chat.js). The server clock decides here.
  -- The entered time is read as UTC (the table stores text, no
  -- zone), so for a WAT user this is up to 1 hour lenient — a
  -- meetup less than an hour in the past can still pass; the
  -- app-side check is the precise one.
  if (NEW.date::date + NEW.time::time) <= now() then
    raise exception 'That time has already passed today — pick a later time or another day.';
  end if;
  return NEW;
end;
$$;

-- ===========================================================================
-- §16) pm_refuse_forged_notify_markers() (NEW, M55 M1) — only the team
--   may insert a '*_notified' security_log marker.
-- ===========================================================================
-- ===========================================================================
-- §16) pm_refuse_forged_notify_markers() (NEW, M55 M1) — a BEFORE
-- INSERT trigger on security_log: only the team may write a
-- '*_notified' marker row.
-- The markers are the dedup the team's confirm / release /
-- dispute-resolve flows read before notifying (hasConfirmNotice,
-- hasReleaseNotice in orders.js, the dispute read in disputes.js)
-- — a forged marker makes the team skip the genuine notice, so the
-- other side never hears that money was held, released or
-- refunded. The insert policy only requires user_id null-or-self +
-- order participation, so any order participant could plant one.
-- Genuine markers are all written by team code (confirmReceipt,
-- resolveReturn) or best-effort try/catch (release_notified,
-- paid_notified, delivery_notified in orders.js) — a refused
-- marker there only risks a duplicate notice, never a blocked
-- money move. The whitelist (§18) must list every marker action or
-- the team's own markers fail the CHECK instead.
-- ===========================================================================
create or replace function public.pm_refuse_forged_notify_markers()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if right(NEW.action, 9) = '_notified' and not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can record a notification marker.';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_refuse_forged_notify_markers_trg on public.security_log;
create trigger pm_refuse_forged_notify_markers_trg
  before insert on public.security_log
  for each row execute function public.pm_refuse_forged_notify_markers();


-- ===========================================================================
-- §17) set_confirmed_shipping_fee() (NEW, M55 M2) — team-only re-price
--   of shipping_fee + total on a reserved/paid shipping order.
-- ===========================================================================
-- ===========================================================================
-- §17) set_confirmed_shipping_fee() (NEW, M55 M2) — the team re-price
-- step for an international order (no fee shown at checkout) or a
-- domestic "far" estimate. The total grows by the fee, so the buyer
-- tops up the difference before the team confirms the transfer.
-- Before this, the fee could not be booked anywhere: shipping_fee is
-- set once at insert and confirmReceipt refuses any amount above the
-- order total, so the extra sat off-ledger. Team-only
-- (pm_is_owner); the update itself is exempted from
-- pm_validate_order_update §1 by the transaction-local flag below —
-- the trigger still refuses any OTHER field change in the same
-- update, and the arithmetic (total = old total - old fee + new
-- fee) is checked there too. Returns the new total. The Admin page
-- notifies the buyer to top up after this returns.
-- ===========================================================================
create or replace function public.set_confirmed_shipping_fee(p_order_id uuid, p_fee integer)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_new_total integer;
begin
  if not public.pm_is_owner() then
    raise exception 'Only the PulseMarket team can set the shipping fee.';
  end if;
  if p_fee is null or p_fee <= 0 then
    raise exception 'Enter a shipping fee over 0.';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'Order not found.';
  end if;
  if v_order.delivery_method <> 'shipping' then
    raise exception 'Only shipping orders have a shipping fee to confirm.';
  end if;
  if v_order.payment_method = 'cash' then
    raise exception 'Cash orders are settled face to face — there is no shipping fee to confirm.';
  end if;
  if v_order.status not in ('reserved', 'paid') then
    raise exception 'The shipping fee can only be set before the money is held — this order is already past that.';
  end if;
  if p_fee = v_order.shipping_fee then
    raise exception 'That is already the shipping fee on this order.';
  end if;
  v_new_total := v_order.total - coalesce(v_order.shipping_fee, 0) + p_fee;
  perform set_config('pulsemarket.shipping_fee_rpc', 'true', true);
  update public.orders
    set shipping_fee = p_fee, total = v_new_total
    where id = p_order_id;
  insert into public.security_log (user_id, order_id, action, detail)
  values (auth.uid(), p_order_id, 'shipping_fee_set',
          'Shipping fee set to ' || p_fee || ' for order ' || v_order.code
          || ' — total is now ' || v_new_total || '.');
  return v_new_total;
end;
$$;
revoke execute on function public.set_confirmed_shipping_fee(uuid, integer) from public;
grant execute on function public.set_confirmed_shipping_fee(uuid, integer) to authenticated;


-- ===========================================================================
-- §18) security_log action whitelist widening (NEW, M55 M1) — carries
--   the M51 §3 list and adds the marker actions + 'shipping_fee_set'.
-- ===========================================================================
-- ===========================================================================
-- §18) security_log action whitelist widening (NEW, M55 M1) — carries
-- the M51 §3 list verbatim and adds the three marker actions the
-- app writes that it never listed ('confirm_notified',
-- 'paid_notified', 'delivery_notified' — the M36 live whitelist
-- listed NO marker action at all, so every marker insert failed
-- the CHECK and was silently swallowed by the app's try/catch: the
-- dedup reads never saw a marker, so a retried confirm / release /
-- delivery could notify twice) plus 'shipping_fee_set' for the new
-- §17 RPC's audit row. The §16 trigger is what stops a participant
-- forging a marker — widening the list alone would have opened
-- that forgery; the two sections go together.
-- ===========================================================================
do $$
begin
  alter table public.security_log
    drop constraint if exists security_log_action_whitelist;
  alter table public.security_log
    add constraint security_log_action_whitelist
    check (action in (
      'wrong_code', 'handoff_locked',
      'delivery_blocked', 'release_blocked', 'handoff_unlocked',
      'dispute_filed', 'dispute_resolved',
      'paid_order_cancelled', 'reserved_order_cancelled',
      'handoff_confirmed', 'reserved_order_expired',
      'dispute_resolved_notified', 'release_notified',
      'partial_release', 'seller_flagged', 'seller_unflagged',
      'return_shipping_set', 'return_share_paid', 'return_booked',
      'confirm_notified', 'paid_notified', 'delivery_notified',
      'shipping_fee_set'
    )) not valid;
exception when duplicate_object then
  null;
end $$;


-- §12) Revoke EXECUTE on all `returns trigger` SECURITY DEFINER
-- functions from public (L9 hygiene). A trigger function is only
-- ever invoked by its trigger — trigger execution does not need
-- the caller's EXECUTE privilege — so revoking the direct-call
-- entry point cannot break any trigger. Any direct RPC-style call
-- to one of these functions was never a supported path (they all
-- take a trigger row, not app arguments). The DO block finds them
-- in pg_proc, so it covers every trigger function live, including
-- ones added by later milestones. (Repo count at build time: 43 — M55 adds pm_refuse_forged_notify_markers.)
-- PLACEMENT: this block is emitted LAST in the file, after §13 /
-- §14 / §15 — a pg_proc loop only sees functions already defined,
-- so running it here at §12 would have missed the NEW §14
-- function (pm_refuse_referenced_evidence_delete) defined below.
-- ===========================================================================
do $$
declare
  r record;
begin
  for r in
    select p.oid::regprocedure as fn
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prorettype = 'trigger'::regtype
      and p.prosecdef
  loop
    execute 'revoke execute on function ' || r.fn || ' from public';
  end loop;
end $$;

-- ===========================================================================

-- ===========================================================================
-- MANUAL V-TESTS (run after M55, in the SQL Editor, as a signed-in
-- test user — replace the ids with real ones from the live tables).
--   V1 — §0/§1 H1: 'Money is now held', 'Money has been held',
--     'Money-held', "Money's held" and a verbatim copy of the
--     team's buyer body ('Your transfer for order PM-X arrived —
--     the money is now held.') are all refused as kind 'order' on
--     a reserved order; 'Money is held' is refused too; the genuine
--     team 'Money held' still lands.
--   V2 — §1 H2: 'Mone<U+0301>y held', 'Money<U+FE0F>held',
--     'Money<U+E0001>held', math-bold '𝐌𝐨𝐧𝐞𝐲 held', dotless-ı
--     'money held' with 'ı', long-s 'ſ' in 'releaſed', and
--     'canceIled' / 'cance11ed' are all refused on a reserved
--     order; the genuine team notices still land.
--   V3 — §1 H3 (unchanged): the honest markPaid body with the exact
--     total (₦5,425 on a ₦5,425 paid order) lands; ₦54,250 is
--     refused; an LBP markPaid body ('LL5,425') lands; a markPaid
--     body with total ₦1,750 lands (the '1' is not folded).
--   V4 — §1 H1: 'Delivery is confirmed' / 'Order is cancelled' on
--     a merely shipped order are refused; on a delivered /
--     cancelled order they land.
--   V5 — §5 L1: 61 verify_seller_code wrong attempts across
--     orders in a minute are refused after the 60th; 5 wrong
--     attempts on one order still lock it.
--   V6 — §6/§17 M2: set_confirmed_shipping_fee on a 'reserved'
--     international order (fee 0 → 7,500) returns the new total
--     and the order shows fee 7,500 / total +7,500; the same call
--     on a 'held' order is refused; on a cash order is refused;
--     a direct UPDATE of shipping_fee/total without the flag is
--     refused; a direct UPDATE that changes item_price AND the fee
--     with the flag set is refused.
--   V7 — §9a L3: a listing insert with a photo URL under another
--     seller's folder is refused; with a URL naming no object in
--     the bucket is refused; with the seller's own uploaded photo
--     lands.
--   V8 — §14 L2: storage remove() of a file a verifications row
--     points at is refused; of a file a listings.photos entry
--     points at is refused; after the row is gone, the same
--     remove() succeeds.
--   V9 — §16/§18 M1: as a buyer, inserting a 'release_notified'
--     marker is refused; as the team it lands; 'confirm_notified'
--     as the team lands (it was missing from the whitelist); a
--     bogus action is still refused by the whitelist.
--   V10 — §18: 'shipping_fee_set' inserts land (team RPC path).
--   V11 — §12: run M55 a second time — expect it to complete with
--     no error (idempotent); trigger functions still fire after
--     the revoke (e.g. a non-seller updating a listing's price is
--     still refused).
--   V12 — App S4: recordReturnShipping with cost 7,000 and GIG
--     discount 7,000 lands (net-0, shares 0/0) and books without
--     paid stamps; discount 7,001 is refused.
-- ===========================================================================
