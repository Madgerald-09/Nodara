-- Keep the previously approved event live while a replacement revision is reviewed.
create table public.event_revisions (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete restrict,
  organizer_id uuid not null references public.profiles(id) on delete restrict,
  payload jsonb not null check (jsonb_typeof(payload) = 'object'),
  status text not null check (status in ('draft', 'pending_review', 'approved', 'declined')),
  decline_reason text check (decline_reason is null or char_length(decline_reason) <= 2000),
  submitted_at timestamptz,
  reviewed_at timestamptz,
  reviewed_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index event_revisions_one_pending_per_event
  on public.event_revisions(event_id) where status = 'pending_review';
create index event_revisions_review_queue_idx on public.event_revisions(status, submitted_at desc);
create index event_revisions_owner_idx on public.event_revisions(organizer_id, created_at desc);
alter table public.event_revisions enable row level security;
revoke all on public.event_revisions from public, anon, authenticated;
grant select on public.event_revisions to authenticated;
create policy event_revisions_owner_or_admin_read on public.event_revisions
  for select to authenticated using (organizer_id = auth.uid() or public.is_platform_admin());

alter table public.event_review_history
  add column revision_id uuid references public.event_revisions(id) on delete restrict;
create index event_review_history_revision_idx on public.event_review_history(revision_id, created_at desc);
create policy event_review_history_organizer_read_own on public.event_review_history
  for select to authenticated using (organizer_id = auth.uid());

create or replace function public.save_event_revision(p_event_id uuid, p_payload jsonb, p_submit boolean)
returns public.event_revisions
language plpgsql security definer set search_path = ''
as $$
declare
  v_event public.events%rowtype;
  v_revision public.event_revisions%rowtype;
  v_payload jsonb := p_payload;
begin
  if auth.uid() is null then raise exception 'authentication required' using errcode = '42501'; end if;
  if p_submit is null or jsonb_typeof(v_payload) is distinct from 'object' then
    raise exception 'revision payload and submit flag are required' using errcode = '22023';
  end if;
  select * into v_event from public.events where id = p_event_id for update;
  if not found or v_event.organizer_id <> auth.uid() then raise exception 'event not found or not owned by caller' using errcode = '42501'; end if;
  if v_event.status <> 'published' or v_event.review_status not in ('approved') and v_event.review_status is not null then
    raise exception 'only a published approved event can have a revision' using errcode = '22023';
  end if;
  if exists(select 1 from public.event_revisions r where r.event_id=p_event_id and r.status='pending_review') then
    raise exception 'an event revision is already awaiting review' using errcode = '23505';
  end if;
  if coalesce(v_payload->>'title','') !~ '^.{3,180}$'
    or coalesce(v_payload->>'description','') = '' or char_length(v_payload->>'description') > 10000
    or coalesce(v_payload->>'category','') = ''
    or coalesce(v_payload->>'location','') = ''
    or coalesce(v_payload->>'country','') = ''
    or coalesce(v_payload->>'currency','') !~ '^[A-Z]{3}$'
    or coalesce(v_payload->>'price','') !~ '^[0-9]+([.][0-9]{1,2})?$'
    or (v_payload ? 'capacity' and v_payload->'capacity' <> 'null'::jsonb and coalesce(v_payload->>'capacity','') !~ '^[1-9][0-9]*$')
    or coalesce(v_payload->>'start_date','') = '' or coalesce(v_payload->>'end_date','') = ''
    or (v_payload->>'end_date')::timestamptz <= (v_payload->>'start_date')::timestamptz
    or (nullif(v_payload->>'cover_image','') is not null and v_payload->>'cover_image' !~ '^https://')
    or (nullif(v_payload->>'source_url','') is not null and v_payload->>'source_url' !~ '^https://')
    or (nullif(v_payload->>'registration_url','') is not null and v_payload->>'registration_url' !~ '^https://') then
    raise exception 'event revision contains invalid or incomplete fields' using errcode = '22023';
  end if;
  select * into v_revision from public.event_revisions r
    where r.event_id=p_event_id and r.status='draft' order by r.created_at desc limit 1 for update;
  if found then
    update public.event_revisions set payload=v_payload, status=case when p_submit then 'pending_review' else 'draft' end,
      submitted_at=case when p_submit then now() else null end, decline_reason=null, reviewed_at=null, reviewed_by=null, updated_at=now()
      where id=v_revision.id returning * into v_revision;
  else
    insert into public.event_revisions(event_id,organizer_id,payload,status,submitted_at)
      values(p_event_id,auth.uid(),v_payload,case when p_submit then 'pending_review' else 'draft' end,case when p_submit then now() else null end)
      returning * into v_revision;
  end if;
  if p_submit then
    insert into public.event_review_history(event_id,organizer_id,admin_id,previous_status,new_status,action,revision_id)
      values(p_event_id,auth.uid(),null,v_event.review_status,'pending_review','resubmitted',v_revision.id);
  end if;
  return v_revision;
end;
$$;

create or replace function public.review_event_revision(p_revision_id uuid, p_decision text, p_reason text default null)
returns public.event_revisions
language plpgsql security definer set search_path = ''
as $$
declare
  v_revision public.event_revisions%rowtype;
  v_event public.events%rowtype;
  v_reason text := nullif(btrim(p_reason),'');
  v_payload jsonb;
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode = '42501'; end if;
  if p_decision is null or p_decision not in ('approve','decline') then raise exception 'invalid revision decision' using errcode = '22023'; end if;
  if p_decision='decline' and v_reason is null then raise exception 'reason required' using errcode = '22023'; end if;
  if v_reason is not null and char_length(v_reason)>2000 then raise exception 'reason is too long' using errcode = '22023'; end if;
  select * into v_revision from public.event_revisions where id=p_revision_id;
  if not found then raise exception 'event revision not found' using errcode = 'P0002'; end if;
  select * into v_event from public.events where id=v_revision.event_id for update;
  if not found then raise exception 'event not found' using errcode = 'P0002'; end if;
  -- Match save_event_revision's event-then-revision lock order to avoid deadlocks.
  select * into v_revision from public.event_revisions where id=p_revision_id for update;
  if v_event.organizer_id=auth.uid() then raise exception 'administrators cannot review their own event' using errcode = '42501'; end if;
  if v_revision.status <> 'pending_review' then raise exception 'revision is not awaiting review' using errcode = '22023'; end if;
  v_payload := v_revision.payload;
  perform pg_catalog.set_config('nodara.event_review_rpc','on',true);
  if p_decision='approve' then
    update public.events set
      title=v_payload->>'title', short_description=nullif(v_payload->>'short_description',''), description=v_payload->>'description',
      category=v_payload->>'category', cover_image=nullif(v_payload->>'cover_image',''), source_url=nullif(v_payload->>'source_url',''),
      registration_url=nullif(v_payload->>'registration_url',''), location=v_payload->>'location', address=nullif(v_payload->>'address',''),
      venue=nullif(v_payload->>'venue',''), country=v_payload->>'country', start_date=(v_payload->>'start_date')::timestamptz,
      end_date=(v_payload->>'end_date')::timestamptz, price=(v_payload->>'price')::numeric, currency=v_payload->>'currency',
      capacity=nullif(v_payload->>'capacity','')::integer, review_status='approved', status='published',
      reviewed_at=now(), reviewed_by=auth.uid(), decline_reason=null
      where id=v_event.id;
    update public.event_revisions set status='approved', reviewed_at=now(), reviewed_by=auth.uid(), decline_reason=null, updated_at=now()
      where id=v_revision.id returning * into v_revision;
    insert into public.event_review_history(event_id,organizer_id,admin_id,previous_status,new_status,action,revision_id)
      values(v_event.id,v_event.organizer_id,auth.uid(),'approved','approved','approved',v_revision.id);
  else
    update public.event_revisions set status='declined', decline_reason=v_reason, reviewed_at=now(), reviewed_by=auth.uid(), updated_at=now()
      where id=v_revision.id returning * into v_revision;
    insert into public.event_review_history(event_id,organizer_id,admin_id,previous_status,new_status,action,reason,revision_id)
      values(v_event.id,v_event.organizer_id,auth.uid(),'approved','declined','declined',v_reason,v_revision.id);
  end if;
  perform pg_catalog.set_config('nodara.event_review_rpc','off',true);
  return v_revision;
end;
$$;
revoke all on function public.save_event_revision(uuid,jsonb,boolean) from public, anon;
revoke all on function public.review_event_revision(uuid,text,text) from public, anon;
grant execute on function public.save_event_revision(uuid,jsonb,boolean) to authenticated;
grant execute on function public.review_event_revision(uuid,text,text) to authenticated;

-- Add an invariant so even privileged booking paths cannot observe a published
-- pending/declined event. Legacy published rows with NULL review_status remain valid.
alter table public.events add constraint events_publication_requires_approval
  check (status <> 'published' or review_status is null or review_status = 'approved') not valid;

drop policy if exists "Published ticket types are public" on public.ticket_types;
create policy "Published approved ticket types are public" on public.ticket_types for select to anon, authenticated
  using (active and exists(select 1 from public.events e where e.id=event_id and e.status='published'
    and (e.review_status is null or e.review_status='approved')));

create or replace function public.get_event_ticket_types(p_event_id uuid)
returns table(id uuid, name text, description text, price numeric, currency text, remaining integer, max_per_booking integer)
language plpgsql security definer set search_path = '' as $$
begin
  if not exists(select 1 from public.events e where e.id=p_event_id and e.status='published'
    and (e.review_status is null or e.review_status='approved')) then return; end if;
  perform public.expire_event_reservations(p_event_id);
  return query select tt.id,tt.name,tt.description,tt.price,tt.currency,
    case when tt.capacity is null then null else greatest(0,tt.capacity-tt.quantity_sold-tt.quantity_reserved) end,
    tt.max_per_booking
  from public.ticket_types tt where tt.event_id=p_event_id and tt.active
    and (tt.sales_start is null or tt.sales_start<=now()) and (tt.sales_end is null or tt.sales_end>now())
  order by tt.price,tt.created_at;
end;
$$;

create or replace function public.create_booking(p_event_id uuid, p_items jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid:=auth.uid(); v_event public.events%rowtype; v_item jsonb; v_type public.ticket_types%rowtype;
  v_qty integer; v_total numeric(12,2):=0; v_count integer:=0; v_currency text;
  v_booking public.bookings%rowtype; v_item_id uuid; v_status text; v_expiry timestamptz;
  v_event_total integer; v_event_reserved integer;
begin
  if v_user is null then raise exception 'Sign in to book tickets'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>10 then
    raise exception 'Choose between one and ten ticket types'; end if;
  if exists(select 1 from jsonb_array_elements(p_items) as chosen(item) group by item->>'ticket_type_id' having count(*)>1) then
    raise exception 'Each ticket type can only appear once'; end if;
  select * into v_event from public.events where id=p_event_id and status='published'
    and (review_status is null or review_status='approved') for update;
  if not found then raise exception 'Event is not available for booking'; end if;
  perform public.expire_event_reservations(p_event_id);
  for v_item in select value from jsonb_array_elements(p_items) loop
    if (v_item->>'ticket_type_id') is null or (v_item->>'quantity') is null or (v_item->>'quantity') !~ '^[0-9]+$' then raise exception 'Invalid ticket selection'; end if;
    v_qty:=(v_item->>'quantity')::integer;
    if v_qty<1 or v_qty>20 then raise exception 'Ticket quantity is out of range'; end if;
    select * into v_type from public.ticket_types where id=(v_item->>'ticket_type_id')::uuid and event_id=p_event_id and active for update;
    if not found then raise exception 'Ticket type is unavailable'; end if;
    if v_qty>v_type.max_per_booking then raise exception 'Ticket limit exceeded'; end if;
    if (v_type.sales_start is not null and v_type.sales_start>now()) or (v_type.sales_end is not null and v_type.sales_end<=now()) then raise exception 'Ticket sales are closed'; end if;
    if v_type.capacity is not null and v_type.quantity_sold+v_type.quantity_reserved+v_qty>v_type.capacity then raise exception 'Not enough tickets remain'; end if;
    if v_currency is not null and v_currency<>v_type.currency then raise exception 'Ticket currencies must match'; end if;
    v_currency:=v_type.currency; v_total:=v_total+v_type.price*v_qty; v_count:=v_count+v_qty;
  end loop;
  if v_count>20 then raise exception 'A booking can contain at most 20 tickets'; end if;
  if v_event.capacity is not null then
    select coalesce(sum(tt.quantity_sold),0)::integer,coalesce(sum(tt.quantity_reserved),0)::integer
      into v_event_total,v_event_reserved from public.ticket_types tt where tt.event_id=p_event_id;
    if v_event_total+v_event_reserved+v_count>v_event.capacity then raise exception 'Event capacity has been reached'; end if;
  end if;
  v_status:=case when v_total=0 then 'confirmed' else 'payment_pending' end;
  v_expiry:=case when v_total=0 then null else now()+interval '15 minutes' end;
  perform set_config('nodara.ticket_inventory_write','on',true);
  insert into public.bookings(event_id,user_id,quantity,total_amount,currency,status,payment_status,expires_at)
    values(p_event_id,v_user,v_count,v_total,coalesce(v_currency,v_event.currency),v_status,case when v_total=0 then 'not_required' else 'pending' end,v_expiry)
    returning * into v_booking;
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_qty:=(v_item->>'quantity')::integer;
    select * into v_type from public.ticket_types where id=(v_item->>'ticket_type_id')::uuid and event_id=p_event_id for update;
    insert into public.booking_items(booking_id,ticket_type_id,quantity,unit_price,currency)
      values(v_booking.id,v_type.id,v_qty,v_type.price,v_type.currency) returning id into v_item_id;
    if v_total=0 then
      update public.ticket_types set quantity_sold=quantity_sold+v_qty where id=v_type.id;
      insert into public.tickets(booking_id,booking_item_id,event_id,ticket_type_id,user_id)
        select v_booking.id,v_item_id,p_event_id,v_type.id,v_user from generate_series(1,v_qty);
    else update public.ticket_types set quantity_reserved=quantity_reserved+v_qty where id=v_type.id;
    end if;
  end loop;
  return jsonb_build_object('booking_id',v_booking.id,'booking_reference',v_booking.booking_reference,'status',v_booking.status,
    'payment_status',v_booking.payment_status,'total_amount',v_booking.total_amount,'currency',v_booking.currency,
    'expires_at',v_booking.expires_at,'ticket_count',case when v_total=0 then v_count else 0 end);
end;
$$;
revoke all on function public.get_event_ticket_types(uuid) from public, anon;
revoke all on function public.create_booking(uuid,jsonb) from public, anon;
grant execute on function public.get_event_ticket_types(uuid) to anon, authenticated;
grant execute on function public.create_booking(uuid,jsonb) to authenticated;

create or replace function public.review_event_submission(p_event_id uuid, p_decision text, p_reason text default null)
returns public.events language plpgsql security definer set search_path = ''
as $$
declare v_event public.events%rowtype; v_reason text:=nullif(btrim(p_reason),''); v_action text;
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode='42501'; end if;
  if p_decision is null or p_decision not in ('approve','decline','unpublish') then raise exception 'invalid review decision' using errcode='22023'; end if;
  if p_decision in ('decline','unpublish') and v_reason is null then raise exception 'reason required' using errcode='22023'; end if;
  if v_reason is not null and char_length(v_reason)>2000 then raise exception 'reason is too long' using errcode='22023'; end if;
  select * into v_event from public.events where id=p_event_id for update;
  if not found then raise exception 'event not found' using errcode='P0002'; end if;
  if v_event.organizer_id=auth.uid() then raise exception 'administrators cannot review their own event' using errcode='42501'; end if;
  perform pg_catalog.set_config('nodara.event_review_rpc','on',true);
  if p_decision='approve' then
    if v_event.review_status is distinct from 'pending_review' then raise exception 'event is not awaiting review' using errcode='22023'; end if;
    if v_event.status<>'draft' then raise exception 'cancelled or completed events cannot be approved' using errcode='22023'; end if;
    update public.events set review_status='approved',status='published',reviewed_at=now(),reviewed_by=auth.uid(),decline_reason=null where id=p_event_id returning * into v_event;
    v_action:='approved';
  elsif p_decision='decline' then
    if v_event.review_status is distinct from 'pending_review' then raise exception 'event is not awaiting review' using errcode='22023'; end if;
    update public.events set review_status='declined',status=case when status in ('cancelled','completed') then status else 'draft' end,
      reviewed_at=now(),reviewed_by=auth.uid(),decline_reason=v_reason where id=p_event_id returning * into v_event;
    v_action:='declined';
  else
    if (v_event.review_status is not null and v_event.review_status<>'approved') or v_event.status<>'published' then
      raise exception 'only approved published events can be unpublished' using errcode='22023'; end if;
    update public.events set review_status='declined',status='draft',reviewed_at=now(),reviewed_by=auth.uid(),decline_reason=v_reason
      where id=p_event_id returning * into v_event;
    v_action:='unpublished';
  end if;
  perform pg_catalog.set_config('nodara.event_review_rpc','off',true);
  insert into public.event_review_history(event_id,organizer_id,admin_id,previous_status,new_status,action,reason)
    values(v_event.id,v_event.organizer_id,auth.uid(),case when v_action='approved' then 'pending_review' when v_action='unpublished' then 'approved' else 'pending_review' end,v_event.review_status,v_action,v_reason);
  return v_event;
end;
$$;
revoke all on function public.review_event_submission(uuid,text,text) from public, anon;
grant execute on function public.review_event_submission(uuid,text,text) to authenticated;

create or replace function public.get_admin_event_overview()
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode='42501'; end if;
  return (select jsonb_build_object(
    'events', count(*),
    'pending', count(*) filter (where review_status='pending_review') +
      (select count(*) from public.event_revisions r where r.status='pending_review'),
    'approved', count(*) filter (where status='published' and (review_status='approved' or review_status is null)),
    'declined', count(*) filter (where review_status='declined') +
      (select count(*) from public.event_revisions r where r.status='declined'),
    'unpublished', count(*) filter (where status='draft' and
      (select h.action from public.event_review_history h where h.event_id=events.id order by h.created_at desc limit 1)='unpublished'),
    'organisers', count(distinct organizer_id)
  ) from public.events);
end;
$$;
revoke all on function public.get_admin_event_overview() from public, anon;
grant execute on function public.get_admin_event_overview() to authenticated;

create function public.get_admin_organiser_summary_page(p_limit integer default 25,p_offset integer default 0,p_search text default null)
returns table(organizer_id uuid,full_name text,username text,created_at timestamptz,submitted_events bigint,approved_events bigint,declined_events bigint,total_count bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not public.is_platform_admin() then raise exception 'administrator access required' using errcode='42501'; end if;
  if p_limit is null or p_limit not between 1 and 500 or p_offset is null or p_offset<0
    or (p_search is not null and char_length(p_search)>100) then raise exception 'Invalid organiser page request' using errcode='22023'; end if;
  return query with summaries as (
    select p.id as organizer_id,p.full_name,p.username,p.created_at,count(e.id)::bigint as submitted_events,
      count(e.id) filter (where e.status='published' and (e.review_status='approved' or e.review_status is null))::bigint as approved_events,
      count(e.id) filter (where e.review_status='declined')::bigint as declined_events
    from public.profiles p join public.events e on e.organizer_id=p.id
    group by p.id,p.full_name,p.username,p.created_at
  ), filtered as (
    select s.* from summaries s where p_search is null or p_search='' or
      coalesce(s.full_name,'') ilike '%'||p_search||'%' or coalesce(s.username,'') ilike '%'||p_search||'%'
  )
  select f.organizer_id,f.full_name,f.username,f.created_at,f.submitted_events,f.approved_events,f.declined_events,
    pg_catalog.count(*) over()::bigint
  from filtered f order by f.created_at desc,f.organizer_id limit p_limit offset p_offset;
end;
$$;
revoke all on function public.get_admin_organiser_summary_page(integer,integer,text) from public, anon;
grant execute on function public.get_admin_organiser_summary_page(integer,integer,text) to authenticated;
-- The original unbounded summary RPC is no longer used by the frontend.
revoke all on function public.get_admin_organiser_summaries() from public, anon, authenticated;

-- Keep public SECURITY DEFINER aggregations aligned with event RLS.
create or replace function public.get_trending_event_ranks(p_period text default 'week')
returns table(event_id uuid, trending_rank integer)
language plpgsql stable security definer set search_path = '' as $$
begin
  if p_period is null or p_period not in ('week','month','all_time') then raise exception 'Unsupported trending period'; end if;
  return query
  with settings as (
    select pg_catalog.now() as now_at,
      case p_period when 'week' then pg_catalog.now()-interval '7 days'
        when 'month' then pg_catalog.now()-interval '30 days' else null::timestamptz end as window_start
  ), activity as (
    select s.event_id,s.user_id as actor_id,'save'::text as signal_type,s.created_at as happened_at
      from public.saved_events s cross join settings x where p_period<>'all_time' and s.created_at>=x.window_start
    union all
    select b.event_id,b.user_id,'booking'::text,b.created_at from public.bookings b cross join settings x
      where b.status='confirmed' and (p_period='all_time' or b.created_at>=x.window_start)
    union all
    select t.event_id,t.holder_user_id,'checkin'::text,t.checked_in_at from public.tickets t cross join settings x
      where t.status='checked_in' and t.checked_in_at is not null and t.holder_user_id is not null
        and (p_period='all_time' or t.checked_in_at>=x.window_start)
  ), deduplicated as (
    select a.event_id,a.actor_id,a.signal_type,pg_catalog.max(a.happened_at) as happened_at
      from activity a where a.actor_id is not null group by a.event_id,a.actor_id,a.signal_type
  ), scored as (
    select d.event_id,pg_catalog.sum(
      case d.signal_type when 'save' then 1.0 when 'booking' then 3.0 else 4.0 end *
      case when p_period='all_time' then 1.0 else pg_catalog.least(1.0,pg_catalog.greatest(0.1,
        1.0-extract(epoch from (x.now_at-d.happened_at))/extract(epoch from (x.now_at-x.window_start)))) end) as score
      from deduplicated d cross join settings x group by d.event_id
  ), ranked as (
    select e.id as event_id,pg_catalog.row_number() over(order by s.score desc,e.start_date asc,e.created_at desc)::integer as position
      from scored s join public.events e on e.id=s.event_id
      where e.status='published' and (e.review_status is null or e.review_status='approved') and e.start_date>pg_catalog.now()
  ) select r.event_id,r.position from ranked r where r.position<=24;
end;
$$;
revoke all on function public.get_trending_event_ranks(text) from public, anon, authenticated;
grant execute on function public.get_trending_event_ranks(text) to anon, authenticated, service_role;

-- These optional feature RPCs are updated only when their base migrations have
-- actually produced the required objects. Production may have migration-ledger
-- entries without those schema effects; don't install broken stubs.
do $optional_functions$
begin
  if pg_catalog.to_regclass('public.community_event_highlights') is not null
    and pg_catalog.to_regprocedure('public.can_manage_community(uuid)') is not null then
    execute $highlight_rpc$
      create or replace function public.set_community_event_highlight(p_community_id uuid,p_event_id uuid,p_featured boolean)
      returns void language plpgsql security definer set search_path = '' as $highlight_body$
      begin
        if auth.uid() is null or not public.can_manage_community(p_community_id) then raise exception 'Community manager access required'; end if;
        if p_featured then
          if not exists(select 1 from public.events e where e.id=p_event_id and e.status='published'
            and (e.review_status is null or e.review_status='approved') and e.start_date>now()) then
            raise exception 'Only approved published upcoming events can be highlighted'; end if;
          insert into public.community_event_highlights(community_id,event_id,added_by) values(p_community_id,p_event_id,auth.uid())
            on conflict(community_id,event_id) do nothing;
        else delete from public.community_event_highlights where community_id=p_community_id and event_id=p_event_id;
        end if;
      end;
      $highlight_body$;
    $highlight_rpc$;
    execute 'revoke all on function public.set_community_event_highlight(uuid,uuid,boolean) from public, anon';
    execute 'grant execute on function public.set_community_event_highlight(uuid,uuid,boolean) to authenticated';
  end if;

  if pg_catalog.to_regclass('public.notifications') is not null
    and pg_catalog.to_regprocedure('public.enqueue_user_notification(uuid,text,text,text,text,text,uuid,text,jsonb)') is not null then
    execute $reminder_rpc$
      create or replace function public.enqueue_due_event_reminders()
      returns integer language plpgsql security definer set search_path = '' as $reminder_body$
      declare r record; v_count integer:=0; v_slot text;
      begin
        if auth.role() is distinct from 'service_role' then raise exception 'Trusted reminder worker required'; end if;
        for r in select distinct t.holder_user_id as user_id,e.id as event_id,e.title,e.start_date
          from public.tickets t join public.bookings b on b.id=t.booking_id join public.events e on e.id=t.event_id
          where t.status='issued' and t.holder_user_id is not null and b.status='confirmed' and b.payment_status in ('not_required','verified')
            and e.status='published' and (e.review_status is null or e.review_status='approved') and e.start_date>now()
            and ((e.start_date>now()+interval '23 hours' and e.start_date<=now()+interval '24 hours')
              or (e.start_date>now()+interval '1 hour' and e.start_date<=now()+interval '2 hours'))
        loop
          v_slot:=case when r.start_date<=now()+interval '2 hours' then '2h' else '24h' end;
          if public.enqueue_user_notification(r.user_id,'reminders','event_reminder_'||v_slot,
            case when v_slot='2h' then 'Your event is coming up' else 'Your event is tomorrow' end,
            left(r.title,700)||' starts at '||to_char(r.start_date at time zone 'UTC','YYYY-MM-DD HH24:MI')||' UTC.',
            'event',r.event_id,'event-reminder:'||r.event_id::text||':'||r.user_id::text||':'||v_slot||':'||r.start_date::text,
            jsonb_build_object('event_start_at',r.start_date)) is not null then v_count:=v_count+1; end if;
        end loop;
        return v_count;
      end;
      $reminder_body$;
    $reminder_rpc$;
    execute 'revoke all on function public.enqueue_due_event_reminders() from public, anon, authenticated';
    execute 'grant execute on function public.enqueue_due_event_reminders() to service_role';
  end if;
end
$optional_functions$;

create or replace function public.guard_event_review_fields()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if pg_catalog.current_setting('nodara.event_review_rpc',true) is not distinct from 'on' then return new; end if;
  if tg_op='INSERT' then
    if new.organizer_id is distinct from auth.uid() then raise exception 'event organizer must match authenticated user' using errcode='42501'; end if;
    if new.status='published' then new.status:='draft'; end if;
    new.review_status:=null; new.submitted_at:=null; new.reviewed_at:=null; new.reviewed_by:=null; new.decline_reason:=null;
    return new;
  end if;
  if new.organizer_id is distinct from old.organizer_id
    or new.review_status is distinct from old.review_status
    or new.submitted_at is distinct from old.submitted_at
    or new.reviewed_at is distinct from old.reviewed_at
    or new.reviewed_by is distinct from old.reviewed_by
    or new.decline_reason is distinct from old.decline_reason then
    raise exception 'review fields are managed by NODARA review workflow' using errcode='42501';
  end if;
  if new.status='published' and old.status<>'published' then raise exception 'submit for administrator review before publishing' using errcode='42501'; end if;
  if old.review_status='pending_review' and (
    new.title is distinct from old.title or new.short_description is distinct from old.short_description or
    new.description is distinct from old.description or new.category is distinct from old.category or
    new.cover_image is distinct from old.cover_image or new.location is distinct from old.location or
    new.address is distinct from old.address or new.venue is distinct from old.venue or new.country is distinct from old.country or
    new.start_date is distinct from old.start_date or new.end_date is distinct from old.end_date or
    new.price is distinct from old.price or new.currency is distinct from old.currency or new.capacity is distinct from old.capacity or
    new.source_url is distinct from old.source_url or new.registration_url is distinct from old.registration_url
  ) then raise exception 'pending submissions cannot be edited; wait for a decision' using errcode='42501'; end if;
  -- Legacy public events remain visible for compatibility, but their content
  -- must also go through review before an organiser can alter the live version.
  if (old.review_status='approved' or old.review_status is null) and old.status='published' then
    if new.status not in ('published','cancelled') then raise exception 'approved events require administrator unpublishing' using errcode='42501'; end if;
    if new.status='published' and (
      new.title is distinct from old.title or new.short_description is distinct from old.short_description or
      new.description is distinct from old.description or new.category is distinct from old.category or
      new.cover_image is distinct from old.cover_image or new.location is distinct from old.location or
      new.address is distinct from old.address or new.venue is distinct from old.venue or new.country is distinct from old.country or
      new.start_date is distinct from old.start_date or new.end_date is distinct from old.end_date or
      new.price is distinct from old.price or new.currency is distinct from old.currency or new.capacity is distinct from old.capacity or
      new.source_url is distinct from old.source_url or new.registration_url is distinct from old.registration_url
    ) then raise exception 'save approved event changes as a revision for administrator review' using errcode='42501'; end if;
  end if;
  return new;
end;
$$;
revoke all on function public.guard_event_review_fields() from public, anon, authenticated;

-- Organisers cannot update a published base record directly. Approved changes
-- are staged in event_revisions and become public only inside review_event_revision.
create or replace function public.submit_event_for_review(p_event_id uuid, p_resubmission boolean default false)
returns public.events language plpgsql security definer set search_path = ''
as $$
declare v_event public.events%rowtype; v_previous_status text;
begin
  if auth.uid() is null then raise exception 'authentication required' using errcode='42501'; end if;
  if p_resubmission is null then raise exception 'resubmission flag is required' using errcode='22023'; end if;
  select * into v_event from public.events where id=p_event_id for update;
  if not found or v_event.organizer_id<>auth.uid() then raise exception 'event not found or not owned by caller' using errcode='42501'; end if;
  if v_event.status in ('cancelled','completed') then raise exception 'event cannot be submitted' using errcode='22023'; end if;
  if v_event.review_status='pending_review' then raise exception 'event is already awaiting review' using errcode='23505'; end if;
  if v_event.review_status='approved' then raise exception 'approved event changes must be saved as a revision' using errcode='22023'; end if;
  if v_event.review_status='declined' and not p_resubmission then raise exception 'declined events must be resubmitted for review' using errcode='22023'; end if;
  v_previous_status:=v_event.review_status;
  perform pg_catalog.set_config('nodara.event_review_rpc','on',true);
  update public.events set status='draft',review_status='pending_review',submitted_at=now(),reviewed_at=null,reviewed_by=null,decline_reason=null where id=p_event_id returning * into v_event;
  perform pg_catalog.set_config('nodara.event_review_rpc','off',true);
  insert into public.event_review_history(event_id,organizer_id,admin_id,previous_status,new_status,action)
    values(v_event.id,v_event.organizer_id,null,case when p_resubmission then v_previous_status else null end,'pending_review',case when p_resubmission then 'resubmitted' else 'submitted' end);
  return v_event;
end;
$$;

-- Review-history rows are append-only for application roles; these triggers
-- protect against accidental privileged-client changes as well as table grants.
create or replace function public.prevent_event_review_history_mutation()
returns trigger language plpgsql set search_path = '' as $$
begin raise exception 'event review history is immutable'; end;
$$;
create trigger event_review_history_immutable before update or delete on public.event_review_history
  for each row execute function public.prevent_event_review_history_mutation();
revoke all on function public.prevent_event_review_history_mutation() from public, anon, authenticated;

