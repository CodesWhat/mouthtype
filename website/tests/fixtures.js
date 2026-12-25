import { test as base, expect } from "@playwright/test";

export const INGESTION_ORIGIN = "https://e.codeswhat.com";

// Every page loads analytics, so no test may reach the real ingestion host. Requests are
// answered locally, and each test can read what it sent from `analytics`.
export const test = base.extend({
  analytics: [
    async ({ context }, use) => {
      const sent = [];
      await context.route(`${INGESTION_ORIGIN}/**`, (route) => {
        sent.push(route.request());
        return route.fulfill({
          status: 200,
          contentType: "application/json",
          headers: { "access-control-allow-origin": "*" },
          body: '{"status":1}',
        });
      });
      await use(sent);
    },
    { auto: true },
  ],
});

export { expect };

// WCAG 1.4.3 for every piece of visible text under `element`, against the backgrounds of its
// ancestors: 4.5:1, or 3:1 from 24px. Disabled controls are exempt. Runs in the page.
export function textContrast(element) {
  const context = document.createElement("canvas").getContext("2d", { willReadFrequently: true });
  // Painting the color handles rgb(), color(srgb ...) and whatever else the engine reports.
  const parse = (color) => {
    context.clearRect(0, 0, 1, 1);
    context.fillStyle = color;
    context.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = context.getImageData(0, 0, 1, 1).data;
    return { rgb: [r, g, b], a: a / 255 };
  };
  const over = ({ rgb, a }, under) => rgb.map((channel, i) => channel * a + under[i] * (1 - a));
  const luminance = (rgb) => {
    const linear = rgb.map((channel) => {
      const value = channel / 255;
      return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
  };
  const results = [];
  const measure = (node, style, text) => {
    let opacity = Number(style.opacity);
    const layers = [];
    // A pseudo-element's own background and opacity sit on top of its host's.
    if (style !== getComputedStyle(node)) layers.push(parse(style.backgroundColor));
    else opacity = 1;
    for (let at = node; at; at = at.parentElement) {
      const own = getComputedStyle(at);
      opacity *= Number(own.opacity);
      layers.push(parse(own.backgroundColor));
    }
    if (opacity === 0) return;
    const background = layers.reduceRight((under, layer) => over(layer, under), [255, 255, 255]);
    const color = parse(style.color);
    const painted = over({ rgb: color.rgb, a: color.a * opacity }, background);
    const [high, low] = [luminance(painted), luminance(background)].sort((a, b) => b - a);
    results.push({
      text: text.slice(0, 40),
      selector: `${node.tagName.toLowerCase()}.${node.getAttribute("class") ?? ""}#${node.id}`,
      ratio: Math.round(((high + 0.05) / (low + 0.05)) * 100) / 100,
      needed: Number.parseFloat(style.fontSize) >= 24 ? 3 : 4.5,
    });
  };
  for (const node of [element, ...element.querySelectorAll("*")]) {
    if (node.closest(":disabled, script, style, noscript, svg, .sr-only")) continue;
    const box = node.getBoundingClientRect();
    if (!node.checkVisibility({ visibilityProperty: true }) || box.width === 0) continue;
    if (box.bottom + window.scrollY <= 0) continue;
    const text = [...node.childNodes]
      .filter((child) => child.nodeType === Node.TEXT_NODE)
      .map((child) => child.textContent)
      .join("")
      .trim();
    if (text) measure(node, getComputedStyle(node), text);
    for (const pseudo of ["::before", "::after"]) {
      const style = getComputedStyle(node, pseudo);
      const content = /^"(.*?)"/.exec(style.content)?.[1].trim();
      if (content && style.display !== "none") measure(node, style, content);
    }
  }
  return results;
}
