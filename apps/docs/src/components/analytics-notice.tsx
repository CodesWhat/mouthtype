/** Says what the docs analytics records. Keep in step with lib/analytics-contract.ts. */
export function AnalyticsNotice() {
  return (
    <p className="text-xs leading-snug text-fd-muted-foreground">
      This site uses cookieless analytics to record page views and exits with the referring domain,
      download, source and GitHub link clicks, and page performance. It's off if your browser sends
      Do Not Track or Global Privacy Control.
    </p>
  );
}
