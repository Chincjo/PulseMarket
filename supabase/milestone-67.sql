-- =====================================================================
-- Milestone 67 — Evidence duration cannot be faked instantly
-- (audit run-2, evidence.verified-tick-caller-duration-and-mimetype).
-- DO NOT RUN until Richard approves in chat. Run ONCE, after M66.
-- NEVER re-run M31-M66 or pin-lock.sql after this.
--
-- Before: duration_seconds and mimetype were caller-declared. The app
-- measures duration from the file, but a direct API caller could
-- upload any small video file, claim 15-30s, and earn the verified
-- tick that gates money (unboxing) and disputes — instantly.
--
-- Fix, smallest feasible without a media-probe Edge Function:
--   1. Recording sessions: the app asks the server to start a session
--      when recording begins (start_evidence_recording). The server
--      stamps started_at; the caller cannot backdate it.
--   2. A video row keeps verified=true ONLY when its file path carries
--      a matching one-time session (same user/order/kind, unused),
--      real server time >= claimed duration - 2s has passed since the
--      session started, the file was uploaded to storage AFTER the
--      session started, the stored mimetype is exactly video/webm or
--      video/mp4, and the file size is plausible for the claimed
--      length (>= 20KB per claimed second). Anything else is stored
--      unverified with a plain reason — never raised, like M49.
--   3. Existing verified video rows predate sessions, so their tick
--      was earned on a claimed duration: downgraded to unverified.
--      Photo kinds are untouched.
--
-- Honest residual: this proves real time passed and a plausible file
-- arrived after it; it does not prove camera origin or content. A
-- caller who waits out the duration can still upload a clip recorded
-- elsewhere. True proof needs server-side probing/attestation (Edge
-- Function) — a later decision for Richard. The team still sees the
-- actual video in every dispute.
--
-- Verify after running:
--   select proname from pg_proc where proname in
--     ('start_evidence_recording','pm_zz_guard_evidence_session');
--   select tgname from pg_trigger
--    where tgname = 'pm_zz_guard_evidence_session_trg';
--   select count(*) from public.evidence
--    where verified and kind in ('packing','unboxing','dispute');
--   -- expect 0 until a fresh in-app recording earns the tick
-- =====================================================================

-- §1) Sessions table. RLS on, no policies: only the definer RPC and
-- trigger below touch it, so callers cannot mint or edit sessions.
create table if not exists public.evidence_recording_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  order_id uuid not null references public.orders (id) on delete cascade,
  kind text not null check (kind in ('packing', 'unboxing', 'dispute')),
  started_at timestamptz not null default now(),
  used_at timestamptz
);
alter table public.evidence_recording_sessions enable row level security;

-- §2) Start a session. Same role/status rules as uploadEvidence, so a
-- session cannot be minted for someone else's order or the wrong side.
create or replace function public.start_evidence_recording(
  p_order_id uuid, p_kind text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders%rowtype;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Sign in first to record evidence.';
  end if;
  if p_kind not in ('packing', 'unboxing', 'dispute') then
    raise exception 'Only video evidence uses a recording session.';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found then raise exception 'Order not found.'; end if;
  if v_order.status not in ('reserved','paid','held','shipped','delivered') then
    raise exception 'This order is finished — evidence can no longer be added for it.';
  end if;
  if p_kind = 'packing' and auth.uid() <> v_order.seller_id then
    raise exception 'Only the seller can record this evidence.';
  end if;
  if p_kind in ('unboxing','dispute') and auth.uid() <> v_order.buyer_id then
    raise exception 'Only the buyer can record this evidence.';
  end if;
  if p_kind = 'unboxing' and v_order.status not in ('shipped','delivered') then
    raise exception 'Record your unboxing video once the parcel has shipped.';
  end if;
  insert into public.evidence_recording_sessions (user_id, order_id, kind)
  values (auth.uid(), p_order_id, p_kind)
  returning id into v_id;
  return v_id;
end $$;
revoke all on function public.start_evidence_recording(uuid, text) from public, anon;
grant execute on function public.start_evidence_recording(uuid, text) to authenticated;

-- §3) Downgrade-only guard. Named pm_zz_* so it fires AFTER
-- pm_verify_evidence_insert_trg (BEFORE triggers fire in name order):
-- M49 recomputes verified from the claimed fields first, then this
-- guard strips the tick unless the session proof holds. It never
-- upgrades a row M49 refused, and photo kinds pass through.
create or replace function public.pm_zz_guard_evidence_session()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_path text;
  v_session_id uuid;
  v_session public.evidence_recording_sessions%rowtype;
  v_mimetype text;
  v_size bigint;
  v_uploaded_at timestamptz;
begin
  if auth.uid() is null then return NEW; end if; -- service role / team repair
  if NEW.kind not in ('packing','unboxing','dispute') then return NEW; end if;
  if not NEW.verified then return NEW; end if;

  if NEW.url like '%/evidence-media/%' then
    v_path := split_part(split_part(NEW.url, '/evidence-media/', 2), '?', 1);
  else
    v_path := split_part(NEW.url, '?', 1);
  end if;

  -- App path: <user>/evidence-<order>-<kind>-<ts>-<rand>-s<session>.<ext>
  begin
    v_session_id := (regexp_match(v_path,
      '-s([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.[a-z0-9]+$'))[1]::uuid;
  exception when others then
    v_session_id := null;
  end;
  if v_session_id is not null then
    select * into v_session from public.evidence_recording_sessions
     where id = v_session_id for update;
  end if;

  select o.metadata ->> 'mimetype',
         (o.metadata ->> 'size')::bigint,
         o.created_at
    into v_mimetype, v_size, v_uploaded_at
    from storage.objects o
   where o.bucket_id = 'evidence-media' and o.name = v_path;

  if v_session.id is null
     or v_session.user_id <> auth.uid()
     or v_session.order_id <> NEW.order_id
     or v_session.kind <> NEW.kind
     or v_session.used_at is not null
     or NEW.duration_seconds is null
     -- Real server time must cover the claimed length (2s slack for
     -- the app's floor/seek measurement), and the session must be
     -- fresh: record, preview, upload — not last week's session.
     or now() < v_session.started_at
                  + make_interval(secs => greatest(NEW.duration_seconds - 2, 0))
     or now() > v_session.started_at + interval '30 minutes'
     -- The file itself must have arrived after recording started.
     or v_uploaded_at is null
     or v_uploaded_at < v_session.started_at - interval '5 seconds'
     or v_mimetype not in ('video/webm', 'video/mp4')
     -- Plausible size for the claimed length: a 1s clip claiming
     -- 20s is far under 20KB per claimed second.
     or coalesce(v_size, 0) < NEW.duration_seconds::bigint * 20000
  then
    NEW.verified := false;
    NEW.verified_reason :=
      'Record this video in the app in one go — it must be a fresh in-app recording of the full length.';
    return NEW;
  end if;

  update public.evidence_recording_sessions
     set used_at = now() where id = v_session.id;
  return NEW;
end $$;
drop trigger if exists pm_zz_guard_evidence_session_trg on public.evidence;
create trigger pm_zz_guard_evidence_session_trg
  before insert on public.evidence
  for each row execute function public.pm_zz_guard_evidence_session();

-- §4) Ticks earned before sessions existed were earned on a claimed
-- duration. Strip them; a fresh in-app recording earns it back.
update public.evidence
   set verified = false,
       verified_reason = 'Record this video in the app again — older recordings cannot be checked.'
 where verified
   and kind in ('packing', 'unboxing', 'dispute');
