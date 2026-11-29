-- Reinstall the public trending RPC after production drift left the migration
-- ledger ahead of its actual schema. Keep this definition aligned with the
-- approval-aware implementation from 202611280002.
create or replace function public.get_trending_event_ranks(p_period text default 'week')
returns table(event_id uuid, trending_rank integer)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_period is null or p_period not in ('week', 'month', 'all_time') then
    raise exception 'Unsupported trending period';
  end if;

  return query
  with settings as (
    select pg_catalog.now() as now_at,
      case p_period
        when 'week' then pg_catalog.now() - interval '7 days'
        when 'month' then pg_catalog.now() - interval '30 days'
        else null::timestamptz
      end as window_start
  ), activity as (
    select s.event_id, s.user_id as actor_id, 'save'::text as signal_type, s.created_at as happened_at
    from public.saved_events s cross join settings x
    where p_period <> 'all_time' and s.created_at >= x.window_start
    union all
    select b.event_id, b.user_id, 'booking'::text, b.created_at
    from public.bookings b cross join settings x
    where b.status = 'confirmed' and (p_period = 'all_time' or b.created_at >= x.window_start)
    union all
    select t.event_id, t.holder_user_id, 'checkin'::text, t.checked_in_at
    from public.tickets t cross join settings x
    where t.status = 'checked_in' and t.checked_in_at is not null and t.holder_user_id is not null
      and (p_period = 'all_time' or t.checked_in_at >= x.window_start)
  ), deduplicated as (
    select a.event_id, a.actor_id, a.signal_type, pg_catalog.max(a.happened_at) as happened_at
    from activity a
    where a.actor_id is not null
    group by a.event_id, a.actor_id, a.signal_type
  ), scored as (
    select d.event_id,
      pg_catalog.sum(
        case d.signal_type when 'save' then 1.0 when 'booking' then 3.0 else 4.0 end
        * case when p_period = 'all_time' then 1.0 else
            least(1.0, greatest(0.1,
              1.0 - extract(epoch from (x.now_at - d.happened_at))
                / extract(epoch from (x.now_at - x.window_start))))
          end
      ) as score
    from deduplicated d cross join settings x
    group by d.event_id
  ), ranked as (
    select e.id as event_id,
      pg_catalog.row_number() over (
        order by s.score desc, e.start_date asc, e.created_at desc
      )::integer as position
    from scored s join public.events e on e.id = s.event_id
    where e.status = 'published'
      and (e.review_status is null or e.review_status = 'approved')
      and e.start_date > pg_catalog.now()
  )
  select r.event_id, r.position from ranked r where r.position <= 24;
end;
$$;

revoke all on function public.get_trending_event_ranks(text) from public, anon, authenticated;
grant execute on function public.get_trending_event_ranks(text) to anon, authenticated, service_role;
