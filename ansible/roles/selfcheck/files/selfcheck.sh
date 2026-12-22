#!/usr/bin/env bash
# selfcheck: is Caddy answering, and if not, what to do about it.
#
# The Auto Scaling group only knows whether the machine is running. It cannot
# know whether the web server on it works. This script is that missing check.
#
# The probe is a TLS handshake against the local port, one for each site in
# /etc/theclamlife/sites.json, because Caddy chooses the certificate by the
# server name in the handshake. Caddy demands Cloudflare's client
# certificate, which this host does not have, so a full HTTP request is
# impossible from here. The handshake still gets far enough to receive
# Caddy's certificate, and that proves the container is up, the port is bound
# and that site's certificate loaded.
#
# With "--probe" the script only reports: exit 0 if Caddy answered for every
# site. The first-boot script uses that before it takes the Elastic IP, so a
# new host serves all of the sites or gets none of the traffic.
#
# Without arguments (every minute, from the timer) it acts, in small steps,
# because replacing a host is a big answer to what may be a small problem:
#
#   1. nothing happens until five checks in a row have failed
#   2. nothing happens in the first fifteen minutes after boot
#   3. the first response is to restart the container, once
#   4. only if five more checks fail is the instance marked unhealthy, once
#
# For the timer a check fails only when Caddy answers for no site at all.
# A restart and a replacement cure a web server that is down. They do not
# cure one that is up and missing a site: that is a fault in what the host
# was told to serve, and restarting Caddy on a configuration it has already
# refused would take the working sites down with it. That case is logged
# here and left to the converge run, which fails for the same reason and
# says why.
#
# The group then starts a replacement and keeps this instance until the new
# one has passed its own first boot. If the fault is in Git and every new
# host fails the same way, this host stays up, so the loop cannot leave the
# group empty.
set -uo pipefail

readonly STATE=/run/selfcheck
readonly SITES_FILE=/etc/theclamlife/sites.json
readonly FAILURES_BEFORE_ACTION=5
readonly MIN_UPTIME_SECONDS=900

# What the last probe found: how many sites there are, how many of them
# Caddy answered for, and the domains it did not answer for.
expected=0
answered=0
missing=""

# One handshake for each site's domain. Prints nothing and always returns
# zero; the callers read the three variables above.
probe() {
  local domains domain answer

  expected=0
  answered=0
  missing=""

  domains=$(jq -r '.[].domain' "$SITES_FILE" 2>/dev/null) || domains=""
  while IFS= read -r domain; do
    if [[ -z "$domain" ]]; then
      continue
    fi
    expected=$((expected + 1))
    answer=$(timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$domain" </dev/null 2>/dev/null || true)
    if [[ "$answer" == *"BEGIN CERTIFICATE"* ]]; then
      answered=$((answered + 1))
    else
      missing="$missing $domain"
    fi
  done <<<"$domains"
}

probe

if [[ "${1:-}" == "--probe" ]]; then
  if ((expected > 0 && answered == expected)); then
    exit 0
  fi
  exit 1
fi

if ((expected == 0)); then
  echo "selfcheck: cannot read any site from $SITES_FILE, so nothing was checked" >&2
  exit 1
fi

mkdir -p "$STATE"

if ((answered > 0)); then
  rm -f "$STATE/failures" "$STATE/restarted"
  if ((answered < expected)); then
    echo "selfcheck: Caddy is up but did not answer for:$missing"
  fi
  exit 0
fi

failures=$(($(cat "$STATE/failures" 2>/dev/null || echo 0) + 1))
echo "$failures" >"$STATE/failures"
uptime_seconds=$(cut -d. -f1 /proc/uptime)
echo "selfcheck: Caddy did not answer ($failures in a row, $uptime_seconds seconds after boot)"

if ((failures < FAILURES_BEFORE_ACTION || uptime_seconds < MIN_UPTIME_SECONDS)); then
  exit 0
fi

if [[ ! -e "$STATE/restarted" ]]; then
  echo "selfcheck: restarting Caddy once before asking for a replacement"
  touch "$STATE/restarted"
  echo 0 >"$STATE/failures"
  docker compose --project-directory /opt/caddy up --detach --force-recreate
  exit 0
fi

if [[ -e "$STATE/reported" ]]; then
  exit 0
fi

export HOME=/root
# shellcheck source=/dev/null
source /etc/theclamlife/host.env
export AWS_REGION AWS_DEFAULT_REGION
: "${INSTANCE_ID:?missing from /etc/theclamlife/host.env}"

echo "selfcheck: still failing after a restart; marking this instance unhealthy"
if aws autoscaling set-instance-health --instance-id "$INSTANCE_ID" --health-status Unhealthy; then
  touch "$STATE/reported"
fi
