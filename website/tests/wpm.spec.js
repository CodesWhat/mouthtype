import { test, expect, INGESTION_ORIGIN, textContrast } from "./fixtures.js";
import {
  DAILY_WRITING_MINUTES,
  ELITE_TYPIST_WPM,
  FOUNDER_BEST_WPM,
  SPEAKING_WPM,
  TYPING_WPM,
} from "../src/wpm-constants.js";
import {
  accuracy,
  countWords,
  grossWpm,
  isPlausible,
  minutesSaved,
  netWpm,
  speakingWpm,
  speedup,
} from "../src/wpm-math.js";

const ORANGE = "rgb(168, 80, 15)";

// Math.random() of 0 always picks the first sentence, so runs are repeatable.
async function open(page, { random = 0, clock = true } = {}) {
  await page.addInitScript((value) => {
    Math.random = () => value;
  }, random);
  if (clock) await page.clock.install({ time: 0 });
  await page.goto("/");
  // Paused, so only fastForward moves time and the math is exact.
  if (clock) await page.clock.pauseAt(1000);
  await page.locator("#speed").scrollIntoViewIfNeeded();
  const target = await page.locator("#wpm-sentence").getAttribute("data-target");
  return target;
}

async function startTyping(page, { clock = true } = {}) {
  await page.getByRole("button", { name: "Start typing", exact: true }).click();
  if (clock) await page.clock.runFor(3000);
  await expect(page.getByLabel("Type the sentence above")).toBeFocused();
}

// Types the whole sentence so that it takes `ms` between first key and last.
async function typeIn(page, target, ms, { typo = false } = {}) {
  await startTyping(page);
  const box = page.getByLabel("Type the sentence above");
  await box.click();
  await page.keyboard.type(target[0]);
  await page.clock.fastForward(ms);
  if (typo) {
    await page.keyboard.type("##########");
    for (let i = 0; i < 10; i += 1) await page.keyboard.press("Backspace");
  }
  await page.keyboard.type(target.slice(1));
}

async function speakFor(page, ms) {
  await page.getByRole("button", { name: /^Start/ }).click();
  await page.clock.fastForward(ms);
  await page.getByRole("button", { name: /^Stop/ }).click();
}

test.describe("result math", () => {
  test("typing uses characters / 5 / minutes", () => {
    expect(grossWpm(300, 60000)).toBe(60);
    expect(grossWpm(150, 30000)).toBe(60);
    expect(grossWpm(10, 0)).toBe(0);
  });

  test("net WPM is gross scaled by accuracy", () => {
    expect(accuracy(100, 10)).toBeCloseTo(0.9);
    expect(accuracy(0, 0)).toBe(1);
    expect(accuracy(10, 20)).toBe(0);
    expect(netWpm(300, 60000, 100, 10)).toBeCloseTo(54);
  });

  test("speaking is words / minutes", () => {
    expect(speakingWpm(27, 10800)).toBeCloseTo(150);
    expect(countWords("one two  three ")).toBe(3);
    expect(countWords("   ")).toBe(0);
  });

  test("guards reject under 1 second and over 400 WPM", () => {
    expect(isPlausible(150, 999)).toBe(false);
    expect(isPlausible(150, 1000)).toBe(true);
    expect(isPlausible(400, 5000)).toBe(true);
    expect(isPlausible(401, 5000)).toBe(false);
    expect(isPlausible(NaN, 5000)).toBe(false);
  });

  test("speedup and minutes saved", () => {
    expect(speedup(152, 41)).toBeCloseTo(3.707, 2);
    expect(minutesSaved(152, 41)).toBeCloseTo(21.9, 1);
    expect(minutesSaved(150, 40)).toBeCloseTo(22);
    expect(minutesSaved(40, 150)).toBe(0);
    expect(minutesSaved(0, 40)).toBe(0);
    expect(DAILY_WRITING_MINUTES).toBe(30);
  });

  test("the hero uses the same averages", async ({ page }) => {
    await page.goto("/");
    await expect(page.locator(".voice-lane .pace-label")).toContainText(`${SPEAKING_WPM} WPM`);
    await expect(page.locator(".typing-lane .pace-label")).toContainText(`${TYPING_WPM} WPM`);
  });
});

test("the section is linkable at /#speed", async ({ page }) => {
  await page.goto("/#speed");
  await expect(page.locator("#speed")).toBeInViewport();
  await expect(page.getByRole("heading", { name: /Type it\./ })).toBeVisible();
});

test("the speed test has a distinct tool frame and typography from the prepared example", async ({ page }, testInfo) => {
  await open(page);
  const testCard = page.locator("#wpm-card");
  const example = page.locator("#demo .example");
  await expect(testCard.getByText("Your speed test", { exact: true })).toBeVisible();
  const background = (el) => getComputedStyle(el).backgroundColor;
  const font = (el) => getComputedStyle(el).fontFamily;
  expect(await testCard.locator("#wpm-main > .example-top").evaluate(background)).not.toBe(
    await example.locator(".example-top").evaluate(background),
  );
  expect(await page.locator("#wpm-sentence").evaluate(font)).not.toBe(
    await page.locator("#example-text").evaluate(font),
  );
  expect(await testCard.locator("#wpm-type-live strong").evaluate(font)).not.toBe(
    await page.locator("#example-text").evaluate(font),
  );
  await page.evaluate(() => document.fonts.ready);
  await testCard.screenshot({ path: testInfo.outputPath("speed-test-card.png"), animations: "disabled" });
  await example.screenshot({ path: testInfo.outputPath("illustrative-example.png"), animations: "disabled" });
});

test("Start typing counts down, focuses the input, and waits for the first key to time", async ({ page }) => {
  const target = await open(page);
  const start = page.getByRole("button", { name: "Start typing", exact: true });
  const box = page.getByLabel("Type the sentence above");
  const countdown = page.getByRole("status");
  await expect(start).toBeVisible();
  await expect(box).toBeDisabled();
  await start.click();
  await expect(start).toBeDisabled();
  await expect(countdown).toHaveText("Starting in 3…");
  await page.keyboard.type("early");
  await expect(box).toHaveValue("");
  await page.clock.runFor(1000);
  await expect(countdown).toHaveText("Starting in 2…");
  await page.clock.runFor(1000);
  await expect(countdown).toHaveText("Starting in 1…");
  await page.clock.runFor(999);
  await expect(box).toBeDisabled();
  await page.clock.runFor(1);
  await expect(countdown).toHaveText("Go!");
  await expect(start).toBeHidden();
  await expect(box).toBeEnabled();
  await expect(box).toBeFocused();
  await page.clock.fastForward(30000);
  await expect(page.locator("#wpm-type-live strong")).toHaveText("--");
  await page.keyboard.type(target[0]);
  await page.clock.fastForward(2000);
  await page.keyboard.type(target.slice(1, 10));
  await page.keyboard.press("Enter");
  await expect(page.locator("#wpm-type-live strong")).toHaveText("60");
  await expect(page.locator("#wpm-speak-panel")).toBeVisible();
});

test("leaving the typing step cancels its countdown without moving focus later", async ({ page }) => {
  await open(page);
  const start = page.getByRole("button", { name: "Start typing", exact: true });
  await start.click();
  await page.clock.runFor(1000);
  await page.getByRole("button", { name: "Speak", exact: true }).click();
  await page.clock.fastForward(5000);
  await expect(page.getByRole("button", { name: "Start", exact: true })).toBeFocused();
  await page.getByRole("button", { name: "Type", exact: true }).click();
  await expect(start).toBeEnabled();
  await expect(start).toBeFocused();
  await expect(page.getByLabel("Type the sentence above")).toBeDisabled();
  await expect(page.getByRole("status")).toBeHidden();
  await start.click();
  await expect(page.getByRole("status")).toHaveText("Starting in 3…");
  await page.clock.runFor(3000);
  await expect(page.getByLabel("Type the sentence above")).toBeFocused();
});

test("typing flow with real keystrokes shows live WPM and moves on to speaking", async ({ page }) => {
  const target = await open(page, { clock: false });
  await startTyping(page, { clock: false });
  const box = page.getByLabel("Type the sentence above");
  await box.click();
  await page.keyboard.type(target.slice(0, 20), { delay: 50 });
  await expect(page.locator("#wpm-type-live strong")).not.toHaveText("--");
  await expect(page.locator("#wpm-live")).toHaveText("");
  await page.keyboard.type(target.slice(20), { delay: 50 });
  await expect(page.locator("#wpm-speak-panel")).toBeVisible();
  await expect(page.locator("#wpm-live")).toContainText("Typing done");
  await page.getByRole("button", { name: "Type", exact: true }).click();
  const shown = Number(await page.locator("#wpm-type-live strong").textContent());
  // 50 ms per key is about 240 WPM, minus overhead.
  expect(shown).toBeGreaterThan(100);
  expect(shown).toBeLessThan(300);
});

test("typing marks right characters, and the wrong character the user typed in orange", async ({ page }) => {
  const target = await open(page);
  await startTyping(page);
  await page.getByLabel("Type the sentence above").click();
  const wrong = target[2] === "x" ? "z" : "x";
  await page.keyboard.type(target.slice(0, 2) + wrong);
  const chars = page.locator("#wpm-sentence i");
  await expect(chars.nth(0)).toHaveAttribute("data-ok", "");
  await expect(chars.nth(1)).toHaveAttribute("data-ok", "");
  const bad = chars.nth(2);
  await expect(bad).toHaveAttribute("data-bad", "");
  await expect(bad).toHaveText(wrong);
  await expect(bad).toHaveCSS("color", ORANGE);
  await expect(chars.nth(3)).toHaveAttribute("data-next", "");
  await page.keyboard.press("Backspace");
  await expect(chars.nth(2)).not.toHaveAttribute("data-bad", "");
  await expect(chars.nth(2)).toHaveText(target[2]);
});

for (const width of [390, 1440]) {
  test(`typed text wraps at spaces and stays inside the card at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    const target = await open(page);
    await startTyping(page);
    // A wrong letter for the first space, then on to just past a later one.
    const typed = `${target.slice(0, 1)}x${target.slice(2, target.indexOf(" ", 70) + 1)}`;
    await page.getByLabel("Type the sentence above").pressSequentially(typed);
    const layout = await page.locator("#wpm-sentence").evaluate((sentence) => {
      const edge = sentence.getBoundingClientRect();
      const chars = [...sentence.querySelectorAll("i")];
      const boxes = chars.map((char) => char.getBoundingClientRect());
      const broken = [];
      for (let i = 1; i < chars.length; i += 1) {
        const wrapped = boxes[i].top > boxes[i - 1].top + 1;
        if (wrapped && chars[i - 1].textContent !== " ") broken.push(i);
      }
      return {
        outside: boxes.filter((box) => box.left < edge.left - 1 || box.right > edge.right + 1).length,
        broken,
        // Letters are left out: the "fi" ligature gives its "i" no width of its own.
        flatSpaces: boxes.filter((box, i) => chars[i].textContent === " " && box.width < 2).length,
      };
    });
    expect(layout).toEqual({ outside: 0, broken: [], flatSpaces: 0 });
    // The trailing space keeps its width, so the caret sits after it.
    const chars = page.locator("#wpm-sentence i");
    const space = await chars.nth(typed.length - 1).boundingBox();
    expect(space.width).toBeGreaterThan(2);
    await expect(chars.nth(typed.length)).toHaveAttribute("data-next", "");
  });
}

test("a wrongly typed space keeps a visible mark", async ({ page }) => {
  await open(page);
  await startTyping(page);
  await page.getByLabel("Type the sentence above").pressSequentially(" ");
  const bad = page.locator("#wpm-sentence i").nth(0);
  await expect(bad).toHaveAttribute("data-bad", "");
  await expect(bad).toHaveCSS("text-decoration-line", "underline");
  expect((await bad.boundingBox()).width).toBeGreaterThan(2);
});

test("starting another typing run clears the last error", async ({ page }) => {
  const target = await open(page);
  await startTyping(page);
  await page.getByLabel("Type the sentence above").pressSequentially(target);
  await expect(page.locator("#wpm-hint")).toContainText("Try again");
  await page.getByRole("button", { name: "Start typing", exact: true }).click();
  await expect(page.locator("#wpm-hint")).toContainText("The clock starts on your first key.");
});

test("typing 60 WPM then speaking 150 WPM gives the exact result card", async ({ page }) => {
  const target = await open(page);
  await typeIn(page, target, target.length * 200); // 60 WPM, no misses
  await expect(page.locator("#wpm-speak-panel")).toBeVisible();
  await expect(page.locator("#wpm-speak-sentence")).toHaveText(target);
  await speakFor(page, countWords(target) * 400); // 150 WPM
  await expect(page.locator("#wpm-result-panel")).toBeVisible();
  await expect(page.locator("#wpm-r-type")).toHaveText("60");
  await expect(page.locator("#wpm-r-speak")).toHaveText("150");
  await expect(page.locator("#wpm-verdict")).toHaveText("You speak 2.5x faster than you type.");
  await expect(page.locator("#wpm-saved")).toContainText("30 minutes of writing a day");
  await expect(page.locator("#wpm-saved")).toContainText("about 18 minutes");
  await expect(page.locator("#wpm-r-type-note")).toHaveText(`Average typist: ${TYPING_WPM}`);
  await expect(page.locator("#wpm-r-speak-note")).toHaveText(`Average speaker: ${SPEAKING_WPM}`);
  await expect(page.getByRole("link", { name: /Download for Mac/ }).first()).toBeVisible();
  await expect(page.locator("#wpm-live")).toContainText("2.5 times faster");
  await expect(page.getByRole("button", { name: "Result", exact: true })).toBeEnabled();
});

test("misses lower net WPM through accuracy", async ({ page }) => {
  const target = await open(page);
  await typeIn(page, target, target.length * 200, { typo: true });
  await speakFor(page, countWords(target) * 400);
  const keystrokes = target.length + 10;
  const expected = Math.round(60 * (1 - 10 / keystrokes));
  await expect(page.locator("#wpm-r-type")).toHaveText(String(expected));
  expect(expected).toBeLessThan(60);
});

test("Enter ends the typing step early", async ({ page }) => {
  const target = await open(page);
  await startTyping(page);
  const box = page.getByLabel("Type the sentence above");
  await box.click();
  await page.keyboard.type(target[0]);
  await page.clock.fastForward(2000);
  await page.keyboard.type(target.slice(1, 10));
  await page.keyboard.press("Enter");
  await expect(page.locator("#wpm-speak-panel")).toBeVisible();
  await expect(page.locator("#wpm-live")).toContainText("Typing done");
});

test("typing guard: finishing in under a second says try again", async ({ page }) => {
  const target = await open(page);
  await startTyping(page);
  await page.getByLabel("Type the sentence above").click();
  await page.keyboard.type(target);
  await expect(page.locator("#wpm-hint")).toContainText("Try again");
  await expect(page.locator("#wpm-type-panel")).toBeVisible();
  await expect(page.getByLabel("Type the sentence above")).toHaveValue("");
  await expect(page.getByLabel("Type the sentence above")).toBeDisabled();
  await expect(page.getByRole("button", { name: "Start typing", exact: true })).toBeFocused();
  await startTyping(page);
  await expect(page.getByLabel("Type the sentence above")).toBeEnabled();
});

test("speaking guards: under 1 s and over 400 WPM show try again", async ({ page }) => {
  const target = await open(page);
  await page.getByRole("button", { name: "Speak", exact: true }).click();
  await speakFor(page, 500);
  await expect(page.locator("#wpm-speak-note")).toContainText("Try again");
  await expect(page.locator("#wpm-speak-panel")).toBeVisible();
  // 27 words in 1 s is far past 400 WPM.
  await speakFor(page, 1000);
  await expect(page.locator("#wpm-speak-note")).toContainText("Try again");
  await expect(page.getByRole("button", { name: /^Start/ })).toBeVisible();
  // The edge: exactly 400 WPM is fine.
  await speakFor(page, Math.ceil((countWords(target) / 400) * 60000));
  await expect(page.locator("#wpm-speak-note")).toBeHidden();
  await expect(page.locator("#wpm-speak-live strong")).toHaveText("400");
});

test("speaking first then typing still reaches the result", async ({ page }) => {
  const target = await open(page);
  await page.getByRole("button", { name: "Speak", exact: true }).click();
  await speakFor(page, countWords(target) * 400);
  await expect(page.locator("#wpm-type-panel")).toBeVisible();
  await expect(page.getByRole("button", { name: "Result", exact: true })).toBeDisabled();
  await typeIn(page, target, target.length * 200);
  await expect(page.locator("#wpm-result-panel")).toBeVisible();
});

test("Try again resets everything", async ({ page }) => {
  const target = await open(page);
  await typeIn(page, target, target.length * 200);
  await speakFor(page, countWords(target) * 400);
  await page.getByRole("button", { name: "Try again" }).click();
  await expect(page.locator("#wpm-type-panel")).toBeVisible();
  await expect(page.getByRole("button", { name: "Start typing", exact: true })).toBeFocused();
  await expect(page.getByLabel("Type the sentence above")).toBeDisabled();
  await expect(page.getByLabel("Type the sentence above")).toHaveValue("");
  await expect(page.getByRole("button", { name: "Result", exact: true })).toBeDisabled();
  await expect(page.locator("#wpm-sentence")).not.toHaveAttribute("data-target", target);
});

test("easter egg compares a fast typist with the founder", async ({ page }) => {
  const target = await open(page);
  await typeIn(page, target, target.length * 200);
  await speakFor(page, countWords(target) * 400);
  await page.getByRole("button", { name: /Think you're fast/ }).click();
  const pros = page.locator("#wpm-pros");
  await expect(pros).toBeVisible();
  await expect(page.locator("#wpm-main")).toBeHidden();
  await expect(pros).toContainText("Fast typist");
  await expect(pros).toContainText("Founder, average");
  await expect(pros).toContainText("740 takes in Mouthtype");
  await expect(pros).toContainText("Best take in Mouthtype");
  await expect(pros.locator('[data-pro-value="elite"]')).toHaveText(String(ELITE_TYPIST_WPM));
  await expect(pros.locator('[data-pro-value="average"]')).toHaveText("212");
  await expect(pros.locator('[data-pro-value="best"]')).toHaveText(String(FOUNDER_BEST_WPM));
  await expect(page.locator("#wpm-pros-verdict")).toHaveText(
    "Scott talks 2.8x faster than a fast typist types.",
  );
  await page.keyboard.press("Escape");
  await expect(page.locator("#wpm-result-panel")).toBeVisible();
  await page.getByRole("button", { name: /Think you're fast/ }).click();
  await page.getByRole("button", { name: "Back to my result" }).click();
  await expect(page.locator("#wpm-r-type")).toHaveText("60");
});

test("keyboard operable and results announced only on completion", async ({ page }) => {
  const target = await open(page);
  const live = page.locator("#wpm-live");
  await expect(live).toHaveAttribute("aria-live", "polite");
  await expect(live).toHaveText("");
  await page.getByRole("button", { name: "Start typing", exact: true }).focus();
  await page.keyboard.press("Enter");
  await page.clock.runFor(3000);
  await expect(page.getByLabel("Type the sentence above")).toBeFocused();
  await page.keyboard.type(target[0]);
  await page.clock.fastForward(target.length * 200);
  await page.keyboard.type(target.slice(1, 30));
  await expect(live).toHaveText("");
  await page.keyboard.type(target.slice(30));
  await expect(live).toContainText("Typing done");
  await expect(page.getByRole("button", { name: /^Start/ })).toBeFocused();
  await page.keyboard.press("Enter");
  await page.clock.fastForward(countWords(target) * 400);
  await page.keyboard.press("Space");
  await expect(page.locator("#wpm-result-panel")).toBeVisible();
  await expect(live).toContainText("Your result");
  await expect(page.getByRole("button", { name: "Try again" })).toBeVisible();
});

test("reduced motion disables the caret blink", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await open(page);
  await startTyping(page);
  const name = await page
    .locator("#wpm-sentence i[data-next]")
    .evaluate((el) => getComputedStyle(el, "::before").animationName);
  expect(name).toBe("none");
});

test("with motion allowed the caret blinks", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await open(page);
  await startTyping(page);
  const name = await page
    .locator("#wpm-sentence i[data-next]")
    .evaluate((el) => getComputedStyle(el, "::before").animationName);
  expect(name).toBe("wpm-blink");
});

test("stores nothing, sends only to the analytics host, and respects the CSP", async ({ page }) => {
  const problems = [];
  const external = [];
  page.on("pageerror", (error) => problems.push(error.message));
  page.on("console", (message) => {
    if (message.type() === "error") problems.push(message.text());
  });
  page.on("request", (request) => {
    const url = request.url();
    if (url.startsWith(INGESTION_ORIGIN)) return;
    if (!url.startsWith("http://127.0.0.1:4177")) external.push(url);
    if (request.method() !== "GET") external.push(`${request.method()} ${url}`);
  });
  const target = await open(page);
  await typeIn(page, target, target.length * 200);
  await speakFor(page, countWords(target) * 400);
  await page.getByRole("button", { name: /Think you're fast/ }).click();
  const stored = await page.evaluate(() => ({
    local: localStorage.length,
    session: sessionStorage.length,
    cookie: document.cookie,
  }));
  expect(stored).toEqual({ local: 0, session: 0, cookie: "" });
  expect(external).toEqual([]);
  expect(problems).toEqual([]);
});

test("fits a phone screen", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const target = await open(page);
  await typeIn(page, target, target.length * 200);
  await speakFor(page, countWords(target) * 400);
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - window.innerWidth,
  );
  expect(overflow).toBeLessThanOrEqual(0);
  await page.getByRole("button", { name: /Think you're fast/ }).click();
  const overflowPros = await page.evaluate(
    () => document.documentElement.scrollWidth - window.innerWidth,
  );
  expect(overflowPros).toBeLessThanOrEqual(0);
});

test("the wrong letters and the try-again note are readable on white and on panel gray", async ({ page }) => {
  const target = await open(page);
  await startTyping(page);
  await page.getByLabel("Type the sentence above").click();
  await page.keyboard.type(target[0] === "x" ? "z" : "x");
  const wrong = page.locator("#wpm-sentence i[data-bad]");
  await expect(wrong).toHaveCSS("text-decoration-line", "underline");
  const [letter] = await wrong.evaluate(textContrast);
  await page.getByRole("button", { name: "Speak", exact: true }).click();
  await speakFor(page, 500);
  const [note] = await page.locator("#wpm-speak-note").evaluate(textContrast);
  expect(letter.ratio).toBeGreaterThanOrEqual(4.5);
  expect(note.ratio).toBeGreaterThanOrEqual(4.5);
  // Both on the panel color too, which is the other surface the variable is meant for.
  for (const selector of ["#wpm-speak-note", "#speed .wpm-lab"]) {
    await page.locator(selector).evaluate((node) => (node.style.background = "var(--panel)"));
  }
  const [onPanel] = await page.locator("#wpm-speak-note").evaluate(textContrast);
  expect(onPanel.ratio).toBeGreaterThanOrEqual(4.5);
});

test("all text in every speed test state meets contrast", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  const target = await open(page);
  const card = page.locator("#speed");
  const low = async (state) =>
    (await card.evaluate(textContrast))
      .filter(({ ratio, needed }) => ratio < needed)
      .map((result) => ({ state, ...result }));
  const failures = await low("start");
  await typeIn(page, target, target.length * 200, { typo: true });
  failures.push(...(await low("speak")));
  await speakFor(page, 500);
  failures.push(...(await low("try again")));
  await speakFor(page, countWords(target) * 400);
  failures.push(...(await low("result")));
  await page.getByRole("button", { name: /Think you're fast/ }).click();
  failures.push(...(await low("pros")));
  expect(failures).toEqual([]);
});
