-- ORCHESTRA AI — Supabase schema
-- Auth: Supabase Auth (auth.users). Each user gets a profile + own editable agents.
-- Approval gate: a task cannot reach approved/running/done without approved_at.
-- No secrets in this file. Provider keys live in Edge Function secrets only.

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- profiles
create table if not exists public.profiles (
  id           uuid primary key references auth.users (id) on delete cascade,
  display_name text not null default '',
  email        text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- ------------------------------------------------------------------ agents
-- One row per agent per user, so every user can rename their own agents.
create table if not exists public.agents (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references public.profiles (id) on delete cascade,
  key        text not null check (key in ('muso','chatgpt','gemini','claude','instinct')),
  name       text not null check (char_length(trim(name)) between 1 and 60),
  role       text not null check (role in ('manager','operations','research','quality','telegram')),
  sort_order int  not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (owner_id, key)
);

-- ------------------------------------------------------------------- tasks
create table if not exists public.tasks (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null references public.profiles (id) on delete cascade,
  type        text not null check (type in ('news','messages','emails','videos','images')),
  title       text not null check (char_length(trim(title)) between 1 and 200),
  prompt      text not null default '',
  status      text not null default 'pending_approval'
              check (status in ('pending_approval','approved','rejected','running','done','failed')),
  approved_at timestamptz,
  approved_by uuid references public.profiles (id),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  -- Approval gate, enforced in the database, not only in the client.
  constraint tasks_approval_gate check (
    status not in ('approved','running','done') or approved_at is not null
  )
);

create table if not exists public.task_steps (
  id         uuid primary key default gen_random_uuid(),
  task_id    uuid not null references public.tasks (id) on delete cascade,
  owner_id   uuid not null references public.profiles (id) on delete cascade,
  agent_key  text not null check (agent_key in ('muso','chatgpt','gemini','claude','instinct')),
  position   int  not null,
  status     text not null default 'queued'
             check (status in ('queued','running','done','failed','skipped')),
  output     text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (task_id, position)
);

create table if not exists public.audit_log (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references public.profiles (id) on delete cascade,
  task_id    uuid references public.tasks (id) on delete set null,
  action     text not null,
  detail     jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists agents_owner_idx     on public.agents (owner_id, sort_order);
create index if not exists tasks_owner_idx      on public.tasks (owner_id, created_at desc);
create index if not exists task_steps_task_idx  on public.task_steps (task_id, position);
create index if not exists audit_owner_idx      on public.audit_log (owner_id, created_at desc);

-- ------------------------------------------------------------- updated_at
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();
drop trigger if exists agents_touch on public.agents;
create trigger agents_touch before update on public.agents
  for each row execute function public.touch_updated_at();
drop trigger if exists tasks_touch on public.tasks;
create trigger tasks_touch before update on public.tasks
  for each row execute function public.touch_updated_at();
drop trigger if exists task_steps_touch on public.task_steps;
create trigger task_steps_touch before update on public.task_steps
  for each row execute function public.touch_updated_at();

-- ------------------------------------------- new user: profile + agents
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

  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ------------------------------------------------------- approve / reject
-- Only the owner can approve, and approval is stamped here, never by client.
create or replace function public.approve_task(p_task_id uuid)
returns public.tasks
language plpgsql
security definer
set search_path = public
as $$
declare
  v_task public.tasks;
begin
  update public.tasks
     set status = 'approved', approved_at = now(), approved_by = auth.uid()
   where id = p_task_id and owner_id = auth.uid()
     and status = 'pending_approval'
  returning * into v_task;
  if v_task.id is null then
    raise exception 'task not found or not pending approval';
  end if;
  insert into public.audit_log (owner_id, task_id, action)
  values (auth.uid(), p_task_id, 'approved');
  return v_task;
end $$;

create or replace function public.reject_task(p_task_id uuid)
returns public.tasks
language plpgsql
security definer
set search_path = public
as $$
declare
  v_task public.tasks;
begin
  update public.tasks
     set status = 'rejected', approved_at = null, approved_by = null
   where id = p_task_id and owner_id = auth.uid()
     and status = 'pending_approval'
  returning * into v_task;
  if v_task.id is null then
    raise exception 'task not found or not pending approval';
  end if;
  insert into public.audit_log (owner_id, task_id, action)
  values (auth.uid(), p_task_id, 'rejected');
  return v_task;
end $$;

revoke all on function public.approve_task(uuid) from public;
revoke all on function public.reject_task(uuid) from public;
grant execute on function public.approve_task(uuid) to authenticated;
grant execute on function public.reject_task(uuid) to authenticated;

-- --------------------------------------------------------------------- RLS
alter table public.profiles   enable row level security;
alter table public.agents     enable row level security;
alter table public.tasks      enable row level security;
alter table public.task_steps enable row level security;
alter table public.audit_log  enable row level security;

drop policy if exists profiles_own on public.profiles;
create policy profiles_own on public.profiles
  for all to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists agents_own on public.agents;
create policy agents_own on public.agents
  for all to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists tasks_own on public.tasks;
create policy tasks_own on public.tasks
  for all to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists task_steps_own on public.task_steps;
create policy task_steps_own on public.task_steps
  for all to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists audit_own_read on public.audit_log;
create policy audit_own_read on public.audit_log
  for select to authenticated
  using (owner_id = auth.uid());

drop policy if exists audit_own_insert on public.audit_log;
create policy audit_own_insert on public.audit_log
  for insert to authenticated
  with check (owner_id = auth.uid());
