-- Reconcile a missing effect from the already-recorded 202611270014 migration.
-- This is intentionally additive and preserves all existing event rows.
alter table public.events
  add column if not exists source_url text,
  add column if not exists registration_url text;

do $repair$
begin
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conname='events_source_url_https_check'
      and conrelid='public.events'::regclass
  ) then
    alter table public.events add constraint events_source_url_https_check
      check (source_url is null or (source_url ~ '^https://[^[:space:]]+$' and length(source_url)<=2048));
  end if;
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conname='events_registration_url_https_check'
      and conrelid='public.events'::regclass
  ) then
    alter table public.events add constraint events_registration_url_https_check
      check (registration_url is null or (registration_url ~ '^https://[^[:space:]]+$' and length(registration_url)<=2048));
  end if;
end
$repair$;
