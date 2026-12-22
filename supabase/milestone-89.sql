-- Milestone 89 DRAFT (2026-12-22): shadow AI suggestion + support
-- draft queue. NOT RUN. Needs Richard's separate approval.
-- Hard wall: rows are suggestions/drafts only. No money, refund,
-- dispute or verification action can be taken from these tables.
-- Support drafts stay pending_rio_check until a human approves;
-- nothing auto-sends. Provider key (later) is server-side only.

create table if not exists public.ai_suggestions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete cascade,
  task text not null check (task in
    ('listing','price','photo','scam_guard','shipping','search',
     'admin_summary','pulseclip','translation','weight_guess')),
  input_hash text not null,
  suggestion jsonb not null default '{}'::jsonb,
  provider text not null default 'local-fallback',
  status text not null default 'suggested'
    check (status in ('suggested','accepted','rejected','expired')),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '24 hours'
);
create index if not exists ai_suggestions_cache_idx
  on public.ai_suggestions (task, input_hash, expires_at);
create index if not exists ai_suggestions_user_idx
  on public.ai_suggestions (user_id, created_at desc);

create table if not exists public.support_drafts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete set null,
  question text not null check (char_length(question) <= 2000),
  draft text not null check (char_length(draft) <= 4000),
  status text not null default 'pending_rio_check'
    check (status in ('pending_rio_check','approved','rejected','sent_by_human')),
  reviewed_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz
);

alter table public.ai_suggestions enable row level security;
alter table public.support_drafts enable row level security;

-- Own suggestions readable/insertable; team reads all. No update
-- of another user's row; status change is own-row or team.
drop policy if exists ai_suggestions_select on public.ai_suggestions;
create policy ai_suggestions_select on public.ai_suggestions
  for select using (auth.uid() = user_id or public.pm_is_owner());
drop policy if exists ai_suggestions_insert on public.ai_suggestions;
create policy ai_suggestions_insert on public.ai_suggestions
  for insert with check (auth.uid() = user_id);
drop policy if exists ai_suggestions_update on public.ai_suggestions;
create policy ai_suggestions_update on public.ai_suggestions
  for update using (auth.uid() = user_id or public.pm_is_owner())
  with check (auth.uid() = user_id or public.pm_is_owner());

-- Support drafts: user creates + reads own; only team reviews.
-- No policy lets a user mark a draft approved/sent.
drop policy if exists support_drafts_select on public.support_drafts;
create policy support_drafts_select on public.support_drafts
  for select using (auth.uid() = user_id or public.pm_is_owner());
drop policy if exists support_drafts_insert on public.support_drafts;
create policy support_drafts_insert on public.support_drafts
  for insert with check (auth.uid() = user_id
    and status = 'pending_rio_check' and reviewed_by is null);
drop policy if exists support_drafts_review on public.support_drafts;
create policy support_drafts_review on public.support_drafts
  for update using (public.pm_is_owner())
  with check (public.pm_is_owner());

revoke all on public.ai_suggestions from anon;
revoke all on public.support_drafts from anon;
grant select, insert, update on public.ai_suggestions to authenticated;
grant select, insert, update on public.support_drafts to authenticated;

-- Rate-limit helper for a future server provider (design only):
-- count a user's suggestions in the last hour/day before any
-- paid call; cache by (task, input_hash) for 24h; monthly cost
-- cap enforced server-side. Local fallbacks cost nothing.
create or replace function public.ai_suggestion_count(p_hours int)
returns int language sql stable security definer
set search_path = public as $$
  select count(*)::int from public.ai_suggestions
  where user_id = auth.uid()
    and created_at > now() - make_interval(hours => greatest(p_hours, 1));
$$;
revoke all on function public.ai_suggestion_count(int) from anon, public;
grant execute on function public.ai_suggestion_count(int) to authenticated;

-- Rollback: drop function public.ai_suggestion_count(int);
-- drop table public.support_drafts; drop table public.ai_suggestions;
