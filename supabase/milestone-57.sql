-- =====================================================================
-- Milestone 57 — night deep check 2026-12-12 fixes.
-- DO NOT RUN until Richard approves in chat. Code first, then SQL.
-- Run ONCE in the Supabase SQL Editor (whole file). Idempotent:
-- safe to re-run. NEVER re-run M31-M56 or pin-lock.sql after this.
-- Before running, check no two orders share a normalised waybill:
--   select upper(regexp_replace(waybill_number,'[^A-Za-z0-9]','','g')), count(*)
--   from public.orders where coalesce(waybill_number,'') <> ''
--   group by 1 having count(*) > 1;
-- (rows there would block the §10 index — tell Richard, do not force.)
-- =====================================================================

-- §1) agreed_terms guard: either participant could rewrite/null the
-- deal snapshot directly (the M40 column revoke does not remove a
-- table-level UPDATE grant). Only respond_offer (flagged) or the
-- clear-both shape (price + terms nulled together) may change it.
create or replace function public.pm_guard_agreed_terms()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if NEW.agreed_terms is distinct from OLD.agreed_terms
     and not coalesce(current_setting('pulsemarket.respond_offer_rpc', true) = 'true', false)
     and not (NEW.agreed_price is null and NEW.agreed_terms is null) then
    raise exception 'The agreed deal terms can only change by accepting an offer.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_agreed_terms_trg on public.conversations;
create trigger pm_guard_agreed_terms_trg before update on public.conversations
  for each row execute function public.pm_guard_agreed_terms();

-- §2) Delivery PIN must actually be verified before shipped->delivered.
-- The lock counted guesses, but the order flip never checked it.
alter table public.delivery_pins add column if not exists verified_at timestamptz;
create or replace function public.verify_delivery_pin(p_order_id uuid, p_pin text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_row public.delivery_pins%rowtype;
  v_attempts integer;
  v_typed text;
begin
  if p_order_id is null then
    return false;
  end if;
  if auth.uid() is null then
    raise exception 'Sign in first to check the delivery PIN.';
  end if;
  -- Only the buyer (who types the PIN at handover) or the team.
  if not exists (
    select 1 from public.orders o
    where o.id = p_order_id
      and (o.buyer_id = auth.uid()
           or public.pm_is_owner())
  ) then
    raise exception 'Only the buyer of this order can check its delivery PIN.';
  end if;
  -- A malformed PIN is not a guess: it never reaches the count.
  v_typed := btrim(coalesce(p_pin, ''));
  if v_typed !~ '^[0-9]{6}$' then
    return false;
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then
    raise exception 'Order not found.';
  end if;
  -- A closed order has no delivery to confirm.
  if v_order.status in ('delivered', 'released', 'cancelled', 'refunded', 'returned') then
    raise exception 'This order is closed — there is no delivery to confirm.';
  end if;
  -- (2026-12-12 morning check) Guesses only count at handover:
  -- before shipping (reserved/paid/held) or while frozen in a
  -- dispute, a wrong PIN used to count and lock, so the buyer
  -- could arrive at handover already locked.
  if v_order.status <> 'shipped' then
    raise exception 'The delivery PIN is checked once the parcel has shipped.';
  end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;
  -- Lock the PIN row first: concurrent guesses for this order queue
  -- here, so each one sees the fresh attempt count (same pattern as
  -- verify_seller_code, milestone-15.sql).
  select * into v_row from public.delivery_pins where order_id = p_order_id for update;
  if not found then
    -- No PIN row yet — the order shipped before this fix, so the
    -- PIN lives only on the order row. Seed the row from it. The
    -- ON CONFLICT arm covers two guesses landing at once: the
    -- loser re-reads the row the winner seeded and carries on
    -- down the normal path below.
    if v_order.delivery_pin is null then
      return false;
    end if;
    insert into public.delivery_pins (order_id, pin, attempts, locked)
    values (p_order_id, v_order.delivery_pin, 0, false)
    on conflict (order_id) do nothing;
    select * into v_row from public.delivery_pins where order_id = p_order_id for update;
  end if;
  if v_row.locked then
    raise exception 'This delivery PIN is locked after 2 wrong tries — ask the PulseMarket team to unlock it.';
  end if;
  -- From here on the log rows below are written by this RPC, so the
  -- flag tells the rate-limit trigger they are exempt (same shape
  -- as 'pulsemarket.handoff_rpc' for verify_seller_code). The flag
  -- is transaction-local and cannot be set through the API.
  perform set_config('pulsemarket.pin_rpc', 'true', true);
  if v_typed = v_row.pin then
    -- Correct PIN: the count resets, so a buyer who typed it right
    -- after one slip is never locked by a stale count.
    update public.delivery_pins set attempts = 0, verified_at = now() where order_id = p_order_id; -- (M57) stamp for the order-flip guard
    return true;
  end if;
  -- Wrong PIN: count it atomically, lock at 2 — then return false
  -- (never raise here: an exception would undo the counting).
  update public.delivery_pins
  set attempts = attempts + 1, verified_at = null
  where order_id = p_order_id
  returning attempts into v_attempts;
  if v_attempts >= 2 then
    update public.delivery_pins set locked = true where order_id = p_order_id;
  end if;
  -- Logging must never roll back the count: the inserts below are
  -- best-effort, so a throttled log still leaves the lock standing.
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
end;
$$;

revoke execute on function public.verify_delivery_pin(uuid, text) from public;
grant execute on function public.verify_delivery_pin(uuid, text) to authenticated;
create or replace function public.unlock_delivery_pin(p_order_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_updated integer;
begin
  if p_order_id is null then
    return false;
  end if;
  if auth.uid() is null then
    raise exception 'Sign in first to unlock a delivery PIN.';
  end if;
  -- Team only: the owner email, same as unlockHandoff's app-side
  -- check (handoff.js) and the delivery_pins read policy (M36 §2).
  if not public.pm_is_owner() then -- (M57) dotted spelling + null-email safe
    raise exception 'Only the PulseMarket team can unlock a delivery PIN.';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then
    raise exception 'Order not found.';
  end if;
  update public.delivery_pins
  set attempts = 0, locked = false, verified_at = null
  where order_id = p_order_id and (locked = true or attempts > 0);
  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    return false;
  end if;
  perform set_config('pulsemarket.pin_rpc', 'true', true);
  begin
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'pin_unlocked',
            'Delivery PIN unlocked by the PulseMarket team for order ' || v_order.code || ' — the buyer can try the PIN again.');
  exception when others then
    null;
  end;
  return true;
end;
$$;


revoke execute on function public.unlock_delivery_pin(uuid) from public;
grant execute on function public.unlock_delivery_pin(uuid) to authenticated;

create or replace function public.pm_require_pin_verified()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if OLD.status = 'shipped' and NEW.status = 'delivered'
     and OLD.delivery_method = 'shipping' then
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

-- §3) Listing insert: no pre-boosted / fake-views / pre-sold listings.
create or replace function public.pm_guard_listing_insert_boost()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  NEW.boost_tier := null;
  NEW.boosted_until := null;
  NEW.views := 0;
  if NEW.status is distinct from 'active' then NEW.status := 'active'; end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_listing_insert_boost_trg on public.listings;
create trigger pm_guard_listing_insert_boost_trg before insert on public.listings
  for each row execute function public.pm_guard_listing_insert_boost();

-- §4) Boost columns change only by the team (paid boost confirmed).
-- A seller could renew a free 72h boost forever by direct update.
create or replace function public.pm_guard_listing_boost_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.boost_tier is distinct from OLD.boost_tier
     or NEW.boosted_until is distinct from OLD.boosted_until then
    raise exception 'A boost is applied by the PulseMarket team once payment is confirmed.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_listing_boost_update_trg on public.listings;
create trigger pm_guard_listing_boost_update_trg before update on public.listings
  for each row execute function public.pm_guard_listing_boost_update();

-- §5) Server-stamp created_at/offered_at: caller-supplied timestamps
-- defeated the chat throttle, offer expiry, checkpoint ordering,
-- evidence freshness, security-log rate limit and the grace window.
create or replace function public.pm_stamp_created_at()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  NEW.created_at := now();
  return NEW;
end $$;
drop trigger if exists pm_stamp_created_at_trg on public.messages;
create trigger pm_stamp_created_at_trg before insert on public.messages
  for each row execute function public.pm_stamp_created_at();
drop trigger if exists pm_stamp_created_at_trg on public.shipping_checkpoints;
create trigger pm_stamp_created_at_trg before insert on public.shipping_checkpoints
  for each row execute function public.pm_stamp_created_at();
drop trigger if exists pm_stamp_created_at_trg on public.evidence;
create trigger pm_stamp_created_at_trg before insert on public.evidence
  for each row execute function public.pm_stamp_created_at();
drop trigger if exists pm_stamp_created_at_trg on public.security_log;
create trigger pm_stamp_created_at_trg before insert on public.security_log
  for each row execute function public.pm_stamp_created_at();

create or replace function public.pm_stamp_offered_at()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  NEW.offered_at := now();
  return NEW;
end $$;
drop trigger if exists pm_stamp_offered_at_trg on public.grace_offers;
create trigger pm_stamp_offered_at_trg before insert on public.grace_offers
  for each row execute function public.pm_stamp_offered_at();

-- §6) A new dispute cannot preset its resolution.
create or replace function public.pm_clear_dispute_resolution()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  NEW.resolution_outcome := null;
  NEW.resolution_note := null;
  NEW.resolved_at := null;
  return NEW;
end $$;
drop trigger if exists pm_clear_dispute_resolution_trg on public.disputes;
create trigger pm_clear_dispute_resolution_trg before insert on public.disputes
  for each row execute function public.pm_clear_dispute_resolution();

-- §7) Evidence-delete guards server-side (were app-only): proof a
-- live/resolved case rests on cannot be deleted by direct API.
create or replace function public.pm_guard_evidence_delete()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_order public.orders%rowtype;
begin
  if auth.uid() is null or public.pm_is_owner() then return OLD; end if;
  if OLD.order_id is null then return OLD; end if;
  select * into v_order from public.orders where id = OLD.order_id;
  if not found then return OLD; end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order has an open dispute — its evidence stays until the team resolves it.';
  end if;
  if v_order.return_status = 'opened' then
    raise exception 'This order has an open return — its evidence stays until the return is resolved.';
  end if;
  if OLD.verified and OLD.kind = 'unboxing' and v_order.status in ('delivered','released') then
    raise exception 'This unboxing video is the proof the delivery was confirmed with — it stays on the order.';
  end if;
  if OLD.verified and OLD.kind in ('packing','waybill','receipt')
     and v_order.status in ('shipped','delivered','released') then
    raise exception 'This is the proof the parcel shipped — it stays on the order.';
  end if;
  if OLD.kind = 'dispute' and exists (
    select 1 from public.disputes d
    where d.order_id = OLD.order_id and d.created_at >= OLD.created_at
  ) then
    raise exception 'This video backs a dispute on this order — it stays as the record.';
  end if;
  if OLD.kind = 'return' and v_order.return_status is not null then
    raise exception 'These photos back a return on this order — they stay as the record.';
  end if;
  return OLD;
end $$;
drop trigger if exists pm_guard_evidence_delete_trg on public.evidence;
create trigger pm_guard_evidence_delete_trg before delete on public.evidence
  for each row execute function public.pm_guard_evidence_delete();

-- §8) No cancelling once the face-to-face handoff has started
-- (cash may have changed hands; cancelled orders cannot dispute).
create or replace function public.pm_guard_handoff_cancel()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if NEW.status = 'cancelled' and OLD.status in ('reserved','paid')
     and (OLD.handoff_scanned_at is not null
          or coalesce(OLD.buyer_confirmed, false)
          or coalesce(OLD.seller_confirmed, false)) then
    raise exception 'The face-to-face handoff has already started, so this order cannot be cancelled here.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_handoff_cancel_trg on public.orders;
create trigger pm_guard_handoff_cancel_trg before update on public.orders
  for each row execute function public.pm_guard_handoff_cancel();

-- §9) Checkpoint cap per order (spam = a buyer notice every minute).
create or replace function public.pm_guard_checkpoint_cap()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if (select count(*) from public.shipping_checkpoints c where c.order_id = NEW.order_id) >= 40 then
    raise exception 'This order already has the maximum tracking updates.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_checkpoint_cap_trg on public.shipping_checkpoints;
create trigger pm_guard_checkpoint_cap_trg before insert on public.shipping_checkpoints
  for each row execute function public.pm_guard_checkpoint_cap();

-- §10) Waybill uniqueness on the normalised text (ABC 123 = abc123).
create unique index if not exists orders_waybill_normalised_unique_idx
  on public.orders (upper(regexp_replace(waybill_number, '[^A-Za-z0-9]', '', 'g')))
  where coalesce(waybill_number, '') <> '';

-- §11) Rejected return restarts the buyer's 48h window.
alter table public.orders add column if not exists return_rejected_at timestamptz;
create or replace function public.pm_stamp_return_rejected()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.return_status = 'rejected' and OLD.return_status is distinct from 'rejected' then
    NEW.return_rejected_at := now();
  end if;
  return NEW;
end $$;
drop trigger if exists pm_stamp_return_rejected_trg on public.orders;
create trigger pm_stamp_return_rejected_trg before update on public.orders
  for each row execute function public.pm_stamp_return_rejected();

-- §12) insert_notification carried from M56 with ONLY the (M57)
-- recipient-party binding added (marked inside).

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
  -- (M56) v_is_new_order is the genuine new-order template
  -- (S1): its body embeds the listing title, so a title
  -- containing a claim word is not a claim.
  v_is_new_order boolean := false;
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
  -- (M56) S3/F8: the strip class gains the missing invisible and
  -- combining classes — Hangul fillers, Khmer vowels, bidi
  -- isolates and deprecated format controls, halfwidth filler,
  -- variation selectors supplement, and the non-Latin combining
  -- blocks (Cyrillic, Hebrew, Arabic, and the rest). A forgery
  -- hiding a claim word behind one of these still splits the
  -- word, so the skeleton test misses it. The denylist cannot
  -- ever be complete (see N6 in the nightly log) — every proven
  -- gap is closed here. S4: the fold below gains the small-
  -- caps/IPA, Armenian, Greek and Cyrillic lookalikes.
  v_title_store := regexp_replace(
    regexp_replace(
      regexp_replace(btrim(coalesce(p_title, '')), E'[\u0300-\u036F\u034F\uFE00-\uFE0F\u200B-\u200F\u202A-\u202E\uFEFF\u2060\u00AD\u180E\u061C\u2061-\u2064\u2066-\u206F\uFFF9-\uFFFB\u115F\u1160\u17B4\u17B5\uFFA0\U000E0000-\U000E007F\U000E0100-\U000E01EF\u0483-\u0489\u0591-\u05BD\u0610-\u061A\u064B-\u065F\u1AB0-\u1AFF\u1DC0-\u1DFF\u20D0-\u20FF\uFE20-\uFE2F]', '', 'g'),
      E'[\u00A0\u2007\u202F\u3164\u2800]', ' ', 'g'),
    E'[\\s\u2007\u202F\u3164\u2800]+', ' ', 'g');
  v_body_store := regexp_replace(
    regexp_replace(
      regexp_replace(btrim(coalesce(p_body, '')), E'[\u0300-\u036F\u034F\uFE00-\uFE0F\u200B-\u200F\u202A-\u202E\uFEFF\u2060\u00AD\u180E\u061C\u2061-\u2064\u2066-\u206F\uFFF9-\uFFFB\u115F\u1160\u17B4\u17B5\uFFA0\U000E0000-\U000E007F\U000E0100-\U000E01EF\u0483-\u0489\u0591-\u05BD\u0610-\u061A\u064B-\u065F\u1AB0-\u1AFF\u1DC0-\u1DFF\u20D0-\u20FF\uFE20-\uFE2F]', '', 'g'),
      E'[\u00A0\u2007\u202F\u3164\u2800]', ' ', 'g'),
    E'[\\s\u2007\u202F\u3164\u2800]+', ' ', 'g');
  v_title_test := translate(lower(v_title_store), E'\u0430\u0435\u043e\u0440\u0441\u0445\u0443\u0456\u0458\u0455\u0410\u0415\u041e\u0420\u0421\u0425\u0423\u0406\u0408\u0405\u03bf\u03b1\u03b5\u03c1\u039f\u0391\u0395\u03a1\u043d\u0442\u043f\u043a\u0432\u0433\u043c\u04bb\u04cf\u03b9\u03f2\u03b7\u03c4\u03bd\u03ba\u03bc\u03c7\uff21\uff22\uff23\uff24\uff25\uff26\uff27\uff28\uff29\uff2a\uff2b\uff2c\uff2d\uff2e\uff2f\uff30\uff31\uff32\uff33\uff34\uff35\uff36\uff37\uff38\uff39\uff3a\uff41\uff42\uff43\uff44\uff45\uff46\uff47\uff48\uff49\uff4a\uff4b\uff4c\uff4d\uff4e\uff4f\uff50\uff51\uff52\uff53\uff54\uff55\uff56\uff57\uff58\uff59\uff5a\u1d0f\u1d1c\u1d20\u1d21\u1d0c\u0251\u0261\u026a\u028f\u0570\u0578\u057d\u0585\u03f9\u03f3\u0501', 'aeopcxyijsAEOPCXYIJSoaepOAEPhmnkbrmhlicntvkuxABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzouvwlagiyhnsocjd');
  v_body_test := translate(lower(v_body_store), E'\u0430\u0435\u043e\u0440\u0441\u0445\u0443\u0456\u0458\u0455\u0410\u0415\u041e\u0420\u0421\u0425\u0423\u0406\u0408\u0405\u03bf\u03b1\u03b5\u03c1\u039f\u0391\u0395\u03a1\u043d\u0442\u043f\u043a\u0432\u0433\u043c\u04bb\u04cf\u03b9\u03f2\u03b7\u03c4\u03bd\u03ba\u03bc\u03c7\uff21\uff22\uff23\uff24\uff25\uff26\uff27\uff28\uff29\uff2a\uff2b\uff2c\uff2d\uff2e\uff2f\uff30\uff31\uff32\uff33\uff34\uff35\uff36\uff37\uff38\uff39\uff3a\uff41\uff42\uff43\uff44\uff45\uff46\uff47\uff48\uff49\uff4a\uff4b\uff4c\uff4d\uff4e\uff4f\uff50\uff51\uff52\uff53\uff54\uff55\uff56\uff57\uff58\uff59\uff5a\u1d0f\u1d1c\u1d20\u1d21\u1d0c\u0251\u0261\u026a\u028f\u0570\u0578\u057d\u0585\u03f9\u03f3\u0501', 'aeopcxyijsAEOPCXYIJSoaepOAEPhmnkbrmhlicntvkuxABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzouvwlagiyhnsocjd');
  v_title_test := lower(translate(v_title_test, E'\U0001D400\U0001D401\U0001D402\U0001D403\U0001D404\U0001D405\U0001D406\U0001D407\U0001D408\U0001D409\U0001D40A\U0001D40B\U0001D40C\U0001D40D\U0001D40E\U0001D40F\U0001D410\U0001D411\U0001D412\U0001D413\U0001D414\U0001D415\U0001D416\U0001D417\U0001D418\U0001D419\U0001D41A\U0001D41B\U0001D41C\U0001D41D\U0001D41E\U0001D41F\U0001D420\U0001D421\U0001D422\U0001D423\U0001D424\U0001D425\U0001D426\U0001D427\U0001D428\U0001D429\U0001D42A\U0001D42B\U0001D42C\U0001D42D\U0001D42E\U0001D42F\U0001D430\U0001D431\U0001D432\U0001D433\U0001D434\U0001D435\U0001D436\U0001D437\U0001D438\U0001D439\U0001D43A\U0001D43B\U0001D43C\U0001D43D\U0001D43E\U0001D43F\U0001D440\U0001D441\U0001D442\U0001D443\U0001D444\U0001D445\U0001D446\U0001D447\U0001D448\U0001D449\U0001D44A\U0001D44B\U0001D44C\U0001D44D\U0001D44E\U0001D44F\U0001D450\U0001D451\U0001D452\U0001D453\U0001D454\U0001D455\U0001D456\U0001D457\U0001D458\U0001D459\U0001D45A\U0001D45B\U0001D45C\U0001D45D\U0001D45E\U0001D45F\U0001D460\U0001D461\U0001D462\U0001D463\U0001D464\U0001D465\U0001D466\U0001D467\U0001D468\U0001D469\U0001D46A\U0001D46B\U0001D46C\U0001D46D\U0001D46E\U0001D46F\U0001D470\U0001D471\U0001D472\U0001D473\U0001D474\U0001D475\U0001D476\U0001D477\U0001D478\U0001D479\U0001D47A\U0001D47B\U0001D47C\U0001D47D\U0001D47E\U0001D47F\U0001D480\U0001D481\U0001D482\U0001D483\U0001D484\U0001D485\U0001D486\U0001D487\U0001D488\U0001D489\U0001D48A\U0001D48B\U0001D48C\U0001D48D\U0001D48E\U0001D48F\U0001D490\U0001D491\U0001D492\U0001D493\U0001D494\U0001D495\U0001D496\U0001D497\U0001D498\U0001D499\U0001D49A\U0001D49B\U0001D49E\U0001D49F\U0001D4A0\U0001D4A1\U0001D4A2\U0001D4A3\U0001D4A4\U0001D4A5\U0001D4A6\U0001D4A7\U0001D4A8\U0001D4A9\U0001D4AA\U0001D4AB\U0001D4AC\U0001D4AD\U0001D4AE\U0001D4AF\U0001D4B0\U0001D4B1\U0001D4B2\U0001D4B3\U0001D4B4\U0001D4B5\U0001D4B6\U0001D4B7\U0001D4B8\U0001D4B9\U0001D4BA\U0001D4BB\U0001D4BC\U0001D4BD\U0001D4BE\U0001D4BF\U0001D4C0\U0001D4C1\U0001D4C2\U0001D4C3\U0001D4C4\U0001D4C5\U0001D4C6\U0001D4C7\U0001D4C8\U0001D4C9\U0001D4CA\U0001D4CB\U0001D4CC\U0001D4CD\U0001D4CE\U0001D4CF\U0001D4D0\U0001D504\U0001D505\U0001D506\U0001D507\U0001D508\U0001D509\U0001D50A\U0001D50B\U0001D50C\U0001D50D\U0001D50E\U0001D50F\U0001D510\U0001D511\U0001D512\U0001D513\U0001D514\U0001D515\U0001D516\U0001D517\U0001D518\U0001D519\U0001D51A\U0001D51B\U0001D51C\U0001D51D\U0001D51E\U0001D51F\U0001D520\U0001D521\U0001D522\U0001D523\U0001D524\U0001D525\U0001D526\U0001D527\U0001D528\U0001D529\U0001D52A\U0001D52B\U0001D52C\U0001D52D\U0001D52E\U0001D52F\U0001D530\U0001D531\U0001D532\U0001D533\U0001D534\U0001D535\U0001D536\U0001D537\U0001D538\U0001D539\U0001D53A\U0001D53B\U0001D53C\U0001D53D\U0001D53E\U0001D53F\U0001D540\U0001D541\U0001D542\U0001D543\U0001D544\U0001D545\U0001D546\U0001D547\U0001D548\U0001D549\U0001D54A\U0001D54B\U0001D54C\U0001D54D\U0001D54E\U0001D54F\U0001D550\U0001D551\U0001D552\U0001D553\U0001D554\U0001D555\U0001D556\U0001D557\U0001D558\U0001D559\U0001D55A\U0001D55B\U0001D55C\U0001D55D\U0001D55E\U0001D55F\U0001D560\U0001D561\U0001D562\U0001D563\U0001D564\U0001D565\U0001D566\U0001D567\U0001D568\U0001D569\U0001D56A\U0001D56B\U0001D5A0\U0001D5A1\U0001D5A2\U0001D5A3\U0001D5A4\U0001D5A5\U0001D5A6\U0001D5A7\U0001D5A8\U0001D5A9\U0001D5AA\U0001D5AB\U0001D5AC\U0001D5AD\U0001D5AE\U0001D5AF\U0001D5B0\U0001D5B1\U0001D5B2\U0001D5B3\U0001D5B4\U0001D5B5\U0001D5B6\U0001D5B7\U0001D5B8\U0001D5B9\U0001D5BA\U0001D5BB\U0001D5BC\U0001D5BD\U0001D5BE\U0001D5BF\U0001D5C0\U0001D5C1\U0001D5C2\U0001D5C3\U0001D5C4\U0001D5C5\U0001D5C6\U0001D5C7\U0001D5C8\U0001D5C9\U0001D5CA\U0001D5CB\U0001D5CC\U0001D5CD\U0001D5CE\U0001D5CF\U0001D5D0\U0001D5D1\U0001D5D2\U0001D5D3\U0001D5D4\U0001D5D5\U0001D5D6\U0001D5D7\U0001D5D8\U0001D5D9\U0001D5DA\U0001D5DB\U0001D5DC\U0001D5DD\U0001D5DE\U0001D5DF\U0001D5E0\U0001D5E1\U0001D5E2\U0001D5E3\U0001D5E4\U0001D5E5\U0001D5E6\U0001D5E7\U0001D5E8\U0001D5E9\U0001D5EA\U0001D5EB\U0001D5EC\U0001D5ED\U0001D5EE\U0001D5EF\U0001D5F0\U0001D5F1\U0001D5F2\U0001D5F3\U0001D5F4\U0001D5F5\U0001D5F6\U0001D5F7\U0001D5F8\U0001D5F9\U0001D5FA\U0001D5FB\U0001D5FC\U0001D5FD\U0001D5FE\U0001D5FF\U0001D600\U0001D601\U0001D602\U0001D603\U0001D604\U0001D605\U0001D606\U0001D607\U0001D608\U0001D609\U0001D60A\U0001D60B\U0001D60C\U0001D60D\U0001D60E\U0001D60F\U0001D610\U0001D611\U0001D612\U0001D613\U0001D614\U0001D615\U0001D616\U0001D617\U0001D618\U0001D619\U0001D61A\U0001D61B\U0001D61C\U0001D61D\U0001D61E\U0001D61F\U0001D620\U0001D621\U0001D622\U0001D623\U0001D624\U0001D625\U0001D626\U0001D627\U0001D628\U0001D629\U0001D62A\U0001D62B\U0001D62C\U0001D62D\U0001D62E\U0001D62F\U0001D630\U0001D631\U0001D632\U0001D633\U0001D634\U0001D635\U0001D636\U0001D637\U0001D638\U0001D639\U0001D63A\U0001D63B\U0001D63C\U0001D63D\U0001D63E\U0001D63F\U0001D640\U0001D641\U0001D642\U0001D643\U0001D644\U0001D645\U0001D646\U0001D647\U0001D648\U0001D649\U0001D64A\U0001D64B\U0001D64C\U0001D64D\U0001D64E\U0001D64F\U0001D650\U0001D651\U0001D652\U0001D653\U0001D654\U0001D655\U0001D656\U0001D657\U0001D658\U0001D659\U0001D65A\U0001D65B\U0001D65C\U0001D65D\U0001D65E\U0001D65F\U0001D660\U0001D661\U0001D662\U0001D663\U0001D664\U0001D665\U0001D666\U0001D667\U0001D668\U0001D669\U0001D66A\U0001D66B\U0001D66C\U0001D66D\U0001D66E\U0001D66F\U0001D670\U0001D671\U0001D672\U0001D673\U0001D674\U0001D675\U0001D676\U0001D677\U0001D678\U0001D679\U0001D67A\U0001D67B\U0001D67C\U0001D67D\U0001D67E\U0001D67F\U0001D680\U0001D681\U0001D682\U0001D683\U0001D684\U0001D685\U0001D686\U0001D687\U0001D688\U0001D689\U0001D68A\U0001D68B\U0001D68C\U0001D68D\U0001D68E\U0001D68F\U0001D690\U0001D691\U0001D692\U0001D693\U0001D694\U0001D695\U0001D696\U0001D697\U0001D698\U0001D699\U0001D69A\U0001D69B\U0001D69C\U0001D69D\U0001D69E\U0001D69F\U0001D6A0\U0001D6A1\U0001D6A2\U0001D6A3\U0001D7CE\U0001D7CF\U0001D7D0\U0001D7D1\U0001D7D2\U0001D7D3\U0001D7D4\U0001D7D5\U0001D7D6\U0001D7D7\U0001D7D8\U0001D7D9\U0001D7DA\U0001D7DB\U0001D7DC\U0001D7DD\U0001D7DE\U0001D7DF\U0001D7E0\U0001D7E1\U0001D7E2\U0001D7E3\U0001D7E4\U0001D7E5\U0001D7E6\U0001D7E7\U0001D7E8\U0001D7E9\U0001D7EA\U0001D7EB\U0001D7EC\U0001D7ED\U0001D7EE\U0001D7EF\U0001D7F0\U0001D7F1\U0001D7F2\U0001D7F3\U0001D7F4\U0001D7F5\U0001D7F6\U0001D7F7\U0001D7F8\U0001D7F9\U0001D7FA\U0001D7FB\U0001D7FC\U0001D7FD\U0001D7FE\U0001D7FF\U0001D49C\u0131\u017f\u2102\u210d\u2115\u2119\u211a\u211d\u2124\u212c\u2130\u2131\u210b\u2110\u2112\u2133\u211b\u212f\u210a\u2134\u212d\u210c\u2111\u211c\u2128', 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzBCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz01234567890123456789012345678901234567890123456789AisCHNPQRZBEFHILMRegoCHIRZ'));
  v_body_test := lower(translate(v_body_test, E'\U0001D400\U0001D401\U0001D402\U0001D403\U0001D404\U0001D405\U0001D406\U0001D407\U0001D408\U0001D409\U0001D40A\U0001D40B\U0001D40C\U0001D40D\U0001D40E\U0001D40F\U0001D410\U0001D411\U0001D412\U0001D413\U0001D414\U0001D415\U0001D416\U0001D417\U0001D418\U0001D419\U0001D41A\U0001D41B\U0001D41C\U0001D41D\U0001D41E\U0001D41F\U0001D420\U0001D421\U0001D422\U0001D423\U0001D424\U0001D425\U0001D426\U0001D427\U0001D428\U0001D429\U0001D42A\U0001D42B\U0001D42C\U0001D42D\U0001D42E\U0001D42F\U0001D430\U0001D431\U0001D432\U0001D433\U0001D434\U0001D435\U0001D436\U0001D437\U0001D438\U0001D439\U0001D43A\U0001D43B\U0001D43C\U0001D43D\U0001D43E\U0001D43F\U0001D440\U0001D441\U0001D442\U0001D443\U0001D444\U0001D445\U0001D446\U0001D447\U0001D448\U0001D449\U0001D44A\U0001D44B\U0001D44C\U0001D44D\U0001D44E\U0001D44F\U0001D450\U0001D451\U0001D452\U0001D453\U0001D454\U0001D455\U0001D456\U0001D457\U0001D458\U0001D459\U0001D45A\U0001D45B\U0001D45C\U0001D45D\U0001D45E\U0001D45F\U0001D460\U0001D461\U0001D462\U0001D463\U0001D464\U0001D465\U0001D466\U0001D467\U0001D468\U0001D469\U0001D46A\U0001D46B\U0001D46C\U0001D46D\U0001D46E\U0001D46F\U0001D470\U0001D471\U0001D472\U0001D473\U0001D474\U0001D475\U0001D476\U0001D477\U0001D478\U0001D479\U0001D47A\U0001D47B\U0001D47C\U0001D47D\U0001D47E\U0001D47F\U0001D480\U0001D481\U0001D482\U0001D483\U0001D484\U0001D485\U0001D486\U0001D487\U0001D488\U0001D489\U0001D48A\U0001D48B\U0001D48C\U0001D48D\U0001D48E\U0001D48F\U0001D490\U0001D491\U0001D492\U0001D493\U0001D494\U0001D495\U0001D496\U0001D497\U0001D498\U0001D499\U0001D49A\U0001D49B\U0001D49E\U0001D49F\U0001D4A0\U0001D4A1\U0001D4A2\U0001D4A3\U0001D4A4\U0001D4A5\U0001D4A6\U0001D4A7\U0001D4A8\U0001D4A9\U0001D4AA\U0001D4AB\U0001D4AC\U0001D4AD\U0001D4AE\U0001D4AF\U0001D4B0\U0001D4B1\U0001D4B2\U0001D4B3\U0001D4B4\U0001D4B5\U0001D4B6\U0001D4B7\U0001D4B8\U0001D4B9\U0001D4BA\U0001D4BB\U0001D4BC\U0001D4BD\U0001D4BE\U0001D4BF\U0001D4C0\U0001D4C1\U0001D4C2\U0001D4C3\U0001D4C4\U0001D4C5\U0001D4C6\U0001D4C7\U0001D4C8\U0001D4C9\U0001D4CA\U0001D4CB\U0001D4CC\U0001D4CD\U0001D4CE\U0001D4CF\U0001D4D0\U0001D504\U0001D505\U0001D506\U0001D507\U0001D508\U0001D509\U0001D50A\U0001D50B\U0001D50C\U0001D50D\U0001D50E\U0001D50F\U0001D510\U0001D511\U0001D512\U0001D513\U0001D514\U0001D515\U0001D516\U0001D517\U0001D518\U0001D519\U0001D51A\U0001D51B\U0001D51C\U0001D51D\U0001D51E\U0001D51F\U0001D520\U0001D521\U0001D522\U0001D523\U0001D524\U0001D525\U0001D526\U0001D527\U0001D528\U0001D529\U0001D52A\U0001D52B\U0001D52C\U0001D52D\U0001D52E\U0001D52F\U0001D530\U0001D531\U0001D532\U0001D533\U0001D534\U0001D535\U0001D536\U0001D537\U0001D538\U0001D539\U0001D53A\U0001D53B\U0001D53C\U0001D53D\U0001D53E\U0001D53F\U0001D540\U0001D541\U0001D542\U0001D543\U0001D544\U0001D545\U0001D546\U0001D547\U0001D548\U0001D549\U0001D54A\U0001D54B\U0001D54C\U0001D54D\U0001D54E\U0001D54F\U0001D550\U0001D551\U0001D552\U0001D553\U0001D554\U0001D555\U0001D556\U0001D557\U0001D558\U0001D559\U0001D55A\U0001D55B\U0001D55C\U0001D55D\U0001D55E\U0001D55F\U0001D560\U0001D561\U0001D562\U0001D563\U0001D564\U0001D565\U0001D566\U0001D567\U0001D568\U0001D569\U0001D56A\U0001D56B\U0001D5A0\U0001D5A1\U0001D5A2\U0001D5A3\U0001D5A4\U0001D5A5\U0001D5A6\U0001D5A7\U0001D5A8\U0001D5A9\U0001D5AA\U0001D5AB\U0001D5AC\U0001D5AD\U0001D5AE\U0001D5AF\U0001D5B0\U0001D5B1\U0001D5B2\U0001D5B3\U0001D5B4\U0001D5B5\U0001D5B6\U0001D5B7\U0001D5B8\U0001D5B9\U0001D5BA\U0001D5BB\U0001D5BC\U0001D5BD\U0001D5BE\U0001D5BF\U0001D5C0\U0001D5C1\U0001D5C2\U0001D5C3\U0001D5C4\U0001D5C5\U0001D5C6\U0001D5C7\U0001D5C8\U0001D5C9\U0001D5CA\U0001D5CB\U0001D5CC\U0001D5CD\U0001D5CE\U0001D5CF\U0001D5D0\U0001D5D1\U0001D5D2\U0001D5D3\U0001D5D4\U0001D5D5\U0001D5D6\U0001D5D7\U0001D5D8\U0001D5D9\U0001D5DA\U0001D5DB\U0001D5DC\U0001D5DD\U0001D5DE\U0001D5DF\U0001D5E0\U0001D5E1\U0001D5E2\U0001D5E3\U0001D5E4\U0001D5E5\U0001D5E6\U0001D5E7\U0001D5E8\U0001D5E9\U0001D5EA\U0001D5EB\U0001D5EC\U0001D5ED\U0001D5EE\U0001D5EF\U0001D5F0\U0001D5F1\U0001D5F2\U0001D5F3\U0001D5F4\U0001D5F5\U0001D5F6\U0001D5F7\U0001D5F8\U0001D5F9\U0001D5FA\U0001D5FB\U0001D5FC\U0001D5FD\U0001D5FE\U0001D5FF\U0001D600\U0001D601\U0001D602\U0001D603\U0001D604\U0001D605\U0001D606\U0001D607\U0001D608\U0001D609\U0001D60A\U0001D60B\U0001D60C\U0001D60D\U0001D60E\U0001D60F\U0001D610\U0001D611\U0001D612\U0001D613\U0001D614\U0001D615\U0001D616\U0001D617\U0001D618\U0001D619\U0001D61A\U0001D61B\U0001D61C\U0001D61D\U0001D61E\U0001D61F\U0001D620\U0001D621\U0001D622\U0001D623\U0001D624\U0001D625\U0001D626\U0001D627\U0001D628\U0001D629\U0001D62A\U0001D62B\U0001D62C\U0001D62D\U0001D62E\U0001D62F\U0001D630\U0001D631\U0001D632\U0001D633\U0001D634\U0001D635\U0001D636\U0001D637\U0001D638\U0001D639\U0001D63A\U0001D63B\U0001D63C\U0001D63D\U0001D63E\U0001D63F\U0001D640\U0001D641\U0001D642\U0001D643\U0001D644\U0001D645\U0001D646\U0001D647\U0001D648\U0001D649\U0001D64A\U0001D64B\U0001D64C\U0001D64D\U0001D64E\U0001D64F\U0001D650\U0001D651\U0001D652\U0001D653\U0001D654\U0001D655\U0001D656\U0001D657\U0001D658\U0001D659\U0001D65A\U0001D65B\U0001D65C\U0001D65D\U0001D65E\U0001D65F\U0001D660\U0001D661\U0001D662\U0001D663\U0001D664\U0001D665\U0001D666\U0001D667\U0001D668\U0001D669\U0001D66A\U0001D66B\U0001D66C\U0001D66D\U0001D66E\U0001D66F\U0001D670\U0001D671\U0001D672\U0001D673\U0001D674\U0001D675\U0001D676\U0001D677\U0001D678\U0001D679\U0001D67A\U0001D67B\U0001D67C\U0001D67D\U0001D67E\U0001D67F\U0001D680\U0001D681\U0001D682\U0001D683\U0001D684\U0001D685\U0001D686\U0001D687\U0001D688\U0001D689\U0001D68A\U0001D68B\U0001D68C\U0001D68D\U0001D68E\U0001D68F\U0001D690\U0001D691\U0001D692\U0001D693\U0001D694\U0001D695\U0001D696\U0001D697\U0001D698\U0001D699\U0001D69A\U0001D69B\U0001D69C\U0001D69D\U0001D69E\U0001D69F\U0001D6A0\U0001D6A1\U0001D6A2\U0001D6A3\U0001D7CE\U0001D7CF\U0001D7D0\U0001D7D1\U0001D7D2\U0001D7D3\U0001D7D4\U0001D7D5\U0001D7D6\U0001D7D7\U0001D7D8\U0001D7D9\U0001D7DA\U0001D7DB\U0001D7DC\U0001D7DD\U0001D7DE\U0001D7DF\U0001D7E0\U0001D7E1\U0001D7E2\U0001D7E3\U0001D7E4\U0001D7E5\U0001D7E6\U0001D7E7\U0001D7E8\U0001D7E9\U0001D7EA\U0001D7EB\U0001D7EC\U0001D7ED\U0001D7EE\U0001D7EF\U0001D7F0\U0001D7F1\U0001D7F2\U0001D7F3\U0001D7F4\U0001D7F5\U0001D7F6\U0001D7F7\U0001D7F8\U0001D7F9\U0001D7FA\U0001D7FB\U0001D7FC\U0001D7FD\U0001D7FE\U0001D7FF\U0001D49C\u0131\u017f\u2102\u210d\u2115\u2119\u211a\u211d\u2124\u212c\u2130\u2131\u210b\u2110\u2112\u2133\u211b\u212f\u210a\u2134\u212d\u210c\u2111\u211c\u2128', 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzBCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz01234567890123456789012345678901234567890123456789AisCHNPQRZBEFHILMRegoCHIRZ'));




  -- (M56) F6: the span test (pm_claim_spans, §0) catches a claim
  -- split across title and body — 'Money' as the title and 'is
  -- held until delivery.' as the body. It only fires when the
  -- claim is in NEITHER field alone, so a genuine chat body or
  -- a genuine new-order body never trips it.
  -- (M56) S1: the genuine new-order body embeds the listing
  -- title (orders.js createOrder), so a title containing
  -- 'released' / 'delivered' / 'cancelled' / 'refund' is not a
  -- claim. The template is fixed and the tail is anchored, so a
  -- forgery cannot append claim words after it. The order is
  -- 'reserved' (or 'paid', if the notice was delayed) when it
  -- is sent.
  -- (2026-12-12 morning check) The title slot must BE the listing
  -- title, not a wildcard: '%' let a party stuff any claim words
  -- into the slot and skip every body test. Compared lowercased
  -- with whitespace collapsed, like v_body_test; a title with
  -- invisible/lookalike characters simply gets no exemption (the
  -- claim tests then run as normal — only a claim-word title in
  -- exotic characters could lose its genuine notice).
  v_is_new_order := p_kind = 'order' and p_order_id is not null and exists (
    select 1 from public.orders o
    join public.listings l on l.id = o.listing_id
    where o.id = p_order_id
      and o.status in ('reserved', 'paid')
      and (v_body_test = 'order ' || lower(o.code) || ' was reserved for '
            || regexp_replace(lower(btrim(l.title)), '\s+', ' ', 'g')
            || E' \u2014 cash, paid face to face when you meet.'
        or v_body_test = 'order ' || lower(o.code) || ' was reserved for '
            || regexp_replace(lower(btrim(l.title)), '\s+', ' ', 'g')
            || E' \u2014 the buyer will transfer the money to pulsemarket.')
  );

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
      or public.pm_claim_words(v_title_test, array['payment', 'confirmed'])
      or (p_kind <> 'release' and public.pm_claim_spans(v_title_test, v_body_test, array['money', 'held'])) -- (M56) F6: never on kind 'release' — the genuine 'Money released' body says 'the held money ... was released', so the span would fire on every genuine release (its body is template-pinned by M53 M4 anyway)
      or public.pm_claim_spans(v_title_test, v_body_test, array['payment', 'confirmed']) then -- (M56) F6
      raise exception 'Only the PulseMarket team can say the money is held.';
    end if;
    -- Body claim, kind 'order' only.
    if p_kind = 'order' and not v_is_new_order -- (M56) S1
      and (public.pm_claim_words(v_body_test, array['money', 'held']) -- (M55) H1
        or public.pm_claim_spans(v_title_test, v_body_test, array['money', 'held'])) then -- (M56) F6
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
        or public.pm_claim_words(split_part(v_body_test, E' \u2014 ', 1), array['delivered'])) -- (M56) S5: label only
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

    -- (M56) F5: a checkpoint title can never genuinely claim a
    -- release or a refund — the fixed labels never contain those
    -- words. Gated the same way as the kind-'order' tests below.
    if (public.pm_claim_words(v_title_test, array['released'])
        or public.pm_claim_words(v_title_test, array['release']))
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if (public.pm_claim_words(v_title_test, array['refund'])
        or public.pm_claim_words(v_title_test, array['refunded'])
        or public.pm_claim_words(v_title_test, array['refunds']))
      and (p_order_id is null
        or not exists (
          select 1 from public.wallet_ledger l
          where l.order_id = p_order_id and l.kind = 'refund'
        )) then
      raise exception 'A refund notification needs a refund that already happened.';
    end if;
    -- (2026-12-12 morning check) The checkpoint BODY was untested:
    -- 'Arrived — money is held, payment confirmed, refund sent'
    -- under a plain 'Parcel update' title landed. Genuine bodies
    -- are the fixed label + seller location, or the shipped
    -- template — neither claims money/payment/release/refund.
    -- ('Delivered' after the dash stays the location slot, S5.)
    if public.pm_claim_words(v_body_test, array['money', 'held'])
      or public.pm_claim_words(v_body_test, array['payment', 'confirmed']) then
      raise exception 'Only the PulseMarket team can say the money is held.';
    end if;
    if public.pm_claim_words(v_body_test, array['released'])
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if (public.pm_claim_words(v_body_test, array['refund'])
        or public.pm_claim_words(v_body_test, array['refunded']))
      and (p_order_id is null
        or not exists (
          select 1 from public.wallet_ledger l
          where l.order_id = p_order_id and l.kind = 'refund'
        )) then
      raise exception 'A refund notification needs a refund that already happened.';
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
    -- (M56) S1: the title half never embeds the listing title, so
    -- it needs no exemption; the body half (and every span test,
    -- which reads the body too) is exempt for the exact genuine
    -- new-order template (v_is_new_order).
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
    if not v_is_new_order -- (M56) S1
      and (public.pm_claim_words(v_body_test, array['delivered']) -- (M55) H1
        or public.pm_claim_words(v_body_test, array['delivery', 'confirmed'])
        or public.pm_claim_words(v_body_test, array['confirmed', 'delivery'])
        or public.pm_claim_spans(v_title_test, v_body_test, array['delivery', 'confirmed']) -- (M56) F6
        or public.pm_claim_spans(v_title_test, v_body_test, array['confirmed', 'delivery'])) -- (M56) F6
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status in ('delivered', 'released')
        )) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
    if (public.pm_claim_words(v_title_test, array['order', 'cancelled']) -- (M55) H1
        or (not v_is_new_order and public.pm_claim_spans(v_title_test, v_body_test, array['order', 'cancelled']))) -- (M56) F6/S1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
    if not v_is_new_order -- (M56) S1
      and (public.pm_claim_words(v_body_test, array['payment', 'confirmed']) -- (M55) H1
        or public.pm_claim_spans(v_title_test, v_body_test, array['payment', 'confirmed'])) then -- (M56) F6
      raise exception 'Only the PulseMarket team can confirm a payment.';
    end if;
    if not v_is_new_order -- (M56) S1
      and public.pm_claim_words(v_body_test, array['released']) -- (M55) H1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if not v_is_new_order -- (M56) S1
      and public.pm_claim_words(v_body_test, array['cancelled']) -- (M55) H1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
    -- (M56) F5: a title claiming a release or a refund. The
    -- genuine 'Money released' notice is kind 'release', sent
    -- AFTER the order is released (orders.js finishRelease
    -- re-reads and refuses unless status = 'released'; the
    -- legacy paths flip first, then notify) — so gating on
    -- status = 'released' passes every genuine one. The
    -- genuine 'Order refunded' notice is kind 'dispute',
    -- team-sent after the refund legs land — so gating on a
    -- refund leg passes it. Anything else claiming a release
    -- or a refund on a live order is refused.
    if (public.pm_claim_words(v_title_test, array['money', 'released'])
        or public.pm_claim_words(v_title_test, array['released'])
        or public.pm_claim_words(v_title_test, array['release'])
        or (not v_is_new_order and public.pm_claim_spans(v_title_test, v_body_test, array['money', 'released']))) -- (M56) F6/S1
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if (public.pm_claim_words(v_title_test, array['refund'])
        or public.pm_claim_words(v_title_test, array['refunded'])
        or public.pm_claim_words(v_title_test, array['refunds']))
      and (p_order_id is null
        or not exists (
          select 1 from public.wallet_ledger l
          where l.order_id = p_order_id and l.kind = 'refund'
        )) then
      raise exception 'A refund notification needs a refund that already happened.';
    end if;
    if not v_is_new_order -- (M56) S1
      and (public.pm_claim_words(v_body_test, array['refund'])
        or public.pm_claim_words(v_body_test, array['refunded']))
      and (p_order_id is null
        or not exists (
          select 1 from public.wallet_ledger l
          where l.order_id = p_order_id and l.kind = 'refund'
        )) then
      raise exception 'A refund notification needs a refund that already happened.';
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
        or public.pm_claim_words(v_title_test, array['confirmed', 'delivery'])
        or public.pm_claim_spans(v_title_test, v_body_test, array['delivery', 'confirmed']) -- (M56) F6
        or public.pm_claim_spans(v_title_test, v_body_test, array['confirmed', 'delivery'])) -- (M56) F6
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status in ('delivered', 'released')
        )) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
    if (public.pm_claim_words(v_title_test, array['order', 'cancelled']) -- (M55) H1
        or public.pm_claim_spans(v_title_test, v_body_test, array['order', 'cancelled'])) -- (M56) F6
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
          or public.pm_claim_words(v_body_test, array['confirmed', 'delivery'])
          or public.pm_claim_spans(v_title_test, v_body_test, array['delivery', 'confirmed']) -- (M56) F6
          or public.pm_claim_spans(v_title_test, v_body_test, array['confirmed', 'delivery'])) -- (M56) F6
        and (p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id and o.status in ('delivered', 'released')
          )) then
        raise exception 'A delivery update can only say delivered once the parcel is delivered.';
      end if;
      if (public.pm_claim_words(v_body_test, array['order', 'cancelled']) -- (M55) H1
          or public.pm_claim_spans(v_title_test, v_body_test, array['order', 'cancelled'])) -- (M56) F6
        and (p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id and o.status = 'cancelled'
          )) then
        raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
      end if;
      -- (M56) F5: released / refund bodies, same gates as the
      -- kind-'order' tests above. The genuine kind-'release'
      -- bodies are the two exact templates (M53 M4 pin) and
      -- pass the released gate; the genuine refund notice is
      -- team-sent and exempt.
      if public.pm_claim_words(v_body_test, array['released'])
        and (p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id and o.status = 'released'
          )) then
        raise exception 'A release notification needs a release that already happened.';
      end if;
      if (public.pm_claim_words(v_body_test, array['refund'])
        or public.pm_claim_words(v_body_test, array['refunded']))
        and (p_order_id is null
          or not exists (
            select 1 from public.wallet_ledger l
            where l.order_id = p_order_id and l.kind = 'refund'
          )) then
        raise exception 'A refund notification needs a refund that already happened.';
      end if;
    end if;
    -- (M56) F5: released / refund titles for every other kind.
    -- A genuine kind-'release' 'Money released' title passes
    -- the released gate (the order IS released by then).
    if (public.pm_claim_words(v_title_test, array['money', 'released'])
        or public.pm_claim_words(v_title_test, array['released'])
        or public.pm_claim_words(v_title_test, array['release'])
        or public.pm_claim_spans(v_title_test, v_body_test, array['money', 'released'])) -- (M56) F6
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if (public.pm_claim_words(v_title_test, array['refund'])
        or public.pm_claim_words(v_title_test, array['refunded'])
        or public.pm_claim_words(v_title_test, array['refunds']))
      and (p_order_id is null
        or not exists (
          select 1 from public.wallet_ledger l
          where l.order_id = p_order_id and l.kind = 'refund'
        )) then
      raise exception 'A refund notification needs a refund that already happened.';
    end if;
  end if;


  -- (2026-12-12 morning check) Account-status claims are team-only:
  -- a counterparty could send 'Account paused' / 'Verification
  -- approved' under any kind and it rendered like a team notice.
  -- Genuine pause/decision notices are team-sent (v_via_team).
  if not v_via_team then
    if public.pm_claim_words(v_title_test, array['account', 'paused'])
      or public.pm_claim_words(v_title_test, array['account', 'suspended'])
      or public.pm_claim_words(v_title_test, array['verification', 'approved'])
      or public.pm_claim_words(v_title_test, array['verification', 'rejected']) then
      raise exception 'Only the PulseMarket team can send account-status notices.';
    end if;
    if p_kind not in ('message', 'dispute')
      and (public.pm_claim_words(v_body_test, array['account', 'paused'])
        or public.pm_claim_words(v_body_test, array['account', 'suspended'])
        or public.pm_claim_words(v_body_test, array['verification', 'approved'])
        or public.pm_claim_words(v_body_test, array['verification', 'rejected'])) then
      raise exception 'Only the PulseMarket team can send account-status notices.';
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
    -- (M57) Recipient-party binding for EVERY kind: the claim
    -- gates above test p_order_id's state, but authorisation
    -- could come from an unrelated conversation, so a seller with
    -- any delivered order could send a forged 'Delivery
    -- confirmed' about a new deal, borrowing the old order's
    -- state. The recipient must be a party to p_order_id. (The
    -- caller need not be: sweep/auto-release runners notify the
    -- real parties about their own order.)
    if p_order_id is not null and not exists (
      select 1 from public.orders o
      where o.id = p_order_id
        and (o.buyer_id = p_user_id or o.seller_id = p_user_id)
    ) then
      raise exception 'A notification about an order can only go to a party to that order.';
    end if;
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

-- End of milestone-57.sql
