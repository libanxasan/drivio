# Multi-repository platform architecture

DriVio is split cleanly into a directed acyclic graph (DAG) with no circular submodules:

```text
drivio-platform (private shared Convex deployment host)
 ├── vendor/drivio     --> libanxasan/drivio (public SDK + standalone Convex backend)
 └── apps/taxi-xpress  --> libanxasan/Taxi-Xpress- (private app + Convex component + Neon backend)
                               └── vendor/drivio --> libanxasan/drivio
```

- **`libanxasan/drivio` (this repository, public):** Flutter `driving_telemetry` SDK, example app, Supabase reference backend, and a standalone Convex backend (`streams:*`, `telemetry:*`, `backfill:*`, `retention:*`) with an extensible `DrivioApp` registration contract (`convex/apps.ts`) and zero private application dependencies.
- **Application repositories (e.g. `libanxasan/Taxi-Xpress-`, private):** Hold their own Neon project (users, auth, approvals, trip archives), Convex component (`convex/`), host bindings (`host/`), and Flutter app depending on `vendor/drivio` as a leaf submodule.
- **Shared host deployment (`libanxasan/drivio-platform`, private):** Mounts `vendor/drivio` and application components (such as `apps/taxi-xpress`) onto the shared Convex deployment (`grateful-parakeet-783`), keeping every application's private auth/archive config out of the public `drivio` repo.

## Live streams and backfill

A stream is one recording session of one owner. Each stream declares the kinds it carries (`points`, `frames`, `events`); backfill restores only those kinds.

1. The phone streams live items (`streams:publish` every 5 seconds for DriVio clients, or via an app's component hook in a host deployment).
2. When the phone goes offline but keeps recording, Convex opens a gap: either the next item arrives more than 60 seconds after the previous one, or `streams:detectSilence` (every minute) finds the stream quiet.
3. When the phone uploads archived continuous chunks to `/v1/telemetry/chunks`, DriVio wakes backfill if that owner has open or partial gaps.
4. Backfill fetches overlapping continuous chunks in bounded passes, verifies SHA-256 checksums, filters decoded items to `stream.kinds`, and writes them in bounded batches (`<= 300` items per mutation), advancing `filledUntil`.
5. Completed gaps become `filled`. Gaps that expire after 48 hours become `incomplete` (if some items were restored) or `unrecoverable` (if none were restored).

## Retention

`ARCHIVE_PERIOD` on the Convex deployment sets how long telemetry is kept (`30d`, `12h`, `90m`, or milliseconds). An hourly job (`retention:purge`) deletes:

- Stream points, frames, events, and gaps older than `cutoff`
- Ended streams only after all child rows referencing them have been removed
- Closed trips and stale unclosed trips (with their chunk rows, storage blobs, and geospatial entries) older than `cutoff`
- Expired upload quota windows and any mounted application component sessions (paginated via `hasMore`)

When `ARCHIVE_PERIOD` is unset or invalid, nothing is deleted.

## Anonymous upload quotas

`/v1/telemetry/chunks` enforces per-owner 1-minute request and byte limits via `uploadQuotas` before storing blobs in Convex File Storage (returning HTTP `429` with `Retry-After` when exceeded):

- `DRIVIO_UPLOAD_REQUESTS_PER_MIN` (default `60`)
- `DRIVIO_UPLOAD_BYTES_PER_MIN` (default `33554432` = 32 MiB)

## Deploying standalone DriVio

```sh
npm ci
npm run check && npm test
npx convex dev --once
```

See [`CONVEX_BACKEND.md`](CONVEX_BACKEND.md) for environment variables and verification steps, and `libanxasan/drivio-platform` for deploying the shared multi-application environment.
