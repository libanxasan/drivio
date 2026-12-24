import batchedReplay from "@convex-dev/batched-replay/convex.config.js";
import geospatial from "@convex-dev/geospatial/convex.config.js";
import { defineApp } from "convex/server";

/**
 * DriVio's standalone telemetry deployment. Holds archived chunks, nearby
 * search, replay, and the live stream with backfill. Multi-app deployments
 * (such as mounting private application components alongside DriVio) live in
 * a separate host repository (for example `drivio-platform`) that depends on
 * this repository without creating a circular submodule.
 */
const app = defineApp();
app.use(geospatial);
app.use(batchedReplay);

export default app;
