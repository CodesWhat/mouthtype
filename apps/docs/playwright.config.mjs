import { defineConfig, devices } from "@playwright/test";

// Smoke tests run against the built static export (out/), served by scripts/serve-export.mjs
// so pages load under the same headers and CSP as production. Build first: npm run build.
const port = 4178;

// Unload-time beacons (pageleave, vitals) are sent after the page is gone, past Playwright's
// route(), so they reach the real ingestion host and land in the production project. Resolve the
// host to loopback so nothing can leave the machine. WebKit has no equivalent switch.
const INGESTION_HOST = "e.codeswhat.com";

export default defineConfig({
  testDir: "./e2e",
  fullyParallel: true,
  workers: process.env.CI ? 2 : 1,
  reporter: "list",
  use: {
    baseURL: `http://127.0.0.1:${port}`,
    headless: true,
  },
  projects: [
    {
      name: "chromium",
      use: {
        ...devices["Desktop Chrome"],
        launchOptions: { args: [`--host-resolver-rules=MAP ${INGESTION_HOST} 127.0.0.1`] },
      },
    },
    { name: "webkit", use: { ...devices["Desktop Safari"] } },
    {
      name: "firefox",
      use: {
        ...devices["Desktop Firefox"],
        launchOptions: { firefoxUserPrefs: { "network.dns.localDomains": INGESTION_HOST } },
      },
    },
  ],
  webServer: {
    command: `node scripts/serve-export.mjs ${port}`,
    url: `http://127.0.0.1:${port}/`,
    reuseExistingServer: false,
    timeout: 15000,
  },
});
