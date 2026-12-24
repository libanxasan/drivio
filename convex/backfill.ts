import { v } from "convex/values";
import { internal } from "./_generated/api";
import { internalAction, internalMutation, internalQuery } from "./_generated/server";
import type { ActionCtx } from "./_generated/server";
import type { Id } from "./_generated/dataModel";
import { decodeTelemetryChunk } from "../backend_reference/telemetry_decoder";
import { archiveSourceFor, type ArchivedChunk } from "./apps";
import { decompress } from "./inspectTelemetry";
import { insertItems } from "./streams";
import {
  backfillDeadlineMs,
  maxOpenGapMs,
  streamEvent,
  streamFrame,
  streamPoint,
  type StreamEvent,
  type StreamFrame,
  type StreamKind,
  type StreamPoint,
} from "./streamFormat";

/**
 * Backfill: when a stream had a gap (the phone was offline but kept recording),
 * the app's archive eventually receives those recordings. Backfill finds the
 * continuous chunks overlapping the gap, decodes them, and restores exactly the
 * kinds of data the app streams, marked `source: "archive"`.
 */

const gapsPerRun = 20;
const maxChunksPerGapPass = 16;
const maxItemsPerRestoreBatch = 300;
const maxTripsScanned = 200;
const maxChunksPerTripScanned = 500;

export const dueGaps = internalQuery({
  args: { now: v.number() },
  handler: async (ctx, { now }) => {
    const due = [];
    for (const status of ["open", "partial"] as const) {
      due.push(
        ...(await ctx.db
          .query("streamGaps")
          .withIndex("by_status_and_nextAttemptAt", (q) =>
            q.eq("status", status).lte("nextAttemptAt", now),
          )
          .take(gapsPerRun)),
      );
    }
    const results = [];
    for (const g of due.slice(0, gapsPerRun)) {
      const stream = await ctx.db.get(g.stream);
      results.push({
        id: g._id,
        app: g.app,
        owner: g.owner,
        from: g.from,
        to: g.to ?? null,
        filledUntil: g.filledUntil ?? null,
        attempts: g.attempts,
        stream: g.stream,
        kinds: stream?.kinds ?? ([] as StreamKind[]),
      });
    }
    return results;
  },
});

/** DriVio's own archive: bounded continuous chunks overlapping [from, to]. */
export const coreChunks = internalQuery({
  args: {
    owner: v.string(),
    from: v.number(),
    to: v.number(),
    limit: v.optional(v.number()),
  },
  handler: async (ctx, { owner, from, to, limit = maxChunksPerGapPass }) => {
    const cap = Math.max(1, Math.min(limit, 64));
    const trips = await ctx.db
      .query("trips")
      .withIndex("by_owner_and_tripId", (q) => q.eq("owner", owner))
      .take(maxTripsScanned);
    const found = [];
    for (const trip of trips) {
      if ((trip.endedAtMillis ?? Infinity) < from || (trip.startedAtMillis ?? 0) > to) {
        continue;
      }
      const chunks = await ctx.db
        .query("chunks")
        .withIndex("by_trip_and_chunkIndex", (q) => q.eq("trip", trip._id))
        .take(maxChunksPerTripScanned);
      for (const chunk of chunks) {
        if (
          chunk.type !== "continuous" ||
          chunk.endedAtMillis < from ||
          chunk.startedAtMillis > to
        ) {
          continue;
        }
        found.push({
          chunkId: chunk.chunkId,
          startedAtMs: chunk.startedAtMillis,
          endedAtMs: chunk.endedAtMillis,
          checksumSha256: chunk.checksum,
          storageId: chunk.storageId,
        });
      }
    }
    found.sort((a, b) => a.startedAtMs - b.startedAtMs);
    return {
      chunks: found.slice(0, cap),
      hasMore: found.length > cap,
    };
  },
});

async function sha256(bytes: ArrayBuffer) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return Array.from(digest, (b) => b.toString(16).padStart(2, "0")).join("");
}

function toItems(
  bytes: ArrayBuffer,
  from: number,
  to: number,
  kinds: ReadonlySet<StreamKind>,
) {
  const decoded = decodeTelemetryChunk(decompress(bytes));
  const inside = (t: number) => t > from && t < to;
  const points: StreamPoint[] = kinds.has("points")
    ? decoded.locations
        .filter((l) => inside(l.timestampMillis))
        .map((l) => ({
          t: l.timestampMillis,
          latitude: l.latitude,
          longitude: l.longitude,
          speedMps: l.speedMps,
          headingDegrees: l.headingDegrees,
          accuracyMeters: l.accuracyMeters,
          altitudeMeters: l.altitudeMeters,
          speedAccuracyMps: l.speedAccuracyMps,
          headingAccuracyDegrees: l.headingAccuracyDegrees,
          isMocked: l.isMocked,
        }))
    : [];
  const frames: StreamFrame[] = kinds.has("frames")
    ? decoded.motionFrames
        .filter((f) => inside(f.startedAtMillis as number))
        .map(
          ({ startedAtMillis, ...frame }) =>
            ({ ...frame, t: startedAtMillis }) as unknown as StreamFrame,
        )
    : [];
  const events: StreamEvent[] = kinds.has("events")
    ? decoded.events
        .filter((e) => inside(e.startedAtMillis as number))
        .map((e) => ({
          t: e.startedAtMillis as number,
          endedAt: e.endedAtMillis as number,
          eventId: e.id as string,
          eventType: e.eventType as number,
          confidence: e.confidence as number,
          minimumValue: e.minimumValue as number,
          maximumValue: e.maximumValue as number,
          meanValue: e.meanValue as number,
          latitude: e.latitude as number | undefined,
          longitude: e.longitude as number | undefined,
          speedBeforeMps: e.speedBeforeMps as number | undefined,
          speedAfterMps: e.speedAfterMps as number | undefined,
          effectiveSpeedLimitKph: e.effectiveSpeedLimitKph as number | undefined,
        }))
    : [];
  return { points, frames, events };
}

function splitBatches(
  points: StreamPoint[],
  frames: StreamFrame[],
  events: StreamEvent[],
): Array<{ points: StreamPoint[]; frames: StreamFrame[]; events: StreamEvent[] }> {
  const batches: Array<{
    points: StreamPoint[];
    frames: StreamFrame[];
    events: StreamEvent[];
  }> = [];
  let p = 0;
  let f = 0;
  let e = 0;
  while (p < points.length || f < frames.length || e < events.length) {
    let budget = maxItemsPerRestoreBatch;
    const pSlice = points.slice(p, p + budget);
    p += pSlice.length;
    budget -= pSlice.length;
    const fSlice = budget > 0 ? frames.slice(f, f + budget) : [];
    f += fSlice.length;
    budget -= fSlice.length;
    const eSlice = budget > 0 ? events.slice(e, e + budget) : [];
    e += eSlice.length;
    batches.push({ points: pSlice, frames: fSlice, events: eSlice });
  }
  return batches;
}

async function archivedChunks(
  ctx: ActionCtx,
  app: string,
  owner: string,
  from: number,
  to: number,
): Promise<{ chunks: ArchivedChunk[]; hasMore: boolean } | null> {
  if (app === "drivio") {
    const { chunks, hasMore } = await ctx.runQuery(internal.backfill.coreChunks, {
      owner,
      from,
      to,
      limit: maxChunksPerGapPass,
    });
    return {
      hasMore,
      chunks: chunks.map((chunk) => ({
        startedAtMs: chunk.startedAtMs,
        endedAtMs: chunk.endedAtMs,
        checksumSha256: chunk.checksumSha256,
        download: async () => {
          const blob = await ctx.storage.get(chunk.storageId as Id<"_storage">);
          if (!blob) throw new Error(`Chunk ${chunk.chunkId} is missing from storage`);
          return blob.arrayBuffer();
        },
      })),
    };
  }
  const source = archiveSourceFor(app);
  if (!source) return null;
  const found = await source.find(owner, from, to);
  if (found === null) return null;
  const sorted = [...found].sort((a, b) => a.startedAtMs - b.startedAtMs);
  return {
    chunks: sorted.slice(0, maxChunksPerGapPass),
    hasMore: sorted.length > maxChunksPerGapPass,
  };
}

/** Fills due gaps from archives in bounded batches. Runs via cron and after archive uploads. */
export const run = internalAction({
  args: {},
  returns: v.null(),
  handler: async (ctx) => {
    const now = Date.now();
    let scheduleFollowUp = false;
    for (const gap of await ctx.runQuery(internal.backfill.dueGaps, { now })) {
      const to = gap.to ?? Math.min(now, gap.from + maxOpenGapMs);
      const searchFrom = gap.filledUntil ?? gap.from;
      const kinds = new Set<StreamKind>(gap.kinds);
      let coveredUntil = searchFrom;
      let hasMoreChunks = false;
      let error: string | undefined;
      try {
        const found = await archivedChunks(ctx, gap.app, gap.owner, searchFrom, to);
        if (found === null) {
          error = `No archive configured for ${gap.app}`;
        } else {
          hasMoreChunks = found.hasMore;
          for (const chunk of found.chunks) {
            const bytes = await chunk.download();
            if ((await sha256(bytes)) !== chunk.checksumSha256) {
              throw new Error("Archive checksum mismatch");
            }
            const items = toItems(bytes, gap.from, to, kinds);
            const batches = splitBatches(items.points, items.frames, items.events);
            const nextCovered = Math.max(coveredUntil, chunk.endedAtMs);
            for (const batch of batches) {
              await ctx.runMutation(internal.backfill.restore, {
                gap: gap.id,
                points: batch.points,
                frames: batch.frames,
                events: batch.events,
                coveredUntil: nextCovered,
                complete: false,
                finalize: false,
              });
            }
            coveredUntil = nextCovered;
          }
        }
      } catch (failure) {
        error = failure instanceof Error ? failure.message : String(failure);
      }
      const complete =
        !hasMoreChunks && gap.to !== null && coveredUntil >= gap.to && error === undefined;
      await ctx.runMutation(internal.backfill.restore, {
        gap: gap.id,
        points: [],
        frames: [],
        events: [],
        coveredUntil,
        complete,
        finalize: true,
        immediateRetry: hasMoreChunks && error === undefined,
        error,
      });
      if (hasMoreChunks && error === undefined) {
        scheduleFollowUp = true;
      }
    }
    if (scheduleFollowUp) {
      await ctx.scheduler.runAfter(0, internal.backfill.run, {});
    }
    return null;
  },
});

export const restore = internalMutation({
  args: {
    gap: v.id("streamGaps"),
    points: v.array(streamPoint),
    frames: v.array(streamFrame),
    events: v.array(streamEvent),
    coveredUntil: v.number(),
    complete: v.boolean(),
    finalize: v.optional(v.boolean()),
    immediateRetry: v.optional(v.boolean()),
    error: v.optional(v.string()),
  },
  returns: v.null(),
  handler: async (
    ctx,
    {
      gap: gapId,
      points,
      frames,
      events,
      coveredUntil,
      complete,
      finalize = true,
      immediateRetry = false,
      error,
    },
  ) => {
    const gap = await ctx.db.get(gapId);
    const stream = gap ? await ctx.db.get(gap.stream) : null;
    if (
      !gap ||
      !stream ||
      gap.status === "filled" ||
      gap.status === "incomplete" ||
      gap.status === "unrecoverable"
    ) {
      return null;
    }
    const inserted = await insertItems(ctx, stream, "archive", {
      points,
      frames,
      events,
    });
    const restored = gap.restored + inserted;
    const filledUntil = Math.max(gap.filledUntil ?? gap.from, coveredUntil);

    if (!finalize) {
      await ctx.db.patch(gapId, {
        restored,
        filledUntil,
        status: restored > 0 ? "partial" : gap.status,
      });
      return null;
    }

    const now = Date.now();
    const attempts = gap.attempts + 1;
    const expired = now > gap.from + backfillDeadlineMs;
    const status = complete
      ? "filled"
      : expired
        ? restored > 0
          ? "incomplete"
          : "unrecoverable"
        : restored > 0
          ? "partial"
          : gap.status;
    await ctx.db.patch(gapId, {
      status,
      restored,
      attempts,
      lastError: error,
      filledUntil,
      nextAttemptAt: immediateRetry
        ? now
        : now + Math.min(5 * 60_000 * 2 ** Math.min(attempts, 4), 60 * 60_000),
    });
    return null;
  },
});

/** Makes an owner's open gaps due now, after new archive data arrived. */
export const wake = internalMutation({
  args: { owner: v.string() },
  returns: v.null(),
  handler: async (ctx, { owner }) => {
    const now = Date.now();
    let woken = 0;
    for (const status of ["open", "partial"] as const) {
      const gaps = await ctx.db
        .query("streamGaps")
        .withIndex("by_owner_and_status", (q) =>
          q.eq("owner", owner).eq("status", status),
        )
        .take(gapsPerRun);
      for (const gap of gaps) {
        await ctx.db.patch(gap._id, { nextAttemptAt: now });
        woken++;
      }
    }
    if (woken > 0) {
      await ctx.scheduler.runAfter(0, internal.backfill.run, {});
    }
    return null;
  },
});

/**
 * Operator check: can this deployment read an app's archive? Queries a window
 * for an owner that has no data, so only reachability and the key are tested.
 */
export const checkArchive = internalAction({
  args: { app: v.string() },
  returns: v.object({
    configured: v.boolean(),
    ok: v.boolean(),
    error: v.optional(v.string()),
  }),
  handler: async (_ctx, { app }) => {
    const source = archiveSourceFor(app);
    if (!source) return { configured: false, ok: false };
    try {
      const found = await source.find("archive-check|archive-check", 0, 1);
      return found === null
        ? { configured: false, ok: false }
        : { configured: true, ok: true };
    } catch (error) {
      return {
        configured: true,
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      };
    }
  },
});
