-- ===========================================================================
-- Milestone 49 — Night deep check, 2026-12-08: seven follow-ups to the
--   security-audit fixes (M47/M48) and to gaps the night sweep found
--   in the carried-forward triggers. Each section carries its function
--   forward WHOLE from the latest definition (see the per-section
--   header) with ONLY the change marked (M49) — verified by diff.
--
--   STATUS: UNRUN. Run ONCE in the Supabase SQL Editor, top to
--   bottom, after Richard approves in chat. Code first, then SQL is
--   the rule — but this milestone ships NO app-code change, so there
--   is nothing to push first: the app already sends the /verify and
--   /handoff links §1 unblocks (listings.js, handoff.js), and
--   already refuses 'delivered' checkpoints outright (§7 backstop).
--   M44–M48 are ALL live — NEVER re-run any of them.
--
--   NEVER RE-RUN after this file runs:
--     milestone-47.sql — it would downgrade insert_notification
--       (§1) and pm_validate_order_update (§2) to the pre-M49
--       bodies.
--     milestone-27.sql — it would downgrade
--       pm_verify_evidence_insert (§3).
--     milestone-31.sql — it would downgrade
--       pm_validate_conversation_update (§4).
--     milestone-23.sql / milestone-24.sql — they would downgrade
--       verify_seller_code (§5) and pm_freeze_handoff_fields (§6).
--     milestone-39.sql — it would downgrade
--       pm_validate_checkpoint_insert (§7).
--   The earlier never-re-run rules still stand (see the
--   milestone-47.sql header): M31–M46, M7, M10–M17, M33 after
--   M34/M36, M38 after M40/M42, M40 after M42, M42 after M43,
--   M44 after M47, M45 after M46, M46 after M47. This file itself
--   is idempotent (create or replace — a re-run installs the same
--   bodies again), but NEVER re-run it after a later milestone
--   redefines one of its functions — check the latest milestone
--   first. M48 is untouched by this file and stays live as-is.
--
--   §1 — insert_notification(), carried forward from
--     milestone-47.sql §1 with ONLY the (M49) changes: '/verify'
--     and '/handoff/<uuid>' join the link allowlist, and a
--     '/handoff/' branch joins the link-binding section. This
--     closes the known M47 gap: verification-decision notices
--     (team -> /verify, listings.js) and handoff-code notices
--     (seller -> /handoff/<uuid>, handoff.js) never landed —
--     the allowlist refused both links.
--   §2 — pm_validate_order_update(), carried forward from
--     milestone-47.sql §2 with ONLY the (M49) §7 changes: the
--     handoff photos are bound to THIS order and role (same
--     pattern as the M47 §9 waybill/receipt binding), must exist
--     in storage, and must differ from each other.
--   §3 — pm_verify_evidence_insert(), carried forward from
--     milestone-27.sql §6 with ONLY the (M49) change: the file
--     must be THIS order's evidence of THIS kind
--     (<user>/evidence-<orderId>-<kind>-<ts>.<ext>, the path
--     uploadEvidence writes in src/lib/evidence.js). The
--     kind→role rule (unboxing/dispute/return = buyer,
--     packing/waybill/receipt = seller) was already enforced by
--     M27 §6 and is carried forward unchanged.
--   §4 — pm_validate_conversation_update(), carried forward from
--     milestone-31.sql §1 with ONLY the (M49) change: clearing
--     the agreed price (no open order) also clears agreed_terms,
--     so a stranded snapshot cannot refuse the next order in
--     pm_validate_order_insert (same as the M40 §4 cancel-clear
--     trigger, which already clears both).
--   §5 — verify_seller_code(), carried forward from
--     milestone-24.sql §9 (the LATEST definition — NOT the
--     milestone-14 copy). NO change: the atomic wrong-code count
--     the night check asked for is ALREADY live since M23/M24
--     (SELECT ... FOR UPDATE + SET code_attempts =
--     code_attempts + 1 ... RETURNING). The M14 body must NOT be
--     restored: M24 §9 deliberately REMOVED the
--     'update verifications set flagged = true' line — only the
--     buyer can call this function, so it flagged the honest
--     buyer and locked them out of the marketplace while the
--     5-attempt lock already stops the guessing. Re-adding it
--     would reintroduce that bug.
--   §6 — pm_freeze_handoff_fields(), carried forward from
--     milestone-23.sql §13 with ONLY the (M49) change: the frozen
--     check tests NEW.frozen as well as OLD.frozen, so a single
--     combined UPDATE flipping frozen=true together with a
--     handoff field is refused (pm_validate_order_update already
--     does this — M47 §2 note; this aligns the freeze trigger).
--   §7 — pm_validate_checkpoint_insert(), carried forward from
--     milestone-39.sql §3 with ONLY the (M49) changes: the rank
--     check from milestone-22.sql is restored — a checkpoint
--     whose rank is below the latest checkpoint's rank is
--     refused, and a repeated 'delivered' checkpoint is refused
--     — with M22's order-row lock so the check reads a stable
--     latest row. The rank check was dropped when M36 §17 carried
--     the trigger forward from the M16 copy instead of the M22
--     one. The app also refuses 'delivered' checkpoints outright
--     (addCheckpoint, src/lib/shipping.js), so delivery is
--     confirmed only via the delivery PIN + unboxing video.
--
-- VERIFY AFTER RUNNING (in the SQL Editor):
--   The functions below read the caller from the JWT, so a raw
--   test without one proves nothing. For EVERY step below, act
--   as a user first, in the SAME session, with:
--     select set_config('request.jwt.claims',
--       '{"sub":"<user-uuid>","email":"<that-user-email>"}', false);
--   and reset it afterwards with:
--     select set_config('request.jwt.claims', '', false);
--   Most checks need the two-account test (a buyer and a seller
--   with a conversation and orders) — run them there, not on
--   empty tables. V1 (markers) needs no test data. See V1–V7 at
--   the end of this file.
-- ===========================================================================

-- ===========================================================================
-- §1) M47 §1 — insert_notification(), carried forward from
--   supabase/milestone-47.sql §1 (the latest definition) with
--   ONLY the (M49) changes (verified by diff): '/verify' and
--   '/handoff/<uuid>' join the link allowlist, and a '/handoff/'
--   branch joins the link-binding section. No existing gate,
--   message or behaviour is changed.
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
  -- link it (handoff.js). Both were refused by this allowlist
  -- until now, so neither notice ever landed. Anything else —
  -- an external URL, a // host, a made-up path, a malformed
  -- UUID — is refused. With this check in place the release
  -- branch's substring(p_link from 8)::uuid cast can no
  -- longer fail on a bad link, so it needs no wrapping.
  if p_link is not null and btrim(p_link) <> '' then
    if btrim(p_link) ~* '^/(order|chat|tracking|dispute|listing|handoff)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      or btrim(p_link) ~* '^/chat$'
      or btrim(p_link) ~* '^/wallet$'
      or btrim(p_link) ~* '^/verify$' then
      null;
    else
      raise exception 'A notification can only link to a page inside this app.';
    end if;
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
  -- The body test excludes the honest markPaid wording ('…
  -- before the money is held'), which says the team confirms
  -- first and claims nothing held yet.
  if p_kind = 'order' and not v_via_team
    and (
      lower(btrim(p_title)) ~ 'money held|payment confirmed'
      or (p_body is not null
          and lower(p_body) like '%money is held%'
          and lower(p_body) not like '%before the money is held%')
    ) then
    raise exception 'Only the PulseMarket team can say the money is held.';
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
    if (lower(btrim(p_title)) like '%delivered%'
        or (p_body is not null and lower(p_body) like '%delivered%'))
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
      -- notice names no order and is refused. /verify needs
      -- no branch: it is a plain route like /chat and /wallet.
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
-- §2) M47 §2 — pm_validate_order_update(), carried forward from
--   supabase/milestone-47.sql §2 (the latest definition) with
--   ONLY the §7 handoff-photo checks changed (marked (M49),
--   verified by diff): each handoff photo must match the app's
--   bound upload pattern for THIS order and role
--   ('<user>/handoff-<orderId>-buyer-<ts>.jpg' /
--   '-seller-<ts>.jpg', handoff.js uploadHandoffPhoto), must
--   exist in storage, and the two photos must differ — the same
--   three rules M47 §9 put on the waybill/receipt photos. The
--   trigger re-creation from M47 §2 is carried forward unchanged.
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

  -- 1) Money and identity fields never change after the order is placed.
  if NEW.id is distinct from OLD.id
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
    or NEW.ship_to_country is distinct from OLD.ship_to_country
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

  -- 9) Shipping proof: seller only, only with the held -> shipped move.
  -- (f) One exception: setting ONLY the shipping_advance_released
  -- flag, on a shipped/delivered order whose proof is complete and
  -- whose advance is already in the ledger — the retry step in
  -- submitShippingProof, after the advance was paid but the flag
  -- update was lost.
  if NEW.delivery_pin is distinct from OLD.delivery_pin
    or NEW.waybill_number is distinct from OLD.waybill_number
    or NEW.waybill_photo is distinct from OLD.waybill_photo
    or NEW.receipt_photo is distinct from OLD.receipt_photo
    or NEW.driver_phone is distinct from OLD.driver_phone
    or NEW.shipping_proof_at is distinct from OLD.shipping_proof_at
    or NEW.shipping_advance_released is distinct from OLD.shipping_advance_released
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
        and NEW.delivery_pin ~ '^[0-9]{6}$'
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
      if not v_owner or OLD.return_status <> 'opened' then
        raise exception 'Only the PulseMarket team can resolve an open return.';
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
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.total then
            raise exception 'A seller-fault return refunds the buyer the order total in full — the recorded refund does not match.';
          end if;
        elsif OLD.return_reason like 'Buyer fault%' then
          if (select coalesce(sum(amount), 0) from public.wallet_ledger
              where order_id = OLD.id and kind = 'refund' and bucket = 'available') <> OLD.item_price then
            raise exception 'A buyer-fault return refunds the buyer the item price only — the recorded refund does not match.';
          end if;
        end if;
        if OLD.return_reason like 'Buyer fault%'
          and greatest(OLD.shipping_fee - coalesce((
            select sum(amount) from public.wallet_ledger
            where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available'
          ), 0), 0) > 0
          and not exists (
            select 1 from public.wallet_ledger
            where order_id = OLD.id and kind = 'release' and bucket = 'available'
              and amount = greatest(OLD.shipping_fee - coalesce((
                select sum(amount) from public.wallet_ledger
                where order_id = OLD.id and kind = 'shipping_advance' and bucket = 'available'
              ), 0), 0)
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

drop trigger if exists pm_validate_order_update_trg on public.orders;
create trigger pm_validate_order_update_trg
  before update on public.orders
  for each row execute function public.pm_validate_order_update();

-- ===========================================================================
-- §3) M27 §6 — pm_verify_evidence_insert(), carried forward from
--   supabase/milestone-27.sql §6 (the latest definition) with
--   ONLY the (M49) change (verified by diff): the stored file
--   must be THIS order's evidence of THIS kind. uploadEvidence
--   (src/lib/evidence.js) stores every evidence file at
--   <user-id>/evidence-<orderId>-<kind>-<timestamp>.<ext> in the
--   evidence-media bucket, so a URL in the caller's own folder
--   for another order — or for another kind — is not this
--   order's evidence: a buyer could otherwise file a dispute
--   video recorded for a different order, or a seller's packing
--   video could stand in as the buyer's unboxing video. The
--   check fails closed as unverified, like every other check in
--   this trigger — it never raises, so the row is still stored
--   and the student can see why it did not count. The
--   kind→role rule (unboxing/dispute/return = buyer,
--   packing/waybill/receipt = seller) was already enforced by
--   M27 §6 and is carried forward unchanged, as are the
--   duration bounds and the verified recomputation. The trigger
--   is re-created, as in M27.
-- ===========================================================================
create or replace function public.pm_verify_evidence_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_seconds integer;
  v_path text;
  v_order public.orders%rowtype;
  v_mimetype text;
begin
  if auth.uid() is null then
    return NEW;
  end if;

  -- (M27 §6) Evidence belongs to an order. A direct API insert used
  -- to be able to file evidence with no order at all; the row then
  -- earned a tick that no order page could ever show.
  if NEW.order_id is null then
    NEW.verified := false;
    NEW.verified_reason := 'Evidence needs an order.';
    return NEW;
  end if;

  -- (M26 H1) The file must really exist in the caller's own folder in
  -- the evidence-media bucket. A direct API insert used to be able to
  -- claim any URL with any duration and earn a verified tick: this
  -- trigger only recomputed verified from caller-supplied fields and
  -- never checked the file existed. Parse the stored URL back to its
  -- storage path (public URL, signed URL, or bare path — see
  -- storagePathFromUrl in src/lib/evidence.js), require the path to
  -- sit under the caller's own user folder, and require a matching
  -- row in storage.objects. Anything else fails closed as unverified
  -- (verified := false + reason, the trigger's existing behaviour for
  -- every failed check — it never raises), so the row is still stored
  -- and the student can see why it did not count.
  if NEW.url like '%/evidence-media/%' then
    v_path := split_part(split_part(NEW.url, '/evidence-media/', 2), '?', 1);
  else
    -- Bare storage path (no URL at all), query string stripped.
    v_path := split_part(NEW.url, '?', 1);
  end if;
  if v_path is null
    or v_path = ''
    or v_path not like auth.uid()::text || '/%'
    or not exists (
      select 1 from storage.objects
      where bucket_id = 'evidence-media'
        and name = v_path
    ) then
    NEW.verified := false;
    NEW.verified_reason := 'Evidence must be a file you uploaded from this app.';
    return NEW;
  end if;

  -- (M49) The file must be THIS order's evidence of THIS kind.
  -- uploadEvidence writes '<user>/evidence-<orderId>-<kind>-
  -- <timestamp>.<ext>' and inserts the row with the same kind, so
  -- an honest app upload always matches this pattern. A file for
  -- another order, or for another kind on the same order, fails
  -- closed as unverified. coalesce on NEW.kind: a null kind can
  -- never match a real upload path, so it fails here instead of
  -- passing on a null pattern (LIKE NULL is never true).
  if v_path not like auth.uid()::text || '/evidence-' || NEW.order_id::text || '-' || coalesce(NEW.kind, '') || '-%' then
    NEW.verified := false;
    NEW.verified_reason := 'Evidence must be a file uploaded from this app for this order.';
    return NEW;
  end if;

  -- (M27 §6) The stored file's mimetype must match the claimed
  -- media_type: a video renamed .jpg (or a photo renamed .webm)
  -- used to earn a tick, because the trigger only trusted the
  -- caller's media_type field. Supabase stores the real mimetype
  -- at upload; a missing mimetype fails closed like every other
  -- failed check here (unverified, never raised).
  select (o.metadata ->> 'mimetype') into v_mimetype
  from storage.objects o
  where o.bucket_id = 'evidence-media'
    and o.name = v_path;
  if NEW.media_type = 'photo'
    and (v_mimetype is null or v_mimetype not like 'image/%') then
    NEW.verified := false;
    NEW.verified_reason := 'This must be a photo file, not a video.';
    return NEW;
  end if;
  if NEW.media_type = 'video'
    and (v_mimetype is null or v_mimetype not like 'video/%') then
    NEW.verified := false;
    NEW.verified_reason := 'This must be a video file, not a photo.';
    return NEW;
  end if;

  -- (M27 §6) Role check: packing / waybill / receipt are the
  -- seller's proof that the parcel went out; unboxing / dispute /
  -- return are the buyer's proof of what arrived. The app enforces
  -- this, but a direct API insert used to let the buyer "pack" the
  -- parcel or the seller file a "dispute" video against their own
  -- order. Handoff photos are left open — both sides are at the
  -- meetup, and either may take the photo. The team is exempt, as
  -- everywhere else in this file.
  select * into v_order from public.orders where id = NEW.order_id;
  if not found then
    NEW.verified := false;
    NEW.verified_reason := 'That order does not exist.';
    return NEW;
  end if;
  if NEW.kind in ('packing', 'waybill', 'receipt')
    and auth.uid() <> v_order.seller_id
    and not public.pm_is_owner() then
    NEW.verified := false;
    NEW.verified_reason := 'Only the seller can add this proof.';
    return NEW;
  end if;
  if NEW.kind in ('unboxing', 'dispute', 'return')
    and auth.uid() <> v_order.buyer_id
    and not public.pm_is_owner() then
    NEW.verified := false;
    NEW.verified_reason := 'Only the buyer can add this proof.';
    return NEW;
  end if;

  if NEW.kind in ('handoff', 'waybill', 'receipt', 'return') then
    -- Photo kinds: a photo present is enough; videos never count.
    NEW.duration_seconds := null;
    if NEW.media_type <> 'photo' then
      NEW.verified := false;
      NEW.verified_reason := 'This must be a photo, not a video.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
    return NEW;
  end if;

  -- Video kinds.
  if NEW.media_type <> 'video' then
    NEW.verified := false;
    NEW.verified_reason := 'This must be a video — record it in the app.';
    return NEW;
  end if;
  if NEW.duration_seconds is null then
    NEW.verified := false;
    NEW.verified_reason := 'Could not measure the video length.';
    return NEW;
  end if;
  v_seconds := NEW.duration_seconds;

  if NEW.kind = 'dispute' then
    if v_seconds < 10 or v_seconds > 20 then
      NEW.verified := false;
      NEW.verified_reason := 'Video is ' || v_seconds || 's — dispute evidence must be 10–20s.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
  elsif NEW.kind = 'packing' then
    if v_seconds < 15 or v_seconds > 30 then
      NEW.verified := false;
      NEW.verified_reason := 'Video is ' || v_seconds || 's — packing video must be 15–30s.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
  elsif NEW.kind = 'unboxing' then
    if v_seconds <= 0 or v_seconds > 60 then
      NEW.verified := false;
      NEW.verified_reason := 'Video is ' || v_seconds || 's — unboxing video must be no longer than 60 seconds.';
    else
      NEW.verified := true;
      NEW.verified_reason := null;
    end if;
  else
    NEW.verified := false;
    NEW.verified_reason := 'Unknown evidence kind.';
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_verify_evidence_insert_trg on public.evidence;
create trigger pm_verify_evidence_insert_trg
  before insert on public.evidence
  for each row execute function public.pm_verify_evidence_insert();

-- ===========================================================================
-- §4) M31 §1 — pm_validate_conversation_update(), carried forward
--   from supabase/milestone-31.sql §1 (the latest definition) with
--   ONLY the (M49) change (verified by diff): in the branch that
--   allows clearing agreed_price to null when no open order
--   exists, the agreed snapshot is cleared too
--   (NEW.agreed_terms := null). Without it a cancelled order
--   leaves a stranded snapshot behind whenever the price is
--   cleared by any path other than the M40 §4 cancel-clear
--   trigger (which already clears both), and the stranded
--   snapshot then refuses the next order in
--   pm_validate_order_insert. Setting a price still needs an
--   accepted offer, and clearing under a live order is still
--   refused. The trigger is re-created, as in M31.
-- ===========================================================================
create or replace function public.pm_validate_conversation_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return NEW;
  end if;
  if NEW.listing_id is distinct from OLD.listing_id
    or NEW.buyer_id is distinct from OLD.buyer_id
    or NEW.seller_id is distinct from OLD.seller_id
    or NEW.listing_title is distinct from OLD.listing_title
    or NEW.listing_price is distinct from OLD.listing_price
    or NEW.seller_label is distinct from OLD.seller_label
    or NEW.created_at is distinct from OLD.created_at
  then
    raise exception 'A conversation cannot be moved to another listing or person.';
  end if;
  if NEW.agreed_price is distinct from OLD.agreed_price then
    if NEW.agreed_price is null then
      -- (M31) An agreed price may be cleared ONLY when no open
      -- order exists for this listing. At cancel time the order
      -- itself is already 'cancelled', so the orders trigger below
      -- passes this check; a direct caller clearing the price
      -- under a live order is still refused.
      if exists (
        select 1 from public.orders o
        where o.listing_id = OLD.listing_id
          and o.status in ('reserved', 'paid', 'held', 'shipped', 'delivered')
      ) then
        raise exception 'An agreed price cannot be removed while an order is open for this listing.';
      end if;
      -- (M49) The snapshot dies with the price: a stranded
      -- agreed_terms would refuse the next order in
      -- pm_validate_order_insert (it honours a snapshot whose
      -- price is gone). Same as the M40 §4 cancel-clear trigger,
      -- which already clears both. Assigning NEW.agreed_terms
      -- here is fine despite the M40 §5 column revoke: the
      -- revoke blocks an UPDATE statement that SETS the column,
      -- and this trigger (SECURITY DEFINER) writes it, exactly
      -- as the cancel-clear trigger already does.
      NEW.agreed_terms := null;
    else
      if not exists (
        select 1 from public.messages m
        where m.conversation_id = OLD.id
          and m.kind = 'offer'
          and m.offer_status = 'accepted'
          and m.offer_amount = NEW.agreed_price
      ) then
        raise exception 'An agreed price can only be set to an offer the other side accepted.';
      end if;
      -- (M19) Later-rejected / flagged: the agreed price cannot be
      -- set in a chat where either side is no longer an approved,
      -- unflagged student.
      if not public.pm_chat_verification_ok(OLD.buyer_id, OLD.seller_id) then
        raise exception 'An agreed price cannot be set — one of the students in this chat is no longer verified.';
      end if;
    end if;
  end if;
  if NEW.buyer_last_read_at is distinct from OLD.buyer_last_read_at
    and auth.uid() <> OLD.buyer_id then
    raise exception 'Only the buyer can mark their side read.';
  end if;
  if NEW.seller_last_read_at is distinct from OLD.seller_last_read_at
    and auth.uid() <> OLD.seller_id then
    raise exception 'Only the seller can mark their side read.';
  end if;
  -- (M20 M-10) last_message_at may only move forward to about now.
  -- A far-future value would pin the chat at the top of the list
  -- and a backwards value would bury it. Five minutes of slack
  -- covers a phone clock running fast.
  if NEW.last_message_at is distinct from OLD.last_message_at then
    if NEW.last_message_at is null
      or NEW.last_message_at < coalesce(OLD.last_message_at, NEW.last_message_at)
      or NEW.last_message_at > now() + interval '5 minutes' then
      raise exception 'last_message_at can only move to now.';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_validate_conversation_update_trg on public.conversations;
create trigger pm_validate_conversation_update_trg
  before update on public.conversations
  for each row execute function public.pm_validate_conversation_update();

-- ===========================================================================
-- §5) M24 §9 — verify_seller_code(), carried forward from
--   supabase/milestone-24.sql §9 (the LATEST definition — it
--   supersedes milestone-23.sql §10 and milestone-14.sql §2).
--   NO CHANGE (verified by diff against M24): the atomic
--   wrong-code count the night check asked for is ALREADY live —
--   the order row is locked with SELECT ... FOR UPDATE before
--   the count is read, and the count is incremented with
--   SET code_attempts = code_attempts + 1 ... RETURNING
--   code_attempts, so parallel wrong guesses cannot all write
--   back the same number. Do NOT "fix" this from the M14 copy:
--   M14 read the count without a lock, and M24 §9 also
--   deliberately REMOVED the 'update verifications set flagged
--   = true' line — only the buyer can call this function, so it
--   flagged the honest buyer and locked them out of the
--   marketplace (a flagged buyer fails pm_chat_verification_ok
--   and cannot send/answer offers or sell) while the 5-attempt
--   lock already stops the guessing. The 5-attempt lock itself
--   is unchanged: at 5 wrong codes the handoff locks and the
--   attempts are written to security_log. The revoke/grant is
--   carried forward from M23 (M24 redefined the function
--   without re-granting; CREATE OR REPLACE preserves grants,
--   and restating them here is a no-op).
-- ===========================================================================
create or replace function public.verify_seller_code(p_order_id uuid, p_code text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_code text;
  v_attempts integer;
  v_typed text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to scan the seller code.';
  end if;
  v_typed := upper(btrim(coalesce(p_code, '')));
  if v_typed = '' then
    raise exception 'Type the seller code shown on the seller''s phone.';
  end if;

  -- Lock the order row first: concurrent scans for this order queue
  -- here, so each one sees the fresh attempt count (Milestone 14
  -- read the count without a lock, and parallel wrong guesses all
  -- wrote back the same number).
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'Order not found.';
  end if;
  if v_order.delivery_method <> 'meetup' then
    raise exception 'This handoff is only for meet-in-person orders.';
  end if;
  if v_order.status in ('cancelled', 'refunded', 'released') then
    raise exception 'This order is closed — there is no handoff to scan.';
  end if;
  -- (Milestone 23) A frozen order (open dispute) must not be
  -- scanned: the code check is the first handoff step, and letting
  -- it through would let a seller get the buyer to scan after a
  -- "never received it" dispute was filed. The app refuses it too
  -- (handoff.js), and the handoff-fields trigger (§13) is the
  -- backstop for direct updates.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;
  if v_order.buyer_id <> auth.uid() then
    raise exception 'Only the buyer can scan the seller code.';
  end if;
  if v_order.handoff_locked then
    raise exception 'This handoff is locked — contact support.';
  end if;
  if v_order.handoff_scanned_at is not null then
    raise exception 'This handoff has already been scanned.';
  end if;

  select code into v_code from public.handoff_codes where order_id = p_order_id;
  if v_code is null then
    raise exception 'This handoff has no seller code yet — the seller opens the handoff first.';
  end if;

  -- From here on the orders trigger would refuse these writes from
  -- an app user, so the flag below tells it this change came from
  -- the code check itself. The flag is transaction-local
  -- (set_config ... true) and cannot be set through the API.
  perform set_config('pulsemarket.handoff_rpc', 'true', true);

  if v_typed = v_code then
    update public.orders
    set handoff_scanned_at = now(), updated_at = now()
    where id = p_order_id;
    return true;
  end if;

  -- Wrong code: count it atomically, log it and lock at 5 — then
  -- return false (never raise here: an exception would undo the
  -- counting). (Milestone 24) The old code also flagged the
  -- caller's verification row — but only the BUYER can call this
  -- function, so it flagged the honest buyer and locked them out
  -- of the marketplace (a flagged buyer fails
  -- pm_chat_verification_ok and cannot send/answer offers or sell)
  -- while the 5-attempt lock already stops the guessing. The flag
  -- is no longer set here; unlocking a handoff never unflagged,
  -- so accounts flagged by the old code stay flagged until the
  -- team clears them (see the pre-run check).
  update public.orders
  set code_attempts = code_attempts + 1, updated_at = now()
  where id = p_order_id
  returning code_attempts into v_attempts;

  if v_attempts >= 5 then
    update public.orders
    set handoff_locked = true, updated_at = now()
    where id = p_order_id;
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'wrong_code',
            'Wrong seller code attempt ' || v_attempts || ' of 5 for order ' || v_order.code || '.');
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'handoff_locked',
            'Handoff locked after ' || v_attempts || ' wrong seller codes for order ' || v_order.code || '.');
  else
    insert into public.security_log (user_id, order_id, action, detail)
    values (auth.uid(), p_order_id, 'wrong_code',
            'Wrong seller code attempt ' || v_attempts || ' of 5 for order ' || v_order.code || '.');
  end if;
  return false;
end;
$$;

revoke execute on function public.verify_seller_code(uuid, text) from public;
grant execute on function public.verify_seller_code(uuid, text) to authenticated;

-- ===========================================================================
-- §6) M23 §13 — pm_freeze_handoff_fields(), carried forward from
--   supabase/milestone-23.sql §13 (the only definition) with ONLY
--   the (M49) change (verified by diff): the frozen check tests
--   NEW.frozen as well as OLD.frozen. A single combined UPDATE
--   flipping frozen=true together with a handoff field used to
--   slip past this trigger (it read OLD.frozen only) — the
--   bypass was closed in practice because
--   pm_validate_order_update already checks both (M47 §2 note),
--   but this aligns the freeze trigger itself, so the rule no
--   longer depends on both triggers firing. The team bypass and
--   the unfreeze exemption are unchanged: the unfreeze itself
--   only flips `frozen`, so it never trips this check. The
--   trigger is re-created, as in M23.
-- ===========================================================================
create or replace function public.pm_freeze_handoff_fields()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- (Milestone 23) No handoff evidence may change while the order
  -- is frozen (open dispute): the scan, photos and confirmations
  -- are the meetup proof the team is reviewing. Money cannot move
  -- while frozen (status moves and release are blocked), but the
  -- handoff fields are plain columns the old trigger left alone —
  -- a seller could get the buyer to scan + confirm after a
  -- "never received it" dispute was filed, and the team would see
  -- "handoff complete" with no way to know it happened after the
  -- filing. The team bypasses this (a bad state can always be
  -- fixed by hand), and the unfreeze itself only flips `frozen`,
  -- so this never blocks it. The verify_seller_code RPC refuses
  -- frozen scans on its own (§10); this is the backstop for
  -- direct updates. confirmHandoff also logs a timestamped
  -- 'handoff_confirmed' security event, so the team can see WHEN
  -- each side confirmed.
  -- (M49) Test NEW.frozen too: a single combined UPDATE flipping
  -- frozen=true together with a handoff field used to pass this
  -- trigger, because it only read the order as it stood BEFORE
  -- the update. pm_validate_order_update already refuses that
  -- shape (M47 §2); this trigger now does the same on its own.
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  if (coalesce(OLD.frozen, false) or coalesce(NEW.frozen, false))
    and (NEW.handoff_scanned_at is distinct from OLD.handoff_scanned_at
         or NEW.handoff_photo_buyer is distinct from OLD.handoff_photo_buyer
         or NEW.handoff_photo_seller is distinct from OLD.handoff_photo_seller
         or NEW.buyer_confirmed is distinct from OLD.buyer_confirmed
         or NEW.seller_confirmed is distinct from OLD.seller_confirmed) then
    raise exception 'This order is frozen — the handoff cannot change until the dispute is resolved.';
  end if;
  return NEW;
end;
$$;

drop trigger if exists pm_freeze_handoff_fields_trg on public.orders;
create trigger pm_freeze_handoff_fields_trg
  before update on public.orders
  for each row execute function public.pm_freeze_handoff_fields();

-- ===========================================================================
-- §7) M39 §3 — pm_validate_checkpoint_insert(), carried forward
--   from supabase/milestone-39.sql §3 (the latest definition)
--   with ONLY the (M49) changes (verified by diff): the rank
--   check from milestone-22.sql is restored — a checkpoint whose
--   rank is below the latest checkpoint's rank for the order is
--   refused, and a repeated 'delivered' checkpoint is refused —
--   with M22's order-row lock so the check reads a stable latest
--   row. The rank check was dropped when M36 §17 carried the
--   trigger forward from the M16 copy instead of the M22 one
--   (M38 §5 and M39 §3 then carried the stripped version on).
--   Rank order (M22): picked_up 1, left_origin 2, stopped 3,
--   arrived_terminal 4, out_for_delivery 5, ready_for_pickup 6,
--   delivered 7. The app also refuses 'delivered' checkpoints
--   outright (addCheckpoint, src/lib/shipping.js), so delivery
--   is confirmed only via the delivery PIN + unboxing video —
--   never by a checkpoint; this trigger is the server backstop
--   for a direct API call. The existing guards (shipped /
--   delivered only, frozen, exact repeat, 60s same-status) are
--   unchanged. The trigger is re-created, as in M39.
-- ===========================================================================
create or replace function public.pm_validate_checkpoint_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_last_status text;
  v_last_location text;
  v_last_note text;
  v_last_at timestamptz;
  -- (M49) Rank of the latest checkpoint and of the new one (M22).
  v_last_rank integer;
  v_new_rank integer;
begin
  if auth.uid() is null or public.pm_is_owner() then
    return NEW;
  end if;
  -- (M49) Lock the order row, as M22 did: two checkpoints
  -- inserted at once used to both read the same "latest" row and
  -- both pass, and the rank check below is only meaningful
  -- against a stable latest row.
  select * into v_order from public.orders where id = NEW.order_id for update;
  if not found then
    raise exception 'That order does not exist.';
  end if;
  if v_order.status not in ('shipped', 'delivered') then
    raise exception 'Checkpoints start once the parcel has shipped.';
  end if;
  -- (M36) No checkpoints while the order is frozen: the parcel
  -- is not moving while a dispute is open, so a checkpoint
  -- would be a lie about where it is.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — checkpoints stop until the dispute is resolved.';
  end if;
  -- (M38) Same-status spam guard, on the server clock: the app's
  -- 60s throttle compares the device clock, so a fast clock
  -- bypasses it and each repeat fires the buyer a notification.
  -- Refuse a checkpoint with the same status as the latest one on
  -- this order when that one is under 60 seconds old — the same
  -- rule the app enforces, so no honest update is ever refused.
  select status, location, note, created_at into v_last_status, v_last_location, v_last_note, v_last_at
  from public.shipping_checkpoints
  where order_id = NEW.order_id
  order by created_at desc, id desc
  limit 1;
  -- (M49) Monotonic progression against the latest checkpoint,
  -- restored from milestone-22.sql (M20-b). A checkpoint that
  -- goes backwards (e.g. 'stopped' after 'out_for_delivery')
  -- would rewind the tracking page, and a second 'delivered'
  -- checkpoint would re-fire the buyer a delivery notice for a
  -- parcel whose delivery was already recorded. An unknown
  -- status ranks 0, so it can never move the tracking forward
  -- past a real stop (fail-closed, as in M22).
  if v_last_status is not null then
    v_last_rank := case v_last_status
      when 'picked_up' then 1
      when 'left_origin' then 2
      when 'stopped' then 3
      when 'arrived_terminal' then 4
      when 'out_for_delivery' then 5
      when 'ready_for_pickup' then 6
      when 'delivered' then 7
      else 0
    end;
    v_new_rank := case NEW.status
      when 'picked_up' then 1
      when 'left_origin' then 2
      when 'stopped' then 3
      when 'arrived_terminal' then 4
      when 'out_for_delivery' then 5
      when 'ready_for_pickup' then 6
      when 'delivered' then 7
      else 0
    end;
    if v_new_rank < v_last_rank then
      raise exception 'Checkpoints cannot go backwards — the last stop was %.', v_last_status;
    end if;
    if NEW.status = 'delivered' and v_last_status = 'delivered' then
      raise exception 'This order already has a delivered checkpoint.';
    end if;
  end if;
  -- (M39) Exact repeat, at any age: the app refuses an update
  -- identical to the latest one (same status, location and note)
  -- — the 60s rule below only catches fast repeats, so a
  -- direct-API caller could re-send the same update after a
  -- minute and fire the buyer a duplicate notification. (E2,
  -- night deep check 2026-12-06: the comparison is NOT identical
  -- to the app's after all — SQL coalesces null, blank and
  -- whitespace-only to '' on both sides, while the app compares a
  -- whitespace-only new value ('') against a stored blank (null)
  -- as different. The SQL check is slightly stricter: it can refuse
  -- a repeat the app would have allowed, which is fail-closed and
  -- cannot break a legit distinct update.)
  if v_last_status = NEW.status
    and coalesce(btrim(v_last_location), '') = coalesce(btrim(NEW.location), '')
    and coalesce(btrim(v_last_note), '') = coalesce(btrim(NEW.note), '') then
    raise exception 'That update is already on the tracking page.';
  end if;
  if v_last_status = NEW.status
    and v_last_at is not null
    and v_last_at > now() - interval '60 seconds' then
    raise exception 'Wait a moment before adding the same update again.';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_validate_checkpoint_insert_trg on public.shipping_checkpoints;
create trigger pm_validate_checkpoint_insert_trg
  before insert on public.shipping_checkpoints
  for each row execute function public.pm_validate_checkpoint_insert();

-- ===========================================================================
-- VERIFY AFTER RUNNING (two-account test; set the JWT first, see the
--   header — V1 needs no test data):
--   V1  Installation evidence: the live bodies contain the new
--         markers —
--           select pg_get_functiondef('public.insert_notification()'::regprocedure);
--         expect '^/verify$' and 'handoff' in the body.
--           select pg_get_functiondef('public.pm_validate_order_update()'::regprocedure);
--         expect 'handoff-' and '-buyer-%' and '-seller-%' in the body.
--           select pg_get_functiondef('public.pm_verify_evidence_insert()'::regprocedure);
--         expect '/evidence-' and 'for this order.' in the body.
--           select pg_get_functiondef('public.pm_validate_conversation_update()'::regprocedure);
--         expect 'NEW.agreed_terms := null;' in the body.
--           select pg_get_functiondef('public.pm_freeze_handoff_fields()'::regprocedure);
--         expect 'coalesce(NEW.frozen, false)' in the body.
--           select pg_get_functiondef('public.pm_validate_checkpoint_insert()'::regprocedure);
--         expect 'v_new_rank < v_last_rank' and 'already has a delivered checkpoint' in the body.
--           select pg_get_functiondef('public.verify_seller_code(uuid, text)'::regprocedure);
--         expect 'for update' and 'code_attempts + 1' in the body
--         (unchanged from M24 — §5 carries it forward as-is).
--   V2  Verify + handoff notices land (§1): as the team, decide a
--         verification (approve) and check the student gets a
--         'Your verification was approved' notice linking
--         /verify; open a handoff on a meetup order and check
--         both sides get a handoff-code notice linking
--         /handoff/<order id>. A handoff notice naming a
--         DIFFERENT order in the link than in orderId must still
--         be refused ('must name the order it is about') — run
--         that mismatch check as the SELLER or BUYER, not as the
--         team: the link-binding block sits inside 'if not
--         v_via_team', so the team is exempt.
--   V3  Handoff photo from another order refused (§2): as the
--         buyer, set handoff_photo_buyer on order B to order A's
--         handoff photo URL — expect a refusal mentioning the
--         photo must be for this order. Orders A and B must
--         share the SAME buyer, or the older folder check refuses
--         first with 'must be a photo uploaded from this app.'
--         and the expected message fails. Setting both handoff
--         photos to the SAME file must be refused too (same-buyer
--         precondition again). Then complete a meetup handoff
--         through the app with its own photos — expect success.
--   V4  Fake evidence insert with no file refused (§3): as the
--         buyer, insert an evidence row for order B whose url
--         points at a real file uploaded for order A — expect
--         the row to land UNVERIFIED ('for this order'), not
--         verified. The buyer needs a 'packing' file for order B
--         to run the kind→role leg — the app may refuse a buyer
--         packing upload, so use a direct storage upload for it.
--         An honest upload through the app must still land
--         verified, and the kind→role rule must still hold
--         (buyer 'packing' → UNVERIFIED, 'Only the seller can
--         add this proof.').
--   V5  Agreed-price clear then order at listing price works
--         (§4): accept an offer, place NO order, then clear
--         agreed_price by a DIRECT conversation update (not via
--         cancel — the M40 §4 cancel-clear trigger already sets
--         both fields to null, so a cancelled order would pass
--         this check with or without §4) and check agreed_terms
--         is null too; then place a fresh order on the listing —
--         expect it to price at the listing price, not refuse on
--         a stale snapshot.
--   V6  5 wrong codes still lock (§5, unchanged behaviour): as
--         the buyer, scan 5 wrong codes on a meetup order —
--         expect the 5th to lock the handoff
--         (handoff_locked = true) and the 6th to be refused
--         ('locked — contact support'). The buyer's verification
--         row must NOT be flagged (M24 §9 — flagging the honest
--         buyer was the bug).
--   V7  Frozen + handoff-field combined update refused (§6),
--         backwards / repeated-delivered checkpoint refused
--         (§7): as the buyer on an unfrozen order, one UPDATE
--         setting frozen = true AND buyer_confirmed = true —
--         expect a refusal mentioning the handoff cannot change
--         while frozen. As the seller on a shipped order, add
--         an 'out_for_delivery' checkpoint, then a 'stopped'
--         one — expect the backwards one to be refused
--         ('cannot go backwards'); a second 'delivered'
--         checkpoint after a delivered one must be refused too.
--         (The app refuses 'delivered' checkpoints outright, so
--         test the repeated-'delivered' refusal by direct
--         insert, or accept the app refusal as the guard.)
--   V8  Nothing else changed: repeat the M47 V1–V6 checks
--         (forged 'Money held' refused, forged 'Delivered'
--         refused, cross-context dispute refused, recycled
--         shipping photo refused, M44 V1–V3) — expect the same
--         results as before M49.
--
-- End of milestone-49.sql. Verify with V1–V8 above, then record the
-- run (date + who ran it) in the milestone log as usual.
-- ===========================================================================
