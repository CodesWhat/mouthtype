import { defineConfig } from "vite";
import deployment from "./vercel.json" with { type: "json" };
import { fileURLToPath } from "node:url";
import { support } from "./support.config.js";

// vite preview ignores vercel.json routes, so mirror the ones that set a Content-Type for the page tests.
const contentTypes = {
  name: "vercel-content-types",
  configurePreviewServer(server) {
    server.middlewares.use((request, response, next) => {
      const path = (request.url ?? "").split("?")[0];
      const route = deployment.routes.find(
        (entry) => entry.headers?.["Content-Type"] && new RegExp(`^${entry.src}$`).test(path),
      );
      if (route) response.setHeader("Content-Type", route.headers["Content-Type"]);
      next();
    });
  },
};

// Fills the %SUPPORT_*% placeholders in every page from support.config.js, so each link has one source.
const supportLinks = {
  name: "support-links",
  transformIndexHtml: (html) =>
    html
      .replaceAll("%SUPPORT_SPONSORS_URL%", support.sponsorsUrl)
      .replaceAll("%SUPPORT_DONATE_URL%", support.donateUrl),
};

export default defineConfig({
  plugins: [contentTypes, supportLinks],
  build: {
    rolldownOptions: {
      input: Object.fromEntries(
        [
          "index",
          "404",
          "start/index",
          "download/index",
          "linux/index",
          "docs/index",
          "why-mouthtype/index",
          "compare/index",
          "compare/apple-dictation/index",
          "compare/wispr-flow/index",
        ].map((page) => [
          page,
          fileURLToPath(new URL(`./${page}.html`, import.meta.url)),
        ]),
      ),
    },
  },
  preview: {
    headers: deployment.routes[0].headers,
  },
});
