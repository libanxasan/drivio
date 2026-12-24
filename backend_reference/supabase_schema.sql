-- Reference Postgres / Supabase schema for DriVio archive ingestion.
-- Uploads are written by the service-role Edge Function after verifying the
-- caller's JWT and trip ownership; authenticated users have read-only RLS
-- access to their own rows.

create table if not exists public.driving_telemetry_trips (
  id text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  started_at timestamptz,
  ended_at timestamptz,
  status text not null default 'recording' check (status in ('recording', 'closed')),
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ended_at is null or started_at is null or ended_at >= started_at)
);

create table if not exists public.driving_telemetry_chunks (
  id uuid primary key default gen_random_uuid(),
  trip_id text not null references public.driving_telemetry_trips(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  chunk_id text not null,
  chunk_index integer not null check (chunk_index >= 0),
  chunk_type text not null check (
    chunk_type in ('continuous', 'eventEvidence', 'hourlyAggregate', 'route', 'tripManifest')
  ),
  payload_format text not null check (payload_format in ('compact-binary', 'json')),
  schema_version integer not null check (schema_version >= 1),
  started_at timestamptz not null,
  ended_at timestamptz not null,
  compressed_byte_size integer not null check (compressed_byte_size > 0 and compressed_byte_size <= 4194304),
  checksum_sha256 text not null check (checksum_sha256 ~ '^[0-9a-f]{64}$'),
  storage_path text not null,
  processing_status text not null default 'pending' check (
    processing_status in ('pending', 'processing', 'processed', 'failed')
  ),
  processing_error text,
  created_at timestamptz not null default now(),
  processed_at timestamptz,
  check (ended_at >= started_at),
  unique (trip_id, chunk_id),
  unique (trip_id, chunk_index)
);

create index if not exists driving_telemetry_trips_user_started_idx
  on public.driving_telemetry_trips (user_id, started_at desc);

create index if not exists driving_telemetry_chunks_user_created_idx
  on public.driving_telemetry_chunks (user_id, created_at desc);

create index if not exists driving_telemetry_chunks_processing_idx
  on public.driving_telemetry_chunks (processing_status, created_at);

create index if not exists driving_telemetry_chunks_trip_idx
  on public.driving_telemetry_chunks (trip_id, chunk_index);

alter table public.driving_telemetry_trips enable row level security;
alter table public.driving_telemetry_chunks enable row level security;

drop policy if exists "Users read their telemetry trips" on public.driving_telemetry_trips;
create policy "Users read their telemetry trips"
on public.driving_telemetry_trips
for select
to authenticated
using ((select auth.uid()) = user_id);

drop policy if exists "Users read their telemetry chunks" on public.driving_telemetry_chunks;
create policy "Users read their telemetry chunks"
on public.driving_telemetry_chunks
for select
to authenticated
using ((select auth.uid()) = user_id);

insert into storage.buckets (id, name, public)
values ('driving-telemetry', 'driving-telemetry', false)
on conflict (id) do nothing;
