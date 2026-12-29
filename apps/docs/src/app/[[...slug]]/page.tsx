import defaultMdxComponents from "fumadocs-ui/mdx";
import { DocsBody, DocsDescription, DocsPage, DocsTitle } from "fumadocs-ui/page";
import { notFound } from "next/navigation";
import { AnalyticsNotice } from "@/components/analytics-notice";
import { absoluteUrl, SITE_CONFIG } from "@/lib/site-config";
import { getDocsPage, source } from "@/lib/source";

export default async function Page(props: { params: Promise<{ slug?: string[] }> }) {
  const params = await props.params;
  const page = getDocsPage(params.slug);
  if (!page) notFound();

  const data = page.data;
  const { body: MDX, toc } = await data.load();

  return (
    <DocsPage
      toc={toc}
      full={data.full}
      // Phones have no visible sidebar, so the notice also sits under the page. Wider screens
      // show it in the sidebar footer.
      footer={{
        children: (
          <div className="md:hidden">
            <AnalyticsNotice />
          </div>
        ),
      }}
    >
      <DocsTitle>{data.title}</DocsTitle>
      <DocsDescription>{data.description}</DocsDescription>
      <DocsBody>
        <MDX components={defaultMdxComponents} />
      </DocsBody>
    </DocsPage>
  );
}

export async function generateStaticParams() {
  return source.generateParams();
}

export async function generateMetadata(props: { params: Promise<{ slug?: string[] }> }) {
  const params = await props.params;
  const page = getDocsPage(params.slug);
  if (!page) notFound();

  const url = absoluteUrl(page.url);

  return {
    title: page.url === "/" ? { absolute: `${SITE_CONFIG.name} docs` } : page.data.title,
    description: page.data.description,
    alternates: { canonical: url },
    openGraph: {
      title: page.data.title,
      description: page.data.description,
      url,
      type: "article",
      siteName: SITE_CONFIG.name,
      images: [
        { url: SITE_CONFIG.socialImage, width: 1200, height: 630, alt: "Mouthtype documentation" },
      ],
    },
  };
}
