#!/usr/bin/env bash
# Check the DNS records that Odoo and mail on hestia need, against what is actually
# published. The records themselves are in docs/hestia-mail-dns.md and are added by hand
# by the owner in Cloudflare; this script only reads DNS (and nothing else), so it is
# safe to run from anywhere, as often as you like.
#
# One line per check: PASS, FAIL or SKIP. SKIP is for the optional records (TLS-RPT,
# MTA-STS, autoconfig) that are deliberately not published yet. The exit status is 0
# only when every *required* check passed.
#
# Usage: scripts/check-hestia-mail-dns.sh [domain] [ipv4] [dkim-selector]
#   defaults: vanwaaijproductions.com 157.90.114.18 mail
#   RESOLVER=1.1.1.1  ask that resolver instead of the system one (bypasses a local
#                     or split-DNS resolver, and any cached negative answer). It may be
#                     a name, so RESOLVER=owen.ns.cloudflare.com asks the zone's own
#                     nameserver, which answers before any cache does; `host#port` for
#                     a resolver on another port.
#
# Exit: 0 all required checks passed, 1 a required check failed, 2 bad usage,
#       3 no `dig` on PATH.
set -uo pipefail

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-2}"
}

case "${1:-}" in
  -h | --help) usage 0 ;;
esac
[ "$#" -le 3 ] || usage

domain=${1:-vanwaaijproductions.com}
ip=${2:-157.90.114.18}
selector=${3:-mail}
mail_host="mail.$domain"
odoo_host="odoo.$domain"

command -v dig >/dev/null || {
  echo "SKIP  everything          no \`dig\` on PATH (bind/dnsutils)" >&2
  exit 3
}

dig_args=(+time=3 +tries=2)
if [ -n "${RESOLVER:-}" ]; then
  dig_args+=("@${RESOLVER%%#*}")
  [ "$RESOLVER" = "${RESOLVER%%#*}" ] || dig_args+=(-p "${RESOLVER##*#}")
fi

# Every check below reads an empty answer as "the record is missing", so a `dig` that
# cannot run at all (a resolver that does not answer, a typo in RESOLVER) would look
# like a zone with nothing in it. One query up front tells the two apart: dig exits
# non-zero on a usage or communication error and zero for NXDOMAIN or an empty answer.
if ! dig "${dig_args[@]}" +noall +answer "$domain" SOA >/dev/null; then
  echo "FAIL  dig                    cannot query ${RESOLVER:-the system resolver}; nothing below would mean anything" >&2
  exit 3
fi

failed=0
pass() { printf 'PASS  %-22s %s\n' "$1" "$2"; }
skip() { printf 'SKIP  %-22s %s\n' "$1" "$2"; }
fail() {
  printf 'FAIL  %-22s %s\n' "$1" "$2"
  failed=1
}

# rrs <type> <name>: the values of the records of exactly that type, one per line. Not
# `dig +short`, which also prints the CNAMEs it followed - telling an explicit A record
# apart from a wildcard CNAME that happens to lead to one is the whole point here.
rrs() {
  dig "${dig_args[@]}" +noall +answer "$2" "$1" |
    awk -v t="$1" 'toupper($4) == toupper(t) {
      v = $5
      for (i = 6; i <= NF; i++) v = v " " $i
      print v
    }'
}

# A TXT value as the sender sees it: the quotes gone and the 255-character strings of a
# long record (a DKIM key) joined back together.
txts() { rrs TXT "$1" | sed 's/" "//g; s/^"//; s/"$//'; }

# The TXT values at <name> that start with <prefix> (one line each, usually one).
one_txt() {
  local name=$1 prefix=$2
  txts "$name" | grep "^$prefix" || true
}

echo "Checking $domain: mail host $mail_host, Odoo $odoo_host, hestia $ip, DKIM selector $selector"
if [ -n "${RESOLVER:-}" ]; then echo "Resolver: $RESOLVER"; else echo "Resolver: the system one (set RESOLVER=1.1.1.1 to bypass it)"; fi

# Facts about the zone, printed rather than judged: they explain most failures below.
soa=$(rrs SOA "$domain" | head -1)
wildcard=$(rrs CNAME "zzz-does-not-exist-$RANDOM.$domain" | head -1)
if [ -z "$soa" ]; then
  echo "Zone:     no SOA for $domain - the zone itself does not resolve, so expect everything to fail"
else
  echo "Zone:     SOA ${soa%% *}"
fi
if [ -n "$wildcard" ]; then
  echo "Wildcard: *.$domain is a CNAME to $wildcard - it answers for every name that has no record of its own,"
  echo "          so a name below that resolves to that target has no explicit record yet"
fi
echo

# --- required: the two A records, and no AAAA ------------------------------------------
for pair in "mail:$mail_host" "odoo:$odoo_host"; do
  name=${pair%%:*}
  host=${pair#*:}
  got=$(rrs A "$host")
  cname=$(rrs CNAME "$host" | head -1)
  if [ "$got" = "$ip" ]; then
    pass "A $name" "$host -> $ip"
  elif [ -n "$cname" ]; then
    fail "A $name" "$host is a CNAME to $cname (the zone's wildcard, or the wrong record type); expected an A to $ip"
  elif [ -z "$got" ]; then
    fail "A $name" "$host has no A record; expected $ip"
  else
    fail "A $name" "$host -> $(echo "$got" | tr '\n' ' ')(expected exactly $ip; a Cloudflare proxy address means the cloud is orange)"
  fi

  got6=$(rrs AAAA "$host")
  if [ -z "$got6" ]; then
    pass "no AAAA $name" "$host has no AAAA, which is right: hestia has no public IPv6"
  elif [ -n "$cname" ]; then
    # The AAAA belongs to the CNAME target, and the wildcard stops answering for this
    # name the moment it gets an A record of its own: nothing to judge yet.
    skip "no AAAA $name" "$host inherits AAAA $(echo "$got6" | tr '\n' ' ')from $cname; it goes away with the A record above"
  else
    fail "no AAAA $name" "$host has AAAA $(echo "$got6" | tr '\n' ' ')- hestia does not answer on IPv6; senders that prefer it will fail"
  fi
done

# --- required: MX ----------------------------------------------------------------------
mx=$(rrs MX "$domain")
mx_count=$(printf '%s' "$mx" | grep -c . || true)
if [ -z "$mx" ]; then
  fail "MX" "$domain has no MX record; expected '10 $mail_host.'"
elif [ "$mx_count" != 1 ]; then
  fail "MX" "$domain has $mx_count MX records ($(echo "$mx" | tr '\n' ' ')); expected exactly '10 $mail_host.'"
elif [ "$mx" = "10 $mail_host." ]; then
  pass "MX" "$domain -> 10 $mail_host."
else
  fail "MX" "$domain -> '$mx'; expected '10 $mail_host.'"
fi

# --- required: SPF ---------------------------------------------------------------------
spf=$(one_txt "$domain" "v=spf1")
spf_count=$(printf '%s' "$spf" | grep -c . || true)
if [ -z "$spf" ]; then
  fail "SPF" "$domain has no v=spf1 TXT record"
elif [ "$spf_count" != 1 ]; then
  fail "SPF" "$domain has $spf_count SPF records; a domain may publish exactly one"
else
  case "$spf" in
    *"-all") spf_tail="-all (hard fail: the end state)" ;;
    *"~all") spf_tail="~all (soft fail: fine for the first days, not permanently)" ;;
    *) spf_tail="" ;;
  esac
  if [ -z "$spf_tail" ]; then
    fail "SPF" "'$spf' does not end in -all or ~all, so it authorises nothing in particular"
  elif ! printf '%s' "$spf" | grep -q "ip4:$ip"; then
    fail "SPF" "'$spf' does not list ip4:$ip, so mail sent directly by hestia fails SPF"
  else
    pass "SPF" "$spf"
    printf '      %-22s ends in %s\n' "" "$spf_tail"
    printf '%s' "$spf" | grep -q "include:" ||
      printf '      %-22s %s\n' "" "no include:, so this is the direct-sending form; while a relay sends, its include is needed (Q16)"
  fi
fi

# --- required: DKIM --------------------------------------------------------------------
dkim_name="$selector._domainkey.$domain"
dkim=$(one_txt "$dkim_name" "v=DKIM1")
if [ -z "$dkim" ]; then
  fail "DKIM" "$dkim_name has no v=DKIM1 TXT record (read the value on hestia with scripts/stalwart-dkim-record.sh $selector)"
else
  p=$(printf '%s' "$dkim" | sed -n 's/.*[; ]*p=\([A-Za-z0-9+/=]*\).*/\1/p')
  if [ "${#p}" -lt 200 ]; then
    fail "DKIM" "$dkim_name has a v=DKIM1 record whose p= is ${#p} characters; a 2048-bit key is about 392"
  else
    pass "DKIM" "$dkim_name: ${#p}-character p= ($(printf '%s' "$dkim" | cut -c1-28)...)"
    printf '%s' "$dkim" | grep -q "k=rsa" ||
      printf '      %-22s %s\n' "" "no k=rsa in the record; the module signs with rsa-sha256, so add it"
  fi
fi

# --- required: DMARC, and the external-destination record it needs ---------------------
dmarc=$(one_txt "_dmarc.$domain" "v=DMARC1")
rua_domain=""
if [ -z "$dmarc" ]; then
  fail "DMARC" "_dmarc.$domain has no v=DMARC1 TXT record"
else
  policy=$(printf '%s' "$dmarc" | sed -n 's/.*[; ]p=\([a-z]*\).*/\1/p')
  rua=$(printf '%s' "$dmarc" | sed -n 's/.*rua=mailto:\([^;, ]*\).*/\1/p')
  if [ -z "$policy" ]; then
    fail "DMARC" "'$dmarc' has no p= (the policy); expected p=none to start"
  elif [ -z "$rua" ]; then
    fail "DMARC" "'$dmarc' has no rua=, so no reports are sent and the policy can never be tightened safely"
  else
    pass "DMARC" "p=$policy, rua=$rua"
    [ "$policy" = none ] &&
      printf '      %-22s %s\n' "" "p=none only reports; tighten to quarantine after two weeks of clean reports (docs/hestia-mail-dns.md)"
    rua_domain=${rua#*@}
  fi
fi

if [ -z "$rua_domain" ] || [ "$rua_domain" = "$domain" ]; then
  skip "DMARC rua domain" "no external report address to authorise${rua_domain:+ (rua is inside $domain)}"
else
  report_name="$domain._report._dmarc.$rua_domain"
  if [ -n "$(one_txt "$report_name" "v=DMARC1")" ]; then
    pass "DMARC rua domain" "$report_name exists, so $rua_domain accepts reports about $domain"
  else
    fail "DMARC rua domain" "$report_name is missing; RFC 7489 7.1 makes reporters refuse to send to $rua_domain without it"
  fi
fi

# --- required: reverse DNS -------------------------------------------------------------
ptr=$(dig "${dig_args[@]}" +short -x "$ip" | head -1)
if [ -z "$ptr" ]; then
  fail "PTR" "$ip has no reverse DNS; expected $mail_host. (Hetzner console)"
elif [ "$ptr" = "$mail_host." ]; then
  pass "PTR" "$ip -> $ptr"
else
  fail "PTR" "$ip -> $ptr (expected $mail_host.; Google and Outlook reject a sender whose PTR does not match)"
fi

# --- optional: TLS-RPT -----------------------------------------------------------------
tlsrpt=$(one_txt "_smtp._tls.$domain" "v=TLSRPTv1")
if [ -z "$tlsrpt" ]; then
  skip "TLS-RPT" "_smtp._tls.$domain not published (optional)"
elif printf '%s' "$tlsrpt" | grep -q "rua="; then
  pass "TLS-RPT" "$tlsrpt"
else
  fail "TLS-RPT" "'$tlsrpt' has no rua=, so the record does nothing"
fi

# --- optional: MTA-STS (a later item; see docs/hestia-mail-dns.md) ---------------------
sts=$(one_txt "_mta-sts.$domain" "v=STSv1")
if [ -z "$sts" ]; then
  skip "MTA-STS" "_mta-sts.$domain not published (a later item: it needs an HTTPS host)"
else
  sts_a=$(rrs A "mta-sts.$domain")
  if [ "$sts_a" = "$ip" ]; then
    pass "MTA-STS" "$sts, and mta-sts.$domain -> $ip (the policy file itself is not checked here)"
  else
    fail "MTA-STS" "$sts is published but mta-sts.$domain does not resolve to $ip, so no sender can read the policy"
  fi
fi

# --- optional: autoconfig / autodiscover (a later item) --------------------------------
auto=$(rrs A "autoconfig.$domain")
auto_cname=$(rrs CNAME "autoconfig.$domain" | head -1)
if [ -z "$auto" ] || [ -n "$auto_cname" ]; then
  skip "autoconfig" "autoconfig.$domain has no record of its own${auto_cname:+ (the wildcard answers, -> $auto_cname)}; a later item"
elif [ "$auto" = "$ip" ]; then
  pass "autoconfig" "autoconfig.$domain -> $ip"
else
  fail "autoconfig" "autoconfig.$domain -> $auto, which is not hestia"
fi

echo
if [ "$failed" = 0 ]; then
  echo "All required records are correct. DNS being right is not the same as mail being"
  echo "accepted: send to a Gmail and an Outlook address and read spf/dkim/dmarc in the headers."
else
  echo "At least one required record is wrong; the records to add are in docs/hestia-mail-dns.md."
fi
exit "$failed"
