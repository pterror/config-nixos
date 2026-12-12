#!/usr/bin/env bash
# bump-nodes.sh: Update custom_nodes.json to latest HEAD for each pinned node.
#
# For every entry in custom_nodes.json, fetch the upstream default-branch HEAD
# via the GitHub API, prefetch the tarball to get a fresh sha256, and rewrite
# the file in place. Prints a summary diff at the end. Requires `gh`, `jq`,
# and `nix`.

set -u -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
JSON="$SCRIPT_DIR/../custom_nodes.json"

if ! command -v gh >/dev/null || ! command -v jq >/dev/null; then
    echo "Need gh and jq on PATH" >&2
    exit 1
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

count=$(jq 'length' "$JSON")
updated=0

# Stream entries through jq so we can rebuild a fresh array.
echo "[" > "$tmp"

for i in $(seq 0 $((count - 1))); do
    entry=$(jq -c ".[$i]" "$JSON")
    name=$(jq -r '.name'  <<<"$entry")
    owner=$(jq -r '.owner' <<<"$entry")
    repo=$(jq -r '.repo'  <<<"$entry")
    old_rev=$(jq -r '.rev' <<<"$entry")

    new_rev=$(gh api "repos/$owner/$repo/commits/HEAD" --jq .sha 2>/dev/null || true)
    if [ -z "$new_rev" ]; then
        echo "  ! $name: failed to fetch HEAD, keeping $old_rev" >&2
        new_rev="$old_rev"
        new_hash=$(jq -r '.hash' <<<"$entry")
    elif [ "$new_rev" = "$old_rev" ]; then
        new_hash=$(jq -r '.hash' <<<"$entry")
    else
        raw=$(nix-prefetch-url --unpack "https://github.com/$owner/$repo/archive/$new_rev.tar.gz" 2>/dev/null)
        if [ -z "$raw" ]; then
            echo "  ! $name: prefetch failed at $new_rev, keeping $old_rev" >&2
            new_rev="$old_rev"
            new_hash=$(jq -r '.hash' <<<"$entry")
        else
            new_hash=$(nix hash convert --hash-algo sha256 --to sri "$raw")
            updated=$((updated + 1))
            echo "  ~ $name: ${old_rev:0:10} -> ${new_rev:0:10}"
        fi
    fi

    sep=","; [ "$i" -eq "$((count - 1))" ] && sep=""
    jq -nc --arg name "$name" --arg owner "$owner" --arg repo "$repo" \
           --arg rev "$new_rev" --arg hash "$new_hash" \
           '{name: $name, owner: $owner, repo: $repo, rev: $rev, hash: $hash}' \
        | sed 's/^/  /' \
        | sed "s/\$/$sep/" >> "$tmp"
done

echo "]" >> "$tmp"

mv "$tmp" "$JSON"
trap - EXIT
echo
echo "Bumped $updated of $count nodes."
