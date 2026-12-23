-- ORCHESTRA AI — open model
-- Anyone registers and works immediately. Users never bring provider keys
-- and never need their own Muse account: ChatGPT/Gemini/Claude keys are
-- ours, server-side Edge Function secrets only, so usage draws on our
-- quota. Per-user limits below protect that shared quota.
-- Muso is manager first (sort_order 1) and follows up at the end of every
-- chain; Instinct executes via the Telegram bridge, approved tasks only.
-- No secrets in this file. Nothing here deploys itself.

-- ------------------------------------------------------------- user quotas
create table if not exists public.user_quotas (
  owner_id            uuid primary key references public.profiles (id) on delete cascade,
  plan                text not null default 'free' check (plan in ('free','pro','owner')),
  daily_tasks_limit   int  not null default 10    check (daily_tasks_limit >= 0),
  daily_steps_limit   int  not null default 40    check (daily_steps_limit >= 0),
  daily_tokens_limit  int  not null default 50000 check (daily_tokens_limit >= 0),
  monthly_tokens_limit int not null default 500000 check (monthly_tokens_limit >= 0),
  max_prompt_chars    int  not null default 8000  check (max_prompt_chars > 0),
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

-- -------------------------------------------------------------- usage log
-- One row per reserved unit of work. Written only by reserve_usage()
-- (security definer); users can read their own usage, never write it.
create table if not exists public.usage_events (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null references public.profiles (id) on delete cascade,
  task_id          uuid references public.tasks (id) on delete set null,
  step_id          uuid references public.task_steps (id) on delete set null,
  event_type       text not null check (event_type in ('task_created','step_run')),
  provider         text not null default '',
  estimated_tokens int  not null default 0 check (estimated_tokens >= 0),
  created_at       timestamptz not null default now()
);

create index if not exists usage_owner_time_idx
  on public.usage_events (owner_id, created_at desc);
create index if not exists usage_owner_type_time_idx
  on public.usage_events (owner_id, event_type, created_at desc);

drop trigger if exists user_quotas_touch on public.user_quotas;
create trigger user_quotas_touch before update on public.user_quotas
  for each row execute function public.touch_updated_at();

-- Backfill quotas for profiles created before this migration.
insert into public.user_quotas (owner_id)
select id from public.profiles
on conflict (owner_id) do nothing;

-- New users: profile + agents (Muso first) + free quota, in one trigger,
-- so registration is immediately usable with no key entry of any kind.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, display_name, email)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'display_name', ''),
    new.email
  )
  on conflict (id) do nothing;

  insert into public.agents (owner_id, key, name, role, sort_order) values
    (new.id, 'muso',     'موسو',    'manager',    1),
    (new.id, 'chatgpt',  'صاحبك',   'operations', 2),
    (new.id, 'gemini',   'جيمناي',  'research',   3),
    (new.id, 'claude',   'كلود',    'quality',    4),
    (new.id, 'instinct', 'انستاكت', 'telegram',   5)
  on conflict (owner_id, key) do nothing;

  insert into public.user_quotas (owner_id)
  values (new.id)
  on conflict (owner_id) do nothing;

  return new;
end $$;

-- ------------------------------------------------------------ quota reads
-- Day/month boundaries are Africa/Cairo, matching the owner's timezone.
create or replace function public.my_usage()
returns table (
  tasks_today   bigint,
  steps_today   bigint,
  tokens_today  bigint,
  tokens_month  bigint
)
language sql
stable
security definer
set search_path = public
as $$
  select
    count(*) filter (where event_type = 'task_created'
      and (created_at at time zone 'Africa/Cairo')::date
        = (now() at time zone 'Africa/Cairo')::date),
    count(*) filter (where event_type = 'step_run'
      and (created_at at time zone 'Africa/Cairo')::date
        = (now() at time zone 'Africa/Cairo')::date),
    coalesce(sum(estimated_tokens) filter (where
      (created_at at time zone 'Africa/Cairo')::date
        = (now() at time zone 'Africa/Cairo')::date), 0),
    coalesce(sum(estimated_tokens) filter (where
      date_trunc('month', created_at at time zone 'Africa/Cairo')
        = date_trunc('month', now() at time zone 'Africa/Cairo')), 0)
  from public.usage_events
  where owner_id = auth.uid()
$$;

create or replace function public.get_my_quota()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_quota public.user_quotas;
  v_usage record;
begin
  if auth.uid() is null then
    raise exception 'sign in required';
  end if;

  insert into public.profiles (id) values (auth.uid())
  on conflict (id) do nothing;
  insert into public.user_quotas (owner_id) values (auth.uid())
  on conflict (owner_id) do nothing;

  select * into v_quota from public.user_quotas where owner_id = auth.uid();
  select * into v_usage from public.my_usage();

  return jsonb_build_object(
    'plan', v_quota.plan,
    'limits', jsonb_build_object(
      'daily_tasks',    v_quota.daily_tasks_limit,
      'daily_steps',    v_quota.daily_steps_limit,
      'daily_tokens',   v_quota.daily_tokens_limit,
      'monthly_tokens', v_quota.monthly_tokens_limit,
      'max_prompt_chars', v_quota.max_prompt_chars
    ),
    'usage', jsonb_build_object(
      'tasks_today',  v_usage.tasks_today,
      'steps_today',  v_usage.steps_today,
      'tokens_today', v_usage.tokens_today,
      'tokens_month', v_usage.tokens_month
    ),
    'remaining', jsonb_build_object(
      'tasks_today',  greatest(v_quota.daily_tasks_limit - v_usage.tasks_today, 0),
      'steps_today',  greatest(v_quota.daily_steps_limit - v_usage.steps_today, 0),
      'tokens_today', greatest(v_quota.daily_tokens_limit - v_usage.tokens_today, 0),
      'tokens_month', greatest(v_quota.monthly_tokens_limit - v_usage.tokens_month, 0)
    ),
    'timezone', 'Africa/Cairo'
  );
end $$;

-- ------------------------------------------------------- quota enforcement
-- Reserve before spending our provider quota. Serialised per user with an
-- advisory lock so parallel requests cannot race past a limit.
-- Raises 'quota_exceeded:<which>' — the Edge Function maps that to HTTP 429.
create or replace function public.reserve_usage(
  p_event_type text,
  p_provider text default '',
  p_estimated_tokens int default 0,
  p_task_id uuid default null,
  p_step_id uuid default null
)
returns public.usage_events
language plpgsql
security definer
set search_path = public
as $$
declare
  v_quota public.user_quotas;
  v_usage record;
  v_event public.usage_events;
begin
  if auth.uid() is null then
    raise exception 'sign in required';
  end if;
  if p_event_type not in ('task_created','step_run') then
    raise exception 'bad event_type';
  end if;

  perform pg_advisory_xact_lock(hashtext('orchestra-quota:' || auth.uid()::text));

  insert into public.profiles (id) values (auth.uid())
  on conflict (id) do nothing;
  insert into public.user_quotas (owner_id) values (auth.uid())
  on conflict (owner_id) do nothing;
  select * into v_quota from public.user_quotas where owner_id = auth.uid();
  select * into v_usage from public.my_usage();

  if p_event_type = 'task_created'
     and v_usage.tasks_today >= v_quota.daily_tasks_limit then
    raise exception 'quota_exceeded:daily_tasks';
  end if;
  if p_event_type = 'step_run'
     and v_usage.steps_today >= v_quota.daily_steps_limit then
    raise exception 'quota_exceeded:daily_steps';
  end if;
  if coalesce(p_estimated_tokens, 0) > 0 then
    if v_usage.tokens_today + p_estimated_tokens > v_quota.daily_tokens_limit then
      raise exception 'quota_exceeded:daily_tokens';
    end if;
    if v_usage.tokens_month + p_estimated_tokens > v_quota.monthly_tokens_limit then
      raise exception 'quota_exceeded:monthly_tokens';
    end if;
  end if;

  insert into public.usage_events
    (owner_id, task_id, step_id, event_type, provider, estimated_tokens)
  values
    (auth.uid(), p_task_id, p_step_id, p_event_type,
     coalesce(p_provider, ''), greatest(coalesce(p_estimated_tokens, 0), 0))
  returning * into v_event;

  return v_event;
end $$;

-- Give a reservation back when nothing was actually spent (for example a
-- provider key is not configured server-side yet, so the step is skipped).
create or replace function public.release_usage(p_usage_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.usage_events
   where id = p_usage_id and owner_id = auth.uid();
end $$;

revoke all on function public.my_usage() from public;
revoke all on function public.get_my_quota() from public;
revoke all on function public.reserve_usage(text, text, int, uuid, uuid) from public;
revoke all on function public.release_usage(uuid) from public;
grant execute on function public.get_my_quota() to authenticated;
grant execute on function public.reserve_usage(text, text, int, uuid, uuid) to authenticated;
grant execute on function public.release_usage(uuid) to authenticated;

-- --------------------------------------------------------------------- RLS
-- Users read their own quota/usage. They cannot raise their own limits:
-- no insert/update/delete policies, so only the service role (owner) can.
alter table public.user_quotas  enable row level security;
alter table public.usage_events enable row level security;

drop policy if exists user_quotas_own_read on public.user_quotas;
create policy user_quotas_own_read on public.user_quotas
  for select to authenticated
  using (owner_id = auth.uid());

drop policy if exists usage_events_own_read on public.usage_events;
create policy usage_events_own_read on public.usage_events
  for select to authenticated
  using (owner_id = auth.uid());
