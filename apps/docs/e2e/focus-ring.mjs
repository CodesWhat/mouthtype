import { inflateSync } from "node:zlib";

// Measures the focus indicator as painted: the same pixels are captured without and with keyboard
// focus, so outlines, box-shadow rings and anything that clips them are all covered.

// Enough of PNG for Playwright's screenshots: 8-bit RGB or RGBA, not interlaced.
function decode(png) {
  const width = png.readUInt32BE(16);
  const height = png.readUInt32BE(20);
  const bytes = png[25] === 6 ? 4 : 3;
  const chunks = [];
  for (let at = 8; at < png.length; at += png.readUInt32BE(at) + 12) {
    if (png.toString("ascii", at + 4, at + 8) === "IDAT") {
      chunks.push(png.subarray(at + 8, at + 8 + png.readUInt32BE(at)));
    }
  }
  const raw = inflateSync(Buffer.concat(chunks));
  const stride = width * bytes;
  const data = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y += 1) {
    const filter = raw[y * (stride + 1)];
    for (let x = 0; x < stride; x += 1) {
      const a = x >= bytes ? data[y * stride + x - bytes] : 0;
      const b = y > 0 ? data[(y - 1) * stride + x] : 0;
      const c = x >= bytes && y > 0 ? data[(y - 1) * stride + x - bytes] : 0;
      const p = a + b - c;
      const paeth =
        Math.abs(p - a) <= Math.abs(p - b) && Math.abs(p - a) <= Math.abs(p - c)
          ? a
          : Math.abs(p - b) <= Math.abs(p - c)
            ? b
            : c;
      const predicted = [0, a, b, (a + b) >> 1, paeth][filter];
      data[y * stride + x] = (raw[y * (stride + 1) + 1 + x] + predicted) & 255;
    }
  }
  return { width, height, bytes, data };
}

function luminance(data, at) {
  const [r, g, b] = [0, 1, 2].map((channel) => {
    const value = data[at + channel] / 255;
    return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/**
 * `coverage` is how much of a one-pixel line around the element reaches 3:1 between the two
 * states: 1 or more means a whole ring, near 0 means no visible focus. `ratio` is the contrast that
 * at least that one-pixel line's worth of pixels reaches. `sides` is the share of the worst edge
 * that has a 3:1 pixel next to it, so a ring clipped away on one side shows up.
 */
export async function measureFocusRing(page, element) {
  // Keyboard modality, so that a programmatic focus() counts as :focus-visible.
  await page.keyboard.press("Shift");
  await element.evaluate((node) => {
    node.scrollIntoView({ block: "center", inline: "nearest", behavior: "instant" });
    document.activeElement?.blur();
  });
  await page.mouse.move(0, 0);
  // Let smooth scrolling, scroll spies and drawers settle.
  await page.waitForTimeout(400);
  const box = await element.boundingBox();
  const viewport = page.viewportSize();
  const x = Math.max(0, Math.floor(box.x) - 6);
  const y = Math.max(0, Math.floor(box.y) - 6);
  const clip = {
    x,
    y,
    width: Math.min(viewport.width, Math.ceil(box.x + box.width) + 6) - x,
    height: Math.min(viewport.height, Math.ceil(box.y + box.height) + 6) - y,
  };
  const shoot = async () =>
    decode(await page.screenshot({ clip, animations: "disabled", caret: "hide", scale: "css" }));
  const before = await shoot();
  await element.evaluate((node) => node.focus({ preventScroll: true }));
  const focusVisible = await element.evaluate((node) => node.matches(":focus-visible"));
  await page.waitForTimeout(400);
  const after = await shoot();

  const ratios = [];
  for (let at = 0; at < after.data.length; at += after.bytes) {
    const [low, high] = [luminance(before.data, at), luminance(after.data, at)].sort(
      (a, b) => a - b,
    );
    if (high > low) ratios.push((high + 0.05) / (low + 0.05));
  }
  ratios.sort((a, b) => b - a);

  // Whether any pixel of a short run across the edge changed by 3:1, for each step along it.
  const strong = (px, py) => {
    if (px < 0 || py < 0 || px >= after.width || py >= after.height) return false;
    const at = (py * after.width + px) * after.bytes;
    const [low, high] = [luminance(before.data, at), luminance(after.data, at)].sort(
      (a, b) => a - b,
    );
    return (high + 0.05) / (low + 0.05) >= 3;
  };
  const left = Math.round(box.x) - clip.x;
  const top = Math.round(box.y) - clip.y;
  const right = left + Math.round(box.width) - 1;
  const bottom = top + Math.round(box.height) - 1;
  const across = [-4, -3, -2, -1, 0, 1, 2, 3, 4];
  // The corners are left out, since rounded ones bend away from the box.
  const share = (from, to, hit) => {
    let hits = 0;
    for (let i = from + 8; i <= to - 8; i += 1) hits += across.some((d) => hit(i, d)) ? 1 : 0;
    return hits / Math.max(1, to - from - 15);
  };
  const sides = Math.min(
    share(left, right, (i, d) => strong(i, top + d)),
    share(left, right, (i, d) => strong(i, bottom + d)),
    share(top, bottom, (i, d) => strong(left + d, i)),
    share(top, bottom, (i, d) => strong(right + d, i)),
  );
  const line = Math.round(2 * (box.width + box.height) * 0.8);
  return {
    focusVisible,
    sides: Math.round(sides * 100) / 100,
    ratio: Math.round((ratios[line - 1] ?? 1) * 100) / 100,
    coverage: Math.round((ratios.filter((ratio) => ratio >= 3).length / line) * 100) / 100,
  };
}
