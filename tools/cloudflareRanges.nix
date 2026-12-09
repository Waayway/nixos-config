# Cloudflare's published edge address ranges: the only peers whose forwarded headers
# (`X-Forwarded-For`, `CF-Connecting-IP`) a site behind Cloudflare's proxy may believe.
# Used as `tools.cloudflareRanges { }`; `hosting.traefik.public.trustedForwarders` takes
# `.all`, and so does an app's own list of trusted proxies (modules/server/hosting/orakel.nix).
#
# Written down from the lists Cloudflare publishes, fetched on 2026-12-09:
#   https://www.cloudflare.com/ips-v4
#   https://www.cloudflare.com/ips-v6
# They change rarely (a new range now and then, announced on that page). Re-fetch both
# URLs, replace the lists below verbatim and bump the date above; nothing else in the
# flake holds a copy.
{ }:
rec {
  ipv4 = [
    "173.245.48.0/20"
    "103.21.244.0/22"
    "103.22.200.0/22"
    "103.31.4.0/22"
    "141.101.64.0/18"
    "108.162.192.0/18"
    "190.93.240.0/20"
    "188.114.96.0/20"
    "197.234.240.0/22"
    "198.41.128.0/17"
    "162.158.0.0/15"
    "104.16.0.0/13"
    "104.24.0.0/14"
    "172.64.0.0/13"
    "131.0.72.0/22"
  ];

  ipv6 = [
    "2400:cb00::/32"
    "2606:4700::/32"
    "2803:f800::/32"
    "2405:b500::/32"
    "2405:8100::/32"
    "2a06:98c0::/29"
    "2c0f:f248::/32"
  ];

  all = ipv4 ++ ipv6;
}
