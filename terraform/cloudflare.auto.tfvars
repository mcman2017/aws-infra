# Cloudflare's published IPv4 ranges: the only addresses allowed to reach
# port 443 on the origin.
#
# Source:   https://www.cloudflare.com/ips-v4
# Reviewed: 2026-12-21
#
# This is a reviewed copy on purpose. If Terraform fetched the list at plan
# time, a change on Cloudflare's side would rewrite my firewall without anyone
# reading it. The drift workflow compares this file with the published list
# every week and fails when they differ; the fix is a pull request that edits
# this file and the date above.
cloudflare_ipv4_cidrs = [
  "173.245.48.0/20",
  "103.21.244.0/22",
  "103.22.200.0/22",
  "103.31.4.0/22",
  "141.101.64.0/18",
  "108.162.192.0/18",
  "190.93.240.0/20",
  "188.114.96.0/20",
  "197.234.240.0/22",
  "198.41.128.0/17",
  "162.158.0.0/15",
  "104.16.0.0/13",
  "104.24.0.0/14",
  "172.64.0.0/13",
  "131.0.72.0/22",
]
