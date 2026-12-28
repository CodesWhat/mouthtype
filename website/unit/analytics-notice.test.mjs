import assert from "node:assert/strict";
import fs from "node:fs";
import { test } from "node:test";

const NOTICE =
  "This site uses cookieless analytics to record page views and exits with the referring domain, selected link clicks, brew command copies and page performance. It's off if your browser sends Do Not Track or Global Privacy Control.";

const PAGES = [
  "index.html",
  "start/index.html",
  "download/index.html",
  "linux/index.html",
  "why-mouthtype/index.html",
  "compare/index.html",
  "compare/apple-dictation/index.html",
  "compare/wispr-flow/index.html",
];

for (const page of PAGES) {
  test(`${page} footer says what analytics records`, () => {
    const html = fs.readFileSync(new URL(`../${page}`, import.meta.url), "utf8");
    const footer = html.match(/<footer[\s\S]*<\/footer>/u)?.[0] ?? "";
    assert.ok(footer.includes(`<p class="footer-note analytics-note">${NOTICE}</p>`));
  });
}
