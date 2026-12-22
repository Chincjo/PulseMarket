-- ===========================================================================
-- MILESTONE 87 — public Seller @ID. DRAFT ONLY, DO NOT RUN until
-- Richard approves SQL separately (code first, then SQL once).
-- One unique @handle per verified seller, same ID in PulseHub.
-- Chosen optionally at sign-up, reserved pending, active only
-- after verification approval. Signup works before this runs.
-- No money, fees, wallet, orders or verification rules change.
-- Rollback (only if Richard approves): drop trigger pm_activate_seller_handle on public.verifications;
-- drop table public.seller_handle_requests; drop table public.seller_handles;
-- drop function public.pm_activate_seller_handle(); drop function public.pm_validate_seller_handle_request();
-- drop function public.pm_validate_seller_handle(); drop function public.seller_handle_available(text);
-- drop function public.pm_seller_handle_problem(text);
-- ===========================================================================

create table if not exists public.seller_handles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  handle text not null unique
    check (handle ~ '^[a-z0-9_]{3,24}$'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);


create or replace function public.pm_seller_handle_problem(p_handle text)
returns text language plpgsql immutable set search_path = public as $$
declare v_handle text; v_squashed text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if v_handle !~ '^[a-z0-9_]{3,24}$' then
    return 'Use 3 to 24 letters, numbers or _ only.';
  end if;
  if v_handle ~ '^[0-9_]+$'
     or v_handle ~ '(^|_)(0|234)[789][01][0-9]{8}($|_)' then
    return 'Seller ID cannot look like a phone number.';
  end if;
  v_squashed := replace(v_handle, '_', '');
  if v_handle in (
      'admin','administrator','support','official','pulsemarket','pulsehub',
      'pulse_market','pulse_hub','team','staff','moderator','mod','help',
      'verified','trusted','topseller','top_seller','seller','buyer','system',
      'security','payments','payment','wallet','escrow','refund','whatsapp',
      'telegram','instagram','tiktok','facebook','gmail','yahoo','outlook',
      'hotmail','root','owner','rio','richard')
     or v_squashed ~ 'pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|gmail|yahoo|outlook|hotmail' then
    return 'That Seller ID is reserved or looks like PulseMarket.';
  end if;
  return null;
end $$;

create or replace function public.pm_validate_seller_handle()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_problem text;
  v_status text;
  v_flagged boolean;
begin
  NEW.handle := lower(regexp_replace(btrim(coalesce(NEW.handle, '')), '^@+', ''));
  v_problem := public.pm_seller_handle_problem(NEW.handle);
  if v_problem is not null then raise exception '%', v_problem; end if;

  -- Only an approved, unflagged verified account can claim/change.
  select status, flagged into v_status, v_flagged
    from public.verifications where user_id = NEW.user_id;
  if v_status is distinct from 'approved' or coalesce(v_flagged, false) then
    raise exception 'Only verified sellers can claim a Seller ID.';
  end if;

  if tg_op = 'INSERT' then
    NEW.created_at := now();
    NEW.updated_at := now();
  else
    if NEW.user_id is distinct from OLD.user_id then
      raise exception 'Seller ID cannot move to another account.';
    end if;
    -- Slow impersonation churn: one change every 7 days.
    if NEW.handle is distinct from OLD.handle
       and OLD.updated_at > now() - interval '7 days' then
      raise exception 'You can change your Seller ID again after 7 days.';
    end if;
    NEW.created_at := OLD.created_at;
    NEW.updated_at := case when NEW.handle is distinct from OLD.handle
      then now() else OLD.updated_at end;
  end if;
  return NEW;
end $$;

drop trigger if exists pm_validate_seller_handle on public.seller_handles;
create trigger pm_validate_seller_handle
  before insert or update on public.seller_handles
  for each row execute function public.pm_validate_seller_handle();

alter table public.seller_handles enable row level security;

drop policy if exists seller_handles_public_read on public.seller_handles;
create policy seller_handles_public_read on public.seller_handles
  for select to anon, authenticated using (true);

drop policy if exists seller_handles_claim_own on public.seller_handles;
create policy seller_handles_claim_own on public.seller_handles
  for insert to authenticated with check (auth.uid() = user_id);

drop policy if exists seller_handles_update_own on public.seller_handles;
create policy seller_handles_update_own on public.seller_handles
  for update to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- Public sees handle + user_id only (user_id already public as
-- listings.seller_id). No delete: a freed ID could be re-claimed
-- to impersonate the old seller; team handles removal if needed.
revoke all on public.seller_handles from anon, authenticated;
grant select (user_id, handle) on public.seller_handles to anon, authenticated;
grant insert (user_id, handle) on public.seller_handles to authenticated;
grant update (handle) on public.seller_handles to authenticated;

-- ---------------------------------------------------------------------------
-- Pending sign-up reservations. Not public, not active, no trust badge.
-- 30-day expiry stops unverified squatting; activation only on approval.
-- ---------------------------------------------------------------------------
create table if not exists public.seller_handle_requests (
  user_id uuid primary key references auth.users(id) on delete cascade,
  handle text not null unique
    check (handle ~ '^[a-z0-9_]{3,24}$'),
  expires_at timestamptz not null default (now() + interval '30 days'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create or replace function public.pm_validate_seller_handle_request()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_problem text;
begin
  NEW.handle := lower(regexp_replace(btrim(coalesce(NEW.handle, '')), '^@+', ''));
  v_problem := public.pm_seller_handle_problem(NEW.handle);
  if v_problem is not null then raise exception '%', v_problem; end if;
  if tg_op = 'UPDATE' and NEW.user_id is distinct from OLD.user_id then
    raise exception 'Seller ID cannot move to another account.';
  end if;
  if exists (select 1 from public.seller_handles
             where handle = NEW.handle and user_id <> NEW.user_id) then
    raise exception 'That Seller ID is already taken.';
  end if;
  -- Free an expired reservation so the unique index does not squat forever.
  delete from public.seller_handle_requests
   where handle = NEW.handle and user_id <> NEW.user_id and expires_at <= now();
  if exists (select 1 from public.seller_handle_requests
             where handle = NEW.handle and user_id <> NEW.user_id
               and expires_at > now()) then
    raise exception 'That Seller ID is already reserved.';
  end if;
  if tg_op = 'INSERT' then
    NEW.created_at := now();
  else
    NEW.created_at := OLD.created_at;
  end if;
  NEW.updated_at := now();
  NEW.expires_at := now() + interval '30 days';
  return NEW;
end $$;

drop trigger if exists pm_validate_seller_handle_request on public.seller_handle_requests;
create trigger pm_validate_seller_handle_request
  before insert or update on public.seller_handle_requests
  for each row execute function public.pm_validate_seller_handle_request();

-- Activate a pending reservation when verification is approved, and
-- also if a request is made by an already-approved account. Failure
-- to activate (race/taken) never blocks verification approval itself.
create or replace function public.pm_activate_seller_handle()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_handle text; v_status text; v_flagged boolean;
begin
  if tg_table_name = 'verifications' then
    v_user := NEW.user_id; v_status := NEW.status; v_flagged := NEW.flagged;
  else
    v_user := NEW.user_id;
    select status, flagged into v_status, v_flagged
      from public.verifications where user_id = v_user;
  end if;
  if v_status is distinct from 'approved' or coalesce(v_flagged, false) then
    return NEW;
  end if;
  select handle into v_handle from public.seller_handle_requests
   where user_id = v_user and expires_at > now();
  if v_handle is null then return NEW; end if;
  begin
    insert into public.seller_handles (user_id, handle)
    values (v_user, v_handle)
    on conflict do nothing;
  exception when others then
    return NEW;
  end;
  if exists (select 1 from public.seller_handles
             where user_id = v_user and handle = v_handle) then
    delete from public.seller_handle_requests where user_id = v_user;
  end if;
  return NEW;
end $$;

drop trigger if exists pm_activate_seller_handle on public.verifications;
create trigger pm_activate_seller_handle
  after insert or update of status, flagged on public.verifications
  for each row execute function public.pm_activate_seller_handle();

drop trigger if exists pm_activate_seller_handle_request on public.seller_handle_requests;
create trigger pm_activate_seller_handle_request
  after insert or update on public.seller_handle_requests
  for each row execute function public.pm_activate_seller_handle();

alter table public.seller_handle_requests enable row level security;

drop policy if exists seller_handle_requests_own_read on public.seller_handle_requests;
create policy seller_handle_requests_own_read on public.seller_handle_requests
  for select to authenticated using (auth.uid() = user_id);

drop policy if exists seller_handle_requests_own_insert on public.seller_handle_requests;
create policy seller_handle_requests_own_insert on public.seller_handle_requests
  for insert to authenticated with check (auth.uid() = user_id);

drop policy if exists seller_handle_requests_own_update on public.seller_handle_requests;
create policy seller_handle_requests_own_update on public.seller_handle_requests
  for update to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

revoke all on public.seller_handle_requests from anon, authenticated;
grant select (handle, expires_at) on public.seller_handle_requests to authenticated;
grant insert (user_id, handle) on public.seller_handle_requests to authenticated;
grant update (handle) on public.seller_handle_requests to authenticated;

-- Availability without exposing pending holders. Reserved/invalid = false.
create or replace function public.seller_handle_available(p_handle text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare v_handle text;
begin
  v_handle := lower(regexp_replace(btrim(coalesce(p_handle, '')), '^@+', ''));
  if public.pm_seller_handle_problem(v_handle) is not null then return false; end if;
  return not exists (select 1 from public.seller_handles where handle = v_handle)
     and not exists (select 1 from public.seller_handle_requests
                     where handle = v_handle and expires_at > now());
end $$;

revoke all on function public.seller_handle_available(text) from public;
grant execute on function public.seller_handle_available(text) to anon, authenticated;
