#!/usr/bin/env bash
# Refreshes Packages/TorrentKit/Sources/TorrentKit/Resources/cacert.pem: the CA certificates
# libtorrent (OpenSSL) trusts for HTTPS trackers and web seeds. It is Mozilla's root store as
# extracted by curl (https://curl.se/docs/caextract.html), checked against the sha256 that
# curl publishes beside it. Run it now and then, and before each release.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/Packages/TorrentKit/Sources/TorrentKit/Resources/cacert.pem"
URL="https://curl.se/ca/cacert.pem"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL --proto '=https' --tlsv1.2 -o "$TMP/cacert.pem" "$URL"
curl -fsSL --proto '=https' --tlsv1.2 -o "$TMP/cacert.pem.sha256" "$URL.sha256"
want="$(awk '{print $1}' "$TMP/cacert.pem.sha256")"
got="$(shasum -a 256 "$TMP/cacert.pem" | awk '{print $1}')"
if [[ "$want" != "$got" ]]; then
    echo "error: sha256 mismatch for $URL (expected $want, got $got)" >&2
    exit 1
fi
# The names above the certificates are only for readers; the repository is ASCII.
perl -CSD -MUnicode::Normalize -pi -e '$_ = NFD($_); s/[^\x00-\x7f]//g' "$TMP/cacert.pem"
if cmp -s "$TMP/cacert.pem" "$DEST"; then
    echo "already up to date: $(grep -m1 'Certificate data from Mozilla' "$DEST" | sed 's/^## //')"
    exit 0
fi
mv "$TMP/cacert.pem" "$DEST"
echo "updated: $(grep -m1 'Certificate data from Mozilla' "$DEST" | sed 's/^## //')"
echo "$(grep -c 'BEGIN CERTIFICATE' "$DEST") certificates"
