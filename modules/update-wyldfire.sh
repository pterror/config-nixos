#!/usr/bin/env bash
set -euo pipefail

# Update the local Wyldfire package from upstream's prebuilt Debian release.
# Usage: ./modules/update-wyldfire.sh [version]
if [[ $# -gt 1 ]]; then
    echo "Usage: $0 [version]" >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NIX_FILE="$SCRIPT_DIR/wyldfire.nix"

if [[ $# -eq 1 ]]; then
    VERSION=${1#v}
else
    echo "Fetching latest Wyldfire release..."
    RELEASE=$(curl -fsSL https://api.github.com/repos/WyChatTeam/Wyldfire-releases/releases/latest)
    VERSION=$(printf '%s' "$RELEASE" | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v?([^"]+)".*/\1/p')
fi
if [[ ! $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Invalid Wyldfire version: $VERSION" >&2
    exit 1
fi

UPDATE_TMP=$(mktemp -d)
trap 'rm -rf "$UPDATE_TMP"' EXIT
URL="https://github.com/WyChatTeam/Wyldfire-releases/releases/download/v${VERSION}/Wyldfire_${VERSION}_amd64.deb"
echo "Downloading $URL..."
curl -fL "$URL" -o "$UPDATE_TMP/wyldfire.deb"
SRC_HASH=$(nix hash file "$UPDATE_TMP/wyldfire.deb")

# Only change the pin after both download and hashing succeed.
sed -i \
    -e "s|version = \"[^\"]*\";|version = \"$VERSION\";|" \
    -e "s|hash = \"sha256-[^\"]*\";|hash = \"$SRC_HASH\";|" \
    "$NIX_FILE"
echo "Updated Wyldfire to $VERSION ($SRC_HASH). Rebuild NixOS to install it."
