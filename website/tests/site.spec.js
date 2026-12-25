import { test, expect, textContrast } from "./fixtures.js";

for (const [choice, title, tagline] of [
  [0, "Words, straight", "SOFTWARE FOR SAYING THINGS"],
  [0.99, "Say it.", "FROM YOUR HEAD. THROUGH YOUR MOUTH."],
]) {
  test(`headline stays fixed after loading ${title}`, async ({ page }) => {
    await page.addInitScript((value) => {
      Math.random = () => value;
    }, choice);
    await page.clock.install();
    await page.goto("/");
    await expect(page.locator("h1")).toContainText(title);
    await expect(page.locator("#hero-tagline")).toHaveText(tagline);
    await expect(page.locator("#headline-control, .orbit")).toHaveCount(0);
    await page.clock.fastForward(60000);
    await expect(page.locator("h1")).toContainText(title);
    await page.reload();
    await expect(page.locator("h1")).toContainText(title);
  });
}

test("real pill assets and prepared cleanup example work", async ({ page }) => {
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  await page.goto("/");
  await expect(page.locator("#pill-preview")).toHaveAttribute(
    "src",
    /classic-recording/,
  );
  await page.getByLabel("Hi-Fi", { exact: true }).check();
  await expect(page.locator("#pill-preview")).toHaveAttribute(
    "src",
    /hifi-recording/,
  );
  await expect(page.locator("#pill-preview")).toHaveJSProperty(
    "naturalWidth",
    1020,
  );
  await page.getByRole("button", { name: "As spoken", exact: true }).click();
  await expect(page.locator("#example-text")).toContainText("um send");
  await page.getByRole("button", { name: "Cleaned up", exact: true }).click();
  await expect(page.locator("#example-text")).toHaveText(
    "Send the mockups to Sean before Friday.",
  );
  await expect(page.locator("#example-note")).toContainText(
    "Saved spelling applied.",
  );
  expect(errors).toEqual([]);
});

for (const width of [1440, 768, 390, 320]) {
  test(`layout and local links fit at ${width}px`, async ({
    page,
  }, testInfo) => {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.setViewportSize({ width, height: 900 });
    await page.goto("/");
    await page.evaluate(() => document.fonts.ready);
    expect(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
    ).toBe(true);
    expect(
      await page.locator(".edition, .feature-steps, #preview-note").count(),
    ).toBe(0);
    const brokenLinks = await page
      .locator('a[href^="#"]')
      .evaluateAll((links) =>
        links
          .map((link) => link.getAttribute("href"))
          .filter(
            (href) =>
              href.length > 1 && !document.getElementById(href.slice(1)),
          ),
      );
    expect(brokenLinks).toEqual([]);
    // Lazy pictures below the fold aren't fetched yet in every browser.
    await page
      .locator("img")
      .evaluateAll((images) =>
        Promise.all(
          images.map((image) => {
            image.loading = "eager";
            return image.decode().catch(() => {});
          }),
        ),
      );
    expect(
      await page
        .locator("img")
        .evaluateAll((images) =>
          images.every((image) => image.complete && image.naturalWidth > 0),
        ),
    ).toBe(true);
    await page.screenshot({
      path: testInfo.outputPath("page.png"),
      fullPage: true,
    });
  });
}

test("production response applies the deployment policy", async ({
  request,
}) => {
  const response = await request.get("/");
  expect(response.status()).toBe(200);
  expect(response.headers()["content-security-policy"]).toContain(
    "script-src 'self'",
  );
  expect(response.headers()["permissions-policy"]).toContain("microphone=()");
  expect(response.headers()["x-content-type-options"]).toBe("nosniff");
});

for (const width of [320, 390, 1360]) {
  test(`hero labels example paces on screen at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 880 });
    await page.goto("/");
    const preview = page.locator(".product-preview");
    await preview.scrollIntoViewIfNeeded();
    await expect(preview).toHaveAttribute("data-demo", "running");
    for (const text of ["Example speaking · 150 WPM", "Example typing · 40 WPM"]) {
      const label = preview.getByText(text, { exact: true });
      await expect(label).toBeInViewport();
      expect(await label.evaluate((element) => {
        const range = document.createRange();
        range.selectNodeContents(element);
        const textBox = range.getBoundingClientRect();
        const labelBox = element.getBoundingClientRect();
        return textBox.right <= labelBox.right && textBox.bottom <= labelBox.bottom;
      })).toBe(true);
    }
  });
}

test("hero cycles examples at labelled paces without moving its layout", async ({
  page,
}, testInfo) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await page.clock.install();
  await page.goto("/");
  await page.locator(".product-preview").scrollIntoViewIfNeeded();
  await expect(page.locator("#voice-copy")).toBeVisible();
  await expect(page.locator(".voice-lane .pace-label")).toContainText("150 WPM");
  await expect(page.locator(".typing-lane .pace-label")).toContainText("40 WPM");
  const regions = [".preview-paper", ".voice-lane", ".typing-lane", ".pill-slot", ".shortcut-hint", ".skin-controls"];
  const bounds = await Promise.all(regions.map((selector) => page.locator(selector).boundingBox()));
  await page.clock.runFor(3000);
  await expect(page.locator("#voice-copy")).toHaveText(
    "I'll send the first draft before lunch.",
  );
  expect((await page.locator("#typing-copy").innerText()).length).toBeLessThan(
    38,
  );
  await page.screenshot({
    path: testInfo.outputPath("pace-comparison.png"),
    fullPage: false,
  });
  await page.clock.runFor(8000);
  await expect(page.locator("#typing-copy")).toHaveText(
    "I'll send the first draft before lunch.",
  );
  await page.clock.runFor(5000);
  await expect(page.locator("#voice-copy")).not.toHaveText("I'll send the first draft before lunch.");
  await page.clock.runFor(20000);
  await expect(page.locator(".product-preview")).toHaveAttribute(
    "data-demo",
    "running",
  );
  expect(await Promise.all(regions.map((selector) => page.locator(selector).boundingBox()))).toEqual(bounds);
  await page.getByLabel("Hi-Fi", { exact: true }).check();
  expect(await Promise.all(regions.map((selector) => page.locator(selector).boundingBox()))).toEqual(bounds);
  const legend = await page.locator(".skin-controls legend").boundingBox();
  const controls = await page.locator(".skin-controls").boundingBox();
  expect(Math.abs(legend.x + legend.width / 2 - controls.x - controls.width / 2)).toBeLessThan(1);
  await expect(page.locator(".asset-caption")).toHaveCount(0);
});

test("principles move right continuously and stop for reduced motion", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await page.goto("/");
  const track = page.locator(".principles-track");
  await expect(track).toHaveCount(1);
  const positions = await track.evaluate(async (element) => {
    const animation = element.getAnimations()[0];
    animation.pause();
    animation.currentTime = 0;
    await new Promise(requestAnimationFrame);
    const before = element.getBoundingClientRect().x;
    animation.currentTime = 2000;
    await new Promise(requestAnimationFrame);
    return [before, element.getBoundingClientRect().x];
  });
  expect(positions[1]).toBeGreaterThan(positions[0] + 10);
  await expect(page.locator('.principles-group[aria-hidden="true"]')).toHaveCount(1);
  const groups = await page.locator(".principles-group").evaluateAll((elements) => elements.map((element) => element.getBoundingClientRect().width));
  expect(groups[0]).toBeCloseTo(groups[1], 3);
  expect((await track.boundingBox()).width).toBeCloseTo(groups[0] * 2, 2);
  await page.emulateMedia({ reducedMotion: "reduce" });
  await expect(track).toHaveCSS("animation-name", "none");
  await page.locator(".principles").scrollIntoViewIfNeeded();
  for (const title of ["On your machine.", "In your own words.", "Out of your way."]) {
    await expect(page.getByText(title, { exact: true }).first()).toBeInViewport();
  }
});

test("desktop pill choices use readable labels and larger click targets", async ({ page }) => {
  await page.setViewportSize({ width: 1360, height: 880 });
  await page.goto("/");
  const controls = page.locator(".skin-controls");
  const classic = controls.getByRole("radio", { name: "Classic", exact: true });
  const hifi = controls.getByRole("radio", { name: "Hi-Fi", exact: true });
  const label = controls.getByText("Hi-Fi", { exact: true }).locator("..");

  await expect(controls.locator("legend")).toHaveCSS("font-size", "10px");
  await expect(label).toHaveCSS("font-size", "14px");
  await expect(label).toHaveCSS("height", "40px");
  await expect(classic).toBeChecked();

  await label.click({ position: { x: 10, y: 5 } });
  await expect(hifi).toBeChecked();
  await expect(hifi).toBeFocused();
  await hifi.press("ArrowLeft");
  await expect(classic).toBeChecked();
});

test("mobile example cycles and both skins keep their reserved space", async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 950 });
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await page.clock.install();
  await page.goto("/");
  await page.evaluate(() => document.fonts.ready);
  await page.locator(".product-preview").scrollIntoViewIfNeeded();
  const paper = await page.locator(".preview-paper").boundingBox();
  const controls = await page.locator(".skin-controls").boundingBox();
  const initialScroll = await page.evaluate(() => scrollY);
  for (const step of [3000, 12500, 12500]) {
    await page.clock.runFor(step);
    const fits = await page.locator(".pace-lane p").evaluateAll((elements) =>
      elements.every((element) => element.scrollHeight <= element.clientHeight && element.scrollWidth <= element.clientWidth));
    expect(fits).toBe(true);
    expect(await page.locator(".preview-paper").boundingBox()).toEqual(paper);
  }
  await page.getByLabel("Hi-Fi", { exact: true }).check();
  const after = await page.locator(".skin-controls").boundingBox();
  expect(after.y + await page.evaluate(() => scrollY)).toEqual(controls.y + initialScroll);
  expect({ ...after, y: controls.y }).toEqual(controls);
});

test("reduced motion shows the finished comparison without animation", async ({
  page,
}) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await page.goto("/");
  await expect(page.locator(".product-preview")).toHaveAttribute(
    "data-demo",
    "complete",
  );
  await expect(page.locator("#voice-copy")).toHaveText(
    "I'll send the first draft before lunch.",
  );
  await expect(page.locator("#typing-copy")).toHaveText(
    "I'll send the first draft before lunch.",
  );
  const pill = await page.locator("#pill-preview").boundingBox();
  const typed = await page.locator("#typing-copy").boundingBox();
  expect(pill.y - typed.y - typed.height).toBeGreaterThanOrEqual(0);
  const hint = await page.locator(".shortcut-hint").boundingBox();
  expect(hint.y - pill.y - pill.height).toBeGreaterThanOrEqual(18);
  const key = await page.locator(".shortcut-hint kbd").boundingBox();
  const label = await page.locator(".shortcut-hint span").boundingBox();
  expect(key.x + key.width).toBeLessThan(label.x);
});

test("a pending hero still starts after returning from page cache", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 200 });
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await page.goto("/");
  await expect(page.locator("#voice-copy")).toHaveText("");
  await page.evaluate(() => {
    dispatchEvent(new PageTransitionEvent("pagehide", { persisted: true }));
  });
  await expect(page.locator("#voice-copy")).toHaveText("");
  await page.evaluate(() => {
    dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true }));
  });
  await page.locator(".product-preview").scrollIntoViewIfNeeded();
  await expect(page.locator(".product-preview")).toHaveAttribute("data-demo", "running");
  await expect(page.locator("#voice-copy")).not.toHaveText("");
});

for (const width of [320, 390, 600]) {
  test(`alpha note stays compact and square at ${width}px`, async ({ page }, testInfo) => {
    await page.setViewportSize({ width, height: 900 });
    await page.goto('/');
    await page.evaluate(() => document.fonts.ready);
    const note = await page.locator('.alpha-stamp').filter({ hasText: 'macOS 26+' }).boundingBox();
    expect(note.width).toBeLessThan(180);
    expect(note.height / note.width).toBeGreaterThan(0.95);
    expect(note.height / note.width).toBeLessThan(1.05);
    expect(Math.abs(note.x + note.width / 2 - width / 2)).toBeLessThan(2);
    await page.locator('.alpha-section').screenshot({ path: testInfo.outputPath('alpha-note.png') });
  });
}

test("Linux preview links to source setup and feedback", async ({ page }) => {
  await page.goto("/");
  const status = page.getByRole("region", { name: "Still finding its voice." });
  await expect(status.getByText("Linux preview")).toBeVisible();
  await expect(status.getByText(/Arch\/Omarchy/)).toContainText("Source install");
  await expect(status.getByRole("link", { name: "Share feedback" })).toHaveAttribute(
    "href",
    "https://github.com/CodesWhat/mouthtype/issues/new/choose",
  );
  await status.getByRole("link", { name: "Try on Linux" }).click();
  await expect(page.getByRole("heading", { name: "Mouthtype for Linux." })).toBeVisible();
});

test("hero menu bar mouth renders, animates and holds still under reduced motion", async ({
  page,
}) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await page.goto("/");
  const mouth = page.locator(".menubar-mouth");
  await expect(mouth).toBeVisible();
  expect(await mouth.boundingBox()).toMatchObject({ width: 16, height: 15 });
  const sprite = await page.request.get("/assets/menubar-mouth-sprite@2x.png");
  expect(sprite.ok()).toBe(true);
  const seen = new Set();
  for (let i = 0; i < 30; i += 1) {
    seen.add(await mouth.getAttribute("data-frame"));
    await page.waitForTimeout(70);
  }
  expect(seen.size).toBeGreaterThan(2);

  await page.emulateMedia({ reducedMotion: "reduce" });
  await expect(mouth).toHaveAttribute("data-frame", "0");
  await page.waitForTimeout(800);
  await expect(mouth).toHaveAttribute("data-frame", "0");
});

test("hero menu bar mouth does not shift the hero layout", async ({ page }) => {
  await page.setViewportSize({ width: 360, height: 800 });
  await page.goto("/");
  const bar = page.locator(".menubar");
  const before = await bar.boundingBox();
  await page.waitForTimeout(600);
  expect(await bar.boundingBox()).toEqual(before);
  expect(before.x + before.width).toBeLessThanOrEqual(360);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(360);
});

// IntersectionObserver callbacks are delivered on the next rendering update in
// real time, outside the fake clock. Wait for one so the card's own observer
// (registered earlier, notified first) has armed the cycle before runFor.
async function scrollCardIntoView(page) {
  const card = page.locator("#demo .example");
  await card.scrollIntoViewIfNeeded();
  await card.evaluate(
    (el) =>
      new Promise((resolve) => {
        const probe = new IntersectionObserver(
          ([entry]) => {
            if (!entry.isIntersecting) return;
            probe.disconnect();
            resolve();
          },
          { threshold: 0.4 },
        );
        probe.observe(el);
      }),
  );
}

test("example card auto-alternates until the user touches it", async ({ page }) => {
  await page.clock.install();
  await page.goto("/");
  const text = page.locator("#example-text");
  await scrollCardIntoView(page);
  await expect(text).toContainText("Send the mockups");
  await page.clock.runFor(6000 + 400);
  await expect(text).toContainText("um send");
  await page.clock.runFor(6000 + 400);
  await expect(text).toContainText("Send the mockups");
  await expect(text.locator("mark")).toHaveText("Sean");
  await expect(page.locator("#example-live")).toHaveText("");
  await page.locator(".compare-switch button[data-copy=heard]").hover();
  await page.clock.runFor(20000);
  await expect(text).toContainText("Send the mockups");
  await page.getByRole("button", { name: "As spoken", exact: true }).click();
  await page.clock.runFor(500);
  await expect(page.locator("#example-live")).toContainText("As spoken");
  await expect(text).toContainText("um send");
});

test("example card does not auto-cycle with reduced motion", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await page.clock.install();
  await page.goto("/");
  await page.locator("#demo .example").scrollIntoViewIfNeeded();
  await page.clock.runFor(20000);
  await expect(page.locator("#example-text")).toContainText("Send the mockups");
});

test("example card does not cycle while offscreen", async ({ page }) => {
  await page.clock.install();
  await page.goto("/");
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.clock.runFor(20000);
  await page.locator("#demo .example").scrollIntoViewIfNeeded();
  await expect(page.locator("#example-text")).toContainText("Send the mockups");
});

test("primary buttons use the highlight lime with dark ink", async ({ page }) => {
  await page.goto("/");
  const button = page.locator("a.primary").first();
  await expect(button).toHaveCSS("background-color", "rgb(211, 229, 139)");
  await expect(button).toHaveCSS("color", "rgb(17, 24, 39)");
});

// WCAG 1.4.11: a focus ring needs 3:1 against whatever it is drawn over.
function focusRingContrast(element) {
  const parse = (color) => {
    const [r, g, b, a = 1] = color.match(/\d+(?:\.\d+)?/g).map(Number);
    return { rgb: [r, g, b], a };
  };
  const luminance = (rgb) => {
    const linear = rgb.map((channel) => {
      const value = channel / 255;
      return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
  };
  const backgroundAt = (x, y) => {
    const layers = [];
    for (const node of document.elementsFromPoint(x, y)) {
      // Hit testing also reports enlarged ::after hit areas, which paint nothing there.
      const { left, right, top, bottom } = node.getBoundingClientRect();
      if (x < left || x > right || y < top || y > bottom) continue;
      const layer = parse(getComputedStyle(node).backgroundColor);
      if (layer.a > 0) layers.push(layer);
      if (layer.a === 1) break;
    }
    return layers.reduceRight(
      (under, { rgb, a }) => rgb.map((channel, i) => channel * a + under[i] * (1 - a)),
      [255, 255, 255],
    );
  };

  element.scrollIntoView({ block: "center", behavior: "instant" });
  const style = getComputedStyle(element);
  const name = `${element.tagName.toLowerCase()}.${element.className} "${element.textContent.trim().slice(0, 30)}"`;
  if (style.outlineStyle === "none") return { name, ratio: 0 };
  const ring = luminance(parse(style.outlineColor).rgb);
  const reach = parseFloat(style.outlineOffset) + parseFloat(style.outlineWidth) / 2;
  const box = element.getBoundingClientRect();
  const ratios = [0.1, 0.3, 0.5, 0.7, 0.9]
    .flatMap((at) => [
      [box.left + box.width * at, box.top - reach],
      [box.left + box.width * at, box.bottom + reach],
      [box.left - reach, box.top + box.height * at],
      [box.right + reach, box.top + box.height * at],
    ])
    .filter(([x, y]) => x >= 0 && y >= 0 && x < innerWidth && y < innerHeight)
    .map(([x, y]) => {
      const under = luminance(backgroundAt(x, y));
      return (Math.max(ring, under) + 0.05) / (Math.min(ring, under) + 0.05);
    });
  return { name, ratio: ratios.length ? Math.min(...ratios) : 0 };
}

// WebKit leaves links out of the Tab order, so there each element is focused directly after a key
// press, which still matches :focus-visible. Chromium and Firefox are walked with Tab.
async function ringsOnPage(page, browserName) {
  const rings = [];
  if (browserName === "webkit") {
    await page.keyboard.press("Shift");
    const focusable = page.locator(
      'a[href], button:enabled, input:enabled, textarea:enabled, summary, [tabindex]:not([tabindex="-1"])',
    );
    for (const element of await focusable.filter({ visible: true }).all()) {
      await element.focus();
      expect(await element.evaluate((node) => node.matches(":focus-visible"))).toBe(true);
      rings.push(await element.evaluate(focusRingContrast));
    }
    return rings;
  }
  for (let step = 0; step < 200; step += 1) {
    await page.keyboard.press("Tab");
    const element = page.locator("*:focus");
    if ((await element.count()) === 0) break;
    if (await element.evaluate((node) => node.dataset.ringSeen === "true")) break;
    await element.evaluate((node) => (node.dataset.ringSeen = "true"));
    rings.push(await element.evaluate(focusRingContrast));
  }
  return rings;
}

for (const [path, width] of [
  ["/", 1280],
  ["/", 390],
  ["/start/", 1280],
  ["/download/", 1280],
  ["/linux/", 1280],
  ["/why-mouthtype/", 1280],
  ["/compare/", 1280],
  ["/compare/apple-dictation/", 1280],
  ["/compare/wispr-flow/", 1280],
]) {
  test(`focus rings reach 3:1 on ${path} at ${width}px`, async ({ page, browserName }) => {
    await page.setViewportSize({ width, height: 720 });
    await page.goto(path);
    await page.evaluate(() => document.fonts.ready);
    const rings = await ringsOnPage(page, browserName);
    if (path === "/") {
      await page.locator("#wpm-type-start").press("Enter");
      await expect(page.locator("#wpm-input")).toBeFocused({ timeout: 10000 });
      rings.push(await page.locator("#wpm-input").evaluate(focusRingContrast));
    }
    expect(rings.length).toBeGreaterThan(5);
    expect(rings.filter(({ ratio }) => ratio < 3)).toEqual([]);
  });
}

for (const [path, width] of [
  ["/", 1280],
  ["/", 390],
  ["/start/", 1280],
  ["/download/", 1280],
  ["/linux/", 1280],
  ["/why-mouthtype/", 1280],
  ["/compare/", 1280],
  ["/compare/apple-dictation/", 1280],
  ["/compare/wispr-flow/", 1280],
]) {
  test(`text meets contrast on ${path} at ${width}px`, async ({ page }) => {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.setViewportSize({ width, height: 720 });
    await page.goto(path);
    await page.evaluate(() => document.fonts.ready);
    const results = await page.locator("body").evaluate(textContrast);
    expect(results.length).toBeGreaterThan(10);
    expect(results.filter(({ ratio, needed }) => ratio < needed)).toEqual([]);
  });
}

for (const [width, picture] of [
  [1440, /home-window-(1430|2860)\.webp$/],
  [390, /home-phone\.webp$/],
]) {
  test(`the Home picture sits under the hero and can be read at ${width}px`, async ({ page }) => {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.setViewportSize({ width, height: 900 });
    await page.goto("/");
    await page.evaluate(() => document.fonts.ready);
    await expect(page.locator(".hero + #takes")).toHaveCount(1);
    const heading = page.locator("#takes-title");
    await expect(heading).toHaveText(/Your takes, saved\s*on your Mac\./);
    const lines = await heading.evaluate(
      (element) => Math.round(element.getBoundingClientRect().height / parseFloat(getComputedStyle(element).lineHeight)),
    );
    expect(lines).toBe(2);
    const image = page.locator("#takes img");
    await expect(image).toHaveAttribute("loading", "lazy");
    await expect(image).toHaveAttribute("alt", /Home page: recent takes/);
    await image.scrollIntoViewIfNeeded();
    await expect.poll(() => image.evaluate((element) => element.currentSrc)).toMatch(picture);
    await expect.poll(() => image.evaluate((element) => element.complete && element.naturalWidth > 0)).toBe(true);
    // The space is held from width and height, so the loaded picture has the shape the page reserved.
    const shape = await image.evaluate((element) => {
      const box = element.getBoundingClientRect();
      return { drawn: box.width / box.height, file: element.naturalWidth / element.naturalHeight, width: box.width };
    });
    expect(Math.abs(shape.drawn - shape.file)).toBeLessThan(0.01);
    expect(shape.width).toBeGreaterThan(width < 600 ? 300 : 1200);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  });
}
