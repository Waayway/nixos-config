#!/usr/bin/env bash
# Print the DKIM TXT record for hosting.mail's domain, read from the live Stalwart 1.x
# server. Run ON hestia, as root (the admin password file is 0400, owned by `stalwart`,
# readable by root; `sudo scripts/stalwart-dkim-record.sh`).
#
# Stalwart 1.x has no DNS-record file to `cat` any more (0.15.5's `mail.dns` is gone,
# docs/mail.md): the public key lives in the `DkimSignature` object and is read back
# with `stalwart-cli query`/`get`. This script does exactly that and nothing else - it
# does not touch DNS, and it does not change anything on the server.
#
# The admin password never appears on the command line or in shell history: it is read
# from the same runtime file mail.nix's own unit writes
# (/run/stalwart/secrets/mailAdminPassword) and handed to stalwart-cli through the
# STALWART_PASSWORD environment variable, the same way that unit's own `apply` script
# does it.
#
# Usage: scripts/stalwart-dkim-record.sh [selector]
#   selector defaults to "mail" (hosting.mail.dkim.selector's default).
#   STALWART_URL      override the server endpoint (default: http://127.0.0.1:8080,
#                     mail.nix's loopback httpPort). Mainly for testing against a
#                     standalone rehearsal server.
#   STALWART_PASSWORD if already set, used as-is instead of reading the secret file
#                     (testing only - on hestia this is never pre-set).
set -euo pipefail

usage() {
  echo "usage: $0 [selector]" >&2
  exit 2
}
[ "$#" -le 1 ] || usage
selector=${1:-mail}

secret_file=/run/stalwart/secrets/mailAdminPassword
url=${STALWART_URL:-http://127.0.0.1:8080}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && git rev-parse --show-toplevel)

# Fall back to a one-off run from this flake's own pinned nixpkgs-unstable when the
# tool is not on PATH (stalwart-cli is not in any environment.systemPackages today -
# see the report): same package mail.nix's own unit already runs, so there is nothing
# to build or fetch that is not already in the Nix store.
with_tool() {
  local pkg=$1 bin=$2
  shift 2
  if command -v "$bin" >/dev/null 2>&1; then
    "$bin" "$@"
  else
    nix run --inputs-from "$repo_root" "nixpkgs-unstable#${pkg}" -- "$@"
  fi
}
cli() { with_tool stalwart-cli stalwart-cli --no-color "$@"; }
jqf() { with_tool jq jq "$@"; }

if [ -z "${STALWART_PASSWORD:-}" ]; then
  if [ ! -r "$secret_file" ]; then
    echo "stalwart-dkim-record: cannot read $secret_file - run this as root (sudo)" >&2
    exit 1
  fi
  STALWART_PASSWORD=$(cat "$secret_file")
fi
export STALWART_URL="$url"
export STALWART_USER=admin
export STALWART_PASSWORD

# DkimSignature has no `--where selector=...` support server-side ("Filter on property
# selector is not supported or invalid" - checked live against a 1.2.0/stalwart-cli
# 2.0.0 server), so every DkimSignature is listed and filtered here instead.
# shellcheck disable=SC2016 # $sel is a jq --arg, not a shell variable
id=$(cli query DkimSignature --json | jqf -r --arg sel "$selector" 'select(.selector == $sel) | .id' | head -1)
if [ -z "$id" ]; then
  echo "stalwart-dkim-record: no DkimSignature for selector '$selector' yet - has the mail module applied at least once?" >&2
  exit 1
fi

pubkey=$(cli get DkimSignature "$id" --json | jqf -r '.publicKey')
if [ -z "$pubkey" ] || [ "$pubkey" = "null" ]; then
  echo "stalwart-dkim-record: DkimSignature '$id' has no publicKey" >&2
  exit 1
fi

printf 'v=DKIM1; k=rsa; p=%s\n' "$pubkey"
