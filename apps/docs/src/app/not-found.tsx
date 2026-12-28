import type { Metadata } from "next";
import Link from "next/link";
import { AnalyticsNotice } from "@/components/analytics-notice";
import { SearchButton } from "@/components/search-button";

export const metadata: Metadata = {
  title: { absolute: "404: This page could not be found." },
};

export default function NotFound() {
  return (
    <main className="flex min-h-dvh flex-col items-center justify-center gap-4 px-4 py-12 text-center">
      <h1 className="text-2xl font-medium">404</h1>
      <p>This page could not be found.</p>
      <Link href="/" className="text-fd-primary underline underline-offset-4">
        Go to the docs home
      </Link>
      <SearchButton label="Search the docs" />
      <div className="max-w-md">
        <AnalyticsNotice />
      </div>
    </main>
  );
}
