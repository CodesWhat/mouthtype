import type { Metadata } from "next";
import { AnalyticsNotice } from "@/components/analytics-notice";

export const metadata: Metadata = {
  title: { absolute: "404: This page could not be found." },
};

export default function NotFound() {
  return (
    <main className="flex min-h-dvh flex-col items-center justify-center gap-4 px-4 py-12 text-center">
      <h1 className="text-2xl font-medium">404</h1>
      <p>This page could not be found.</p>
      <div className="max-w-md">
        <AnalyticsNotice />
      </div>
    </main>
  );
}
