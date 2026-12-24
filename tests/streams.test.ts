/// <reference types="vite/client" />
import { convexTest } from "convex-test";
import { exportJWK, exportPKCS8, generateKeyPair } from "jose";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import geospatialTest from "@convex-dev/geospatial/test";
import batchedReplayTest from "@convex-dev/batched-replay/test";
import schema from "../convex/schema";
import { api, internal } from "../convex/_generated/api";
import { parseArchivePeriod } from "../convex/archivePeriod";
import { decodeTelemetryChunk } from "../backend_reference/telemetry_decoder";
import { continuousChunk, sha256Hex, type Fix } from "./dtl1";

const modules = import.meta.glob("../convex/**/*.ts");
const site = "https://deployment.test.convex.site";
const otherIssuer = "https://external-app.test/api/auth";
const T0 = Date.UTC(2026, 10, 22, 8, 0, 0);
let keys: { privateKey: string; jwks: string };

function setup() {
  const t = convexTest(schema, modules);
  geospatialTest.register(t);
  batchedReplayTest.register(t);
  return t;
}
type T = ReturnType<typeof setup>;

async function drivioUser(t: T, session = "s1") {
  const userId = await t.run((ctx) => ctx.db.insert("users", { isAnonymous: true }));
  const subject = `${userId}|${session}`;
  return {
    userId,
    as: t.withIdentity({
      issuer: site,
      subject,
      tokenIdentifier: `${site}|${subject}`,
    }),
  };
}

const fix = (t: number, i = 0): Fix => ({
  t,
  latitude: 11.57 + i * 1e-4,
  longitude: 43.14 + i * 1e-4,
  speedMps: 12,
});
const livePoint = (t: number, i = 0) => ({
  ...fix(t, i),
  headingDegrees: 90,
  accuracyMeters: 5,
  isMocked: false,
});
const everySecond = (from: number, to: number) =>
  Array.from({ length: Math.floor((to - from) / 1000) + 1 }, (_, i) => from + i * 1000);

async function chunkRequest(
  userId: string,
  startedAt: number,
  endedAt: number,
  opts: {
    tripId?: string;
    chunkId?: string;
    chunkIndex?: number;
    frames?: boolean;
    events?: boolean;
  } = {},
) {
  const tripId = opts.tripId ?? "trip-1";
  const chunkId = opts.chunkId ?? `continuous-${startedAt}`;
  const chunkIndex = opts.chunkIndex ?? 0;
  const times = everySecond(startedAt, endedAt);
  const body = continuousChunk({
    tripId,
    chunkId,
    chunkIndex,
    startedAt,
    endedAt,
    fixes: times.map((time, i) => fix(time, i)),
    frames: opts.frames ? times.map((time) => ({ t: time, vertical: 0.5 })) : [],
    events: opts.events ? [{ id: `event-${chunkIndex}`, t: startedAt + 30_000, type: 1 }] : [],
  });
  return {
    method: "POST",
    body: body as unknown as BodyInit,
    headers: {
      "content-type": "application/octet-stream",
      "x-user-id": userId,
      "x-trip-id": tripId,
      "x-chunk-id": chunkId,
      "x-chunk-index": String(chunkIndex),
      "x-chunk-type": "continuous",
      "x-schema-version": "1",
      "x-payload-format": "compact-binary",
      "x-checksum-sha256": await sha256Hex(body),
      "x-started-at-ms": String(startedAt),
      "x-ended-at-ms": String(endedAt),
    },
  };
}

beforeAll(async () => {
  const pair = await generateKeyPair("RS256", { extractable: true });
  keys = {
    privateKey: (await exportPKCS8(pair.privateKey)).trimEnd().replace(/\n/g, " "),
    jwks: JSON.stringify({ keys: [{ use: "sig", ...(await exportJWK(pair.publicKey)) }] }),
  };
});

beforeEach(() => {
  vi.stubEnv("CONVEX_SITE_URL", site);
  vi.stubEnv("SITE_URL", site);
  vi.stubEnv("JWT_PRIVATE_KEY", keys.privateKey);
  vi.stubEnv("JWKS", keys.jwks);
});

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

describe("DriVio's own clients", () => {
  it("sign in anonymously", async () => {
    const t = setup();
    const result = await t.action(api.auth.signIn, { provider: "anonymous" });
    expect(result.tokens?.token).toBeTruthy();
    expect(result.tokens?.refreshToken).toBeTruthy();
  });

  it("stream live data, detect a gap and backfill it in bounded batches from DriVio's archive", async () => {
    vi.useFakeTimers();
    const t = setup();
    const { userId, as } = await drivioUser(t);
    const kinds = ["points", "frames", "events"] as const;
    await as.mutation(api.streams.publish, {
      streamId: "trip-1",
      kinds: [...kinds],
      points: everySecond(T0, T0 + 10_000).map(livePoint),
    });
    // Offline for 20 minutes, still recording.
    const back = T0 + 20 * 60_000;
    await as.mutation(api.streams.publish, {
      streamId: "trip-1",
      kinds: [...kinds],
      points: everySecond(back, back + 5_000).map(livePoint),
    });
    let view = await as.query(api.streams.recent, {
      streamId: "trip-1",
      kind: "points",
      limit: 500,
    });
    expect(view.gaps).toEqual([
      { from: T0 + 10_000, to: back, status: "open", restored: 0 },
    ]);
    expect(view.items).toHaveLength(17);

    // The archive arrives: one continuous chunk across the whole drive (>2,300 items total).
    const upload = await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, T0, back + 5_000, { frames: true, events: true }),
    );
    expect(upload.status).toBe(201);
    await t.finishAllScheduledFunctions(vi.runAllTimers);

    const points = await t.run((ctx) => ctx.db.query("streamPoints").collect());
    const archived = points.filter((item) => item.source === "archive");
    expect(archived.length).toBe(Math.floor((back - (T0 + 10_000)) / 1000) - 1);
    expect(archived.every((item) => item.t > T0 + 10_000 && item.t < back)).toBe(true);
    expect(points.filter((item) => item.source === "live")).toHaveLength(17);
    view = await as.query(api.streams.recent, { streamId: "trip-1", kind: "points" });
    expect(view.gaps[0]).toMatchObject({ status: "filled", restored: expect.any(Number) });
    const frames = await t.run((ctx) => ctx.db.query("streamFrames").collect());
    expect(frames.length).toBe(archived.length);
    const events = await as.query(api.streams.recent, { streamId: "trip-1", kind: "events" });
    expect(events.items).toMatchObject([{ eventId: "event-0", source: "archive" }]);
  });

  it("restore only the kinds the app streams", async () => {
    vi.useFakeTimers();
    const t = setup();
    const { userId, as } = await drivioUser(t);
    await as.mutation(api.streams.publish, {
      streamId: "trip-1",
      kinds: ["points"],
      points: [livePoint(T0)],
    });
    await as.mutation(api.streams.publish, {
      streamId: "trip-1",
      kinds: ["points"],
      points: [livePoint(T0 + 300_000)],
    });
    await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, T0, T0 + 300_000, { frames: true }),
    );
    await t.finishAllScheduledFunctions(vi.runAllTimers);
    expect(
      (await as.query(api.streams.recent, { streamId: "trip-1", kind: "points", limit: 500 }))
        .items.length,
    ).toBeGreaterThan(290);
    expect(
      (await as.query(api.streams.recent, { streamId: "trip-1", kind: "frames" })).items,
    ).toEqual([]);
  });

  it("marks an expired partially-restored gap as incomplete instead of filled", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(T0);
    const t = setup();
    const { userId, as } = await drivioUser(t);
    const back = T0 + 10 * 60_000;
    await as.mutation(api.streams.publish, {
      streamId: "trip-partial",
      kinds: ["points"],
      points: [livePoint(T0)],
    });
    await as.mutation(api.streams.publish, {
      streamId: "trip-partial",
      kinds: ["points"],
      points: [livePoint(back)],
    });

    // Only the first half of the gap was archived.
    await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, T0, T0 + 4 * 60_000, { tripId: "trip-partial" }),
    );
    await t.finishAllScheduledFunctions(vi.runAllTimers);
    let view = await as.query(api.streams.recent, { streamId: "trip-partial", kind: "points" });
    expect(view.gaps[0].status).toBe("partial");
    expect(view.gaps[0].restored).toBeGreaterThan(0);

    // Advance past the 48 h backfill deadline without the second half arriving.
    vi.setSystemTime(T0 + 49 * 60 * 60_000);
    await t.run(async (ctx) => {
      for (const gap of await ctx.db.query("streamGaps").collect()) {
        await ctx.db.patch(gap._id, { nextAttemptAt: 0 });
      }
    });
    await t.action(internal.backfill.run, {});

    view = await as.query(api.streams.recent, { streamId: "trip-partial", kind: "points" });
    expect(view.gaps[0].status).toBe("incomplete");
    expect(view.gaps[0].restored).toBeGreaterThan(0);
  });

  it("open a gap when a stream goes silent and close it when it resumes", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(T0);
    const t = setup();
    const { as } = await drivioUser(t);
    await as.mutation(api.streams.publish, {
      streamId: "s",
      kinds: ["points"],
      points: [livePoint(T0)],
    });
    vi.setSystemTime(T0 + 30_000);
    await t.mutation(internal.streams.detectSilence, {});
    expect((await as.query(api.streams.recent, { streamId: "s", kind: "points" })).gaps).toEqual(
      [],
    );
    vi.setSystemTime(T0 + 3 * 60_000);
    await t.mutation(internal.streams.detectSilence, {});
    await t.mutation(internal.streams.detectSilence, {});
    expect((await as.query(api.streams.recent, { streamId: "s", kind: "points" })).gaps).toEqual([
      { from: T0, to: null, status: "open", restored: 0 },
    ]);
    await as.mutation(api.streams.publish, {
      streamId: "s",
      kinds: ["points"],
      points: [livePoint(T0 + 3 * 60_000)],
    });
    expect((await as.query(api.streams.recent, { streamId: "s", kind: "points" })).gaps).toEqual([
      { from: T0, to: T0 + 3 * 60_000, status: "open", restored: 0 },
    ]);
  });

  it("enforces per-owner upload quotas on /v1/telemetry/chunks", async () => {
    vi.stubEnv("DRIVIO_UPLOAD_REQUESTS_PER_MIN", "2");
    const t = setup();
    const { userId, as } = await drivioUser(t);

    const r1 = await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, T0, T0 + 2_000, { chunkIndex: 0, chunkId: "c0" }),
    );
    expect(r1.status).toBe(201);
    const r2 = await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, T0 + 2_000, T0 + 4_000, { chunkIndex: 1, chunkId: "c1" }),
    );
    expect(r2.status).toBe(201);
    const r3 = await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, T0 + 4_000, T0 + 6_000, { chunkIndex: 2, chunkId: "c2" }),
    );
    expect(r3.status).toBe(429);
    expect(Number(r3.headers.get("retry-after"))).toBeGreaterThan(0);
  });

  it("keep unknown issuers out of DriVio's own stream and archive", async () => {
    const t = setup();
    const external = t.withIdentity({
      issuer: otherIssuer,
      subject: "user-a",
      tokenIdentifier: `${otherIssuer}|user-a`,
    });
    await expect(
      external.mutation(api.streams.publish, { streamId: "s", kinds: ["points"], points: [] }),
    ).rejects.toThrow("Sign in");
    expect(
      (await external.fetch("/v1/telemetry/chunks", await chunkRequest("user-a", T0, T0 + 1000)))
        .status,
    ).toBe(403);
  });
});

describe("ARCHIVE_PERIOD and retention", () => {
  it("parses periods and ignores invalid values", () => {
    expect(parseArchivePeriod(undefined)).toBeNull();
    expect(parseArchivePeriod("")).toBeNull();
    expect(parseArchivePeriod("30d")).toBe(30 * 86_400_000);
    expect(parseArchivePeriod("12h")).toBe(12 * 3_600_000);
    expect(parseArchivePeriod("90000")).toBe(90_000);
    expect(parseArchivePeriod("one year")).toBeNull();
    expect(parseArchivePeriod("-5d")).toBeNull();
  });

  it("deletes old stream children with ended streams and purges stale unclosed trips", async () => {
    vi.useFakeTimers();
    const oldTime = Date.UTC(2026, 0, 1, 8, 0, 0);
    vi.setSystemTime(oldTime);
    const t = setup();
    const { userId, as } = await drivioUser(t);

    // Ended stream with a child point whose timestamp is newer than endedAt (must still be cleaned, not orphaned).
    await as.mutation(api.streams.publish, {
      streamId: "old-stream",
      kinds: ["points"],
      points: [livePoint(oldTime)],
    });
    await as.mutation(api.streams.close, { streamId: "old-stream" });

    // Stale unclosed trip (no tripManifest uploaded).
    const upload = await as.fetch(
      "/v1/telemetry/chunks",
      await chunkRequest(userId, oldTime, oldTime + 2_000, { tripId: "stale-open-trip" }),
    );
    expect(upload.status).toBe(201);

    // Move clock forward 40 days and add a recent stream point.
    const now = oldTime + 40 * 86_400_000;
    vi.setSystemTime(now);
    await as.mutation(api.streams.publish, {
      streamId: "new-stream",
      kinds: ["points"],
      points: [livePoint(now)],
    });

    expect(await t.mutation(internal.retention.purge, {})).toEqual({ deleted: 0, cutoff: null });
    vi.stubEnv("ARCHIVE_PERIOD", "not a period");
    expect(await t.mutation(internal.retention.purge, {})).toEqual({ deleted: 0, cutoff: null });

    vi.stubEnv("ARCHIVE_PERIOD", "30d");
    const result = await t.mutation(internal.retention.purge, {});
    expect(result.deleted).toBeGreaterThanOrEqual(3);

    const remainingStreams = await t.run((ctx) => ctx.db.query("streams").collect());
    expect(remainingStreams.map((s) => s.streamId)).toEqual(["new-stream"]);
    const remainingPoints = await t.run((ctx) => ctx.db.query("streamPoints").collect());
    expect(remainingPoints).toHaveLength(1);
    expect(remainingPoints[0].t).toBe(now);
    expect(await t.run((ctx) => ctx.db.query("trips").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("chunks").collect())).toEqual([]);
  });
});

describe("DTL1 TypeScript decoder validation", () => {
  it("rejects unknown chunkType enum index", () => {
    // DTL1 magic + schemaVersion=1 + chunkType=99
    const invalid = new Uint8Array([0x44, 0x54, 0x4c, 0x31, 0x01, 0x63]);
    expect(() => decodeTelemetryChunk(invalid)).toThrow(/Unknown telemetry chunk type/);
  });
});
