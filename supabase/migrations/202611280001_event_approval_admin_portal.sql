-- Admin allowlist and event review workflow. Existing records remain intact.
create table if not exists public.platform_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  granted_at timestamptz not null default now(),
  granted_by uuid references auth.users(id) on delete set null
);
alter table public.platform_admins enable row level security;
revoke all on public.platform_admins from public, anon, authenticated;
grant select on public.platform_admins to authenticated;

alter table public.events
  add column if not exists review_status text,
  add column if not exists submitted_at timestamptz,
  add column if not exists reviewed_at timestamptz,
  add column if not exists reviewed_by uuid references auth.users(id) on delete set null,
  add column if not exists decline_reason text;
alter table public.events drop constraint if exists events_review_status_check;
alter table public.events add constraint events_review_status_check
  check (review_status is null or review_status in ('pending_review', 'approved', 'declined'));
alter table public.events drop constraint if exists events_decline_reason_length_check;
alter table public.events add constraint events_decline_reason_length_check
  check (decline_reason is null or char_length(decline_reason) <= 2000);
-- The existing Solana migration uses column-level UPDATE grants. These later
-- event-content fields are editable by organisers but must remain separate
-- from protected review metadata.
grant update (source_url, registration_url) on public.events to authenticated;
create index if not exists events_review_queue_idx on public.events (review_status, submitted_at desc);
create index if not exists events_reviewed_by_idx on public.events (reviewed_by, reviewed_at desc);

create table if not exists public.event_review_history (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete restrict,
  organizer_id uuid not null references public.profiles(id) on delete restrict,
  admin_id uuid references auth.users(id) on delete restrict,
  previous_status text,
  new_status text not null check (new_status in ('pending_review', 'approved', 'declined')),
  action text not null check (action in ('submitted', 'approved', 'declined', 'unpublished', 'resubmitted')),
  reason text check (reason is null or char_length(reason) <= 2000),
  created_at timestamptz not null default now()
);
create index if not exists event_review_history_event_idx on public.event_review_history (event_id, created_at desc);
create index if not exists event_review_history_admin_idx on public.event_review_history (admin_id, created_at desc);
create index if not exists event_review_history_organizer_idx on public.event_review_history (organizer_id, created_at desc);
alter table public.event_review_history enable row level security;
revoke all on public.event_review_history from public, anon, authenticated;
grant select on public.event_review_history to authenticated;

create or replace function public.is_platform_admin()
returns boolean language sql stable security definer set search_path = ''
as $$ select auth.uid() is not null and exists (select 1 from public.platform_admins pa where pa.user_id = auth.uid()); $$;
revoke all on function public.is_platform_admin() from public, anon;
grant execute on function public.is_platform_admin() to authenticated;

create or replace function public.get_admin_event_overview()
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode = '42501'; end if;
  return (select jsonb_build_object(
    'events', count(*),
    'pending', count(*) filter (where review_status = 'pending_review'),
    'approved', count(*) filter (where status = 'published' and (review_status = 'approved' or review_status is null)),
    'declined', count(*) filter (where review_status = 'declined'),
    'organisers', count(distinct organizer_id)
  ) from public.events);
end;
$$;

create or replace function public.get_admin_organiser_summaries()
returns table(organizer_id uuid, full_name text, username text, created_at timestamptz, submitted_events bigint, approved_events bigint, declined_events bigint)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode = '42501'; end if;
  return query
    select p.id, p.full_name, p.username, p.created_at, count(e.id),
      count(e.id) filter (where e.status = 'published' and (e.review_status = 'approved' or e.review_status is null)),
      count(e.id) filter (where e.review_status = 'declined')
    from public.profiles p
    join public.events e on e.organizer_id = p.id
    group by p.id, p.full_name, p.username, p.created_at
    order by max(e.created_at) desc;
end;
$$;
revoke all on function public.get_admin_event_overview() from public, anon;
revoke all on function public.get_admin_organiser_summaries() from public, anon;
grant execute on function public.get_admin_event_overview() to authenticated;
grant execute on function public.get_admin_organiser_summaries() to authenticated;

create policy platform_admins_read_self_or_admin on public.platform_admins
  for select to authenticated using (user_id = auth.uid() or public.is_platform_admin());
create policy event_review_history_admin_read on public.event_review_history
  for select to authenticated using (public.is_platform_admin());
create policy events_admin_read_all on public.events
  for select to authenticated using (public.is_platform_admin());
create policy events_organizer_read_own on public.events
  for select to authenticated using (organizer_id = auth.uid());
create policy profiles_admin_read on public.profiles
  for select to authenticated using (public.is_platform_admin());
create policy ticket_types_admin_read on public.ticket_types
  for select to authenticated using (public.is_platform_admin());

create or replace function public.guard_event_review_fields()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if pg_catalog.current_setting('nodara.event_review_rpc', true) is not distinct from 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.organizer_id is distinct from auth.uid() then raise exception 'event organizer must match authenticated user' using errcode = '42501'; end if;
    if new.status = 'published' then new.status := 'draft'; end if;
    new.review_status := null; new.submitted_at := null; new.reviewed_at := null; new.reviewed_by := null; new.decline_reason := null;
    return new;
  end if;
  if new.organizer_id is distinct from old.organizer_id
    or new.review_status is distinct from old.review_status
    or new.submitted_at is distinct from old.submitted_at
    or new.reviewed_at is distinct from old.reviewed_at
    or new.reviewed_by is distinct from old.reviewed_by
    or new.decline_reason is distinct from old.decline_reason then
    raise exception 'review fields are managed by NODARA review workflow' using errcode = '42501';
  end if;
  if new.status = 'published' and old.status <> 'published' then raise exception 'submit for administrator review before publishing' using errcode = '42501'; end if;
  if old.review_status = 'approved' and old.status = 'published' then
    if new.status not in ('published', 'cancelled') then raise exception 'approved events require administrator unpublishing' using errcode = '42501'; end if;
    if new.status = 'published' and (
      new.title is distinct from old.title or new.short_description is distinct from old.short_description or
      new.description is distinct from old.description or new.category is distinct from old.category or
      new.cover_image is distinct from old.cover_image or new.location is distinct from old.location or
      new.address is distinct from old.address or new.venue is distinct from old.venue or
      new.country is distinct from old.country or new.start_date is distinct from old.start_date or
      new.end_date is distinct from old.end_date or new.price is distinct from old.price or
      new.currency is distinct from old.currency or new.capacity is distinct from old.capacity or
      new.source_url is distinct from old.source_url or new.registration_url is distinct from old.registration_url
    ) then raise exception 'submit approved event changes for administrator review' using errcode = '42501'; end if;
  end if;
  return new;
end;
$$;
drop trigger if exists guard_event_review_fields on public.events;
create trigger guard_event_review_fields before insert or update on public.events for each row execute function public.guard_event_review_fields();
revoke all on function public.guard_event_review_fields() from public, anon, authenticated;

create or replace function public.submit_event_for_review(p_event_id uuid, p_resubmission boolean default false)
returns public.events language plpgsql security definer set search_path = ''
as $$
declare v_event public.events%rowtype; v_previous_status text;
begin
  if auth.uid() is null then raise exception 'authentication required' using errcode = '42501'; end if;
  if p_resubmission is null then raise exception 'resubmission flag is required' using errcode = '22023'; end if;
  select * into v_event from public.events where id = p_event_id for update;
  if not found or v_event.organizer_id <> auth.uid() then raise exception 'event not found or not owned by caller' using errcode = '42501'; end if;
  if v_event.status in ('cancelled', 'completed') then raise exception 'event cannot be submitted' using errcode = '22023'; end if;
  if v_event.review_status = 'pending_review' then raise exception 'event is already awaiting review' using errcode = '23505'; end if;
  if v_event.review_status = 'approved' then raise exception 'approved events cannot be resubmitted' using errcode = '22023'; end if;
  if v_event.review_status = 'declined' and not p_resubmission then raise exception 'declined events must be resubmitted for review' using errcode = '22023'; end if;
  if p_resubmission and not (
    v_event.review_status = 'declined' or
    (v_event.review_status = 'approved' and v_event.status = 'published')
  ) then raise exception 'only declined events or approved published event changes can be resubmitted' using errcode = '22023'; end if;
  v_previous_status := v_event.review_status;
  perform pg_catalog.set_config('nodara.event_review_rpc', 'on', true);
  update public.events set status = 'draft', review_status = 'pending_review', submitted_at = now(), reviewed_at = null, reviewed_by = null, decline_reason = null where id = p_event_id returning * into v_event;
  perform pg_catalog.set_config('nodara.event_review_rpc', 'off', true);
  insert into public.event_review_history(event_id, organizer_id, admin_id, previous_status, new_status, action)
  values (v_event.id, v_event.organizer_id, null, case when p_resubmission then v_previous_status else null end, 'pending_review', case when p_resubmission then 'resubmitted' else 'submitted' end);
  return v_event;
end;
$$;

create or replace function public.review_event_submission(p_event_id uuid, p_decision text, p_reason text default null)
returns public.events language plpgsql security definer set search_path = ''
as $$
declare v_event public.events%rowtype; v_reason text := nullif(btrim(p_reason), ''); v_action text;
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode = '42501'; end if;
  if p_decision is null or p_decision not in ('approve', 'decline', 'unpublish') then raise exception 'invalid review decision' using errcode = '22023'; end if;
  if p_decision in ('decline', 'unpublish') and v_reason is null then raise exception 'reason required' using errcode = '22023'; end if;
  if v_reason is not null and char_length(v_reason) > 2000 then raise exception 'reason is too long' using errcode = '22023'; end if;
  select * into v_event from public.events where id = p_event_id for update;
  if not found then raise exception 'event not found' using errcode = 'P0002'; end if;
  if v_event.organizer_id = auth.uid() then raise exception 'administrators cannot review their own event' using errcode = '42501'; end if;
  perform pg_catalog.set_config('nodara.event_review_rpc', 'on', true);
  if p_decision = 'approve' then
    if v_event.review_status <> 'pending_review' then raise exception 'event is not awaiting review' using errcode = '22023'; end if;
    if v_event.status <> 'draft' then raise exception 'cancelled or completed events cannot be approved' using errcode = '22023'; end if;
    update public.events set review_status='approved', status='published', reviewed_at=now(), reviewed_by=auth.uid(), decline_reason=null where id=p_event_id returning * into v_event;
    v_action := 'approved';
  elsif p_decision = 'decline' then
    if v_event.review_status <> 'pending_review' then raise exception 'event is not awaiting review' using errcode = '22023'; end if;
    update public.events set review_status='declined', status=case when status in ('cancelled','completed') then status else 'draft' end, reviewed_at=now(), reviewed_by=auth.uid(), decline_reason=v_reason where id=p_event_id returning * into v_event;
    v_action := 'declined';
  else
    if (v_event.review_status <> 'approved' and v_event.review_status is not null) or v_event.status <> 'published' then raise exception 'only approved published events can be unpublished' using errcode = '22023'; end if;
    update public.events set review_status='declined', status='draft', reviewed_at=now(), reviewed_by=auth.uid(), decline_reason=v_reason where id=p_event_id returning * into v_event;
    v_action := 'unpublished';
  end if;
  perform pg_catalog.set_config('nodara.event_review_rpc', 'off', true);
  insert into public.event_review_history(event_id, organizer_id, admin_id, previous_status, new_status, action, reason)
  values (v_event.id, v_event.organizer_id, auth.uid(), case when v_action='approved' then 'pending_review' when v_action='unpublished' then 'approved' else 'pending_review' end, v_event.review_status, v_action, v_reason);
  return v_event;
end;
$$;

revoke all on function public.submit_event_for_review(uuid, boolean) from public, anon;
revoke all on function public.review_event_submission(uuid, text, text) from public, anon;
grant execute on function public.submit_event_for_review(uuid, boolean) to authenticated;
grant execute on function public.review_event_submission(uuid, text, text) to authenticated;

drop policy if exists "Published events and own events are readable" on public.events;
create policy events_public_approved_or_legacy on public.events for select to anon, authenticated
  using (status='published' and (review_status is null or review_status='approved'));
