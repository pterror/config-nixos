#!/usr/bin/env bash
set -euo pipefail

# Update Marinara's source pin and pnpm dependency hash together.
# Usage: ./modules/update-marinara.sh
# Requires access to the Nix daemon and network to fetch dependencies.
if [[ $# -ne 0 ]]; then
    echo "Usage: $0" >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
NIX_FILE="$REPO_DIR/flakes/marinara/package.nix"
UPDATE_TMP=$(mktemp -d)
cp "$REPO_DIR/flake.lock" "$UPDATE_TMP/flake.lock"
cp "$NIX_FILE" "$UPDATE_TMP/package.nix"
UPDATE_COMPLETE=false
cleanup() {
    if [[ $UPDATE_COMPLETE != true ]]; then
        cp "$UPDATE_TMP/flake.lock" "$REPO_DIR/flake.lock"
        cp "$UPDATE_TMP/package.nix" "$NIX_FILE"
        echo "Update failed; restored the previous lock file and package." >&2
    fi
    rm -rf "$UPDATE_TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

nix flake update --flake "$REPO_DIR" marinara/marinara-src

# Build just the dependency fetcher with a fake hash. Nix reports its actual
# hash on mismatch, even when the old dependency output is already cached.
export MARINARA_UPDATE_ROOT="$REPO_DIR"
DEPS_EXPR='let
  root = builtins.getFlake (builtins.getEnv "MARINARA_UPDATE_ROOT");
  package = root.inputs.marinara.packages.${builtins.currentSystem}.marinara-engine;
in package.pnpmDeps.overrideAttrs (_: { outputHash = ""; })'
echo "Fetching Marinara's pnpm dependencies to compute their hash..."
if nix build --impure --no-link --print-out-paths --expr "$DEPS_EXPR" \
    >"$UPDATE_TMP/output" 2>"$UPDATE_TMP/build.log"; then
    DEPS_HASH=$(nix hash path "$(cat "$UPDATE_TMP/output")")
else
    cat "$UPDATE_TMP/build.log" >&2
    DEPS_HASH=$(sed -nE 's/^[[:space:]]*got:[[:space:]]+(sha256-[A-Za-z0-9+/=]+)[[:space:]]*$/\1/p' "$UPDATE_TMP/build.log")
    if [[ -z $DEPS_HASH || $DEPS_HASH == *$'\n'* ]]; then
        echo "Could not determine the pnpm dependency hash." >&2
        exit 1
    fi
fi

sed -i "s|hash = \"sha256-[^\"]*\";|hash = \"$DEPS_HASH\";|" "$NIX_FILE"

# Verify the recorded hash using the real dependency derivation.
nix build --impure --no-link --expr 'let
  root = builtins.getFlake (builtins.getEnv "MARINARA_UPDATE_ROOT");
in root.inputs.marinara.packages.${builtins.currentSystem}.marinara-engine.pnpmDeps'

UPDATE_COMPLETE=true
echo "Updated Marinara's source and pnpm hash ($DEPS_HASH). Rebuild NixOS to install it."
