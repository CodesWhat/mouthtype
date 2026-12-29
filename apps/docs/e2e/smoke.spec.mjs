import { expect, test } from "@playwright/test";
import { measureFocusRing } from "./focus-ring.mjs";

const GUIDE = "/dictating/";

// Fails any test that logs a console error, throws a page error or loads a failed request.
test.beforeEach(({ page }) => {
  const problems = [];
  page.on("console", (message) => {
    if (message.type() === "error") problems.push(`console: ${message.text()}`);
  });
  page.on("pageerror", (error) => problems.push(`pageerror: ${error.message}`));
  // ERR_ABORTED is a navigation or link prefetch cancelled on purpose, not a failure.
  page.on("requestfailed", (request) => {
    const reason = request.failure()?.errorText ?? "";
    if (!/ABORTED|cancelled|aborted/i.test(reason))
      problems.push(`requestfailed: ${request.url()} ${reason}`);
  });
  page.problems = problems;
});

test.afterEach(({ page }) => {
  expect(page.problems).toEqual([]);
});

test("home page renders with canonical and og:image", async ({ page }) => {
  await page.goto("/");
  await expect(page.getByRole("heading", { level: 1 }).first()).toBeVisible();
  await expect(page.locator('link[rel="canonical"]')).toHaveAttribute(
    "href",
    "https://docs.mouthtype.app/",
  );
  await expect(page.locator('meta[property="og:image"]')).toHaveAttribute(
    "content",
    /^https:\/\/mouthtype\.app\/social\/.+\.png$/,
  );
});

test("a guide renders with canonical and og:image", async ({ page }) => {
  await page.goto(GUIDE);
  await expect(page.getByRole("heading", { level: 1 }).first()).toBeVisible();
  await expect(page.locator('link[rel="canonical"]')).toHaveAttribute(
    "href",
    `https://docs.mouthtype.app${GUIDE}`,
  );
  await expect(page.locator('meta[property="og:image"]')).toHaveAttribute(
    "content",
    /^https:\/\/mouthtype\.app\/social\/.+\.png$/,
  );
});

test("sidebar navigation reaches a guide from the home page", async ({ page, isMobile }) => {
  test.skip(isMobile, "the sidebar is a drawer on small viewports; covered by the phone test");
  await page.goto("/");
  await page.getByRole("complementary").locator(`a[href="${GUIDE}"]`).click();
  await expect(page).toHaveURL(new RegExp(`${GUIDE}$`));
  await expect(page.getByRole("heading", { level: 1 }).first()).toBeVisible();
});

test.describe("phone viewport", () => {
  test.use({ viewport: { width: 390, height: 780 } });

  test("the sidebar drawer opens, navigates and closes", async ({ page }) => {
    await page.goto("/");
    const drawer = page.locator("#nd-sidebar-mobile");
    const link = drawer.locator(`a[href="${GUIDE}"]`);
    const open = page.getByRole("button", { name: "Open Sidebar" }).first();
    await expect(drawer).toHaveAttribute("data-state", "closed");

    await open.click();
    await expect(drawer).toHaveAttribute("data-state", "open");
    await expect(link).toBeInViewport();

    await drawer.getByRole("button", { name: "Close Sidebar" }).click();
    await expect(drawer).toHaveAttribute("data-state", "closed");
    // The drawer stays visible through its exit animation, then gets visibility:hidden in place
    // (it is not moved off-screen), so toBeInViewport can't tell closed from open. Hidden is the
    // real end state, and toBeHidden retries until the animation finishes.
    await expect(drawer).toBeHidden();
    await expect(link).toBeHidden();

    await open.click();
    await expect(drawer).toHaveAttribute("data-state", "open");
    await expect(link).toBeVisible();
    await link.click();
    await expect(page).toHaveURL(new RegExp(`${GUIDE}$`));
    await expect(drawer).toBeHidden();
    await expect(page.getByRole("heading", { level: 1 }).first()).toBeVisible();
    await expect(open).toBeVisible();
  });

  test("the page does not scroll sideways", async ({ page }) => {
    await page.goto(GUIDE);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(
      true,
    );
  });
});

test("search opens, finds a page and closes", async ({ page }) => {
  await page.goto("/");
  await page
    .getByRole("button", { name: /search/i })
    .locator("visible=true")
    .first()
    .click();
  const dialog = page.getByRole("dialog");
  await expect(dialog).toBeVisible();
  await dialog.getByRole("combobox", { name: "Search" }).fill("dictation");
  await expect(dialog.getByRole("option").first()).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
});

for (const [colorScheme, route] of [
  ["light", "/dictionary/"],
  ["dark", "/automation/url-scheme-and-cli/"],
]) {
  test.describe(`${colorScheme} code highlighting`, () => {
    test.use({ colorScheme });

    test("the code text meets WCAG AA contrast", async ({ page }) => {
      await page.goto(route);
      await expect(page.locator("html")).toHaveClass(new RegExp(`\\b${colorScheme}\\b`));
      const ratios = await page.locator("figure.shiki code span[style]").evaluateAll((spans) => {
        function luminance(color) {
          const rgb = color
            .match(/\d+(?:\.\d+)?/g)
            .slice(0, 3)
            .map(Number);
          const linear = rgb.map((channel) => {
            const value = channel / 255;
            return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
          });
          return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
        }

        return spans
          .filter((span) => span.textContent.trim())
          .map((span) => {
            const foreground = luminance(getComputedStyle(span).color);
            const background = luminance(getComputedStyle(span.closest("figure")).backgroundColor);
            return (
              (Math.max(foreground, background) + 0.05) / (Math.min(foreground, background) + 0.05)
            );
          });
      });
      expect(ratios.length).toBeGreaterThan(0);
      expect(Math.min(...ratios)).toBeGreaterThanOrEqual(4.5);
    });
  });
}

// WCAG 1.4.11 asks 3:1 of a focus indicator. Measured from painted pixels, whatever draws it.
for (const colorScheme of ["light", "dark"]) {
  test.describe(`${colorScheme} focus rings`, () => {
    test.use({ colorScheme });

    async function check(page, controls) {
      const rings = {};
      for (const [name, locator] of Object.entries(controls)) {
        rings[name] = await measureFocusRing(page, locator.first());
      }
      const weak = Object.entries(rings).filter(
        ([, ring]) => !ring.focusVisible || ring.ratio < 3 || ring.sides < 0.9,
      );
      expect(weak).toEqual([]);
    }

    test("reach 3:1 on desktop controls", async ({ page }) => {
      await page.setViewportSize({ width: 1280, height: 800 });
      await page.goto("/automation/url-scheme-and-cli/", { waitUntil: "networkidle" });
      const sidebar = page.locator("#nd-sidebar");
      const article = page.locator("#nd-page");
      await check(page, {
        "search button": sidebar.locator("[data-search-full]"),
        "theme toggle": sidebar.getByRole("button", { name: /Switch to .* theme/ }),
        "collapse sidebar": sidebar.getByRole("button", { name: "Collapse Sidebar" }),
        "sidebar link": sidebar.getByRole("link", { name: "Download" }),
        "current sidebar link": sidebar.locator('a[data-active="true"]'),
        "sidebar folder": sidebar.getByRole("button", { name: "Privacy and data" }),
        "table of contents link": page.locator('#nd-toc a[href^="#"]'),
        "code copy button": article.getByRole("button", { name: "Copy Text" }),
        "code block": article.locator("figure [tabindex='0']"),
        "previous card": article.locator(':scope > div.grid a:has-text("Automation")'),
        "next card": article.locator(':scope > div.grid a:has-text("Editor hints")'),
      });
      await page.goto("/dictating/", { waitUntil: "networkidle" });
      await check(page, { "link in body text": page.locator(".prose p a") });
    });

    test("reach 3:1 in the narrow window contents list", async ({ page }) => {
      await page.setViewportSize({ width: 900, height: 800 });
      await page.goto("/automation/url-scheme-and-cli/", { waitUntil: "networkidle" });
      await page.locator("#nd-tocnav button, header button[aria-expanded]").last().press("Enter");
      await check(page, {
        "contents link": page.locator('[data-toc-popover-content] a[href^="#"]'),
      });
    });

    test("reach 3:1 on the phone menu", async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 780 });
      await page.goto("/dictating/", { waitUntil: "networkidle" });
      const open = page.getByRole("button", { name: "Open Sidebar" });
      await check(page, {
        "menu button": open,
        "search icon": page.locator("#nd-subnav").getByRole("button", { name: "Open Search" }),
      });
      // By keyboard: after a mouse click WebKit and Firefox stop matching :focus-visible.
      await open.first().press("Enter");
      const drawer = page.locator("#nd-sidebar-mobile");
      await expect(drawer).toHaveAttribute("data-state", "open");
      await check(page, {
        "close button": drawer.getByRole("button", { name: "Close Sidebar" }),
        "drawer link": drawer.getByRole("link", { name: "Download" }),
        "drawer folder": drawer.getByRole("button", { name: "Privacy and data" }),
      });
    });
  });
}

const NOTICE =
  "This site uses cookieless PostHog analytics to record page views and exits with the referring domain, download, source and GitHub link clicks, and page performance. It's off if your browser sends Do Not Track or Global Privacy Control. To count daily visitors, PostHog hashes your IP address and browser's user agent with a salt that changes every day, and doesn't keep either one with the event.";

for (const [width, colorScheme] of [
  [1360, "light"],
  [1360, "dark"],
  [390, "light"],
  [390, "dark"],
]) {
  test.describe(`analytics notice, ${width}px ${colorScheme}`, () => {
    test.use({ viewport: { width, height: 800 }, colorScheme });

    const notices = (page) => page.getByText("PostHog analytics").locator("visible=true");
    const fitsWidth = (page) =>
      page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth);

    test("a docs page shows the notice once at the bottom or in the sidebar", async ({ page }) => {
      await page.goto(GUIDE);
      await expect(notices(page)).toHaveCount(1);
      await notices(page).scrollIntoViewIfNeeded();
      await expect(notices(page)).toBeInViewport({ ratio: 1 });
      await expect(notices(page)).toHaveText(NOTICE);
      expect(await fitsWidth(page)).toBe(true);
    });

    test("the 404 page links home and opens search", async ({ page }) => {
      await page.goto("/404.html");
      await expect(page.getByRole("link", { name: "Go to the docs home" })).toHaveAttribute(
        "href",
        "/",
      );
      await page.getByRole("button", { name: /Search the docs/ }).click();
      await expect(page.getByRole("dialog")).toBeVisible();
    });

    test("the 404 page shows the notice", async ({ page }) => {
      await page.goto("/404.html");
      await expect(notices(page)).toHaveCount(1);
      await expect(notices(page)).toHaveText(NOTICE);
      expect(await fitsWidth(page)).toBe(true);
    });

    test("the sidebar footer says what analytics records", async ({ page }) => {
      await page.goto("/");
      let sidebar = page.locator("#nd-sidebar");
      if (width < 768) {
        await page.getByRole("button", { name: "Open Sidebar" }).first().click();
        sidebar = page.locator("#nd-sidebar-mobile");
      }
      const note = sidebar.getByText("PostHog analytics");
      await expect(note).toBeInViewport({ ratio: 1 });
      await expect(note).toHaveText(NOTICE);
    });
  });
}
