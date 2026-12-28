import { remarkSteps } from "fumadocs-core/mdx-plugins/remark-steps";
import { defineConfig } from "fumadocs-mdx/config";
import remarkCustomHeadingId from "remark-custom-heading-id";

import remarkDocsBlocks from "./src/lib/remark-docs-blocks.mjs";
import remarkLiteralIdentifierExpressions from "./src/lib/remark-literal-identifier-expressions.mjs";

export default defineConfig({
  mdxOptions: {
    rehypeCodeOptions: {
      // Keep GitHub highlighting legible on the docs code-block backgrounds.
      colorReplacements: {
        "github-light": { "#d73a49": "#bc2638", "#e36209": "#a94a07" },
        "github-dark": { "#6a737d": "#848d97" },
      },
    },
    remarkPlugins: [
      remarkCustomHeadingId,
      remarkLiteralIdentifierExpressions,
      remarkDocsBlocks,
      remarkSteps,
    ],
  },
});
