-- Enable Supabase Cron and schedule exact-once cleanup for expired unpaid
-- reservations. This only manages the named cron job; it does not mutate
-- bookings or ticket inventory during migration.

do $$
begin
  if to_regprocedure('public.expire_expired_payment_reservations(integer)') is null then
    raise exception 'Cannot schedule reservation expiry: the trusted expiry function is missing';
  end if;
end;
$$;

create extension if not exists pg_cron with schema pg_catalog;

grant usage on schema cron to postgres;
grant all privileges on all tables in schema cron to postgres;

do $$
declare
  v_existing record;
begin
  select jobid, schedule, command into v_existing
  from cron.job
  where jobname = 'nodara-expire-payment-reservations';

  if found then
    if v_existing.schedule <> '* * * * *'
      or v_existing.command <> 'select public.expire_expired_payment_reservations(500);' then
      raise exception 'The NODARA reservation-expiry job exists with unexpected settings; review it before changing it';
    end if;
  else
    perform cron.schedule(
      'nodara-expire-payment-reservations',
      '* * * * *',
      'select public.expire_expired_payment_reservations(500);'
    );
  end if;
end;
$$;
