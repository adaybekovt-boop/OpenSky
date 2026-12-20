#!/usr/bin/env bash
# Once: puts the local «SkyDrive Local Signing» identity into the GitHub repository secrets, so release builds
# are signed by it too (permissions survive updates; the app accepts only updates signed by it).
# Run it yourself: it handles a private key. Needs `gh auth login` with access to the repository.
set -euo pipefail
REPO="${1:-adaybekovt-boop/SKYNT}"
KC="$HOME/Library/Keychains/skydrive-signing.keychain-db"
PW_FILE="$HOME/Library/Application Support/SkyDrive/signing/keychain-password"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
security unlock-keychain -p "$(cat "$PW_FILE")" "$KC"
P12_PW="$(openssl rand -hex 24)"
security export -k "$KC" -t identities -f pkcs12 -P "$P12_PW" -o "$TMP/signing.p12"
base64 -i "$TMP/signing.p12" | gh secret set SKYDRIVE_SIGNING_P12 --repo "$REPO"
printf '%s' "$P12_PW" | gh secret set SKYDRIVE_SIGNING_P12_PASSWORD --repo "$REPO"
echo "Secrets set for $REPO"
