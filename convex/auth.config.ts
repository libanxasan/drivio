import type { AuthConfig } from "convex/server";

// Convex Auth for DriVio's own clients. Multi-app host deployments append
// application token issuers in their own auth.config.ts.
export default {
  providers: [
    { domain: process.env.CONVEX_SITE_URL!, applicationID: "convex" },
  ],
} satisfies AuthConfig;
