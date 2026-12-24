import { v } from "convex/values";
import { GeospatialIndex } from "@convex-dev/geospatial";
import { components, internal } from "./_generated/api";
import { internalMutation } from "./_generated/server";
import type { MutationCtx } from "./_generated/server";
import type { Id } from "./_generated/dataModel";
import { apps } from "./apps";
import { archivePeriodMs } from "./archivePeriod";

const batch = 200;
const tripBatch = 20;
const locations = new GeospatialIndex<Id<"trips">, { owner: string }>(
  components.geospatial,
);

async function purgeStreamChildren(
  ctx: MutationCtx,
  streamId: Id<"streams">,
): Promise<{ deleted: number; hasRemaining: boolean }> {
  let deleted = 0;
  let hasRemaining = false;
  for (const table of ["streamPoints", "streamFrames", "streamEvents"] as const) {
    const rows = await ctx.db
      .query(table)
      .withIndex("by_stream_and_t", (q) => q.eq("stream", streamId))
      .take(batch);
    for (const row of rows) await ctx.db.delete(row._id);
    deleted += rows.length;
    if (rows.length === batch) hasRemaining = true;
  }
  for (const status of [
    "open",
    "partial",
    "filled",
    "incomplete",
    "unrecoverable",
  ] as const) {
    const gaps = await ctx.db
      .query("streamGaps")
      .withIndex("by_stream_and_status", (q) =>
        q.eq("stream", streamId).eq("status", status),
      )
      .take(batch);
    for (const gap of gaps) await ctx.db.delete(gap._id);
    deleted += gaps.length;
    if (gaps.length === batch) hasRemaining = true;
  }
  return { deleted, hasRemaining };
}

async function purgeTripWithChunks(
  ctx: MutationCtx,
  tripId: Id<"trips">,
): Promise<{ deleted: number; hasRemaining: boolean }> {
  const chunks = await ctx.db
    .query("chunks")
    .withIndex("by_trip_and_chunkIndex", (q) => q.eq("trip", tripId))
    .take(batch);
  for (const chunk of chunks) {
    await ctx.storage.delete(chunk.storageId);
    await ctx.db.delete(chunk._id);
  }
  if (chunks.length === batch) {
    return { deleted: chunks.length, hasRemaining: true };
  }
  await locations.remove(ctx, tripId);
  await ctx.db.delete(tripId);
  return { deleted: 1, hasRemaining: false };
}

/**
 * Deletes telemetry older than ARCHIVE_PERIOD: stream data, gaps, ended streams
 * (only after their child rows are removed), closed and stale unclosed trips
 * with their chunk files, expired quota windows, and mounted application
 * sessions. Without ARCHIVE_PERIOD nothing is deleted.
 */
export const purge = internalMutation({
  args: {},
  returns: v.object({
    deleted: v.number(),
    cutoff: v.union(v.number(), v.null()),
  }),
  handler: async (ctx) => {
    const period = archivePeriodMs();
    if (period === null) return { deleted: 0, cutoff: null };
    const now = Date.now();
    const cutoff = now - period;
    let deleted = 0;
    let more = false;

    for (const table of ["streamPoints", "streamFrames", "streamEvents"] as const) {
      const rows = await ctx.db
        .query(table)
        .withIndex("by_t", (q) => q.lt("t", cutoff))
        .take(batch);
      for (const row of rows) await ctx.db.delete(row._id);
      deleted += rows.length;
      more ||= rows.length === batch;
    }

    const gaps = await ctx.db
      .query("streamGaps")
      .withIndex("by_from", (q) => q.lt("from", cutoff))
      .take(batch);
    for (const gap of gaps) await ctx.db.delete(gap._id);
    deleted += gaps.length;
    more ||= gaps.length === batch;

    const streams = await ctx.db
      .query("streams")
      .withIndex("by_endedAt", (q) => q.gt("endedAt", 0).lt("endedAt", cutoff))
      .take(batch);
    for (const stream of streams) {
      const children = await purgeStreamChildren(ctx, stream._id);
      deleted += children.deleted;
      if (children.hasRemaining) {
        more = true;
      } else {
        await ctx.db.delete(stream._id);
        deleted++;
      }
    }
    more ||= streams.length === batch;

    // Purge closed trips older than cutoff.
    const closedTrips = await ctx.db
      .query("trips")
      .withIndex("by_endedAtMillis", (q) =>
        q.gt("endedAtMillis", 0).lt("endedAtMillis", cutoff),
      )
      .take(tripBatch);
    for (const trip of closedTrips) {
      const res = await purgeTripWithChunks(ctx, trip._id);
      deleted += res.deleted;
      more ||= res.hasRemaining;
    }
    more ||= closedTrips.length === tripBatch;

    // Also purge stale unclosed trips (never received a tripManifest) past cutoff.
    const openTrips = await ctx.db
      .query("trips")
      .withIndex("by_endedAtMillis", (q) => q.eq("endedAtMillis", undefined))
      .take(tripBatch * 2);
    let purgedOpenTrips = 0;
    for (const trip of openTrips) {
      const lastActivity = trip.latestLocationAt ?? trip._creationTime;
      if (lastActivity >= cutoff || trip._creationTime >= cutoff) continue;
      const res = await purgeTripWithChunks(ctx, trip._id);
      deleted += res.deleted;
      more ||= res.hasRemaining;
      purgedOpenTrips++;
      if (purgedOpenTrips >= tripBatch) {
        more = true;
        break;
      }
    }

    // Clean up stale upload quota windows older than 5 minutes.
    const staleQuotas = await ctx.db
      .query("uploadQuotas")
      .withIndex("by_windowStart", (q) => q.lt("windowStart", now - 5 * 60_000))
      .take(batch);
    for (const quota of staleQuotas) await ctx.db.delete(quota._id);
    more ||= staleQuotas.length === batch;

    // Delegate retention to any mounted applications (e.g. in drivio-platform).
    for (const app of apps) {
      if (!app.purge) continue;
      const res = await app.purge(ctx, cutoff);
      deleted += res.deleted;
      more ||= Boolean(res.hasMore);
    }

    if (more) await ctx.scheduler.runAfter(0, internal.retention.purge, {});
    return { deleted, cutoff };
  },
});
