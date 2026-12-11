-- ===========================================================================
-- Milestone 50 — Morning deep check, 2026-12-09: four follow-ups to
--   the security-audit fixes (M47/M48/M49) and to gaps the morning
--   sweep found in the carried-forward triggers. Each function
--   section carries its function forward WHOLE from the latest
--   definition (see the per-section header) with ONLY the change
--   marked (M50) — verified by diff.
--
--   STATUS: UNRUN. Run ONCE in the Supabase SQL Editor, top to
--   bottom, AFTER M48 and M49 have both run (M48's run was
--   approved 2026-12-09 ~06:57 WAT and started in the SQL Editor;
--   M49 is still unrun). §1 carries M49 §1 and §2 carries M49 §7,
--   so running this file before M49 would install the M49 bodies
--   without the M49 changes — do not do that.
--   Code first, then SQL is the rule — but this milestone ships NO
--   app-code change, so there is nothing to push first: the app
--   already refuses 'delivered' checkpoints outright
--   (shipping.js addCheckpoint), already uploads checkpoint photos
--   to the bound path (shipping.js uploadEvidencePhoto, label
--   'checkpoint'), already sends kind 'message' notices only with
--   the app-fixed titles, and the app auto-release sweep calls
--   release_order (§3), so it inherits the guard.
--   M44–M49 are ALL live or awaiting their run — NEVER re-run any
--   of them. NEVER RE-RUN after this file runs:
--     milestone-47.sql — it would downgrade insert_notification
--       (§1) to the pre-M50 body.
--     milestone-49.sql — it would downgrade insert_notification
--       (§1) and pm_validate_checkpoint_insert (§2) to the
--       pre-M50 bodies.
--     milestone-39.sql — it would downgrade
--       pm_validate_checkpoint_insert (§2).
--     milestone-26.sql — it would downgrade release_order (§3).
--   The earlier never-re-run rules still stand (see the
--   milestone-47.sql and milestone-49.sql headers): M31–M46, M7,
--   M10–M17, M33 after M34/M36, M38 after M40/M42, M40 after M42,
--   M42 after M43, M44 after M47, M45 after M46, M46 after M47,
--   M48 after M49 is NOT a rule (M48 touches only
--   pm_validate_conversation_insert, which no later milestone
--   redefines). This file itself is idempotent (create or
--   replace — a re-run installs the same bodies again), but NEVER
--   re-run it after a later milestone redefines one of its
--   functions — check the latest milestone first.
--
--   §1 — insert_notification(), carried forward from
--     milestone-49.sql §1 with ONLY the (M50) changes:
--     (a) the M47-a payment-held title gate now covers kind
--     'message' too (title test only — a kind 'message' body is
--     the user's own chat text); (b) a non-team /verify link is
--     refused in the link-binding section (the only genuine
--     /verify notice is the team's verification decision, kind
--     'system'). Closes the M47 High-1 residual: a chat
--     counterparty could send kind 'message', title 'Money
--     held', and it rendered exactly like the team's notice.
--   §2 — pm_validate_checkpoint_insert(), carried forward from
--     milestone-49.sql §7 with ONLY the (M50) changes: (M20-a)
--     a 'delivered' checkpoint needs a delivered order, and
--     (M20-c) a checkpoint photo must be the seller's own upload
--     for THIS order (M47 order-bound form, not M22's weak
--     folder-only check). Both guards were dropped when M36 §17
--     carried the function forward from M16.
--   §3 — release_order(), carried forward from
--     milestone-26.sql (the latest definition) with ONLY the
--     (M50) change: an open or under-review dispute blocks
--     release even when the frozen flag is false, in BOTH paths
--     (main release and half-move completion). Same guard M36
--     put on auto_release_overdue_orders.
--   §4 — Stranded-snapshot backfill (data fix, no function):
--     M49 §4 only clears agreed_terms when a future update
--     clears agreed_price. Conversations stranded BEFORE M40 —
--     agreed_price NULL with agreed_terms still set (M36 §12's
--     cancel-clear cleared only the price) — never trigger it,
--     and pm_validate_order_insert still refuses the next order
--     on the stale snapshot. Run the count first; if it is 0
--     there is nothing to cure.
--
--   NOT fixed here (needs Richard's decision — do not build):
--     * The 48h clock never pauses while an order is frozen.
--       After a dispute is RESOLVED the order unfreezes with
--       delivered_at already 48h+ old, so auto-release, manual
--       release and the app sweep can all pay the seller before
--       the team completes the separate manual refund the
--       resolve notice promises. §3 guards only OPEN disputes.
--       Fix options: record the dispute outcome on resolve and
--       refuse release while a refund is due; make resolve +
--       refund atomic; or shift delivered_at by the frozen
--       duration on unfreeze. Richard picks one.
--     * No timeout for held-never-shipped or shipped-never-
--       confirmed orders: the money can sit held indefinitely
--       until a human notices. Needs a team decision (ship-by
--       deadline / auto-refund / stale-order queue).
--     * Evidence duration_seconds is still caller-supplied:
--       a genuine 1-second clip can be inserted claiming 20s
--       and earn a verified tick. True fix needs server-side
--       duration measurement (Edge Function) — owner decision.
--     * International shipping is still priced ₦0 and the extra
--       shipping money a buyer transfers later never enters the
--       order or ledger — team decisions, already open.
--
--   V1–V7 manual test list at the end. No app-code change ships
--   with M50, so after approval the SQL runs on its own (once).
-- ===========================================================================

-- ===========================================================================
-- §1) M49 §1 — insert_notification(), carried forward from
--   supabase/milestone-49.sql §1 (the latest definition) with
--   ONLY the (M50) changes marked above (verified by diff):
--   (a) the M47-a payment-held TITLE gate now covers kind
--   'message' as well as kind 'order' (body test stays
--   kind-'order'-only — a kind 'message' body is the user's own
--   chat text); (b) a non-team /verify link is refused in the
--   link-binding section.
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
  -- (M50) The title test now covers kind 'message' too: a chat
  -- counterparty could send kind 'message', title 'Money held',
  -- and the notice renders exactly like the team's (the known
  -- sender-label gap). The honest kind 'message' titles are
  -- app-fixed — 'New message', 'New offer', 'Bargain price',
  -- 'Bargain confirmed' / 'declined', 'Offer accepted' /
  -- 'declined', 'Meetup planned' / 'cancelled' (chat.js) — so
  -- none ever claims the money is held. The body test stays
  -- kind-'order'-only: a kind 'message' body IS the user's own
  -- chat text, which may legitimately contain the words "money
  -- is held" — refusing it would silence a real chat notice.
  if p_kind in ('order', 'message') and not v_via_team
    and (
      lower(btrim(p_title)) ~ 'money held|payment confirmed'
      or (p_kind = 'order'
          and p_body is not null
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
-- §2) M49 §7 — pm_validate_checkpoint_insert(), carried forward
--   from supabase/milestone-49.sql §7 (the latest definition)
--   with ONLY the (M50) changes marked above (verified by diff):
--   (M20-a) a 'delivered' checkpoint needs a delivered order,
--   and (M20-c) a checkpoint photo must be the seller's own
--   upload for THIS order. The trigger re-creation from M49 §7
--   is carried forward unchanged.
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
  -- (M50) (M20-a, restored) A checkpoint can only say
  -- delivered once the order itself is delivered. The app
  -- refuses 'delivered' checkpoints outright (addCheckpoint,
  -- src/lib/shipping.js); this is the server backstop for a
  -- direct API call, which RLS otherwise allows (the seller
  -- may insert checkpoints for their own orders). It composes
  -- with the repeated-'delivered' refusal below: the first
  -- 'delivered' checkpoint is gated on the order status, the
  -- second is refused outright.
  if NEW.status = 'delivered' and v_order.status <> 'delivered' then
    raise exception 'A checkpoint can only say delivered once the order is delivered.';
  end if;
  -- (M50) (M20-c, restored in the M47 order-bound form, not the
  -- M22 folder-only form) A checkpoint photo must be the
  -- seller's own upload for THIS order. The app uploads
  -- checkpoint photos to
  -- '<seller>/shipping/<orderId>-checkpoint-<timestamp>.jpg'
  -- in evidence-media (shipping.js uploadEvidencePhoto, label
  -- 'checkpoint'). M22's folder-only check let a seller ship
  -- order B with order A's photos; a URL string in the right
  -- shape with no file behind it does not pass either. The
  -- trigger only fires on INSERT, so existing checkpoint rows
  -- are never re-checked and nothing needs grandfathering.
  -- The team is exempt (owner bypass at the top), so a team
  -- correction under another name still works.
  if NEW.photo is not null
    and (
      NEW.photo not like '%/storage/v1/object/public/evidence-media/' || v_order.seller_id::text || '/shipping/' || NEW.order_id::text || '-checkpoint-%'
      or not exists (
        select 1 from storage.objects o
        where o.bucket_id = 'evidence-media'
          and o.name = split_part(NEW.photo, '/evidence-media/', 2)
      )
    ) then
    raise exception 'The checkpoint photo must be a photo uploaded from this app for this order.';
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
-- §3) M26 — release_order(), carried forward from
--   supabase/milestone-26.sql (the latest definition — nothing
--   M27–M49 redefines it) with ONLY the (M50) change marked
--   above (verified by diff): an open or under-review dispute
--   blocks release even when the frozen flag is false, in both
--   the main path and the half-move completion branch. No grants
--   follow the function in M26 (CREATE OR REPLACE preserves
--   them), so none are restated here.
-- ===========================================================================
create or replace function public.release_order(p_order_id uuid)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  -- Captured ONCE, up front: every check below uses v_caller (and
  -- pm_is_owner(), which reads the caller's JWT email), never a
  -- re-read after a trigger could have run.
  v_caller uuid := auth.uid();
  v_order public.orders%rowtype;
  v_advance integer := 0;
  v_held_out integer;
  v_avail_in integer;
  v_has_held_leg boolean := false;
  v_has_avail_leg boolean := false;
  v_held_amount integer;
  v_avail_amount integer;
begin
  if p_order_id is null then
    raise exception 'A release needs an order.';
  end if;
  if v_caller is null then
    raise exception 'Sign in to release this order.';
  end if;

  -- Lock the order row first: concurrent releases queue here, and
  -- the sums below are read after the lock (same pattern as the
  -- ledger trigger and auto_release_overdue_orders()).
  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found.';
  end if;

  if v_order.payment_method <> 'held' then
    raise exception 'Cash orders are settled face to face — there is no held money to release.';
  end if;

  -- (M20-a) Party check FIRST: nobody who is not the buyer, the
  -- seller or the team learns anything about this order — not even
  -- whether it is already released. (The full actor check with the
  -- seller's 48h rule still runs below, before any money moves.)
  if not (v_caller = v_order.buyer_id
          or v_caller = v_order.seller_id
          or public.pm_is_owner()) then
    raise exception 'Only the buyer, the seller or the PulseMarket team can release this order.';
  end if;

  -- Which release legs, if any, are already written? Read now so
  -- the idempotency branches below and the inserts both use the
  -- same picture.
  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held'
  ) into v_has_held_leg;

  select exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available'
  ) into v_has_avail_leg;

  -- Money math, re-derived from the order: the shipping advance
  -- already paid is subtracted from both legs so the seller is
  -- never paid the same money twice. An advance can never exceed
  -- the shipping fee (the ledger trigger's held-sum backstop
  -- refuses it), so total - advance stays positive for any real
  -- order; a negative value here means corrupt data, so refuse
  -- instead of writing a nonsense leg.
  -- (M20-b) Computed here, before the early return, so the leg
  -- amounts below can be verified against it.
  select coalesce(sum(amount), 0) into v_advance
  from public.wallet_ledger
  where order_id = v_order.id
    and kind = 'shipping_advance'
    and bucket = 'available';

  v_held_out := v_order.total - v_advance;
  v_avail_in := v_order.item_price + v_order.shipping_fee - v_advance;

  if v_held_out < 0 then
    raise exception 'There is nothing left held for this order — the advance already covered it.';
  end if;
  if v_avail_in < 0 then
    raise exception 'There is nothing left to release for this order.';
  end if;

  -- Already released, money already moved: return the order
  -- as-is, never pay twice. (A 'released' order with NO release
  -- legs cannot exist — the order-update trigger refuses it — so
  -- one that is ever found is refused loudly instead of papered
  -- over.)
  if v_order.status = 'released' then
    if v_has_held_leg and v_has_avail_leg then
      -- (M20-b) A half-move leg with a WRONG amount must never be
      -- papered over by returning the order as-is.
      select amount into v_held_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'held';
      if v_held_amount <> -v_held_out then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      select amount into v_avail_amount
      from public.wallet_ledger
      where order_id = v_order.id and kind = 'release' and bucket = 'available';
      if v_avail_amount <> v_avail_in then
        raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
      end if;
      return v_order;
    end if;
    -- (Milestone 23) A released order missing ONE leg is a pre-M19
    -- half-move (or a crash between the two leg writes): complete
    -- the missing leg instead of stranding the seller's money with
    -- no repair path. The existing leg is verified against the
    -- expected amount first, and only the missing leg is written.
    -- Buyer or team only. The ledger trigger (§4b) accepts a
    -- release leg on a released order only when it completes a
    -- missing leg, so no other path can use this to pay twice.
    if v_has_held_leg or v_has_avail_leg then
      -- (Milestone 24) A refunded order must never be completed:
      -- if the money was already refunded, finishing the release
      -- would pay the seller too. And the seller may complete
      -- their own half-move after 48h (same time gate as a normal
      -- release) — the old check excluded them, so a half-released
      -- order could only be completed by the buyer or the team.
      if exists (
        select 1 from public.wallet_ledger
        where order_id = v_order.id and kind = 'refund'
      ) then
        raise exception 'This order was already refunded — the release cannot be completed.';
      end if;
      -- (Milestone 26, M9) The half-move completion must refuse a frozen
      -- order and an open return, exactly like the main release path
      -- below — completing a half-move would otherwise pay the seller
      -- while a dispute or return is open. Checks and messages copied
      -- verbatim from the main path.
      -- Verify: frozen or open-return half-move completion is refused.
      if coalesce(v_order.frozen, false) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      -- (M50) A dispute can be open without the frozen flag set
      -- (the flag is flipped by a separate update) — the dispute
      -- row itself is the guard, so an open or under-review
      -- dispute blocks release even when frozen is false. Same
      -- guard M36 put on auto_release_overdue_orders.
      if exists (
        select 1 from public.disputes d
        where d.order_id = v_order.id
          and d.status in ('open', 'under_review')
      ) then
        raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
      end if;
      if coalesce(v_order.return_status, '') = 'opened' then
        raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
      end if;
      if not (v_caller = v_order.buyer_id or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and v_order.delivered_at <= now() - interval '48 hours')) then
        raise exception 'Only the buyer, the PulseMarket team, or the seller after 48 hours can complete this release.';
      end if;
      if v_has_held_leg then
        select amount into v_held_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'held';
        if v_held_amount <> -v_held_out then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if v_has_avail_leg then
        select amount into v_avail_amount
        from public.wallet_ledger
        where order_id = v_order.id and kind = 'release' and bucket = 'available';
        if v_avail_amount <> v_avail_in then
          raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
        end if;
      end if;
      if not v_has_held_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
           'Released from hold for order ' || v_order.code, v_order.buyer_id);
      end if;
      if not v_has_avail_leg then
        insert into public.wallet_ledger
          (order_id, user_id, bucket, kind, amount, note, created_by)
        values
          (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
           'Released to seller for order ' || v_order.code, v_order.buyer_id);
      end if;
      update public.listings
      set status = 'sold'
      where id = v_order.listing_id
        and status = 'reserved';
      return v_order;
    end if;
    -- (Milestone 26, H6) Wording only: this branch runs when the order is
    -- marked released but NO release legs exist, so no money moved — the old
    -- message claimed the opposite. (The ledger-trigger repair is another
    -- worker's section.)
    -- Verify: zero-leg released order reports no money moved.
    raise exception 'This order is marked released but no release legs exist — no money moved. Ask the PulseMarket team to repair it.';
  end if;

  -- Milestone 17: release opens only after delivery is confirmed.
  if v_order.status = 'held' then
    raise exception 'The money is still held — release opens once delivery is confirmed. Confirm delivery first, then release the money to the seller.';
  end if;
  if v_order.status <> 'delivered' then
    raise exception 'This order is % — there is no held money to release.', v_order.status;
  end if;

  -- Milestone 12: a frozen order (open dispute) cannot release
  -- until the team resolves it.
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- (M50) A dispute can be open without the frozen flag set (the
  -- flag is flipped by a separate update) — the dispute row
  -- itself is the guard, so an open or under-review dispute
  -- blocks release even when frozen is false. Same guard M36 put
  -- on auto_release_overdue_orders. The app auto-release sweep
  -- calls this function, so it inherits the guard — no app
  -- change needed.
  if exists (
    select 1 from public.disputes d
    where d.order_id = v_order.id
      and d.status in ('open', 'under_review')
  ) then
    raise exception 'This order is frozen — a dispute is open. The PulseMarket team resolves it first.';
  end if;

  -- A return that is open stops any release: the money must stay
  -- put until the team resolves the return.
  if coalesce(v_order.return_status, '') = 'opened' then
    raise exception 'A return is open for this order — the PulseMarket team resolves it first.';
  end if;

  -- A refund already drained the hold (a return was resolved, or
  -- the team refunded a held order): there is nothing left to
  -- release. This cannot happen for a 'delivered' order through
  -- the app — resolving a return always moves the order to
  -- 'refunded' — but a direct API write could leave the rows
  -- behind, so refuse in plain words instead of letting the
  -- ledger trigger's held-sum backstop refuse it cryptically.
  if exists (
    select 1 from public.wallet_ledger
    where order_id = v_order.id and kind = 'refund' and bucket = 'held'
  ) then
    raise exception 'This order was already refunded — there is no held money to release.';
  end if;

  -- Actor: buyer any time; team any time; seller only once 48h
  -- have passed since delivery (the auto-release branch — a
  -- seller releasing early would skip the buyer's return window).
  if not (v_caller = v_order.buyer_id
          or public.pm_is_owner()
          or (v_caller = v_order.seller_id
              and v_order.delivered_at is not null
              and v_order.delivered_at <= now() - interval '48 hours')) then
    if v_caller = v_order.seller_id then
      raise exception 'The seller can only release 48 hours after delivery — the buyer still has time to check the item.';
    end if;
    raise exception 'Only the buyer or the PulseMarket team can release this order.';
  end if;

  -- Milestone 7: a meet-in-person order releases only after the
  -- handoff is complete — code scanned, both photos, both sides
  -- confirmed. (Shipping orders were gated on the verified
  -- unboxing video at delivery, not at release — same as the
  -- order-update trigger, which checks the handoff only for a
  -- meet-in-person release.)
  if v_order.delivery_method = 'meetup' then
    if not (v_order.handoff_scanned_at is not null
            and v_order.handoff_photo_buyer is not null
            and v_order.handoff_photo_seller is not null
            and coalesce(v_order.buyer_confirmed, false)
            and coalesce(v_order.seller_confirmed, false)) then
      raise exception 'Handoff not complete — the buyer must scan the seller code and both sides must confirm with photos.';
    end if;
  end if;

  -- (M20-b) Any release leg already written must equal the expected
  -- amount — a retried call or a pre-M19 half-move with a wrong
  -- amount is refused loudly instead of completed blindly.
  if v_has_held_leg then
    select amount into v_held_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'held';
    if v_held_amount <> -v_held_out then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;
  if v_has_avail_leg then
    select amount into v_avail_amount
    from public.wallet_ledger
    where order_id = v_order.id and kind = 'release' and bucket = 'available';
    if v_avail_amount <> v_avail_in then
      raise exception 'The release legs for this order do not match — ask the PulseMarket team to check it.';
    end if;
  end if;

  -- Ledger legs first, held leg before available leg (the ledger
  -- trigger requires the held leg to exist before the available
  -- leg). Each leg is skipped when it already exists, so a retried
  -- call or a pre-M19 half-move never pays twice. created_by is
  -- the buyer, matching the app-side release and M10's
  -- auto-release.
  if not v_has_held_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'held', 'release', -v_held_out,
       'Released from hold for order ' || v_order.code, v_order.buyer_id);
  end if;

  if not v_has_avail_leg then
    insert into public.wallet_ledger
      (order_id, user_id, bucket, kind, amount, note, created_by)
    values
      (v_order.id, v_order.seller_id, 'available', 'release', v_avail_in,
       'Released to seller for order ' || v_order.code, v_order.buyer_id);
  end if;

  -- Status second, in the SAME transaction: either the money and
  -- the status move together, or neither does. The order-update
  -- trigger re-checks the same gates and stamps released_at from
  -- the database clock, so only the status is set here.
  update public.orders
  set status = 'released',
      updated_at = now()
  where id = v_order.id
  returning * into v_order;

  -- (M20-c) The listing flips to sold in the same transaction.
  -- The old code left it to the app's best-effort follow-up, so an
  -- app crash after the RPC left a released order's listing
  -- buyable again. (The app may still set it — setting 'sold'
  -- twice is harmless.)
  -- (M21) Only flip a listing that is still 'reserved'. The seller
  -- may have flipped it back to 'active' mid-order, and an active
  -- listing can only be reserved — so an unconditional flip failed
  -- the whole release and stranded the money. The money move must
  -- never fail over a listing label.
  update public.listings
  set status = 'sold'
  where id = v_order.listing_id
    and status = 'reserved';

  return v_order;
end;
$$;

-- ===========================================================================
-- §4) Stranded-snapshot backfill (data fix, no function).
--   M49 §4 only clears agreed_terms when a future UPDATE clears
--   agreed_price. Conversations stranded BEFORE M40 — agreed_price
--   NULL with agreed_terms still set, because M36 §12's
--   cancel-clear cleared only the price — never trigger it, and
--   pm_validate_order_insert (M40) still refuses the next order
--   on the stale snapshot. Run the count FIRST (read-only):
--     select count(*) from public.conversations
--       where agreed_price is null and agreed_terms is not null;
--   If it is 0, skip this section — there is nothing to cure.
--   If it is > 0, the update below clears the stranded snapshot
--   on exactly those rows (a snapshot without a price is
--   meaningless — M40 §4 and M49 §4 both clear the two together).
--   Idempotent: a re-run matches 0 rows.
-- ===========================================================================
update public.conversations
set agreed_terms = null
where agreed_price is null
  and agreed_terms is not null;

-- ===========================================================================
-- VERIFY AFTER RUNNING (two-account test; set the JWT first, see the
--   header — V1 needs no test data):
--   V1  Installation evidence: the live bodies contain the new
--         markers —
--           select pg_get_functiondef('public.insert_notification()'::regprocedure);
--         expect 'money held|payment confirmed' with
--         "p_kind in ('order', 'message')" and "'^/verify$'" in
--         the body.
--           select pg_get_functiondef('public.pm_validate_checkpoint_insert()'::regprocedure);
--         expect 'A checkpoint can only say delivered once the
--         order is delivered.' and 'must be a photo uploaded from
--         this app for this order.' in the body.
--           select pg_get_functiondef('public.release_order(uuid)'::regprocedure);
--         expect 'and d.status in ('open', 'under_review')' in
--         the body (twice — main path and half-move branch).
--   V2  Forged 'Money held' as kind 'message' refused (§1a): as
--         the buyer on any order, call insert_notification to
--         the seller with kind 'message', title 'Money held',
--         link '/chat/<conversation id>' — expect a refusal
--         ('Only the PulseMarket team can say the money is
--         held.'). An honest chat message must still notify
--         ('New message' lands, even when the message text
--         itself contains the words "money is held" — the body
--         is NOT gated for kind 'message').
--   V3  Non-team /verify link refused (§1b): as the buyer, call
--         insert_notification to the seller with kind 'order',
--         title 'Your verification was approved', link '/verify'
--         — expect a refusal ('must name the order it is
--         about.'). As the team, decide a verification and check
--         the student still gets the genuine kind 'system'
--         notice linking /verify (M49 V2 regression).
--   V4  Checkpoint guards (§2): as the seller on a SHIPPED
--         (not delivered) order, insert a 'delivered' checkpoint
--         by direct insert — expect a refusal ('can only say
--         delivered once the order is delivered.'). Insert a
--         checkpoint with a photo URL from ANOTHER order — expect
--         a refusal ('must be a photo uploaded from this app for
--         this order.'). Then add an honest checkpoint WITH a
--         photo through the app — expect success (the photo path
--         '<seller>/shipping/<order>-checkpoint-<ts>.jpg' must
--         pass the new pattern, public URL form).
--   V5  Release blocked by an open dispute with frozen=false
--         (§3): open a dispute on a delivered order, then (as
--         the team, service role) set frozen=false on the order
--         without resolving the dispute, and call release_order
--         as the buyer — expect a refusal ('a dispute is open').
--         Re-freeze, resolve the dispute as the team, and
--         release normally — expect success (the guard only
--         covers open/under-review disputes, NOT resolved ones
--         — the resolved-dispute race is the open HIGH needing
--         Richard's decision, not this fix).
--   V6  Stranded snapshots cured (§4): run the pre-run count;
--         after the run, the count must be 0. Place a fresh
--         order on a listing whose conversation was stranded —
--         expect it to price at the listing price, not refuse
--         on a stale snapshot.
--   V7  Nothing else changed: repeat the M49 V1–V8 checks
--         (forged 'Money held' kind 'order' refused, forged
--         'Delivered' refused, handoff photo from another order
--         refused, fake evidence insert refused, agreed-price
--         clear works, 5 wrong codes lock, frozen+handoff
--         combined update refused, backwards checkpoint refused)
--         — expect the same results as before M50.
--
-- End of milestone-50.sql. Verify with V1–V7 above, then record the
-- run (date + who ran it) in the milestone log as usual.
-- ===========================================================================
