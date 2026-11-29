-- Production drift repair for Paystack/payment infrastructure.
-- Restores the exact intended payment migrations in dependency order, without
-- replaying the migration ledger or touching existing booking/ticket rows.
-- Apply as one transaction in a staging clone first. Preflight intentionally
-- aborts if any target object already exists or required dependencies differ.
do $$
begin
  if to_regclass('public.payments') is not null
    or to_regclass('public.payment_webhook_events') is not null
    or to_regclass('public.payment_refunds') is not null
    or to_regclass('public.payment_refund_items') is not null
    or to_regclass('public.booking_reservation_expiry_runs') is not null
    or to_regclass('public.booking_reservation_expiry_items') is not null then
    raise exception 'Payment repair preflight failed: at least one target table already exists';
  end if;
  if to_regprocedure('public.payments_updated_at()') is not null
    or to_regprocedure('public.finalize_verified_payment(uuid,text,text,bigint,text,bigint,bigint,timestamp with time zone,jsonb)') is not null
    or to_regprocedure('public.expire_expired_payment_reservations(integer)') is not null
    or to_regprocedure('public.get_event_attendee_refunds(uuid)') is not null
    or to_regprocedure('public.guard_ticket_refund_reservation()') is not null
    or to_regprocedure('public.request_paystack_refund(uuid,uuid,uuid,uuid[])') is not null
    or to_regprocedure('public.record_paystack_refund_initiation(uuid,text,text,text,bigint,text,text)') is not null
    or to_regprocedure('public.fail_unsubmitted_paystack_refund(uuid,text)') is not null
    or to_regprocedure('public.finalize_verified_paystack_refund(uuid,text,text,text,bigint,text,text,timestamp with time zone)') is not null
    or to_regprocedure('public.create_pending_paystack_payment(uuid,uuid,text,bigint,text)') is not null
    or to_regprocedure('public.save_paystack_initialization(uuid,text)') is not null then
    raise exception 'Payment repair preflight failed: at least one target function already exists';
  end if;
  if to_regclass('public.bookings') is null
    or to_regclass('public.booking_items') is null
    or to_regclass('public.ticket_types') is null
    or to_regclass('public.tickets') is null
    or to_regprocedure('public.prepare_booking()') is null then
    raise exception 'Payment repair preflight failed: required booking/ticket dependencies are missing';
  end if;
  if exists (
    select 1
    from (values
      ('bookings','id'),('bookings','event_id'),('bookings','user_id'),
      ('bookings','quantity'),('bookings','total_amount'),('bookings','currency'),
      ('bookings','status'),('bookings','payment_status'),('bookings','expires_at'),
      ('bookings','booking_reference'),('bookings','payment_provider'),('bookings','payment_reference'),
      ('booking_items','id'),('booking_items','booking_id'),('booking_items','ticket_type_id'),
      ('booking_items','quantity'),('booking_items','unit_price'),('booking_items','currency'),
      ('ticket_types','id'),('ticket_types','event_id'),('ticket_types','quantity_reserved'),
      ('ticket_types','quantity_sold'),('tickets','id'),('tickets','booking_id'),
      ('tickets','booking_item_id'),('tickets','event_id'),('tickets','ticket_type_id'),
      ('tickets','user_id'),('tickets','status'),('events','id'),('events','organizer_id'),
      ('profiles','id'),('ticket_checkin_history','ticket_id'),('ticket_transfer_history','ticket_id')
    ) as required(table_name, column_name)
    left join pg_catalog.pg_class c
      on c.relnamespace = 'public'::pg_catalog.regnamespace
      and c.relname = required.table_name
    left join pg_catalog.pg_attribute a
      on a.attrelid = c.oid and a.attname = required.column_name
      and a.attnum > 0 and not a.attisdropped
    where a.attname is null
  ) then
    raise exception 'Payment repair preflight failed: a required booking/ticket column is missing';
  end if;
  if not exists (
    select 1 from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid=t.tgrelid
    join pg_catalog.pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public' and c.relname='bookings'
      and t.tgname='bookings_validate_update' and not t.tgisinternal
  ) then
    raise exception 'Payment repair preflight failed: bookings_validate_update trigger is missing';
  end if;
  if exists (
    select 1 from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid=t.tgrelid
    join pg_catalog.pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public' and c.relname='tickets'
      and t.tgname='tickets_guard_refund_reservation' and not t.tgisinternal
  ) then
    raise exception 'Payment repair preflight failed: refund guard trigger name is already in use';
  end if;
end;
$$;



-- Source: 202611240002_payments_foundation.sql
-- Additive Paystack payment records and trusted paid-booking finalization.
-- Payment provider verification is performed by a trusted server-side function;
-- this migration does not implement checkout, webhooks, or refunds.

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references public.bookings(id) on delete restrict,
  provider text not null default 'paystack' check (provider = 'paystack'),
  internal_reference text not null unique check (char_length(internal_reference) between 1 and 128),
  provider_reference text check (provider_reference is null or char_length(provider_reference) between 1 and 128),
  provider_transaction_id text check (provider_transaction_id is null or char_length(provider_transaction_id) between 1 and 128),
  amount_minor bigint not null check (amount_minor > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  status text not null default 'pending'
    check (status in ('pending', 'successful', 'failed', 'expired', 'refunded', 'partially_refunded')),
  initialization_status text not null default 'pending'
    check (initialization_status in ('pending', 'initialized', 'failed', 'unknown')),
  checkout_url text,
  initialization_error_code text
    check (initialization_error_code is null or initialization_error_code ~ '^[A-Z0-9_]{1,64}$'),
  provider_fee_minor bigint check (provider_fee_minor is null or provider_fee_minor >= 0),
  net_amount_minor bigint check (net_amount_minor is null or net_amount_minor >= 0),
  verified_at timestamptz,
  fulfillment_status text not null default 'pending'
    check (fulfillment_status in ('pending', 'fulfilled', 'manual_review')),
  safe_metadata jsonb not null default '{}'::jsonb
    check (jsonb_typeof(safe_metadata) = 'object' and octet_length(safe_metadata::text) <= 8192),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint payments_fee_not_over_amount check (provider_fee_minor is null or provider_fee_minor <= amount_minor),
  constraint payments_net_matches_fee check (
    net_amount_minor is null or provider_fee_minor is null or net_amount_minor = amount_minor - provider_fee_minor
  ),
  constraint payments_verified_fields check (
    (status not in ('successful', 'partially_refunded', 'refunded') or
      (provider_reference is not null and provider_transaction_id is not null and verified_at is not null))
  ),
  constraint payments_fulfilled_only_after_success check (
    fulfillment_status = 'pending' or status in ('successful', 'partially_refunded', 'refunded')
  ),
  constraint payments_initialization_url_consistency check (
    (initialization_status = 'initialized') = (checkout_url is not null)
  )
);
create unique index payments_provider_reference_unique
  on public.payments(provider, provider_reference) where provider_reference is not null;
create unique index payments_provider_transaction_unique
  on public.payments(provider, provider_transaction_id) where provider_transaction_id is not null;
create index payments_booking_created_idx on public.payments(booking_id, created_at desc);
create index payments_status_created_idx on public.payments(status, created_at desc);
create unique index payments_one_pending_attempt_per_booking
  on public.payments(booking_id) where status = 'pending';

create table public.payment_webhook_events (
  id uuid primary key default gen_random_uuid(),
  provider text not null default 'paystack' check (provider = 'paystack'),
  provider_event_id text not null check (char_length(provider_event_id) between 1 and 255),
  event_type text not null check (char_length(event_type) between 1 and 128),
  processing_status text not null default 'received'
    check (processing_status in ('received', 'processing', 'processed', 'failed', 'ignored')),
  payment_id uuid references public.payments(id) on delete set null,
  received_at timestamptz not null default now(),
  processing_started_at timestamptz,
  processed_at timestamptz,
  safe_error_code text check (safe_error_code is null or safe_error_code ~ '^[A-Z0-9_]{1,64}$'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint payment_webhook_events_unique_provider_event unique(provider, provider_event_id),
  constraint payment_webhook_events_processed_timestamp check (
    (processing_status = 'processed') = (processed_at is not null)
  )
);
create index payment_webhook_events_status_received_idx
  on public.payment_webhook_events(processing_status, received_at);
create index payment_webhook_events_payment_idx on public.payment_webhook_events(payment_id);

create table public.payment_refunds (
  id uuid primary key default gen_random_uuid(),
  payment_id uuid not null references public.payments(id) on delete restrict,
  provider_refund_reference text check (
    provider_refund_reference is null or char_length(provider_refund_reference) between 1 and 128
  ),
  amount_minor bigint not null check (amount_minor > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  status text not null default 'pending'
    check (status in ('pending', 'processing', 'succeeded', 'failed', 'cancelled')),
  created_at timestamptz not null default now(),
  completed_at timestamptz,
  constraint payment_refunds_completion_timestamp check (
    (status in ('succeeded', 'failed', 'cancelled')) = (completed_at is not null)
  )
);
create unique index payment_refunds_provider_reference_unique
  on public.payment_refunds(provider_refund_reference) where provider_refund_reference is not null;
create index payment_refunds_payment_created_idx on public.payment_refunds(payment_id, created_at desc);

alter table public.payments enable row level security;
alter table public.payment_webhook_events enable row level security;
alter table public.payment_refunds enable row level security;

-- No browser role reads or writes trusted payment evidence. The server-side
-- service role bypasses RLS and receives only the table access needed by its APIs.
revoke all privileges on table public.payments, public.payment_webhook_events, public.payment_refunds
  from public, anon, authenticated;
grant all privileges on table public.payments, public.payment_webhook_events, public.payment_refunds
  to service_role;

create function public.payments_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;
create trigger payments_set_updated_at before update on public.payments
  for each row execute function public.payments_updated_at();
create trigger payment_webhook_events_set_updated_at before update on public.payment_webhook_events
  for each row execute function public.payments_updated_at();
revoke all on function public.payments_updated_at() from public, anon, authenticated;
grant execute on function public.payments_updated_at() to service_role;

-- The existing booking trigger intentionally rejects client status/payment edits.
-- This narrow branch permits only the trusted payment finalizer to transition a
-- payment_pending booking to confirmed/verified or record a late verified payment
-- on an already expired booking. Every other protected field remains immutable.
create or replace function public.prepare_booking()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if current_setting('nodara.payment_finalization', true) = 'on'
    and auth.role() = 'service_role' then
    if new.id is distinct from old.id
      or new.event_id is distinct from old.event_id
      or new.user_id is distinct from old.user_id
      or new.quantity is distinct from old.quantity
      or new.total_amount is distinct from old.total_amount
      or new.currency is distinct from old.currency
      or new.booking_reference is distinct from old.booking_reference
      or new.created_at is distinct from old.created_at
      or new.expires_at is distinct from old.expires_at
      or new.payment_provider is distinct from old.payment_provider
      or new.payment_reference is distinct from old.payment_reference
      or new.solana_network is distinct from old.solana_network
      or new.solana_transaction_signature is distinct from old.solana_transaction_signature
      or new.payment_status is distinct from 'verified'
      or not ((old.status = 'payment_pending' and new.status = 'confirmed'
          and old.payment_status = 'pending')
        or (old.status = 'expired' and new.status = 'expired'
          and old.payment_status = 'pending')) then
      raise exception 'Booking fields are protected';
    end if;
    return new;
  end if;

  if new.id is distinct from old.id
    or new.event_id is distinct from old.event_id
    or new.user_id is distinct from old.user_id
    or new.quantity is distinct from old.quantity
    or new.total_amount is distinct from old.total_amount
    or new.currency is distinct from old.currency
    or new.booking_reference is distinct from old.booking_reference
    or new.created_at is distinct from old.created_at
    or new.payment_status is distinct from old.payment_status
    or new.expires_at is distinct from old.expires_at
    or new.payment_provider is distinct from old.payment_provider
    or new.payment_reference is distinct from old.payment_reference
    or new.solana_network is distinct from old.solana_network
    or new.solana_transaction_signature is distinct from old.solana_transaction_signature
    or not ((old.status in ('pending', 'payment_pending') and new.status = 'cancelled')
      or (old.status = 'payment_pending' and new.status = 'expired')) then
    raise exception 'Booking fields are protected';
  end if;
  return new;
end;
$$;
revoke all on function public.prepare_booking() from public, anon, authenticated;

-- Call only after the Paystack transaction has been independently verified by
-- trusted server code. This function never accepts a frontend success claim.
create function public.finalize_verified_payment(
  p_payment_id uuid,
  p_provider_reference text,
  p_provider_transaction_id text,
  p_amount_minor bigint,
  p_currency text,
  p_provider_fee_minor bigint default null,
  p_net_amount_minor bigint default null,
  p_verified_at timestamptz default now(),
  p_safe_metadata jsonb default '{}'::jsonb
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.payments%rowtype;
  v_booking public.bookings%rowtype;
  v_item record;
  v_item_count integer;
  v_ticket_count integer;
  v_quantity bigint;
  v_item_total numeric;
  v_item_currency_count integer;
  v_item_currency text;
  v_expected_minor bigint;
  v_late boolean := false;
  v_inventory_consistent boolean := true;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Trusted payment verifier required';
  end if;
  if p_payment_id is null or p_provider_reference is null
    or char_length(p_provider_reference) not between 1 and 128
    or p_provider_transaction_id is null
    or char_length(p_provider_transaction_id) not between 1 and 128
    or p_amount_minor is null or p_amount_minor <= 0
    or p_currency is null or p_currency !~ '^[A-Z]{3}$'
    or p_verified_at is null or p_verified_at > now() + interval '5 minutes'
    or (p_provider_fee_minor is not null and p_provider_fee_minor < 0)
    or (p_net_amount_minor is not null and p_net_amount_minor < 0)
    or (p_provider_fee_minor is not null and p_provider_fee_minor > p_amount_minor)
    or (p_net_amount_minor is not null and p_provider_fee_minor is not null
      and p_net_amount_minor <> p_amount_minor - p_provider_fee_minor)
    or p_safe_metadata is null or jsonb_typeof(p_safe_metadata) <> 'object'
    or octet_length(p_safe_metadata::text) > 8192 then
    raise exception 'Verified payment evidence is invalid';
  end if;

  select * into v_payment from public.payments where id = p_payment_id for update;
  if not found then raise exception 'Payment was not found'; end if;
  select * into v_booking from public.bookings where id = v_payment.booking_id for update;
  if not found then raise exception 'Payment booking was not found'; end if;

  if v_payment.provider <> 'paystack' then raise exception 'Unsupported payment provider'; end if;
  if v_payment.provider_reference is distinct from p_provider_reference then
    raise exception 'Verified payment reference does not match the payment';
  end if;
  if v_payment.status = 'successful' then
    if v_payment.provider_reference = p_provider_reference
      and v_payment.provider_transaction_id = p_provider_transaction_id
      and v_payment.amount_minor = p_amount_minor and v_payment.currency = p_currency then
      return jsonb_build_object(
        'result', case when v_payment.fulfillment_status = 'manual_review'
          then 'manual_review' else 'already_finalized' end,
        'idempotent', true, 'booking_id', v_booking.id, 'payment_id', v_payment.id
      );
    end if;
    raise exception 'Payment was already finalized with different provider evidence';
  end if;
  -- A later Paystack verify response may confirm a transaction whose earlier
  -- webhook was out of order and recorded as failed. Trusted success evidence
  -- may promote that attempt; all other terminal states remain ineligible.
  if v_payment.status not in ('pending', 'failed') then raise exception 'Payment is not pending'; end if;
  if v_payment.provider_transaction_id is not null then raise exception 'Payment already has a provider transaction'; end if;
  if v_payment.amount_minor <> p_amount_minor or v_payment.currency <> p_currency
    or v_booking.currency <> p_currency then
    raise exception 'Verified payment amount or currency does not match the booking';
  end if;
  if v_booking.total_amount * 100 <> trunc(v_booking.total_amount * 100) then
    raise exception 'Booking amount cannot be represented in minor units';
  end if;
  v_expected_minor := (v_booking.total_amount * 100)::bigint;
  if v_expected_minor <> v_payment.amount_minor then
    raise exception 'Payment amount does not match the booking total';
  end if;

  select count(*)::integer, coalesce(sum(bi.quantity), 0),
    coalesce(sum(bi.unit_price * bi.quantity), 0), count(distinct bi.currency), min(bi.currency)
  into v_item_count, v_quantity, v_item_total, v_item_currency_count, v_item_currency
  from public.booking_items bi where bi.booking_id = v_booking.id;
  if v_item_count = 0 or v_quantity <> v_booking.quantity
    or v_item_total <> v_booking.total_amount or v_item_currency_count <> 1
    or v_item_currency is distinct from v_booking.currency then
    raise exception 'Booking items do not match the reserved booking';
  end if;
  if exists (
    select 1 from public.booking_items bi
    join public.ticket_types tt on tt.id = bi.ticket_type_id
    where bi.booking_id = v_booking.id and tt.event_id <> v_booking.event_id
  ) then
    raise exception 'Booking item references an inconsistent ticket type';
  end if;

  -- Expire only this locked booking. The general expiry routine sweeps every
  -- booking for an event, which is broader than a payment finalization needs.
  if v_booking.status = 'payment_pending' and v_booking.expires_at is not null
    and v_booking.expires_at <= now() then
    for v_item in
      select bi.id as booking_item_id, bi.ticket_type_id, bi.quantity, tt.quantity_reserved
      from public.booking_items bi
      join public.ticket_types tt on tt.id = bi.ticket_type_id
      where bi.booking_id = v_booking.id
      order by tt.id
      for update of tt
    loop
      if v_item.quantity_reserved < v_item.quantity then
        v_inventory_consistent := false;
      end if;
    end loop;
    if v_inventory_consistent then
      perform set_config('nodara.ticket_inventory_write', 'on', true);
      for v_item in
        select bi.ticket_type_id, bi.quantity from public.booking_items bi
        where bi.booking_id = v_booking.id order by bi.ticket_type_id
      loop
        update public.ticket_types set quantity_reserved = quantity_reserved - v_item.quantity
          where id = v_item.ticket_type_id;
      end loop;
      perform set_config('nodara.ticket_inventory_write', 'off', true);
    end if;
    update public.bookings set status = 'expired' where id = v_booking.id;
    v_booking.status := 'expired';
  end if;

  if v_booking.status = 'expired'
    or (v_booking.status = 'confirmed' and v_booking.payment_status = 'verified') then
    v_late := true;
  elsif v_booking.status <> 'payment_pending' or v_booking.payment_status <> 'pending'
    or v_booking.expires_at is null or v_booking.expires_at <= now() then
    raise exception 'Booking is not eligible for payment finalization';
  end if;

  select count(*)::integer into v_ticket_count from public.tickets t where t.booking_id = v_booking.id;
  if v_ticket_count <> 0 then raise exception 'Tickets already exist for this paid booking'; end if;

  if not v_late then
    for v_item in
      select bi.id as booking_item_id, bi.ticket_type_id, bi.quantity,
        tt.quantity_reserved, tt.quantity_sold, tt.capacity
      from public.booking_items bi
      join public.ticket_types tt on tt.id = bi.ticket_type_id
      where bi.booking_id = v_booking.id
      order by tt.id
      for update of tt
    loop
      if v_item.quantity_reserved < v_item.quantity then
        raise exception 'Reserved ticket inventory is inconsistent';
      end if;
    end loop;

    perform set_config('nodara.ticket_inventory_write', 'on', true);
    for v_item in
      select bi.id as booking_item_id, bi.ticket_type_id, bi.quantity
      from public.booking_items bi
      where bi.booking_id = v_booking.id order by bi.ticket_type_id
    loop
      update public.ticket_types
      set quantity_reserved = quantity_reserved - v_item.quantity,
          quantity_sold = quantity_sold + v_item.quantity
      where id = v_item.ticket_type_id;
      if not found then raise exception 'Reserved ticket type was not found'; end if;

      insert into public.tickets(booking_id, booking_item_id, event_id, ticket_type_id, user_id)
      select v_booking.id, v_item.booking_item_id, v_booking.event_id,
        v_item.ticket_type_id, v_booking.user_id
      from generate_series(1, v_item.quantity);
    end loop;
    perform set_config('nodara.ticket_inventory_write', 'off', true);
  end if;

  update public.payments set
    status = 'successful', provider_transaction_id = p_provider_transaction_id,
    provider_fee_minor = p_provider_fee_minor, net_amount_minor = p_net_amount_minor,
    verified_at = p_verified_at, fulfillment_status = case when v_late then 'manual_review' else 'fulfilled' end,
    safe_metadata = p_safe_metadata, updated_at = now()
  where id = v_payment.id;

  perform set_config('nodara.payment_finalization', 'on', true);
  if v_late then
    update public.bookings set payment_status = 'verified'
      where id = v_booking.id and payment_status = 'pending';
  else
    update public.bookings set status = 'confirmed', payment_status = 'verified' where id = v_booking.id;
  end if;
  perform set_config('nodara.payment_finalization', 'off', true);

  return jsonb_build_object(
    'result', case when v_late then 'manual_review' else 'finalized' end,
    'idempotent', false, 'booking_id', v_booking.id, 'payment_id', v_payment.id,
    'ticket_count', case when v_late then 0 else v_quantity end
  );
end;
$$;

revoke all on function public.finalize_verified_payment(uuid, text, text, bigint, text, bigint, bigint, timestamptz, jsonb)
  from public, anon, authenticated;
grant execute on function public.finalize_verified_payment(uuid, text, text, bigint, text, bigint, bigint, timestamptz, jsonb)
  to service_role;

comment on table public.payments is
  'Trusted Paystack transaction records. checkout_url is service-only and returned only to the owning booking user. safe_metadata must contain curated non-secret metadata only; never store webhook bodies or credentials.';
comment on table public.payment_webhook_events is
  'Webhook idempotency and processing ledger. Raw webhook bodies and secrets are intentionally not stored.';
comment on table public.payment_refunds is
  'Trusted refund lifecycle records; provider refund calls are implemented in a later milestone.';
comment on function public.finalize_verified_payment(uuid, text, text, bigint, text, bigint, bigint, timestamptz, jsonb) is
  'Service-role-only finalization after independent Paystack verification. Late payments are recorded for manual review without issuing tickets or restoring inventory.';


-- Source: 202611270003_payment_reservation_expiry.sql
-- Automated cleanup for unpaid ticket reservations. This migration is additive:
-- it preserves the existing booking and payment finalization workflows.

create index if not exists bookings_payment_expiry_due_idx
  on public.bookings(expires_at, id)
  where status = 'payment_pending' and expires_at is not null;

create table public.booking_reservation_expiry_runs (
  id uuid primary key default gen_random_uuid(),
  started_at timestamptz not null default clock_timestamp(),
  finished_at timestamptz,
  processing_status text not null default 'running'
    check (processing_status in ('running', 'succeeded', 'partial')),
  examined_count integer not null default 0 check (examined_count >= 0),
  expired_booking_count integer not null default 0 check (expired_booking_count >= 0),
  released_ticket_count integer not null default 0 check (released_ticket_count >= 0),
  skipped_count integer not null default 0 check (skipped_count >= 0),
  error_count integer not null default 0 check (error_count >= 0),
  safe_error_code text check (safe_error_code is null or safe_error_code ~ '^[0-9A-Z]{5}$'),
  constraint booking_expiry_runs_finished_state check (
    (processing_status = 'running' and finished_at is null)
    or (processing_status <> 'running' and finished_at is not null)
  )
);

create index booking_reservation_expiry_runs_started_idx
  on public.booking_reservation_expiry_runs(started_at desc);

create table public.booking_reservation_expiry_items (
  id uuid primary key default gen_random_uuid(),
  run_id uuid not null references public.booking_reservation_expiry_runs(id) on delete cascade,
  booking_id uuid references public.bookings(id) on delete set null,
  outcome text not null check (outcome in (
    'expired', 'skipped_payment_lock', 'skipped_successful_payment',
    'skipped_booking_changed', 'inventory_inconsistent', 'processing_error'
  )),
  released_ticket_count integer not null default 0 check (released_ticket_count >= 0),
  safe_error_code text check (safe_error_code is null or safe_error_code ~ '^[0-9A-Z]{5}$'),
  processed_at timestamptz not null default clock_timestamp(),
  unique (run_id, booking_id)
);

create index booking_reservation_expiry_items_booking_idx
  on public.booking_reservation_expiry_items(booking_id, processed_at desc);

alter table public.booking_reservation_expiry_runs enable row level security;
alter table public.booking_reservation_expiry_items enable row level security;
revoke all privileges on table public.booking_reservation_expiry_runs,
  public.booking_reservation_expiry_items from public, anon, authenticated;
grant select on table public.booking_reservation_expiry_runs,
  public.booking_reservation_expiry_items to service_role;

create or replace function public.expire_expired_payment_reservations(p_batch_size integer default 500)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_run_id uuid;
  v_now timestamptz := clock_timestamp();
  v_candidate record;
  v_payment record;
  v_booking public.bookings%rowtype;
  v_item record;
  v_total_payments integer;
  v_locked_payments integer;
  v_successful_payment boolean;
  v_type_count integer;
  v_locked_type_count integer;
  v_item_quantity integer;
  v_inventory_consistent boolean;
  v_released integer;
  v_examined integer := 0;
  v_expired integer := 0;
  v_released_total integer := 0;
  v_skipped integer := 0;
  v_errors integer := 0;
  v_sqlstate text;
begin
  -- PostgREST callers must have a signed service_role JWT. Cron and the SQL
  -- migration owner run without an auth JWT and are separately constrained by
  -- EXECUTE grants to postgres/supabase_admin.
  if auth.role() is distinct from 'service_role'
    and session_user not in ('postgres', 'supabase_admin') then
    raise exception 'Trusted reservation expiry runner required';
  end if;
  if p_batch_size is null or p_batch_size < 1 or p_batch_size > 2000 then
    raise exception 'Expiry batch size must be between 1 and 2000';
  end if;

  insert into public.booking_reservation_expiry_runs default values returning id into v_run_id;

  for v_candidate in
    select b.id
    from public.bookings b
    where b.status = 'payment_pending' and b.expires_at is not null and b.expires_at <= v_now
    order by b.expires_at, b.id
    limit p_batch_size
  loop
    v_examined := v_examined + 1;
    v_total_payments := 0;
    v_locked_payments := 0;
    v_successful_payment := false;
    begin
      -- Match finalize_verified_payment's lock order: payment rows first,
      -- booking second, then ticket types in stable ID order.
      select count(*)::integer into v_total_payments
      from public.payments p where p.booking_id = v_candidate.id;
      for v_payment in
        select p.id, p.status from public.payments p
        where p.booking_id = v_candidate.id
        order by p.id
        for update skip locked
      loop
        v_locked_payments := v_locked_payments + 1;
        if v_payment.status = 'successful' then v_successful_payment := true; end if;
      end loop;

      if v_locked_payments <> v_total_payments then
        insert into public.booking_reservation_expiry_items(run_id, booking_id, outcome)
        values (v_run_id, v_candidate.id, 'skipped_payment_lock');
        v_skipped := v_skipped + 1;
        continue;
      end if;
      if v_successful_payment then
        insert into public.booking_reservation_expiry_items(run_id, booking_id, outcome)
        values (v_run_id, v_candidate.id, 'skipped_successful_payment');
        v_skipped := v_skipped + 1;
        continue;
      end if;

      select b.* into v_booking from public.bookings b
      where b.id = v_candidate.id and b.status = 'payment_pending'
        and b.expires_at is not null and b.expires_at <= v_now
      for update skip locked;
      if not found then
        insert into public.booking_reservation_expiry_items(run_id, booking_id, outcome)
        values (v_run_id, v_candidate.id, 'skipped_booking_changed');
        v_skipped := v_skipped + 1;
        continue;
      end if;

      select count(distinct bi.ticket_type_id)::integer into v_type_count
      from public.booking_items bi where bi.booking_id = v_booking.id;
      select coalesce(sum(bi.quantity), 0)::integer into v_item_quantity
      from public.booking_items bi where bi.booking_id = v_booking.id;
      v_locked_type_count := 0;
      v_inventory_consistent := true;
      for v_item in
        select tt.id, tt.quantity_reserved, reserved.quantity
        from public.ticket_types tt
        join (
          select bi.ticket_type_id, sum(bi.quantity)::integer as quantity
          from public.booking_items bi where bi.booking_id = v_booking.id
          group by bi.ticket_type_id
        ) reserved on reserved.ticket_type_id = tt.id
        order by tt.id
        for update of tt
      loop
        v_locked_type_count := v_locked_type_count + 1;
        if v_item.quantity_reserved < v_item.quantity then
          v_inventory_consistent := false;
        end if;
      end loop;
      if v_type_count = 0 or v_locked_type_count <> v_type_count
        or v_item_quantity <> v_booking.quantity or not v_inventory_consistent then
        insert into public.booking_reservation_expiry_items(run_id, booking_id, outcome, safe_error_code)
        values (v_run_id, v_candidate.id, 'inventory_inconsistent', '23514');
        v_errors := v_errors + 1;
        continue;
      end if;

      v_released := v_item_quantity;
      perform set_config('nodara.ticket_inventory_write', 'on', true);
      for v_item in
        select bi.ticket_type_id, sum(bi.quantity)::integer as quantity
        from public.booking_items bi where bi.booking_id = v_booking.id
        group by bi.ticket_type_id order by bi.ticket_type_id
      loop
        update public.ticket_types tt
        set quantity_reserved = tt.quantity_reserved - v_item.quantity
        where tt.id = v_item.ticket_type_id;
      end loop;
      perform set_config('nodara.ticket_inventory_write', 'off', true);

      update public.bookings b set status = 'expired' where b.id = v_booking.id;
      insert into public.booking_reservation_expiry_items(run_id, booking_id, outcome, released_ticket_count)
      values (v_run_id, v_booking.id, 'expired', v_released);
      v_expired := v_expired + 1;
      v_released_total := v_released_total + v_released;
    exception when others then
      get stacked diagnostics v_sqlstate = returned_sqlstate;
      insert into public.booking_reservation_expiry_items(run_id, booking_id, outcome, safe_error_code)
      values (v_run_id, v_candidate.id, 'processing_error', v_sqlstate);
      v_errors := v_errors + 1;
    end;
  end loop;

  update public.booking_reservation_expiry_runs r set
    finished_at = clock_timestamp(),
    processing_status = case when v_errors = 0 then 'succeeded' else 'partial' end,
    examined_count = v_examined,
    expired_booking_count = v_expired,
    released_ticket_count = v_released_total,
    skipped_count = v_skipped,
    error_count = v_errors,
    safe_error_code = case when v_errors > 0 then 'PARTI' else null end
  where r.id = v_run_id;

  return jsonb_build_object(
    'run_id', v_run_id,
    'examined_count', v_examined,
    'expired_booking_count', v_expired,
    'released_ticket_count', v_released_total,
    'skipped_count', v_skipped,
    'error_count', v_errors
  );
end;
$$;

revoke all on function public.expire_expired_payment_reservations(integer)
  from public, anon, authenticated;
grant execute on function public.expire_expired_payment_reservations(integer)
  to service_role, postgres, supabase_admin;

comment on function public.expire_expired_payment_reservations(integer) is
  'Service-role/Cron-only batch expiry for payment_pending reservations. Uses payment→booking→ticket-type locks and exact-once inventory release; late payment verification remains the finalizer manual-review path.';

-- Supabase Cron is optional and enabled per project. When pg_cron is already
-- enabled, install/update one named one-minute job. Otherwise the function is
-- ready and the operator can enable Cron and create the job after migration.
do $$
begin
  if pg_catalog.to_regnamespace('cron') is null
    or pg_catalog.to_regprocedure('cron.schedule(text,text,text)') is null then
    raise notice 'pg_cron is not enabled; schedule nodara-expire-payment-reservations after enabling Supabase Cron.';
  else
    execute 'select cron.schedule($1, $2, $3)'
      using 'nodara-expire-payment-reservations', '* * * * *',
        'select public.expire_expired_payment_reservations(500);';
  end if;
end;
$$;


-- Source: 202611270004_paystack_refunds.sql
-- Paystack refund lifecycle. Refunds are scoped to specific, still-usable tickets
-- so a partial refund never cancels unrelated tickets in the booking.

alter table public.payment_refunds
  add column refund_reference text,
  add column provider_refund_id text,
  add column requested_by uuid references public.profiles(id) on delete set null,
  add column request_key uuid,
  add column safe_error_code text,
  add column updated_at timestamptz not null default now();

update public.payment_refunds
set refund_reference = 'legacy_' || replace(id::text, '-', ''),
    request_key = id;

alter table public.payment_refunds
  alter column refund_reference set not null,
  alter column request_key set not null,
  add constraint payment_refunds_reference_format
    check (refund_reference ~ '^[A-Za-z0-9_-]{8,64}$'),
  add constraint payment_refunds_provider_id_format
    check (provider_refund_id is null or provider_refund_id ~ '^[A-Za-z0-9_-]{1,128}$'),
  add constraint payment_refunds_safe_error_code
    check (safe_error_code is null or safe_error_code ~ '^[A-Z0-9_]{1,64}$');

create unique index payment_refunds_internal_reference_unique
  on public.payment_refunds(refund_reference);
create unique index payment_refunds_request_key_unique
  on public.payment_refunds(request_key);
create unique index payment_refunds_provider_id_unique
  on public.payment_refunds(provider_refund_id) where provider_refund_id is not null;
create index payment_refunds_status_payment_idx
  on public.payment_refunds(payment_id, status, created_at);

create table public.payment_refund_items (
  id uuid primary key default gen_random_uuid(),
  refund_id uuid not null references public.payment_refunds(id) on delete restrict,
  ticket_id uuid not null references public.tickets(id) on delete restrict,
  amount_minor bigint not null check (amount_minor > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  created_at timestamptz not null default now(),
  unique (refund_id, ticket_id)
);
create index payment_refund_items_ticket_idx on public.payment_refund_items(ticket_id, created_at desc);
create index payment_refund_items_refund_idx on public.payment_refund_items(refund_id);

create function public.get_event_attendee_refunds(p_event_id uuid)
returns table(ticket_id uuid, amount_minor bigint, currency text, status text,
  requested_at timestamptz, completed_at timestamptz, safe_error_code text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not exists(
    select 1 from public.events e where e.id=p_event_id and e.organizer_id=auth.uid()
  ) then raise exception 'Event not found or access denied'; end if;
  return query
    select i.ticket_id, i.amount_minor, i.currency, r.status, r.created_at, r.completed_at, r.safe_error_code
    from public.payment_refund_items i
    join public.payment_refunds r on r.id=i.refund_id
    join public.tickets t on t.id=i.ticket_id
    where t.event_id=p_event_id
    order by r.created_at desc;
end;
$$;
revoke all on function public.get_event_attendee_refunds(uuid) from public, anon, authenticated;
grant execute on function public.get_event_attendee_refunds(uuid) to authenticated;

create function public.guard_ticket_refund_reservation()
returns trigger language plpgsql set search_path = '' as $$
begin
  if old.status = 'issued' and new.status = 'checked_in'
    and exists (
      select 1 from public.payment_refund_items i
      join public.payment_refunds r on r.id = i.refund_id
      where i.ticket_id = old.id and r.status in ('pending', 'processing')
    ) then
    raise exception 'Ticket is reserved for a pending refund';
  end if;
  return new;
end;
$$;
create trigger tickets_guard_refund_reservation before update of status on public.tickets
  for each row execute function public.guard_ticket_refund_reservation();
revoke all on function public.guard_ticket_refund_reservation() from public, anon, authenticated;

alter table public.payment_refund_items enable row level security;
revoke all privileges on table public.payment_refund_items from public, anon, authenticated;
grant all privileges on table public.payment_refund_items to service_role;
revoke all privileges on table public.payment_refunds from public, anon, authenticated;
grant all privileges on table public.payment_refunds to service_role;

-- The amount is computed from immutable booking item prices and the selected
-- ticket IDs. A payment row lock serializes overlapping requests and reserves
-- refundable balance before a provider call is made.
create function public.request_paystack_refund(
  p_payment_id uuid,
  p_requester_id uuid,
  p_request_key uuid,
  p_ticket_ids uuid[]
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_payment public.payments%rowtype;
  v_booking public.bookings%rowtype;
  v_event public.events%rowtype;
  v_refund public.payment_refunds%rowtype;
  v_amount bigint := 0;
  v_count integer := 0;
  v_ticket record;
  v_existing numeric;
  v_requester_is_owner boolean;
  v_requester_is_organizer boolean;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Trusted refund service required';
  end if;
  if p_payment_id is null or p_requester_id is null or p_request_key is null
    or p_ticket_ids is null or cardinality(p_ticket_ids) < 1 or cardinality(p_ticket_ids) > 20 then
    raise exception 'Refund request is invalid';
  end if;
  if cardinality(p_ticket_ids) <> (select count(distinct u.ticket_id)::integer from unnest(p_ticket_ids) as u(ticket_id)) then
    raise exception 'Refund ticket list contains duplicates';
  end if;

  select * into v_payment from public.payments where id = p_payment_id for update;
  if not found then raise exception 'Payment was not found'; end if;
  select * into v_booking from public.bookings where id = v_payment.booking_id for update;
  if not found then raise exception 'Booking was not found'; end if;

  select * into v_refund from public.payment_refunds where request_key = p_request_key;
  if found then
    if v_refund.payment_id <> v_payment.id or v_refund.requested_by is distinct from p_requester_id then
      raise exception 'Refund idempotency key is already in use';
    end if;
    if (select array_agg(i.ticket_id order by i.ticket_id) from public.payment_refund_items i where i.refund_id=v_refund.id)
      is distinct from (select array_agg(u.ticket_id order by u.ticket_id) from unnest(p_ticket_ids) as u(ticket_id)) then
      raise exception 'Refund idempotency key was reused for a different ticket selection';
    end if;
    return jsonb_build_object('refund_id', v_refund.id, 'refund_reference', v_refund.refund_reference,
      'amount_minor', v_refund.amount_minor, 'currency', v_refund.currency,
      'status', v_refund.status, 'idempotent', true);
  end if;

  if v_payment.provider <> 'paystack' or v_payment.status not in ('successful', 'partially_refunded')
    or v_payment.fulfillment_status <> 'fulfilled' or v_booking.status <> 'confirmed'
    or v_booking.payment_status <> 'verified' then
    raise exception 'Booking payment is not eligible for a refund';
  end if;

  select * into v_event from public.events where id = v_booking.event_id;
  v_requester_is_owner := v_booking.user_id = p_requester_id;
  v_requester_is_organizer := v_event.organizer_id = p_requester_id;
  if not v_requester_is_owner and not v_requester_is_organizer then
    raise exception 'Refund request access denied';
  end if;

  -- Lock in stable order after payment and booking, matching other financial RPCs.
  perform t.id from public.tickets t
    where t.id = any(p_ticket_ids) and t.booking_id = v_booking.id
    order by t.id for update;
  for v_ticket in
    select t.id, t.event_id, t.status, t.blockchain_status, t.holder_user_id, t.ticket_type_id,
      tt.event_id as ticket_event_id, bi.unit_price, bi.currency
    from public.tickets t
    join public.booking_items bi on bi.id = t.booking_item_id
    join public.ticket_types tt on tt.id = t.ticket_type_id
    where t.id = any(p_ticket_ids) and t.booking_id = v_booking.id
    order by t.id
  loop
    v_count := v_count + 1;
    if v_ticket.event_id <> v_booking.event_id or v_ticket.ticket_event_id <> v_booking.event_id then
      raise exception 'Ticket event does not match its booking';
    end if;
    if v_ticket.status <> 'issued' then raise exception 'Checked-in or cancelled tickets cannot be refunded'; end if;
    if v_ticket.blockchain_status <> 'off_chain' then
      raise exception 'On-chain tickets require verified organiser invalidation before refund';
    end if;
    if exists (select 1 from public.ticket_checkin_history h where h.ticket_id = v_ticket.id)
      or exists (select 1 from public.ticket_transfer_history h where h.ticket_id = v_ticket.id) then
      raise exception 'Checked-in or transferred tickets cannot be refunded';
    end if;
    if v_requester_is_owner and v_ticket.holder_user_id is distinct from p_requester_id then
      raise exception 'Only the current ticket holder may request this refund';
    end if;
    if v_ticket.currency <> v_payment.currency or v_ticket.unit_price * 100 <> trunc(v_ticket.unit_price * 100)
      or (v_ticket.currency = 'XOF' and v_ticket.unit_price <> trunc(v_ticket.unit_price)) then
      raise exception 'Ticket price or currency cannot be represented as a Paystack refund';
    end if;
    v_amount := v_amount + (v_ticket.unit_price * 100)::bigint;
  end loop;
  if v_count <> cardinality(p_ticket_ids) then raise exception 'One or more tickets are not in this booking'; end if;
  if v_amount <= 0 then raise exception 'Refund amount must be positive'; end if;

  if exists (
    select 1 from public.payment_refund_items i
    join public.payment_refunds r on r.id = i.refund_id
    where i.ticket_id = any(p_ticket_ids) and r.status in ('pending', 'processing', 'succeeded')
  ) then raise exception 'One or more tickets already have an active or completed refund'; end if;

  select coalesce(sum(amount_minor), 0) into v_existing from public.payment_refunds
    where payment_id = v_payment.id and status in ('pending', 'processing', 'succeeded');
  if v_existing + v_amount > v_payment.amount_minor then raise exception 'Refund exceeds remaining refundable balance'; end if;

  insert into public.payment_refunds(payment_id, refund_reference, amount_minor, currency, status, requested_by, request_key)
  values(v_payment.id, 'rf_' || replace(gen_random_uuid()::text, '-', ''), v_amount, v_payment.currency,
    'pending', p_requester_id, p_request_key)
  returning * into v_refund;
  insert into public.payment_refund_items(refund_id, ticket_id, amount_minor, currency)
    select v_refund.id, t.id, (bi.unit_price * 100)::bigint, bi.currency
    from public.tickets t join public.booking_items bi on bi.id = t.booking_item_id
    where t.id = any(p_ticket_ids) order by t.id;

  return jsonb_build_object('refund_id', v_refund.id, 'refund_reference', v_refund.refund_reference,
    'amount_minor', v_refund.amount_minor, 'currency', v_refund.currency,
    'status', v_refund.status, 'provider_transaction_id', v_payment.provider_transaction_id,
    'idempotent', false);
end;
$$;

create function public.record_paystack_refund_initiation(
  p_refund_id uuid, p_refund_reference text, p_provider_refund_id text, p_transaction_id text,
  p_amount_minor bigint, p_currency text, p_provider_status text
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_refund public.payment_refunds%rowtype; v_payment public.payments%rowtype; v_status text;
begin
  if auth.role() is distinct from 'service_role' then raise exception 'Trusted refund service required'; end if;
  if p_refund_reference is null or p_provider_refund_id is null or p_transaction_id is null or p_amount_minor is null
    or p_currency is null or p_provider_status not in ('pending', 'processing', 'needs-attention', 'processed', 'failed') then
    raise exception 'Provider refund evidence is invalid';
  end if;
  select p.* into v_payment from public.payments p join public.payment_refunds r on r.payment_id=p.id
    where r.id=p_refund_id for update of p;
  if not found then raise exception 'Refund request was not found'; end if;
  select * into v_refund from public.payment_refunds where id=p_refund_id for update;
  if v_refund.refund_reference <> p_refund_reference
    or v_refund.amount_minor <> p_amount_minor or v_refund.currency <> p_currency then
    raise exception 'Provider refund does not match the request';
  end if;
  if v_payment.provider_transaction_id is distinct from p_transaction_id then
    raise exception 'Provider refund transaction does not match the payment';
  end if;
  if v_refund.provider_refund_id is not null and v_refund.provider_refund_id <> p_provider_refund_id then
    raise exception 'Provider refund ID changed';
  end if;
  if v_refund.status in ('succeeded','failed','cancelled') then
    return jsonb_build_object('refund_id',v_refund.id,'status',v_refund.status,'idempotent',true);
  end if;
  v_status := case when p_provider_status = 'processed' then 'processing'
    when p_provider_status = 'failed' then 'failed' else 'processing' end;
  update public.payment_refunds set provider_refund_reference=p_refund_reference,
    provider_refund_id=p_provider_refund_id, status=v_status,
    completed_at=case when v_status='failed' then now() else null end,
    safe_error_code=case when p_provider_status='needs-attention' then 'PROVIDER_NEEDS_ATTENTION' else null end,
    updated_at=now() where id=v_refund.id;
  return jsonb_build_object('refund_id',v_refund.id,'status',v_status);
end;
$$;

create function public.fail_unsubmitted_paystack_refund(p_refund_id uuid, p_error_code text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.role() is distinct from 'service_role' then raise exception 'Trusted refund service required'; end if;
  if p_error_code is null or p_error_code !~ '^[A-Z0-9_]{1,64}$' then
    raise exception 'Safe refund error code is invalid';
  end if;
  update public.payment_refunds set status='failed', completed_at=now(),
    safe_error_code=p_error_code, updated_at=now()
    where id=p_refund_id and status='pending' and provider_refund_id is null;
  if not found then raise exception 'Refund request was already submitted or changed'; end if;
end;
$$;

-- Call only after GET /refund (or a signed webhook followed by GET /refund)
-- confirms reference, transaction, amount, currency and provider status.
create function public.finalize_verified_paystack_refund(
  p_refund_id uuid, p_refund_reference text, p_provider_refund_id text,
  p_transaction_reference text, p_amount_minor bigint, p_currency text,
  p_provider_status text, p_verified_at timestamptz default now()
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_payment public.payments%rowtype;
  v_refund public.payment_refunds%rowtype;
  v_total bigint;
  v_status text;
  v_ticket_id uuid;
begin
  if auth.role() is distinct from 'service_role' then raise exception 'Trusted refund verifier required'; end if;
  if p_refund_id is null or p_refund_reference is null or p_provider_refund_id is null
    or p_transaction_reference is null or p_amount_minor is null or p_amount_minor <= 0
    or p_currency is null or p_currency !~ '^[A-Z]{3}$'
    or p_provider_status not in ('pending','processing','needs-attention','processed','failed')
    or p_verified_at is null or p_verified_at > now() + interval '5 minutes' then
    raise exception 'Verified provider refund evidence is invalid';
  end if;

  select p.* into v_payment from public.payments p join public.payment_refunds r on r.payment_id=p.id
    where r.id=p_refund_id for update of p;
  if not found then raise exception 'Payment was not found'; end if;
  select * into v_refund from public.payment_refunds where id=p_refund_id for update;
  if v_refund.refund_reference <> p_refund_reference or v_refund.amount_minor <> p_amount_minor
    or v_refund.currency <> p_currency or v_payment.currency <> p_currency
    or v_payment.provider_reference is distinct from p_transaction_reference
    or v_payment.provider_transaction_id is null then
    raise exception 'Verified refund does not match the stored payment';
  end if;
  if v_refund.provider_refund_id is not null and v_refund.provider_refund_id <> p_provider_refund_id then
    raise exception 'Provider refund ID changed';
  end if;
  if v_refund.status='succeeded' and p_provider_status='processed' then
    return jsonb_build_object('status','succeeded','idempotent',true);
  end if;

  v_status := case when p_provider_status='processed' then 'succeeded'
    when p_provider_status='failed' then 'failed' else 'processing' end;
  if v_refund.status='succeeded' and v_status <> 'succeeded' then
    return jsonb_build_object('status','succeeded','idempotent',true);
  end if;
  if v_refund.status='failed' and v_status='processing' then
    return jsonb_build_object('status','failed','idempotent',true);
  end if;

  update public.payment_refunds set provider_refund_reference=p_refund_reference,
    provider_refund_id=p_provider_refund_id, status=v_status,
    completed_at=case when v_status in ('succeeded','failed') then p_verified_at else null end,
    safe_error_code=case when p_provider_status='needs-attention' then 'PROVIDER_NEEDS_ATTENTION' else null end,
    updated_at=now() where id=p_refund_id;

  if v_status='succeeded' then
    for v_ticket_id in select i.ticket_id from public.payment_refund_items i
      where i.refund_id=p_refund_id order by i.ticket_id
    loop
      perform 1 from public.tickets t where t.id=v_ticket_id for update;
      if not found then raise exception 'Refund ticket is no longer available'; end if;
      if exists(select 1 from public.ticket_checkin_history h where h.ticket_id=v_ticket_id)
        or exists(select 1 from public.ticket_transfer_history h where h.ticket_id=v_ticket_id) then
        raise exception 'Ticket was checked in or transferred before refund completion';
      end if;
      update public.tickets set status='cancelled' where id=v_ticket_id and status='issued'
        and blockchain_status='off_chain';
      if not found then raise exception 'Ticket cannot be cancelled for this refund'; end if;
    end loop;
    select coalesce(sum(r.amount_minor),0)::bigint into v_total from public.payment_refunds r
      where r.payment_id=v_payment.id and r.status='succeeded';
    update public.payments set status=case when v_total >= v_payment.amount_minor then 'refunded' else 'partially_refunded' end,
      updated_at=now() where id=v_payment.id;
  end if;
  return jsonb_build_object('status',v_status,'idempotent',false);
end;
$$;

revoke all on function public.request_paystack_refund(uuid,uuid,uuid,uuid[]) from public, anon, authenticated;
revoke all on function public.record_paystack_refund_initiation(uuid,text,text,text,bigint,text,text) from public, anon, authenticated;
revoke all on function public.fail_unsubmitted_paystack_refund(uuid,text) from public, anon, authenticated;
revoke all on function public.finalize_verified_paystack_refund(uuid,text,text,text,bigint,text,text,timestamptz) from public, anon, authenticated;
grant execute on function public.request_paystack_refund(uuid,uuid,uuid,uuid[]) to service_role;
grant execute on function public.record_paystack_refund_initiation(uuid,text,text,text,bigint,text,text) to service_role;
grant execute on function public.fail_unsubmitted_paystack_refund(uuid,text) to service_role;
grant execute on function public.finalize_verified_paystack_refund(uuid,text,text,text,bigint,text,text,timestamptz) to service_role;

comment on table public.payment_refund_items is
  'Immutable per-ticket refund entitlement snapshots. Only trusted refund RPCs can write rows.';
comment on function public.request_paystack_refund(uuid,uuid,uuid,uuid[]) is
  'Service-only refund reservation. Computes amount from ticket price snapshots, rejects checked-in/transferred/on-chain tickets, and serializes balance by locking the payment.';
comment on function public.finalize_verified_paystack_refund(uuid,text,text,text,bigint,text,text,timestamptz) is
  'Service-only synchronization after independent Paystack refund verification. Cancels only the ticket IDs in a successful refund.';


-- Source: 202611270005_payment_initialization_race_guards.sql
-- Serialize payment-attempt creation and checkout URL release with booking
-- expiry. Existing deployed migration files remain untouched.

create function public.create_pending_paystack_payment(
  p_booking_id uuid,
  p_user_id uuid,
  p_reference text,
  p_amount_minor bigint,
  p_currency text
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_booking public.bookings%rowtype;
  v_payment public.payments%rowtype;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Trusted payment initializer required';
  end if;
  if p_booking_id is null or p_user_id is null or p_reference is null
    or p_reference !~ '^[A-Za-z0-9_.=-]{1,128}$'
    or p_amount_minor is null or p_amount_minor <= 0
    or p_currency is null or p_currency !~ '^[A-Z]{3}$' then
    raise exception 'Payment initialization request is invalid';
  end if;

  -- The booking lock serializes this with expiry's booking lock. The expiry
  -- worker locks payments first, then the booking; this routine never locks an
  -- existing payment, so it cannot form a reverse lock cycle.
  select b.* into v_booking from public.bookings b
  where b.id = p_booking_id for update;
  if not found or v_booking.user_id <> p_user_id then
    raise exception 'Booking was not found or access was denied';
  end if;
  if v_booking.status <> 'payment_pending' or v_booking.payment_status <> 'pending'
    or v_booking.expires_at is null or v_booking.expires_at <= clock_timestamp() then
    raise exception 'Booking reservation is no longer payable';
  end if;
  if v_booking.currency <> p_currency
    or v_booking.total_amount * 100 <> trunc(v_booking.total_amount * 100)
    or (v_booking.total_amount * 100)::bigint <> p_amount_minor then
    raise exception 'Payment amount or currency does not match the booking';
  end if;

  select p.* into v_payment from public.payments p
  where p.booking_id = p_booking_id and p.status = 'pending'
  order by p.created_at desc limit 1;
  if found then
    if v_payment.amount_minor <> p_amount_minor or v_payment.currency <> p_currency then
      raise exception 'Existing payment attempt does not match the booking';
    end if;
    return jsonb_build_object(
      'id', v_payment.id,
      'internal_reference', v_payment.internal_reference,
      'provider_reference', v_payment.provider_reference,
      'amount_minor', v_payment.amount_minor,
      'currency', v_payment.currency,
      'status', v_payment.status,
      'initialization_status', v_payment.initialization_status,
      'checkout_url', v_payment.checkout_url,
      'created', false
    );
  end if;

  insert into public.payments(
    booking_id, provider, internal_reference, provider_reference,
    amount_minor, currency, status, initialization_status, safe_metadata
  ) values (
    p_booking_id, 'paystack', p_reference, p_reference,
    p_amount_minor, p_currency, 'pending', 'pending',
    '{"source":"payment_edge_function"}'::jsonb
  ) returning * into v_payment;

  return jsonb_build_object(
    'id', v_payment.id,
    'internal_reference', v_payment.internal_reference,
    'provider_reference', v_payment.provider_reference,
    'amount_minor', v_payment.amount_minor,
    'currency', v_payment.currency,
    'status', v_payment.status,
    'initialization_status', v_payment.initialization_status,
    'checkout_url', v_payment.checkout_url,
    'created', true
  );
end;
$$;

create function public.save_paystack_initialization(
  p_payment_id uuid,
  p_authorization_url text
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.payments%rowtype;
  v_booking public.bookings%rowtype;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Trusted payment initializer required';
  end if;
  if p_payment_id is null or p_authorization_url is null
    or char_length(p_authorization_url) > 2048 then
    raise exception 'Paystack checkout details are invalid';
  end if;

  -- Match finalization and expiry's payment → booking lock order.
  select p.* into v_payment from public.payments p
  where p.id = p_payment_id for update;
  if not found then raise exception 'Payment attempt was not found'; end if;
  select b.* into v_booking from public.bookings b
  where b.id = v_payment.booking_id for update;
  if not found then raise exception 'Payment booking was not found'; end if;

  if v_payment.status <> 'pending' then return false; end if;
  if v_booking.status <> 'payment_pending' or v_booking.payment_status <> 'pending'
    or v_booking.expires_at is null or v_booking.expires_at <= clock_timestamp() then
    -- No checkout URL has been returned to the customer yet. Retain the
    -- provider reference for reconciliation, but prevent a stale checkout link.
    update public.payments set status = 'failed', initialization_status = 'failed',
      initialization_error_code = 'RESERVATION_EXPIRED', updated_at = now()
    where id = v_payment.id and status = 'pending';
    return false;
  end if;

  update public.payments set initialization_status = 'initialized',
    initialization_error_code = null, checkout_url = p_authorization_url,
    safe_metadata = '{"source":"payment_edge_function","initialization":"accepted"}'::jsonb,
    updated_at = now()
  where id = v_payment.id and status = 'pending';
  return found;
end;
$$;

revoke all on function public.create_pending_paystack_payment(uuid,uuid,text,bigint,text)
  from public, anon, authenticated;
revoke all on function public.save_paystack_initialization(uuid,text)
  from public, anon, authenticated;
grant execute on function public.create_pending_paystack_payment(uuid,uuid,text,bigint,text)
  to service_role;
grant execute on function public.save_paystack_initialization(uuid,text)
  to service_role;

comment on function public.create_pending_paystack_payment(uuid,uuid,text,bigint,text) is
  'Service-only idempotent payment-attempt creation. Locks and revalidates the booking so expiry cannot race a stale attempt into existence.';
comment on function public.save_paystack_initialization(uuid,text) is
  'Service-only checkout URL persistence. Uses payment→booking locks and refuses to release checkout after reservation expiry.';
