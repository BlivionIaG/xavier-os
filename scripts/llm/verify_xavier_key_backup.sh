#!/usr/bin/env bash
# Purpose: verify a disposable restore of the already-authorized private Xavier key backup on this Mac.
# Why: a successful file copy alone does not establish that the stored keys match the pinned certificates.
# Usage: bash scripts/llm/verify_xavier_key_backup.sh "$HOME/Backups/xavier-keys-20261113"
# Owner: Xavier backup workflow. Never print, commit, or transfer private key or password contents.
set -euo pipefail
umask 077
sums_name=${XAVIER_BACKUP_SUMS:-SHA256SUMS.builder}
[[ $# == 1 && -d $1 && -f $1/$sums_name ]] || { echo 'usage: verify_xavier_key_backup.sh BACKUP_DIR' >&2; exit 2; }
backup=$(cd "$1" && pwd -P)
parent=$HOME/Backups
[[ -d $parent && ! -L $parent ]] || { echo 'private backup parent unavailable' >&2; exit 2; }
tmp=$(mktemp -d "$parent/.xavier-key-restore.XXXXXXXX")
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT
cp -pR "$backup"/. "$tmp"/
[[ $(wc -l < "$tmp/$sums_name") -eq 14 ]] || { echo 'unexpected original manifest size' >&2; exit 2; }
# Reject absolute, traversal and whitespace paths before allowing the checksum tool to open them.
awk 'NF != 2 || $1 !~ /^[0-9a-f]{64}$/ || $2 ~ /^\// || $2 ~ /(^|\/)\.\.(\/|$)/ {bad=1} END {exit bad}' "$tmp/$sums_name" || { echo 'unsafe original manifest' >&2; exit 2; }
(cd "$tmp" && shasum -a 256 -c "$sums_name")
key=$tmp/xavier-build/mainline/keys/modsign/xavier-module-signing.pem
cert=$key.crt
fingerprint=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')
[[ $fingerprint == 692C67CD6E5ADD19BA6FEFBA87DE0638DCC4109E3EA35B2CE149CEA597C455D2 ]] || { echo 'mainline certificate does not match the pinned public fingerprint' >&2; exit 1; }
a=$(openssl pkey -in "$key" -pubout -outform DER | openssl dgst -sha256)
b=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)
[[ $a == "$b" ]] || { echo 'mainline private key and certificate do not match' >&2; exit 1; }
stock=$tmp/xavier-build/kernel/keys/signing_key.pem
fingerprint=$(openssl x509 -in "$stock" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')
[[ $fingerprint == 14B5023EF13CF976C691597FC972E95925CEBB795722E53288E302C06102227D ]] || { echo 'stock certificate does not match the pinned public fingerprint' >&2; exit 1; }
a=$(openssl pkey -in "$stock" -pubout -outform DER | openssl dgst -sha256)
b=$(openssl x509 -in "$stock" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)
[[ $a == "$b" ]] || { echo 'stock private key and certificate do not match' >&2; exit 1; }
echo 'PASS: restored 14 files match the source manifest; both signing keys match their pinned certificates. Temporary restore removed on exit.'
