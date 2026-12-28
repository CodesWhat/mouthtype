/**
 * Says what the docs analytics records. Keep in step with lib/analytics-contract.ts.
 * A div, because the page styles give a lone p the lead-paragraph rule.
 */
export function AnalyticsNotice() {
  return (
    <div className="text-xs leading-snug text-fd-muted-foreground">
      This site uses cookieless PostHog analytics to record page views and exits with the referring
      domain, download, source and GitHub link clicks, and page performance. It's off if your
      browser sends Do Not Track or Global Privacy Control. To count daily visitors, PostHog hashes
      your IP address and browser's user agent with a salt that changes every day, and doesn't keep
      either one with the event.
    </div>
  );
}
