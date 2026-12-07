-- Periodic follow-ups: leads tagged with a periodic group (HDB (Periodic), Condo (Periodic))
-- are kept on a monthly cycle with the follow-up date on the 15th.
--
-- Rules (all dates are Singapore dates):
--   * Tagged            -> follow-up = 15th of next month, stage -> Follow-Up.
--   * Followed up       -> any qualifying activity logged on/after the due date moves the
--                          follow-up to the next 15th (strictly after today).
--   * No action         -> 5 days after the due date (the 20th, or e.g. the 27th for a manual
--                          22nd) a daily job moves it to the next 15th. Empty dates are refilled.
--   * Untagged          -> once the lead has no periodic group left, the follow-up date is cleared.
-- Every automatic change is logged in activities (created_by = 'system:periodic').
-- Dates are stored like the app stores them: midnight UTC of the calendar date.

set search_path = public;

create extension if not exists pg_cron;

alter table public.lead_groups
  add column if not exists is_periodic boolean not null default false;

insert into public.lead_groups (name, slug, color, is_active, is_periodic)
values
  ('HDB (Periodic)', 'hdb-periodic', '#dbeafe', true, true),
  ('Condo (Periodic)', 'condo-periodic', '#ede9fe', true, true)
on conflict (slug) do update set is_periodic = true;

-- Helpers -----------------------------------------------------------------------------

create or replace function public.sg_today()
returns date
language sql
stable
as $$
  select (now() at time zone 'Asia/Singapore')::date;
$$;

-- 15th of the month after `d`.
create or replace function public.periodic_next_month_15th(d date)
returns date
language sql
immutable
as $$
  select (date_trunc('month', d) + interval '1 month' + interval '14 days')::date;
$$;

-- First 15th strictly after `d`.
create or replace function public.periodic_next_15th_after(d date)
returns date
language sql
immutable
as $$
  select case
    when extract(day from d) < 15 then (date_trunc('month', d) + interval '14 days')::date
    else public.periodic_next_month_15th(d)
  end;
$$;

create or replace function public.lead_is_periodic(p_lead_id uuid)
returns boolean
language sql
stable
as $$
  select exists (
    select 1
    from public.lead_group_assignments a
    join public.lead_groups g on g.id = a.group_id
    where a.lead_id = p_lead_id and g.is_periodic and g.is_active
  );
$$;

-- Set (or clear, when p_date is null) the follow-up date and log it.
create or replace function public.periodic_set_follow_up(p_lead_id uuid, p_date date, p_reason text, p_set_stage boolean)
returns void
language plpgsql
as $$
begin
  update public.leads
  set
    next_action_at = case when p_date is null then null else (p_date::timestamp at time zone 'UTC') end,
    status = case when p_set_stage then 'follow_up' else status end
  where id = p_lead_id;

  if not found then
    return;
  end if;

  insert into public.activities (lead_id, activity_type, description, created_at, created_by)
  values (
    p_lead_id,
    'follow_up',
    case
      when p_date is null then 'Periodic follow-up: ' || p_reason || '; follow-up date cleared'
      else 'Periodic follow-up: next date ' || to_char(p_date, 'FMDD Mon YYYY') || ' (' || p_reason || ')'
    end,
    now(),
    'system:periodic'
  );
end;
$$;

-- Tagging / untagging ------------------------------------------------------------------

create or replace function public.periodic_on_group_assigned()
returns trigger
language plpgsql
as $$
declare
  v_group public.lead_groups;
begin
  select * into v_group from public.lead_groups where id = new.group_id;
  if v_group.id is null or not v_group.is_periodic then
    return new;
  end if;

  perform public.periodic_set_follow_up(
    new.lead_id,
    public.periodic_next_month_15th(public.sg_today()),
    'tagged ' || v_group.name,
    true
  );
  return new;
end;
$$;

create or replace function public.periodic_on_group_unassigned()
returns trigger
language plpgsql
as $$
declare
  v_group public.lead_groups;
begin
  -- When the group itself is being deleted the row is already gone; that case is handled
  -- by periodic_on_group_deleted. When the lead is being deleted there is nothing to do.
  select * into v_group from public.lead_groups where id = old.group_id;
  if v_group.id is null or not v_group.is_periodic then
    return old;
  end if;
  if not exists (select 1 from public.leads where id = old.lead_id) then
    return old;
  end if;
  if public.lead_is_periodic(old.lead_id) then
    return old;
  end if;

  perform public.periodic_set_follow_up(old.lead_id, null, 'removed from ' || v_group.name, false);
  return old;
end;
$$;

create or replace function public.periodic_on_group_deleted()
returns trigger
language plpgsql
as $$
declare
  v_lead_id uuid;
begin
  if not old.is_periodic then
    return old;
  end if;

  for v_lead_id in
    select a.lead_id
    from public.lead_group_assignments a
    where a.group_id = old.id
      and not exists (
        select 1
        from public.lead_group_assignments a2
        join public.lead_groups g2 on g2.id = a2.group_id
        where a2.lead_id = a.lead_id and a2.group_id <> old.id and g2.is_periodic and g2.is_active
      )
  loop
    perform public.periodic_set_follow_up(v_lead_id, null, old.name || ' group deleted', false);
  end loop;
  return old;
end;
$$;

drop trigger if exists periodic_group_assigned on public.lead_group_assignments;
create trigger periodic_group_assigned
  after insert on public.lead_group_assignments
  for each row execute function public.periodic_on_group_assigned();

drop trigger if exists periodic_group_unassigned on public.lead_group_assignments;
create trigger periodic_group_unassigned
  after delete on public.lead_group_assignments
  for each row execute function public.periodic_on_group_unassigned();

drop trigger if exists periodic_group_deleted on public.lead_groups;
create trigger periodic_group_deleted
  before delete on public.lead_groups
  for each row execute function public.periodic_on_group_deleted();

-- Followed up -> next 15th -------------------------------------------------------------

create or replace function public.periodic_on_activity()
returns trigger
language plpgsql
as $$
declare
  v_due date;
  v_description text := coalesce(new.description, '');
begin
  if new.lead_id is null or coalesce(new.created_by, '') = 'system:periodic' then
    return new;
  end if;

  -- Bookkeeping entries are not a follow-up.
  if v_description ~* '^(Assigned to |Reassigned from |Unassigned from |Grade (changed|updated)|Next follow-up set for |Follow-up date cleared|New lead added)' then
    return new;
  end if;

  if not public.lead_is_periodic(new.lead_id) then
    return new;
  end if;

  select (next_action_at at time zone 'UTC')::date into v_due from public.leads where id = new.lead_id;
  if v_due is null or v_due > public.sg_today() then
    return new;
  end if;

  perform public.periodic_set_follow_up(new.lead_id, public.periodic_next_15th_after(public.sg_today()), 'followed up', false);
  return new;
end;
$$;

drop trigger if exists periodic_activity_logged on public.activities;
create trigger periodic_activity_logged
  after insert on public.activities
  for each row execute function public.periodic_on_activity();

-- Daily roll-over ----------------------------------------------------------------------

create or replace function public.periodic_follow_up_rollover()
returns integer
language plpgsql
as $$
declare
  v_today date := public.sg_today();
  v_count integer := 0;
  v_lead record;
begin
  for v_lead in
    select l.id, (l.next_action_at at time zone 'UTC')::date as due
    from public.leads l
    where public.lead_is_periodic(l.id)
      and (l.next_action_at is null or (l.next_action_at at time zone 'UTC')::date + 5 <= v_today)
  loop
    perform public.periodic_set_follow_up(
      v_lead.id,
      public.periodic_next_15th_after(v_today),
      case when v_lead.due is null then 'date was empty' else 'no follow-up logged by ' || to_char(v_lead.due + 5, 'FMDD Mon') end,
      false
    );
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;

-- 00:05 Singapore time (16:05 UTC) every day.
do $$
begin
  if exists (select 1 from cron.job where jobname = 'periodic-follow-up-rollover') then
    perform cron.unschedule('periodic-follow-up-rollover');
  end if;
  perform cron.schedule('periodic-follow-up-rollover', '5 16 * * *', 'select public.periodic_follow_up_rollover()');
end
$$;
