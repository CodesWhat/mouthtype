import { defineConfig, devices } from "@playwright/test";

// Unload-time beacons (pageleave, vitals) are sent after the page is gone, past Playwright's
// route(), so they reach the real ingestion host and land in the production project. Resolve the
// host to loopback so nothing can leave the machine. WebKit has no equivalent switch.
const INGESTION_HOST = "e.codeswhat.com";

export default defineConfig({
  testDir: "./tests",
  fullyParallel: true,
  workers: process.env.CI ? 2 : 1,
  reporter: "list",
  use: {
    baseURL: "http://127.0.0.1:4177",
    headless: true,
  },
  projects: [
    {
      name: "chromium",
      use: {
        ...devices["Desktop Chrome"],
        launchOptions: {
          executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH,
          args: [`--host-resolver-rules=MAP ${INGESTION_HOST} 127.0.0.1`],
        },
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
    command: "npm run preview -- --host 127.0.0.1 --port 4177 --strictPort",
    url: "http://127.0.0.1:4177",
    reuseExistingServer: false,
    timeout: 15000,
  },
});
