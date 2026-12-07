-- Managed By: a single, explicit manager per lead (Leo, Zach, ...).
-- Replaces the convention of tagging leads with the "Leo" / "ZH" groups.
--
-- 1. lead_managers table (editable list in Settings).
-- 2. leads.managed_by_id (nullable = Unassigned).
-- 3. Seed Leo and Zach.
-- 4. Convert existing group tags: "ZH" -> Zach, then "Leo" -> Leo
--    (Leo wins on leads tagged with both).
-- 5. Delete the "Leo" and "ZH" groups (their assignments cascade).

set search_path = public;

create table if not exists public.lead_managers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  color text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists lead_managers_name_lower_key on public.lead_managers (lower(name));

alter table public.lead_managers enable row level security;

drop policy if exists "authenticated_select_all_lead_managers" on public.lead_managers;
drop policy if exists "authenticated_insert_all_lead_managers" on public.lead_managers;
drop policy if exists "authenticated_update_all_lead_managers" on public.lead_managers;
drop policy if exists "authenticated_delete_all_lead_managers" on public.lead_managers;

create policy "authenticated_select_all_lead_managers"
  on public.lead_managers
  for select
  to authenticated
  using (auth.uid() is not null);

create policy "authenticated_insert_all_lead_managers"
  on public.lead_managers
  for insert
  to authenticated
  with check (auth.uid() is not null);

create policy "authenticated_update_all_lead_managers"
  on public.lead_managers
  for update
  to authenticated
  using (auth.uid() is not null)
  with check (auth.uid() is not null);

create policy "authenticated_delete_all_lead_managers"
  on public.lead_managers
  for delete
  to authenticated
  using (auth.uid() is not null);

alter table public.leads
  add column if not exists managed_by_id uuid references public.lead_managers (id) on delete set null;

create index if not exists leads_managed_by_id_idx on public.leads (managed_by_id);

insert into public.lead_managers (name, color)
values ('Leo', '#ffb300'), ('Zach', '#00eb5a')
on conflict (lower(name)) do nothing;

-- ZH -> Zach first, so that Leo overwrites it on leads tagged with both.
update public.leads l
set managed_by_id = (select id from public.lead_managers where lower(name) = 'zach')
where l.managed_by_id is null
  and exists (
    select 1
    from public.lead_group_assignments a
    join public.lead_groups g on g.id = a.group_id
    where a.lead_id = l.id and g.slug = 'zh'
  );

update public.leads l
set managed_by_id = (select id from public.lead_managers where lower(name) = 'leo')
where exists (
  select 1
  from public.lead_group_assignments a
  join public.lead_groups g on g.id = a.group_id
  where a.lead_id = l.id and g.slug = 'leo'
);

delete from public.lead_groups where slug in ('leo', 'zh');
