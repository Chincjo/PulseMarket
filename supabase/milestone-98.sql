-- ===========================================================================
-- MILESTONE 98 — DRAFT ONLY, DO NOT RUN until Richard approves the code
-- push first, then this SQL once separately (night deep check
-- 2026-12-30). REQUIRES M82-M97 already live (M97 ran once
-- 2026-12-30). Idempotent; whole file one transaction. Never re-run
-- M31-M98. Money/fee % do not change (buyer 6%, cash free).
-- Run order: (1) Richard approves + pushes the matching app code,
-- (2) Richard approves this SQL, (3) run this whole file ONCE in
-- the Supabase SQL editor. Never re-run it.
-- Fixes:
--  (1) Seller-debt listing gate now uses the app hole-cap math
--      exactly (per currency, available bucket summed over every
--      row), so a seller whose earnings cover the debt can list.
--  (2) Order insert locks the listing row before the accepted-swap
--      check (buy-outright vs swap-accept race). Note: the accept
--      side serialises through its listing status flip.
--  (3) Dispute guard: legacy outcome fill (null -> value) allowed,
--      resolution note locked after resolve, agreement_accepted_at
--      identity-locked, reopen counts shipping_advance as money
--      moved, locks the order row, and re-freezes the order.
--  (4) Return booking needs paid stamps only for shares above 0.
--  (5) Seller @ID DB mirror: @richardshop lookalikes and
--      team-sounding IDs blocked, exact @richardshop allowed.
--  (6) Contact-guard DB mirror of the 2026-12-30 app patterns.
--  (7) Completed swap flips an active OR reserved listing to sold.
--  (8) Invite: self-referral + PM-XXXXXX format on first fill,
--      checked when invite_code or referred_by is set.
--  (9) Verification direct edits: name/country/currency validated
--      on pending/rejected rows; resubmit corrections untouched.
-- ===========================================================================
begin;

-- 1) Seller-debt listing gate: app hole-cap math exactly.
create or replace function public.pm_guard_listing_insert_m70()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  perform pg_advisory_xact_lock(hashtext('pm_listing:' || auth.uid()::text));
  -- M98: exact app math (shipping.js sellerDebtByCurrency). Per
  -- currency owed = min(debt - repayment, max(0, -available)),
  -- where available sums EVERY available-bucket row. A seller
  -- whose later earnings cover the hole owes nothing and lists.
  if exists (
    select 1 from public.wallet_ledger
    where user_id = auth.uid()
    group by coalesce(currency, 'NGN')
    having least(
      sum(case when kind = 'debt' then abs(amount)
               when kind = 'repayment' then -amount else 0 end),
      greatest(0, -sum(case when bucket = 'available' then amount else 0 end))
    ) > 0
  ) then
    raise exception 'You owe PulseMarket money from an earlier order — settle it with the team first, then list again.';
  end if;
  if (select count(*) from public.listings
      where seller_id = auth.uid()
        and created_at > now() - interval '1 day') >= 20 then
    raise exception 'Too many new listings today — try again tomorrow.';
  end if;
  return NEW;
end $$;
drop trigger if exists pm_guard_listing_insert_m70_trg on public.listings;
create trigger pm_guard_listing_insert_m70_trg before insert on public.listings
  for each row execute function public.pm_guard_listing_insert_m70();

-- 2) Order insert: lock listing before accepted-swap check.
create or replace function public.pm_m96_no_order_on_swap()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- M98: lock the listing row first, so a buy-outright insert and
  -- a swap accept (which flips the listing to reserved) serialise
  -- instead of both passing on stale reads.
  perform 1 from public.listings where id = NEW.listing_id for update;
  if exists (select 1 from public.swap_offers so
             where so.listing_id = NEW.listing_id and so.status = 'accepted') then
    raise exception 'This item is in a swap deal — it cannot be ordered.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m96_no_order_on_swap() from public, anon, authenticated;
drop trigger if exists pm_m96_no_order_on_swap on public.orders;
create trigger pm_m96_no_order_on_swap
  before insert on public.orders
  for each row execute function public.pm_m96_no_order_on_swap();

-- 3) Dispute guard (M97 body + M98 changes).
create or replace function public.pm_validate_dispute_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  -- Identity never moves.
  if NEW.order_id is distinct from OLD.order_id
     or NEW.reporter_id is distinct from OLD.reporter_id
     or NEW.ticket_id is distinct from OLD.ticket_id
     or NEW.category is distinct from OLD.category
     or NEW.explanation is distinct from OLD.explanation
     or NEW.email is distinct from OLD.email
     or NEW.agreement_accepted_at is distinct from OLD.agreement_accepted_at
     or NEW.created_at is distinct from OLD.created_at then
    raise exception 'A dispute record cannot be re-pointed or rewritten.';
  end if;
  if NEW.status in ('open', 'under_review')
    and OLD.status in ('open', 'under_review')
    and (NEW.resolution_outcome is distinct from OLD.resolution_outcome
      or NEW.resolution_note is distinct from OLD.resolution_note
      or NEW.resolved_at is distinct from OLD.resolved_at) then
    raise exception 'A report has no outcome until the PulseMarket team resolves it.';
  end if;
  -- Resolving needs a real outcome and a note (app rule, now in DB).
  if NEW.status = 'resolved' and OLD.status is distinct from 'resolved' then
    if coalesce(NEW.resolution_outcome, '') not in
         ('refund_return', 'release_full', 'release_part', 'other')
       or char_length(btrim(coalesce(NEW.resolution_note, ''))) < 5 then
      raise exception 'Choose an outcome and write a short resolution note first.';
    end if;
    NEW.resolved_at := now();
  elsif NEW.status = 'resolved' and OLD.status = 'resolved' then
    -- M98: a legacy resolved dispute with NO outcome may be filled
    -- once (null -> a real outcome); a recorded outcome and the
    -- resolution note are locked after resolve.
    if OLD.resolution_outcome is not null
       and NEW.resolution_outcome is distinct from OLD.resolution_outcome then
      raise exception 'The outcome is already recorded — it cannot be rewritten.';
    end if;
    if OLD.resolution_outcome is null and NEW.resolution_outcome is not null
       and NEW.resolution_outcome not in
         ('refund_return', 'release_full', 'release_part', 'other') then
      raise exception 'Choose a real resolution outcome.';
    end if;
    if NEW.resolution_note is distinct from OLD.resolution_note then
      raise exception 'The resolution note is already recorded — it cannot be rewritten.';
    end if;
    NEW.resolved_at := OLD.resolved_at;
  elsif OLD.status = 'resolved' and NEW.status in ('open', 'under_review') then
    -- Reopen only before money moved; outcome/note clear so the
    -- money guards read the fresh state, not the old decision.
    -- M98: lock the order row, and a shipping advance counts as
    -- money moved too. Re-freezing runs in the AFTER trigger
    -- below (the dispute must read 'open' again before the owner
    -- freeze guard M97 §7 will allow frozen=true).
    if OLD.order_id is not null then
      perform 1 from public.orders where id = OLD.order_id for update;
    end if;
    if exists (select 1 from public.wallet_ledger
               where order_id = OLD.order_id
                 and kind in ('release', 'refund', 'partial_release', 'shipping_advance')) then
      raise exception 'Money already moved on this order — the dispute cannot be reopened.';
    end if;
    NEW.resolution_outcome := null;
    NEW.resolution_note := null;
    NEW.resolved_at := null;
  end if;
  return NEW;
end $$;
drop trigger if exists trg_validate_dispute_update on public.disputes;
create trigger trg_validate_dispute_update
  before update on public.disputes
  for each row execute function public.pm_validate_dispute_update();

-- 3b) Reopen re-freezes the order (AFTER, so the dispute already
-- reads open and the M97 owner-freeze guard allows it).
create or replace function public.pm_m98_refreeze_on_dispute_reopen()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if OLD.status = 'resolved' and NEW.status in ('open', 'under_review')
     and NEW.order_id is not null then
    perform set_config('pulsemarket.unfreeze_rpc', 'true', true);
    update public.orders
      set frozen = true, updated_at = now()
      where id = NEW.order_id and not coalesce(frozen, false);
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m98_refreeze_on_dispute_reopen() from public, anon, authenticated;
drop trigger if exists pm_m98_refreeze_on_dispute_reopen_trg on public.disputes;
create trigger pm_m98_refreeze_on_dispute_reopen_trg
  after update on public.disputes
  for each row execute function public.pm_m98_refreeze_on_dispute_reopen();

-- 4) Return booking paid stamps only for shares above zero.
create or replace function public.pm_validate_return_shipping_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return NEW; end if;
  if NEW.order_id is distinct from OLD.order_id then
    raise exception 'A return shipping record stays with its order.';
  end if;
  if NEW.dispute_id is distinct from OLD.dispute_id then
    -- M97: a second dispute on the same order may take over the
    -- split while nothing is paid or booked yet.
    if OLD.booked_at is not null or OLD.buyer_paid_at is not null
       or OLD.seller_paid_at is not null
       or not exists (select 1 from public.disputes d
                      where d.id = NEW.dispute_id and d.order_id = OLD.order_id) then
      raise exception 'A return shipping record stays with its order.';
    end if;
  end if;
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
  if (OLD.buyer_paid_at is not null and NEW.buyer_paid_at is distinct from OLD.buyer_paid_at)
    or (OLD.seller_paid_at is not null and NEW.seller_paid_at is distinct from OLD.seller_paid_at) then
    raise exception 'This share is already marked paid — the payment time cannot be changed.';
  end if;
  if NEW.booked_at is distinct from OLD.booked_at then
    if OLD.booked_at is not null then
      raise exception 'This return is already booked.';
    end if;
    -- M98: only a share above zero needs a paid stamp — a net
    -- 1-naira split can leave one share at 0, and that side has
    -- nothing to pay, so booking must not wait for its stamp.
    if NEW.booked_at is not null
      and ((coalesce(NEW.buyer_share, 0) > 0 and NEW.buyer_paid_at is null)
        or (coalesce(NEW.seller_share, 0) > 0 and NEW.seller_paid_at is null)) then
      raise exception 'Both shares must be marked paid before the return can be booked.';
    end if;
  end if;
  if OLD.booked_at is not null and NEW.booking_ref is distinct from OLD.booking_ref then
    raise exception 'This return is already booked — the booking reference cannot be changed.';
  end if;
  return NEW;
end $$;

-- 5) Seller @ID lookalikes/team-sounding (M97 body + additions).
create or replace function public.pm_m92_handle_reserved(p_handle text)
returns boolean language plpgsql immutable set search_path = public as $$
declare v_squashed text; v_notrail text;
begin
  v_squashed := replace(p_handle, '_', '');
  v_notrail := regexp_replace(v_squashed, '[0-9]+$', '');
  return v_squashed ~ '(^admin|admin$)|escrow|wallet|security|moderator|administrator|helpdesk|helpcenter|customerservice|supportdesk'
     or v_squashed ~ '[0-9]{10,}'
     -- M96: 10+ digits anywhere, even split by a letter (@0803a1234567).
     or length(regexp_replace(v_squashed, '[^0-9]', '', 'g')) >= 10
     -- M96: staff/team impersonation (@theteamshop, @realstaff, @mystaff).
     or (v_notrail ~ '^(the|real|my|official)?(team|staff|admin|support|help|owner|system|mod|rio|richard)(shop|store|ng|pm|official|team|support)?$' and v_notrail <> 'richardshop') -- M97: example ID stays allowed, as in the app
     or v_notrail in ('pulse','pmteam','marketpulse','securewallet','seller','buyer','root','moderator','administrator')
     or p_handle in (
      'admin','administrator','support','official','pulsemarket','pulsehub',
      'pulse_market','pulse_hub','team','staff','moderator','mod','help',
      'verified','trusted','topseller','top_seller','seller','buyer','system',
      'security','payments','payment','wallet','escrow','refund','whatsapp',
      'telegram','instagram','tiktok','facebook','gmail','yahoo','outlook',
      'hotmail','root','owner','rio','richard')
     or v_squashed in ('admin','team','staff','owner','system','security','escrow','wallet','payment','payments','refund','help','mod','rio','richard','facebook')
     or v_squashed ~ 'pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|facebook|gmail|yahoo|outlook|hotmail'
     or v_squashed ~ '^(theadmin|admin[0-9]+|theteam|thestaff|theowner)$'
     or p_handle ~ '(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|rio|richard)(ng|s|official|team|support)?[0-9]*($|_)'
     or v_notrail ~ '^(team|staff|owner|system|help|payment|payments|refund|mod)(pm|rio|richard|only|me|ng|official|team|support|desk|center|centre)$'
     or v_notrail ~ '^pm(team|staff|owner|system|help|payment|payments|refund|mod|rio|richard)$'
     or v_notrail ~ '^(rio|richard)(pm|team|staff|owner|official|support)$'
     or v_notrail ~ '^pm(team|staff|owner|support|official|help)(ng|s)?$'
     or v_notrail ~ '^(pulse|pm)(ng|team|staff|owner|support|official|help|shop|store)$'
     or v_notrail ~ '^(team|staff|rio|payment|payments|escrow|wallet|refund|support|official)(shop|store|ng)$'
     or v_notrail ~ '^(help|team|seller|support|official|real|the)?(market|pm)(help|team|support|official|real)?$'
     or v_notrail ~ '^(seller|help|support)(team|desk)$'
     or v_notrail ~ '^(the)?(richard|rio)(real|official)?$'
     -- M98 mirror of app fix: @richardshop lookalikes and
     -- team-sounding IDs blocked; exact @richardshop stays allowed
     -- (callers also test the digit-stripped base, so the exact
     -- handle is exempted by name here, not by v_notrail).
     or (v_notrail ~ '^richard(shop(ng|s|team)?|help)$' and p_handle <> 'richardshop')
     or v_notrail in ('pmshopng','careteam','customercare','servicecenter',
        'servicecentre','servicedesk','trustandsafety','fraudteam',
        'disputeteam','resolutionteam');
end $$;
revoke all on function public.pm_m92_handle_reserved(text) from public;
grant execute on function public.pm_m92_handle_reserved(text) to anon, authenticated;

-- 6) Contact mirror additions (M97 body + new patterns).
create or replace function public.pm_m95_contact_extra()
returns trigger language plpgsql security definer set search_path = public as $$
declare v text; h text;
begin
  if auth.uid() is null or public.pm_is_owner() then return NEW; end if;
  if tg_table_name = 'listings' then
    if tg_op = 'UPDATE'
       and NEW.title is not distinct from OLD.title
       and NEW.description is not distinct from OLD.description
       and NEW.swap_wants is not distinct from OLD.swap_wants
       and NEW.courier is not distinct from OLD.courier
       and NEW.state is not distinct from OLD.state
       and NEW.seller_label is not distinct from OLD.seller_label then
      return NEW;
    end if;
    v := coalesce(NEW.title,'') || ' ' || coalesce(NEW.description,'') || ' '
      || coalesce(NEW.swap_wants,'') || ' ' || coalesce(NEW.courier,'') || ' '
      || coalesce(NEW.state,'') || ' ' || coalesce(NEW.seller_label,'');
  elsif tg_table_name = 'swap_offers' then
    if tg_op = 'UPDATE'
       and NEW.offer_title is not distinct from OLD.offer_title
       and NEW.offer_description is not distinct from OLD.offer_description then
      return NEW;
    end if;
    v := coalesce(NEW.offer_title,'') || ' ' || coalesce(NEW.offer_description,'');
  elsif tg_table_name = 'ratings' then
    if tg_op = 'UPDATE' and NEW.comment is not distinct from OLD.comment then
      return NEW;
    end if;
    v := coalesce(NEW.comment,'');
  elsif tg_table_name = 'shipping_checkpoints' then
    if tg_op = 'UPDATE'
       and NEW.location is not distinct from OLD.location
       and NEW.note is not distinct from OLD.note then
      return NEW;
    end if;
    v := coalesce(NEW.location,'') || ' ' || coalesce(NEW.note,'');
  else
    return NEW;
  end if;
  v := lower(v);
  for h in select (regexp_matches(v, '@[\w.]{4,}', 'g'))[1] loop
    if h <> '@pulsemarket' then
      raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
    end if;
  end loop;
  -- M97 mirror of app contactGuard: 'name dot shop', asking for
  -- the number/bank details without writing them.
  if v ~ '[\w-]+\s+dot\s+(shop|store|online|app)\M'
     or v ~ '(ask|dm|message|text|call)\s+(me\s+)?for\s+(my\s+)?(number|phone|bank details|account details|account number)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  if v ~ '[0-9][0-9 \-]{8,}[0-9]\s+(first ?bank|gtbank|gtb|gt|access( bank)?|union( bank)?|opay|palmpay|moniepoint|uba|zenith|kuda)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  -- M98 mirror of app contactGuard additions (2026-12-30).
  -- Digit-bearing handles for new platforms so honest words pass
  -- ('messenger bag', 'icloud storage'); pointers need no digit.
  if v ~ '\m(messenger|proton|icloud)\s+(is\s+)?@?[\w.]*[0-9][\w.]*'
     or v ~ '[\w-]+\s*(\[\.\]|\(\.\)|\{\.\})\s*(com|net|org|ng|io|co|me|shop|store|online|app)\M'
     or v ~ '\me\s+mail\s+(is\s+)?@?[\w.]*[0-9]'
     or v ~ '\mbank transfer\s+(is\s+)?@?[\w.]*[0-9]'
     or v ~ '\m(bio|profile)( link)? has (my )?(number|phone|contact|details)\M'
     or v ~ '\m(see|check)\s+(my\s+)?page\s+for\s+(my\s+)?(number|phone|contact|handle|whatsapp)\M'
     or v ~ '\mdiscord\s*\.?\s*gg\M'
     or v ~ '\m([a-z]\s+){3,}[a-z]?\s*on\s+(instagram|ig|tiktok|telegram|discord|snapchat|facebook|twitter)\M' then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  -- 'account name <name>' / 'gtb <name>' / '<name> gtb', with the
  -- honest neighbours the app allows kept out by exclusion.
  if (v ~ '\maccount name\s+(is\s+)?[a-z][\w.]{2,}'
      and v !~ '\maccount name\s+(is\s+)?(printed|wrong|invalid|missing|here|on|in)\M')
     or (v ~ '\mgtb\s+(is\s+)?@?[a-z][\w.]{2,}'
      and v !~ '\mgtb\s+(is\s+)?@?(app|account|login|bank|themed|style|shirt|dress|bag|cap|hoodie|book|top)\M')
     or (v ~ '\m[a-z][\w.]{2,}\s+gtb\M'
      and v !~ '\m(transfer|pay|paid|send|sent|bank|my|the|to|via|using)\s+gtb\M') then
    raise exception 'Do not put contact details here — chat inside PulseMarket instead.';
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m95_contact_extra() from public, anon, authenticated;

-- 7) Completed swap: active or reserved -> sold.
create or replace function public.pm_m97_swap_completed_sold()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status = 'accepted'
     and NEW.owner_received_at is not null
     and NEW.offerer_received_at is not null then
    update public.listings set status = 'sold'
     where id = NEW.listing_id and status in ('active', 'reserved'); -- M98: an active listing could strand too
  end if;
  return NEW;
end $$;
revoke all on function public.pm_m97_swap_completed_sold() from public, anon, authenticated;
drop trigger if exists pm_m97_swap_completed_sold on public.swap_offers;
create trigger pm_m97_swap_completed_sold
  after update on public.swap_offers
  for each row execute function public.pm_m97_swap_completed_sold();

-- 8+9) Invite first-fill checks + verification direct-edit validation (M93 body + M98).
create or replace function public.pm_validate_verification_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_resubmit boolean := coalesce(current_setting('pulsemarket.verification_resubmit', true) = 'true', false);
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  -- Milestone 17 resubmit path: resubmit_verification() sets the
  -- transaction flag 'pulsemarket.verification_resubmit' (the same
  -- pattern as the handoff flag the flagged check below
  -- recognises), and the RPC itself already checked the caller is
  -- the row owner and the row is 'rejected'. Only exactly rejected
  -- -> 'pending review' may pass here, and only with new ID
  -- photos — every other column is still locked, so university /
  -- student ID / student email / invite code / referral /
  -- chat_verified_only cannot move on a resubmit.
  -- (M19) replace_verification_photos() sets the same flag, and
  -- its RPC already checked the row is 'pending review', so the
  -- branch also allows 'pending review' -> 'pending review' with
  -- new photos — and nothing else. Both RPCs clear the rejection
  -- reason/note, so they must end up null here.
  if v_resubmit then
    if auth.uid() <> OLD.user_id then
      raise exception 'Only the student can resubmit their own verification.';
    end if;
    if OLD.status not in ('rejected', 'pending review') or NEW.status <> 'pending review' then
      raise exception 'A resubmission can only move a rejected or waiting verification back to pending review.';
    end if;
    if NEW.flagged is distinct from OLD.flagged
      or NEW.invite_code is distinct from OLD.invite_code
      or NEW.referred_by is distinct from OLD.referred_by
      or NEW.chat_verified_only is distinct from OLD.chat_verified_only
      or NEW.account_type is distinct from OLD.account_type
      or NEW.user_id is distinct from OLD.user_id then
      raise exception 'A resubmission can only update the ID photos and corrected details.';
    end if;
    -- M93: identity corrections only from a rejected row (never a
    -- pending photo replace), validated like the form.
    if OLD.status <> 'rejected'
       and (NEW.university is distinct from OLD.university
         or NEW.student_id is distinct from OLD.student_id
         or NEW.student_email is distinct from OLD.student_email
         or NEW.full_name is distinct from OLD.full_name
         or NEW.country is distinct from OLD.country
         or NEW.currency is distinct from OLD.currency) then
      raise exception 'Details can only be corrected when resubmitting a rejected verification.';
    end if;
    if OLD.status = 'rejected' and coalesce(NEW.account_type, 'student') = 'ordinary' then
      if char_length(btrim(coalesce(NEW.full_name,''))) not between 2 and 100
         or btrim(coalesce(NEW.full_name,'')) !~ '[[:alpha:]]'
         or char_length(btrim(coalesce(NEW.country,''))) not between 2 and 80
         or btrim(coalesce(NEW.country,'')) !~ '[[:alpha:]]'
         or coalesce(NEW.currency,'') !~ '^[A-Z]{3}$'
         or coalesce(NEW.full_name,'') ~ '[[:cntrl:]]'
         or coalesce(NEW.country,'') ~ '[[:cntrl:]]' then
        raise exception 'Check your name and country and try again.';
      end if;
    elsif OLD.status = 'rejected' then
      if char_length(btrim(coalesce(NEW.university,''))) not between 2 and 160
         or char_length(regexp_replace(lower(coalesce(NEW.university,'')), '[^a-z0-9]', '', 'g')) < 2
         or char_length(btrim(coalesce(NEW.student_id,''))) not between 2 and 50
         or char_length(regexp_replace(lower(coalesce(NEW.student_id,'')), '[^a-z0-9]', '', 'g')) < 2
         or char_length(btrim(coalesce(NEW.student_email,''))) > 120
         or (nullif(btrim(coalesce(NEW.student_email,'')),'') is not null
             and btrim(NEW.student_email) !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$')
         or coalesce(NEW.university,'') ~ '[[:cntrl:]]'
         or coalesce(NEW.student_id,'') ~ '[[:cntrl:]]'
         or coalesce(NEW.student_email,'') ~ '[[:cntrl:]]' then
        raise exception 'Check your student details and try again.';
      end if;
    end if;
    -- (M25) Photo rules branch on account type. Student rows keep
    -- the M19 checks verbatim (both ID photos, own folder).
    -- Ordinary rows have no student ID photos: the resubmit /
    -- replace needs the selfie (face_photo_url) instead, in the
    -- caller's own folder, and the optional government ID photo
    -- (gov_id_front_url) must be in the caller's own folder and
    -- a different file from the selfie when one is given.
    if coalesce(NEW.account_type, 'student') = 'ordinary' then
      if NEW.face_photo_url is null or btrim(NEW.face_photo_url) = '' then
        raise exception 'A resubmission needs a selfie photo for face verification.';
      end if;
      if split_part(NEW.face_photo_url, '?', 1) not like auth.uid()::text || '/%' then
        raise exception 'The selfie must be a photo you uploaded from this app.';
      end if;
      if NEW.gov_id_front_url is not null and btrim(NEW.gov_id_front_url) <> '' then
        if split_part(NEW.gov_id_front_url, '?', 1) not like auth.uid()::text || '/%' then
          raise exception 'The ID photo must be a photo you uploaded from this app.';
        end if;
        if NEW.gov_id_front_url = NEW.face_photo_url then
          raise exception 'The selfie and the ID photo must be different files.';
        end if;
      end if;
    else
      if NEW.id_front_url is null or btrim(NEW.id_front_url) = ''
        or NEW.id_back_url is null or btrim(NEW.id_back_url) = ''
        or NEW.id_front_url = NEW.id_back_url then
        raise exception 'A resubmission needs photos of the front and back of your student ID.';
      end if;
      if split_part(NEW.id_front_url, '?', 1) not like auth.uid()::text || '/%'
        or split_part(NEW.id_back_url, '?', 1) not like auth.uid()::text || '/%' then
        raise exception 'The ID photos must be photos you uploaded from this app.';
      end if;
    end if;
    -- (M19) A resubmit / replace clears the earlier rejection
    -- reason and note — it must never smuggle a new one in.
    if NEW.rejection_reason is not null or NEW.rejection_note is not null then
      raise exception 'A resubmission clears the earlier rejection reason.';
    end if;
    return NEW;
  end if;
  -- (M18) ID photos can only change through resubmit_verification()
  -- (the branch above, which returns early). A direct update that
  -- swaps the photo URLs is refused — otherwise the resubmit RPC's
  -- own-folder check means nothing.
  -- (M19) Same for replace_verification_photos(): the branch above
  -- is the only way photos change.
  -- (M25) Same branch as above, outside the resubmit flag:
  -- photo URLs can only change through the resubmit / replace
  -- RPCs. Student rows lock the two ID photos; ordinary rows
  -- lock the selfie and the optional government ID photo instead.
  -- (M26, H5) Cross-type photo lock. The old if/else branched
  -- on NEW.account_type only and locked only the row's own-type
  -- photos, so a student row could freely gain a selfie + gov ID
  -- photo and then flip to ordinary in a second statement with
  -- no face review. Each branch below fires when EITHER side is
  -- that type, and each branch locks BOTH photo sets: own-type
  -- photos stay locked exactly as before, and the other type's
  -- photos are locked too. Net effect on a direct (non-resubmit,
  -- non-owner) update: all four photo columns are locked, which
  -- is what the comments above already promise. The resubmit
  -- branch returns early and the owner bypass at the top returns
  -- NEW, so both legitimate paths are untouched.
  -- Verify: as a student, a direct UPDATE setting face_photo_url
  -- must fail; as an ordinary user, a direct UPDATE setting
  -- id_front_url must fail; a resubmit RPC still changes photos.
  if coalesce(OLD.account_type, 'student') = 'student'
    or coalesce(NEW.account_type, 'student') = 'student' then
    if NEW.id_front_url is distinct from OLD.id_front_url
      or NEW.id_back_url is distinct from OLD.id_back_url then
      raise exception 'ID photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
    if NEW.face_photo_url is distinct from OLD.face_photo_url
      or NEW.gov_id_front_url is distinct from OLD.gov_id_front_url then
      raise exception 'Face verification photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
  end if;
  if coalesce(OLD.account_type, 'student') = 'ordinary'
    or coalesce(NEW.account_type, 'student') = 'ordinary' then
    if NEW.face_photo_url is distinct from OLD.face_photo_url
      or NEW.gov_id_front_url is distinct from OLD.gov_id_front_url then
      raise exception 'Face verification photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
    if NEW.id_front_url is distinct from OLD.id_front_url
      or NEW.id_back_url is distinct from OLD.id_back_url then
      raise exception 'ID photos can only be changed by resubmitting your verification or replacing them while under review.';
    end if;
  end if;
  -- (M26, H5 + M6) Once approved, the verified identity is
  -- frozen: a direct update must not change account_type,
  -- full_name, country or currency. The owner bypass at the top
  -- of this function still lets the team correct a row, and the
  -- resubmit branch above only runs for rejected / pending-review
  -- rows, so neither legitimate path is affected. Pending rows
  -- are deliberately NOT locked here (see the section header):
  -- a pending flip is still reviewed under the new type.
  -- Verify: as the user, UPDATE verifications SET country =
  -- 'Ghana' on an approved row must fail with the message below;
  -- the same update on a pending row must pass this check.
  if OLD.status = 'approved' then
    if NEW.account_type is distinct from OLD.account_type
      or NEW.full_name is distinct from OLD.full_name
      or NEW.country is distinct from OLD.country
      or NEW.currency is distinct from OLD.currency then
      raise exception 'Account type, name, country and currency cannot be changed after verification is approved.';
    end if;
  end if;
  -- (M19) The rejection reason and note are set only by the team
  -- review RPC (§3). A student writing them directly — e.g. to
  -- fake a rejection, or to wipe a real one — is refused.
  if NEW.rejection_reason is distinct from OLD.rejection_reason
    or NEW.rejection_note is distinct from OLD.rejection_note then
    raise exception 'Only the PulseMarket team can set a rejection reason.';
  end if;
  if NEW.status is distinct from OLD.status then
    raise exception 'Only the PulseMarket team can change a verification status.';
  end if;
  if NEW.flagged is distinct from OLD.flagged
    and not coalesce(current_setting('pulsemarket.handoff_rpc', true) = 'true', false) then
    raise exception 'Only the PulseMarket team can flag an account.';
  end if;
  if NEW.university is distinct from OLD.university
    or NEW.student_id is distinct from OLD.student_id
    or NEW.student_email is distinct from OLD.student_email
  then
    raise exception 'University, student ID and student email cannot be changed after verification is submitted.';
  end if;
  -- (DB-9) Invite codes may be backfilled exactly once: rows created
  -- before invite codes existed have invite_code NULL, and
  -- getOrCreateInviteCode() fills it in. Any other change is refused.
  -- M98: the first fill must be a real PM-XXXXXX code (app shape:
  -- no I/O/0/1), an empty string counts as not-yet-filled, and
  -- self-referral is checked when the invite code itself is set
  -- (referred_by may already hold the same code).
  if NEW.invite_code is distinct from OLD.invite_code then
    if nullif(btrim(coalesce(OLD.invite_code, '')), '') is not null then
      raise exception 'Invite code cannot be changed after verification is submitted.';
    end if;
    if coalesce(NEW.invite_code, '') !~ '^PM-[A-HJ-NP-Z2-9]{6}$' then
      raise exception 'That invite code does not look right.';
    end if;
    if NEW.invite_code = NEW.referred_by then
      raise exception 'You cannot refer yourself.';
    end if;
  end if;
  if NEW.referred_by is distinct from OLD.referred_by then
    if nullif(btrim(coalesce(OLD.referred_by, '')), '') is not null then
      raise exception 'A referral cannot be changed once recorded.';
    end if;
    if NEW.referred_by is not null
       and NEW.referred_by !~ '^PM-[A-HJ-NP-Z2-9]{6}$' then
      raise exception 'That invite code does not look right.';
    end if;
    if NEW.referred_by = NEW.invite_code then
      raise exception 'You cannot refer yourself.';
    end if;
  end if;
  -- M98: direct edits to name/country/currency on a pending or
  -- rejected row are validated like the form (only the fields
  -- actually changed, so an untouched legacy value cannot block
  -- an honest correction). Resubmit corrections return early
  -- above and are untouched; approved identity stays locked.
  if OLD.status in ('pending review', 'rejected') then
    if NEW.full_name is distinct from OLD.full_name
       and (char_length(btrim(coalesce(NEW.full_name, ''))) not between 2 and 100
         or btrim(coalesce(NEW.full_name, '')) !~ '[[:alpha:]]'
         or coalesce(NEW.full_name, '') ~ '[[:cntrl:]]') then
      raise exception 'Enter your full name (2-100 characters).';
    end if;
    if NEW.country is distinct from OLD.country
       and (char_length(btrim(coalesce(NEW.country, ''))) not between 2 and 80
         or btrim(coalesce(NEW.country, '')) !~ '[[:alpha:]]'
         or coalesce(NEW.country, '') ~ '[[:cntrl:]]') then
      raise exception 'Choose your country.';
    end if;
    if NEW.currency is distinct from OLD.currency
       and coalesce(NEW.currency, '') !~ '^[A-Z]{3}$' then
      raise exception 'That currency does not look right.';
    end if;
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_validate_verification_update_trg on public.verifications;
create trigger pm_validate_verification_update_trg
  before update on public.verifications
  for each row execute function public.pm_validate_verification_update();
revoke all on function public.pm_validate_verification_update() from public, anon, authenticated;

commit;
