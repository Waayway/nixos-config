# tools.isCidr "203.0.113.0/24"  ->  true
#
# Whether a string is an IPv4 or IPv6 range written as `<address>/<prefix length>`: four octets
# of 0-255 and a prefix of 0-32, or hex groups with a colon in them and a prefix of 0-128. For
# lists that end up in a program that refuses a bad one only when it starts (Traefik's
# `forwardedHeaders.trustedIPs`), so a typo fails the evaluation instead. It checks the shape,
# not that an IPv6 address is a valid one: `::::/8` passes, `1.2.3.4`, `1.2.3.4/33`,
# `300.1.1.1/8` and a host name do not.
let
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
in
s:
builtins.match "${octet}(\\.${octet}){3}/([0-9]|[12][0-9]|3[0-2])" s != null
|| builtins.match "[0-9a-fA-F:]*:[0-9a-fA-F:]*/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])" s != null
