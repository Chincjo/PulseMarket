-- ===========================================================================
-- PulseMarket — Milestone 53 (morning deep check, Thu 2026-12-10)
-- STATUS: UNRUN. Run ONCE in the Supabase SQL Editor, top to bottom,
-- AFTER M49, M50, M51 and M52 have all run in that order. NEVER
-- re-run M31–M52 after this runs — the carried functions below would
-- be downgraded. Idempotent: CREATE OR REPLACE, DROP TRIGGER IF
-- EXISTS, and guarded DO blocks, so a re-run is harmless (but do not
-- re-run it on purpose).
--
-- What this milestone fixes (all found by the 2026-12-10 morning
-- deep check; app-side companions were applied locally in the same
-- run and ride with the next code push):
--   H1 §12  Evidence could be forged by direct insert with no file
--            at all — a fake unboxing video passed the delivery gate
--            and a fake dispute video froze money.
--   H2 §1   Zero-width / homoglyph characters bypassed the M47-a /
--            M52 "Money held" title test ('Money<U+200B>held',
--            'M<U+043E>ney held').
--   H3 §1   The markPaid exemption sentence could be reused verbatim
--            to forge a team confirmation on an unpaid order.
--   H4 §4   The sold-listing deal freeze was app-only — after a sale
--            completed, the price/title/photos could be rewritten.
--   M1 §1   Kind 'order' bodies could claim anything except literal
--            "money is held" ('Payment confirmed', 'released').
--   M2 §1   Kind 'message'/'rating'/'boost' titles could claim
--            delivery / cancellation.
--   M3 §1   A kind 'order' notice needed no order at all.
--   M4 §1   'dispute' / 'release' notice content was unvalidated
--            during a genuinely open dispute / after a real release.
--   L1 §6   A direct message insert could plant an above-cap /
--            above-asking offer.
--   L3 §12  The 10-per-kind evidence cap had no server backstop.
--   L4 §5   The listing price cap was currency-blind ($40M USD passed).
--   L6 §10  Deleting a listing with only cancelled orders
--            hard-deleted that history.
--   L7 §9   The return-shipping equal split was not enforced by DB.
--   L8 §11  auto_release_overdue_orders() was granted to authenticated.
--   L9 §7§8 A return could open while a dispute was open (when
--            frozen = false); a dispute could be filed while a
--            return was open.
--   §2      Checkpoints could be added after delivery confirmed.
--   §3      markReturnSharePaid re-stamped paid_at with no guard.
--   §5 is L4; §6 is L1. App-side companions (already in the repo,
--   unpushed): Admin payout notice kind 'system'; evidence.js
--   waybill/receipt delete guard; listings.js deleteListing
--   any-order refusal; shipping.js reactivate read-first; plus the
--   sweep 1–3 app fixes (verify nonce bump, settings toggle guard,
--   admin approve double-tap guard, Verify re-submit locks,
--   checkpoint rank '<', partial-release sequencing, released-order
--   stuck scan, transfer-ref reuse + overpayment refusal, decimal
--   amount input, confirmDelivery re-read, delivery/paid notice
--   dedup).
--   NOT fixed (assessed, deliberate): the "Bargain" label is a
--   body prefix only — the card shows the amount from offer_amount
--   and acceptance locks it via respond_offer, so a forged body
--   can only change the label, never the price. A bare is_bargain
--   column would be equally forgeable without an RPC + RLS column
--   guard, which is disproportionate for a label.
-- ===========================================================================

-- ===========================================================================
-- §1) M52 §1 — insert_notification(), carried forward from
--   supabase/milestone-52.sql §1 (the latest definition) with
--   ONLY the (M53) changes — see the (M53) marks inside.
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
  -- (M53) H2: normalised title/body, computed once after the
  -- length checks and used by EVERY claim test below. _test is
  -- lowercased with Cyrillic/Greek lookalikes folded to Latin;
  -- _store keeps the caller's case but strips the same invisible
  -- characters, so what is tested is what is stored. v_gate_code
  -- is the release gate order's code, for the M4 template test.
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

  -- (M53) H2: normalise title/body once. The M52 test collapsed
  -- ASCII whitespace only — a zero-width space (U+200B), a
  -- non-breaking space (U+00A0) or a Cyrillic lookalike ('M<U+043E>ney
  -- held', <U+043E> = U+043E) sailed through while the browser rendered
  -- it exactly like 'Money held'. The STORE versions strip the
  -- invisible characters and collapse whitespace but keep the
  -- caller's case; the TEST versions are the store versions
  -- lowercased with well-known Cyrillic/Greek confusables folded
  -- to Latin. The fold is not exhaustive — other scripts have
  -- lookalikes too — but it closes the ones a keyboard can type.
  v_title_store := regexp_replace(
    regexp_replace(btrim(coalesce(p_title, '')), E'[\u200B-\u200F\u202A-\u202E\uFEFF\u00A0]', '', 'g'),
    '\s+', ' ', 'g');
  v_body_store := regexp_replace(
    regexp_replace(btrim(coalesce(p_body, '')), E'[\u200B-\u200F\u202A-\u202E\uFEFF\u00A0]', '', 'g'),
    '\s+', ' ', 'g');
  v_title_test := translate(lower(v_title_store), E'\u0430\u0435\u043e\u0440\u0441\u0445\u0443\u0456\u0458\u0455\u0410\u0415\u041e\u0420\u0421\u0425\u0423\u0406\u0408\u0405\u03bf\u03b1\u03b5\u03c1\u039f\u0391\u0395\u03a1', 'aeopcxuijsAEOPCXUIJSoaepOAEP');
  v_body_test := translate(lower(v_body_store), E'\u0430\u0435\u043e\u0440\u0441\u0445\u0443\u0456\u0458\u0455\u0410\u0415\u041e\u0420\u0421\u0425\u0423\u0406\u0408\u0405\u03bf\u03b1\u03b5\u03c1\u039f\u0391\u0395\u03a1', 'aeopcxuijsAEOPCXUIJSoaepOAEP');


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
  if p_kind = 'dispute' and not public.pm_is_owner() then
    if v_title_test not in ('return opened', 'a problem was reported') then
      raise exception 'A dispute notification must be a genuine report or return notice.';
    end if;
    if p_order_id is null
      or not exists (
        select 1 from public.orders o
        where o.id = p_order_id
          and v_body_test like '%' || lower(o.code) || '%'
      ) then
      raise exception 'A dispute notification must name the order it is about.';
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
  -- (M53) H3: the markPaid sentence is no longer removed and
  -- forgotten — a body carrying it must BE the genuine markPaid
  -- notice. The sentence alone proves nothing (a forgery can
  -- quote it verbatim), so the order must actually be 'paid'
  -- (markPaid notifies AFTER the flip) and the body must name
  -- that order's code and total. A reserved (unpaid) order can
  -- no longer wear the team's confirmation sentence.
  -- The body test stays kind-'order'-only: a kind-'message' body
  -- IS the user's own chat text, which may legitimately contain
  -- the words "money is held" — refusing it would silence a real
  -- chat notice.
  if not v_via_team then
    -- Title claim: any kind (H2 — v_title_test is normalised).
    if v_title_test ~ 'money held|payment confirmed' then
      raise exception 'Only the PulseMarket team can say the money is held.';
    end if;
    -- Body claim, kind 'order' only.
    if p_kind = 'order' and v_body_test like '%money is held%' then
      if v_body_test like '%the pulsemarket team confirms the transfer arrived before the money is held%' then
        if p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id
              and o.status = 'paid'
              and v_body_test like '%' || lower(o.code) || '%'
              and regexp_replace(v_body_test, '[^0-9]', '', 'g') like '%' || o.total::text || '%'
          ) then
          raise exception 'Only the PulseMarket team can say the money is held.';
        end if;
        -- The sentence is genuine, but the body must not ALSO
        -- claim the money is held anywhere else in the body
        -- ("...the money is held. Good news — the money is held!")
        -- or the sentence becomes a fig leaf for the same forgery.
        if replace(v_body_test, 'the pulsemarket team confirms the transfer arrived before the money is held', '') like '%money is held%' then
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
    if (v_title_test like '%delivered%'
        or v_body_test like '%delivered%')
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
    if (v_title_test like '%delivered%'
        or v_title_test like '%delivery confirmed%'
        or v_title_test like '%confirmed delivery%'
        or v_body_test like '%delivered%'
        or v_body_test like '%delivery confirmed%'
        or v_body_test like '%confirmed delivery%')
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status in ('delivered', 'released')
        )) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
    if v_title_test like '%order cancelled%'
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
    if v_body_test like '%payment confirmed%' then
      raise exception 'Only the PulseMarket team can confirm a payment.';
    end if;
    if v_body_test like '%released%'
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'released'
        )) then
      raise exception 'A release notification needs a release that already happened.';
    end if;
    if v_body_test like '%cancelled%'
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
  -- return can open on a merely shipped order). The genuine
  -- titles/bodies of those kinds never carry these claims, so
  -- nothing honest is refused.
  if p_kind not in ('order', 'checkpoint') and not v_via_team then
    if (v_title_test like '%delivered%'
        or v_title_test like '%delivery confirmed%'
        or v_title_test like '%confirmed delivery%')
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status in ('delivered', 'released')
        )) then
      raise exception 'A delivery update can only say delivered once the parcel is delivered.';
    end if;
    if v_title_test like '%order cancelled%'
      and (p_order_id is null
        or not exists (
          select 1 from public.orders o
          where o.id = p_order_id and o.status = 'cancelled'
        )) then
      raise exception 'An order-cancelled notice needs an order that was actually cancelled.';
    end if;
    if p_kind not in ('message', 'dispute') then
      if (v_body_test like '%delivered%'
          or v_body_test like '%delivery confirmed%'
          or v_body_test like '%confirmed delivery%')
        and (p_order_id is null
          or not exists (
            select 1 from public.orders o
            where o.id = p_order_id and o.status in ('delivered', 'released')
          )) then
        raise exception 'A delivery update can only say delivered once the parcel is delivered.';
      end if;
      if v_body_test like '%order cancelled%'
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
  values (p_user_id, p_kind, v_title_store, nullif(v_body_store, ''), nullif(btrim(coalesce(p_link, '')), ''), auth.uid())
  returning id into v_id;

  return v_id;
end;
$$;

-- ===========================================================================
-- §2) M50 §2 — pm_validate_checkpoint_insert(), carried forward from
--   supabase/milestone-50.sql §2 (the latest definition) with ONLY
--   the (M53) change — see the (M53) mark inside.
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
  -- (M53) A delivered order takes no more parcel updates: the
  -- old check allowed 'delivered', so a checkpoint could be
  -- added after delivery was confirmed (the app's addCheckpoint
  -- refuses it; this is the server backstop). The M20-a block
  -- below still does the work for a 'delivered' checkpoint on a
  -- shipped order; this new check only closes the delivered-order
  -- case.
  if v_order.status = 'delivered' then
    raise exception 'This order is already delivered — no more parcel updates.';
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

-- ===========================================================================
-- §3) M52 §6 — pm_validate_return_shipping_update(), carried forward from
--   supabase/milestone-52.sql §6 (the latest definition) with ONLY
--   the (M53) change — see the (M53) mark inside.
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
-- §4) M30 — pm_validate_listing_update(), carried forward from
--   supabase/milestone-30.sql (the latest definition) with ONLY
--   the (M53) change — see the (M53) mark inside.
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

  -- (0) A view count may only ever go up by exactly one, by anyone.
  if NEW.views = OLD.views + 1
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

-- ===========================================================================
-- §5) M25 — pm_validate_listing_values(), carried forward from
--   supabase/milestone-25.sql (the latest definition) with ONLY
--   the (M53) change — see the (M53) mark inside.
-- ===========================================================================
create or replace function public.pm_validate_listing_values()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_expected_state text;
  v_cap integer;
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
    v_cap := greatest(1, round(50000000 / public.pm_currency_rate(coalesce(NEW.currency, 'NGN')))::integer);
    select symbol into v_sym from public.currency_rates
      where currency = upper(btrim(coalesce(NEW.currency, '')));
    v_sym := coalesce(v_sym, NEW.currency, '₦');
    if NEW.price is null or NEW.price < 1 or NEW.price > v_cap then
      raise exception 'Price must be between % and %.',
        v_sym || '1', v_sym || to_char(v_cap, 'FM999,999,999');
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
-- §6) M45 — pm_validate_message_insert(), carried forward from
--   supabase/milestone-45.sql (the latest definition) with ONLY
--   the (M53) changes — see the (M53) marks inside.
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
  v_offer_price integer;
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
    if NEW.offer_amount > greatest(1, round(50000000 / public.pm_currency_rate(coalesce(v_offer_currency, 'NGN')))::integer) then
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
-- §7) M52 §2 — pm_validate_order_update(), carried forward from
--   supabase/milestone-52.sql §2 (the latest definition) with ONLY
--   the (M53) change — see the (M53) mark inside.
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

-- ===========================================================================
-- §8) M52 §4 — pm_validate_dispute_insert(), carried forward from
--   supabase/milestone-52.sql §4 (the latest definition) with ONLY
--   the (M53) change — see the (M53) mark inside.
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

-- ===========================================================================
-- §9) return_shipping equal-split CHECK (L7, new).
-- The M51 CHECKs enforce the sum (buyer + seller = cost - discount)
-- but not the split: a direct team-API insert could record
-- buyer_share = 0, seller_share = net, and the money would move by
-- hand on that split. The split is buyer = floor(net / 2), seller =
-- the rest (computeReturnSplit, disputes.js). Integer division in
-- Postgres truncates toward zero, and M52 §7 already guarantees
-- cost >= 0 and gig_discount <= cost, so (cost - gig_discount) / 2
-- IS floor(net / 2). M51 creates this table and it holds no live
-- rows yet, so the check validates cleanly.
-- ===========================================================================
do $$
begin
  if not exists (
    select 1 from pg_constraint c
    join pg_class t on t.oid = c.conrelid
    where c.conname = 'return_shipping_equal_split'
      and t.relname = 'return_shipping'
      and t.relnamespace = 'public'::regnamespace
  ) then
    alter table public.return_shipping
      add constraint return_shipping_equal_split
      check (buyer_share = (cost - gig_discount) / 2);
  end if;
end $$;

-- ===========================================================================
-- §10) listings BEFORE DELETE trigger (L6, new).
-- Deleting a listing cascades to every order for it (and their
-- handoff, checkpoint and evidence rows). The app used to allow
-- deleting a listing whose orders were all cancelled — cancelled
-- history is still history. No order at all may exist, for anyone.
-- The team fixes states by hand via the SQL Editor, which runs with
-- no JWT, so the bypass there stays.
-- ===========================================================================
create or replace function public.pm_validate_listing_delete()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return OLD;
  end if;
  if exists (select 1 from public.orders o where o.listing_id = OLD.id) then
    raise exception 'This listing has orders on it — mark it sold instead of deleting it, so the order history stays.';
  end if;
  return OLD;
end;
$$;
drop trigger if exists pm_validate_listing_delete_trg on public.listings;
create trigger pm_validate_listing_delete_trg
  before delete on public.listings
  for each row execute function public.pm_validate_listing_delete();

-- ===========================================================================
-- §11) REVOKE auto_release_overdue_orders from authenticated (L8).
-- M51 granted the SECURITY DEFINER sweep to authenticated, so any
-- signed-in user could invoke it directly. The app sweep calls
-- release_order() per order and never calls this function; pg_cron
-- uses the service role, which this revoke does not touch.
-- ===========================================================================
revoke execute on function public.auto_release_overdue_orders() from authenticated;

-- ===========================================================================
-- §12) evidence BEFORE INSERT trigger (H1 + L3 cap, new).
-- H1: the M14 verify trigger recomputes 'verified' from
-- caller-supplied duration_seconds / media_type and never sees the
-- file — a direct insert with a fake URL earned a verified
-- unboxing video and satisfied the delivery gate with no video at
-- all, and a fake dispute video froze money with zero evidence.
-- The URL must name a real object in the evidence-media bucket,
-- uploaded by the caller, for THIS order and kind (same shape as
-- the checkpoint-photo check in pm_validate_checkpoint_insert).
-- The trigger name sorts before pm_verify_evidence_insert_trg
-- ('validate' < 'verify'), so validation runs first.
-- L3: the app caps each kind at 10 per order; the cap had no
-- server backstop. The order row is locked first, so two inserts
-- at once cannot both pass.
-- The app uploads the file first and then inserts the row, so a
-- genuine upload always passes. The team is exempt only via the
-- no-JWT bypass at the top (SQL Editor fixes).
-- ===========================================================================
create or replace function public.pm_validate_evidence_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_path text;
  v_kind_count integer;
begin
  if auth.uid() is null then
    return NEW;
  end if;
  select * into v_order from public.orders where id = NEW.order_id for update;
  if not found then
    raise exception 'That order does not exist.';
  end if;
  if v_order.status not in ('reserved', 'paid', 'held', 'shipped', 'delivered') then
    raise exception 'This order is finished — evidence can no longer be added for it.';
  end if;
  if coalesce(v_order.frozen, false) then
    raise exception 'This order is frozen — the PulseMarket team is reviewing it.';
  end if;
  -- Handoff photos are taken in the handover flow, not in the
  -- Evidence Locker (the app never inserts kind 'handoff').
  if NEW.kind = 'handoff' then
    raise exception 'Handoff photos are taken during handover, not in the Evidence Locker.';
  end if;
  -- Unboxing video only once the parcel has shipped (the app's
  -- unboxing rule, evidence.js); the other kinds are free while
  -- the order is live.
  if NEW.kind = 'unboxing' and v_order.status not in ('shipped', 'delivered') then
    raise exception 'The unboxing video can only be recorded once the parcel has shipped.';
  end if;
  -- The kind must match the caller's side of the order.
  if NEW.kind in ('unboxing', 'dispute', 'return') and NEW.user_id is distinct from v_order.buyer_id then
    raise exception 'Only the buyer can add this kind of evidence for this order.';
  end if;
  if NEW.kind in ('packing', 'waybill', 'receipt') and NEW.user_id is distinct from v_order.seller_id then
    raise exception 'Only the seller can add this kind of evidence for this order.';
  end if;
  if NEW.kind not in ('packing', 'unboxing', 'dispute', 'waybill', 'receipt', 'return') then
    raise exception 'Choose what kind of evidence this is.';
  end if;
  -- The URL must name a real file the caller uploaded for this
  -- order and kind. The app writes
  -- '<user-id>/evidence-<orderId>-<kind>-<timestamp>.<ext>' into
  -- evidence-media and stores its public URL, so the path is the
  -- part after '/evidence-media/' (a bare path is accepted too).
  if NEW.url is null or btrim(NEW.url) = '' then
    raise exception 'Evidence needs a file — upload it in the app first.';
  end if;
  v_path := split_part(NEW.url, '/evidence-media/', 2);
  if v_path = '' then
    v_path := NEW.url;
  end if;
  if v_path not like auth.uid()::text || '/evidence-' || NEW.order_id::text || '-' || NEW.kind || '-%' then
    raise exception 'That file was not uploaded for this order — upload it in the app first.';
  end if;
  if not exists (
    select 1 from storage.objects o
    where o.bucket_id = 'evidence-media'
      and o.name = v_path
  ) then
    raise exception 'That file is not in the evidence store — upload it in the app first.';
  end if;
  select count(*) into v_kind_count
    from public.evidence
    where order_id = NEW.order_id and kind = NEW.kind;
  if v_kind_count >= 10 then
    raise exception 'You already have 10 recordings of this kind for this order.';
  end if;
  return NEW;
end;
$$;
drop trigger if exists pm_validate_evidence_insert_trg on public.evidence;
create trigger pm_validate_evidence_insert_trg
  before insert on public.evidence
  for each row execute function public.pm_validate_evidence_insert();

-- ===========================================================================
-- MANUAL V-TESTS (run after M53, in the SQL Editor, as a signed-in
-- test user — replace the ids with real ones from the live tables).
--   V1 — Forged evidence insert is refused: insert into evidence
--     (kind 'unboxing', media_type 'video', duration_seconds 30,
--     url 'https://example.com/fake.mp4') on a shipped order —
--     expect 'That file was not uploaded for this order'.
--   V2 — Genuine evidence insert passes: upload a file in the app
--     for the order and kind, then insert the row with its public
--     URL — expect it to save (and pm_verify_evidence_insert to
--     mark it verified when the duration fits).
--   V3 — Zero-width 'Money held' is refused: kind 'order', title
--     'Money<U+200B>held', a reserved order — expect 'Only the
--     PulseMarket team can say the money is held.'
--   V4 — Homoglyph 'M<U+043E>ney held' (Cyrillic <U+043E>) is refused the same way.
--   V5 — Forged markPaid body on a RESERVED order is refused:
--     kind 'order', title 'Buyer marked this order as paid', body
--     'The buyer says they transferred ₦5,425 for order PM-… — the
--     PulseMarket team confirms the transfer arrived before the
--     money is held.' — expect the money-held refusal.
--   V6 — The honest markPaid body still passes: same body on a
--     'paid' order, naming its code and total — expect the notice
--     to land.
--   V7 — Sold-listing deal edit is refused: update a 'sold'
--     listing's price as its seller — expect the sold-listing refusal.
--   V8 — Absurd offer is refused: insert kind 'offer',
--     offer_amount 999999999 into a conversation — expect the
--     above-asking refusal; a genuine offer at/below the price passes.
--   V9 — $40,000,000 USD listing is refused: insert a listing with
--     currency 'USD', price 40000000 — expect the price-cap refusal
--     naming the USD cap.
--   V10 — Return while a dispute is open is refused: open a dispute,
--     then update the order's return_status to 'opened' — expect
--     'This order has an open dispute'.
--   V11 — Dispute while a return is open is refused: open a return,
--     then insert a dispute on the order — expect 'This order has
--     an open return'.
--   V12 — Checkpoint on a delivered order is refused: insert a
--     checkpoint on a 'delivered' order — expect 'This order is
--     already delivered'.
--   V13 — Paid_at re-stamp is refused: update return_shipping
--     setting buyer_paid_at to a new time when it is already set —
--     expect 'This share is already marked paid'.
--   V14 — Unequal split is refused: insert return_shipping with
--     cost 1000, gig_discount 0, buyer_share 0, seller_share 1000 —
--     expect the equal-split CHECK to fire; 500/500 passes.
--   V15 — Listing delete with orders is refused: delete a listing
--     that has any order (even only cancelled ones) — expect the
--     delete refusal.
--   V16 — auto_release_overdue_orders is no longer callable as a
--     signed-in user: select auto_release_overdue_orders() —
--     expect a permission error.
--   V17 — Forged kind 'message' delivery claim is refused: kind
--     'message', title 'Delivery confirmed', no order — expect the
--     delivery refusal.
--   V18 — Forged kind 'release' amount claim is refused: after a
--     real small release, kind 'release', title 'Money released',
--     body 'The held money for order PM-… was released to the
--     seller. ₦500,000.' — expect 'A release notification must use
--     the genuine release wording.'
-- ===========================================================================
