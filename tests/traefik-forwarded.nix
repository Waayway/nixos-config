# Evaluation check of `hosting.traefik.public.trustedForwarders` (modules/server/hosting/traefik.nix)
# and of `tools.cloudflareRanges`.
#
# Behind Cloudflare's proxy every request reaches Traefik from a Cloudflare edge address.
# Traefik replaces `X-Forwarded-For` for peers it does not trust, so an app that rate-limits
# per client sees one client for the whole internet unless the edge ranges are trusted. The
# reverse mistake is as bad: trusting a range that is not a proxy lets any visitor choose
# the address the app sees. So the relationships checked here are about *which peers* are
# believed and *where*:
#
#   - by default nobody is trusted: the rendered static configuration carries no forwarded
#     headers setting at all (so a host that does not use the option, hestia, renders what
#     it always did);
#   - with a list, both public entrypoints (:80 and :443) trust exactly that set, the same
#     set on both, and the loopback entrypoint the Tailscale Services reach stays out of it;
#   - a host without the public ingress renders no trust even if the list is set, because
#     there is no entrypoint for it to apply to;
#   - an entry that is not a CIDR range (an address without a prefix, a prefix out of
#     range, an octet over 255, a host name) is refused at evaluation, not rendered into a
#     file Traefik would then reject at start-up;
#   - Cloudflare's list is two families with no overlap and no repeats, and the module
#     accepts every entry of it.
#
# What is read is the real rendered file: `format.generate` passes its input to the
# derivation as a JSON string, readable without building anything (and without
# import-from-derivation, which is what makes the pre-existing `monitoring` check fail
# under `nix flake check`).
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.traefik-forwarded.drvPath`.
{
  pkgs,
  lib,
  tools,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.hestia;
  hestia = host.config;
  cloudflare = tools.cloudflareRanges { };

  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  sorted = lib.sort (a: b: a < b);
  extend = modules: (host.extendModules { inherit modules; }).config;
  withList = l: extend [ { hosting.traefik.public.trustedForwarders = l; } ];
  passes = c: lib.all (a: a.assertion) c.assertions;

  renderedText = c: c.services.traefik.staticConfigFile.value;
  rendered = c: builtins.fromJSON (renderedText c);
  entryPoint = c: n: (rendered c).entryPoints.${n};
  trusted = c: n: (entryPoint c n).forwardedHeaders.trustedIPs or null;
  publicEntryPoints = [
    "web"
    "websecure"
  ];

  # Documentation ranges (RFC 5737, RFC 3849): the check must not depend on Cloudflare's own
  # list being what is configured.
  sample = [
    "203.0.113.0/24"
    "198.51.100.7/32"
    "2001:db8::/32"
  ];
  onSample = withList sample;
  onCloudflare = withList cloudflare.all;

  # Each of these is something a hand-edit could plausibly produce, and none is a CIDR range.
  notRanges = [
    "173.245.48.0" # no prefix length
    "173.245.48.0/33" # prefix longer than an IPv4 address
    "300.1.1.1/8" # octet over 255
    "2400:cb00::/129" # prefix longer than an IPv6 address
    "2400:cb00::" # no prefix length
    "cloudflare.com" # a name
    "10.0.0.0/8 " # trailing space
    ""
  ];
  # And a few that are, so the refusals above are not a check that refuses everything.
  ranges = [
    "10.0.0.0/8"
    "192.0.2.1/32"
    "::1/128"
    "2606:4700::/32"
    "2a06:98c0::/29"
  ];

  noPublic = extend [
    {
      hosting.traefik.public.enable = lib.mkForce false;
      hosting.traefik.public.trustedForwarders = sample;
    }
  ];
in
# by default nobody is trusted, and the rendered configuration says nothing about it
assert hestia.hosting.traefik.public.enable;
assert hestia.hosting.traefik.public.trustedForwarders == [ ];
assert lib.all (n: trusted hestia n == null) publicEntryPoints;
assert !(lib.hasInfix "forwardedHeaders" (renderedText hestia));
assert !(lib.hasInfix "trustedIPs" (renderedText hestia));
# saying "nobody" out loud renders the very same file as not saying it
assert
  (withList [ ]).services.traefik.staticConfigFile.outPath
  == hestia.services.traefik.staticConfigFile.outPath;

# with a list, both public entrypoints trust exactly that set - none dropped, none added -
# and the same set, so the redirect on :80 and the site on :443 cannot disagree
assert lib.all (n: trusted onSample n != null) publicEntryPoints;
assert lib.all (n: sorted (trusted onSample n) == sorted sample) publicEntryPoints;
assert trusted onSample "web" == trusted onSample "websecure";
assert lib.all (n: sorted (trusted onCloudflare n) == sorted cloudflare.all) publicEntryPoints;
# a different list renders a different file: the list is what the file follows
assert
  onSample.services.traefik.staticConfigFile.outPath
  != onCloudflare.services.traefik.staticConfigFile.outPath;
assert
  onSample.services.traefik.staticConfigFile.outPath
  != hestia.services.traefik.staticConfigFile.outPath;
# the loopback entrypoint the Tailscale Services reach is behind Tailscale's own proxy and
# believes nobody, whatever the list says
assert !((entryPoint onSample "tailnet") ? forwardedHeaders);
assert !((entryPoint onCloudflare "tailnet") ? forwardedHeaders);
# everything else in the file is what it was without the list: trust is the only difference
assert
  (lib.filterAttrs (n: _: !(lib.elem n publicEntryPoints)) (rendered onSample).entryPoints)
  == (lib.filterAttrs (n: _: !(lib.elem n publicEntryPoints)) (rendered hestia).entryPoints);
assert lib.all (
  n: removeAttrs (entryPoint onSample n) [ "forwardedHeaders" ] == entryPoint hestia n
) publicEntryPoints;
assert
  removeAttrs (rendered onSample) [ "entryPoints" ]
  == removeAttrs (rendered hestia) [ "entryPoints" ];

# without the public ingress there is no entrypoint to apply it to
assert !(noPublic.hosting.traefik.public.enable);
assert !(lib.hasInfix "trustedIPs" (renderedText noPublic));
assert !((rendered noPublic).entryPoints ? web) && !((rendered noPublic).entryPoints ? websecure);

# what counts as a range is decided per entry, not by the shape of the list around it: the
# real ones pass, and each kind of non-range is refused
assert lib.all tools.isCidr ranges;
assert lib.all (bad: !(tools.isCidr bad)) notRanges;
# the module applies that to what it is given, and a refusal reaches the build instead of
# being a flag nobody reads
assert passes onSample;
assert passes onCloudflare;
assert passes (withList ranges);
assert !(passes (withList (ranges ++ [ "10.0.0.0/33" ])));
assert ok onSample.system.build.toplevel.drvPath;
assert !(ok (withList (sample ++ [ "173.245.48.0" ])).system.build.toplevel.drvPath);

# Cloudflare's list: both families, no repeats, no overlap between the two, one list for all,
# and every range of it is one the module accepts
assert cloudflare.ipv4 != [ ] && cloudflare.ipv6 != [ ];
assert lib.all (r: lib.hasInfix "." r && !(lib.hasInfix ":" r)) cloudflare.ipv4;
assert lib.all (r: lib.hasInfix ":" r && !(lib.hasInfix "." r)) cloudflare.ipv6;
assert cloudflare.all == cloudflare.ipv4 ++ cloudflare.ipv6;
assert lib.length (lib.unique cloudflare.all) == lib.length cloudflare.all;
assert lib.all tools.isCidr cloudflare.all;

pkgs.runCommand "traefik-forwarded" { } "touch $out"
