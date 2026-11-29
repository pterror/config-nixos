#!/usr/bin/env bash
set -euo pipefail

# Run independent package updaters in parallel, with labelled output.
# Usage: ./modules/update-all.sh [codex|claude-code|wyldfire|marinara ...]
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGES=(codex claude-code wyldfire marinara)

usage() {
    echo "Usage: $0 [codex|claude-code|wyldfire|marinara ...]"
    echo "With no arguments, update all four packages to their latest versions."
    echo "For a specific version, run the individual updater directly."
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
if [[ $# -gt 0 ]]; then
    PACKAGES=("$@")
fi

# Validate the entire selection before any updater modifies files.
for package in "${PACKAGES[@]}"; do
    case "$package" in
        codex|claude-code|wyldfire|marinara) ;;
        *) echo "Unknown package: $package" >&2; usage >&2; exit 2 ;;
    esac
done

PIDS=()
stop_updates() {
    if [[ ${#PIDS[@]} -gt 0 ]]; then
        kill "${PIDS[@]}" 2>/dev/null || true
        wait "${PIDS[@]}" 2>/dev/null || true
    fi
    exit "$1"
}
trap 'stop_updates 130' INT
trap 'stop_updates 143' TERM

# Start each package only once, even if it was selected more than once.
SELECTED=()
for package in "${PACKAGES[@]}"; do
    if [[ " ${SELECTED[*]} " == *" $package "* ]]; then
        continue
    fi
    SELECTED+=("$package")
    printf 'Starting %s updater...\n' "$package"
    (
        bash "$SCRIPT_DIR/update-$package.sh" 2>&1 | sed -u "s/^/[$package] /"
    ) &
    PIDS+=("$!")
done

SUCCEEDED=()
FAILED=()
for i in "${!PIDS[@]}"; do
    package=${SELECTED[$i]}
    if wait "${PIDS[$i]}"; then
        SUCCEEDED+=("$package")
    else
        FAILED+=("$package")
    fi
done

printf '\nUpdate summary\n'
if [[ ${#SUCCEEDED[@]} -gt 0 ]]; then
    printf 'Succeeded: %s\n' "${SUCCEEDED[*]}"
fi
if [[ ${#FAILED[@]} -gt 0 ]]; then
    printf 'Failed: %s\n' "${FAILED[*]}" >&2
    exit 1
fi
echo "Rebuild NixOS to install the updated packages."
