#!/usr/bin/env bash
# CI only, GitHub-hosted runners only: grants Accessibility (and Post Event) to the ad-hoc signed Mouthtype.app the UI smoke builds, so the insertion
# smoke can read the real focus and paste into TextEdit. It writes the system TCC database, which needs passwordless sudo and
# a runner image with SIP off, so it checks both and says plainly which one refused. It refuses to run anywhere else.
#   scripts/ui-smoke-grant-accessibility.sh <bundle-id> <path-to-Mouthtype.app>
# Exit 0 only when the grant rows read back as allowed. Any other exit means the insertion smoke has to skip.
set -uo pipefail

if [ "${GITHUB_ACTIONS:-}" != "true" ]; then
  echo "refusing to edit the TCC database outside GitHub Actions" >&2
  exit 2
fi
# GITHUB_ACTIONS is also set on self-hosted runners and by wrappers, and a machine somebody uses must never have its TCC
# database rewritten. Only a GitHub-hosted runner is a disposable VM.
if [ "${RUNNER_ENVIRONMENT:-}" != "github-hosted" ]; then
  echo "refusing to edit the TCC database: this is not a GitHub-hosted runner (RUNNER_ENVIRONMENT is not github-hosted)" >&2
  exit 2
fi
if [ "$#" -ne 2 ]; then
  echo "usage: $0 <bundle-id> <path-to-Mouthtype.app>" >&2
  exit 2
fi
bundle_id="$1"
app_path="$2"
db="/Library/Application Support/com.apple.TCC/TCC.db"
services=(kTCCServiceAccessibility kTCCServicePostEvent)

echo "--- machine"
sw_vers
echo "csrutil: $(csrutil status 2>&1 | head -n 1)"

if ! sudo -n true 2>/dev/null; then
  echo "no passwordless sudo, cannot write the TCC database" >&2
  exit 1
fi
if [ ! -f "$db" ]; then
  echo "no system TCC database at $db" >&2
  exit 1
fi

echo "--- schema"
sudo -n sqlite3 "$db" ".schema access" || { echo "cannot read the system TCC database (SIP or a sandbox is in the way)" >&2; exit 1; }
columns="$(sudo -n sqlite3 "$db" "SELECT name FROM pragma_table_info('access');")"
for column in service client client_type auth_value auth_reason auth_version flags last_modified; do
  if ! grep -qx "$column" <<<"$columns"; then
    echo "the access table has no $column column on this macOS, so the insert below would be wrong" >&2
    exit 1
  fi
done

echo "--- grant"
now="$(date +%s)"
# client_type 0 is a bundle ID and 1 an absolute path. auth_value 2 is allowed, auth_reason 4 is a system set. csreq stays
# NULL, which tccd does not check, so the ad-hoc signature does not matter.
for service in "${services[@]}"; do
  for entry in "0|$bundle_id" "1|$app_path"; do
    client_type="${entry%%|*}"
    client="${entry#*|}"
    sudo -n sqlite3 "$db" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, flags, last_modified) VALUES ('$service', '$client', $client_type, 2, 4, 1, 0, $now);" || {
      echo "insert refused for $service $client" >&2
      exit 1
    }
  done
done
# tccd caches decisions, so make it read the new rows.
sudo -n killall tccd 2>/dev/null || true

echo "--- verify"
status=0
for service in "${services[@]}"; do
  for client in "$bundle_id" "$app_path"; do
    value="$(sudo -n sqlite3 "$db" "SELECT auth_value FROM access WHERE service='$service' AND client='$client';")"
    echo "$service $client auth_value=${value:-none}"
    if [ "$value" != "2" ]; then status=1; fi
  done
done
exit "$status"
