import type { PublicHttpAction } from "convex/server";
import type { MutationCtx } from "./_generated/server";

/** A chunk found in an app's archive, ready to download and verify. */
export type ArchivedChunk = {
  startedAtMs: number;
  endedAtMs: number;
  checksumSha256: string;
  download(): Promise<ArrayBuffer>;
};

/** Where an app keeps its archives, for stream backfill. Null when not configured. */
export type ArchiveSource = {
  find(owner: string, from: number, to: number): Promise<ArchivedChunk[] | null>;
};

/**
 * Extension contract for applications mounted on a DriVio Convex host deployment.
 * This public repository ships with no private applications mounted (`apps = []`);
 * multi-app deployments (for example `drivio-platform`) mount app components and
 * register them in their own `convex/apps.ts`.
 */
export type DrivioApp = {
  name: string;
  routes: { path: string; handler: PublicHttpAction }[];
  archiveSource?: () => ArchiveSource;
  purge?: (
    ctx: MutationCtx,
    cutoff: number,
  ) => Promise<{ deleted: number; hasMore?: boolean }>;
};

export const apps: DrivioApp[] = [];

export function archiveSourceFor(app: string) {
  return apps.find((candidate) => candidate.name === app)?.archiveSource?.() ?? null;
}
