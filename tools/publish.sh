#!/usr/bin/env bash
# Publish the committed state of this repo to the Steam Workshop (like a push).
#   tools/publish.sh            update the Workshop item with HEAD
#   tools/publish.sh --dry-run  build the .gma and show the change notes, do not upload
#   tools/publish.sh --icon     also replace the Workshop icon with workshop/icon.jpg (512x512 JPEG)
# Needs: Steam running and logged in as the item's owner; Garry's Mod installed.
# After a successful upload HEAD is tagged workshop-<UTC date-time>; the change
# notes are the commit subjects since the previous workshop-* tag.
set -euo pipefail

ITEM_ID=3848305404
GMOD_BIN="${GMOD_BIN:-D:/Steam/steamapps/common/GarrysMod/bin}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DRY=0; ICON=()
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --icon) ICON=(-icon "$REPO/workshop/icon.jpg") ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

cd "$REPO"
if [ -n "$(git status --porcelain -- lua addon.json)" ]; then
    echo "Uncommitted changes in lua/ or addon.json: only committed code is published." >&2
    git status --short -- lua addon.json >&2
fi

# Change notes: commit subjects since the last published tag
LAST="$(git describe --tags --match 'workshop-*' --abbrev=0 2>/dev/null || true)"
if [ -n "$LAST" ]; then RANGE="$LAST..HEAD"; else RANGE="HEAD"; fi
NOTES="$(git log -n 30 --no-merges --format='- %s' $RANGE -- lua addon.json)"
[ -z "$NOTES" ] && { echo "Nothing new in lua/ or addon.json since $LAST."; exit 0; }
# The in-game "what's new" must be rewritten for every release
news() { sed -n '/^Dispatcher.NEWS = {/,/^}/p'; }
if [ -n "$LAST" ] && [ "$(git show "$LAST:lua/autorun/server/dispatcher_init.lua" | tr -d '\r' | news)" = "$(git show HEAD:lua/autorun/server/dispatcher_init.lua | tr -d '\r' | news)" ]; then
    echo "Dispatcher.NEWS is the same as in $LAST: rewrite it for this release (lua/autorun/server/dispatcher_init.lua)." >&2
    [ $DRY = 1 ] || exit 1
fi
VERSION="$(grep -o 'Dispatcher.VERSION = "[^"]*"' lua/autorun/server/dispatcher_init.lua | cut -d'"' -f2)"
# The newest CHANGELOG.md section, when it is for this version: player-facing
# notes instead of the commit subjects
CL="$(awk '/^## /{n++} n==1' CHANGELOG.md 2>/dev/null || true)"
if [ -n "$CL" ] && echo "$CL" | head -1 | grep -qF "$VERSION"; then
    # Markdown -> Steam BBCode: **bold** -> [b]bold[/b], no backticks
    NOTES="$(echo "$CL" | tail -n +2 | sed '/^$/d' | sed -E 's/\*\*([^*]+)\*\*/[b]\1[\/b]/g; s/`//g')"
fi
CHANGES="$VERSION ($(git rev-parse --short HEAD))
$NOTES"

# Snapshot of HEAD -> .gma
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
git archive HEAD | tar -x -C "$TMP"
GMA="$TMP/dispatcher.gma"
"$GMOD_BIN/gmad.exe" create -folder "$TMP" -out "$GMA" | tail -2

echo "---- change notes ----"
echo "$CHANGES"
echo "----------------------"
if [ $DRY = 1 ]; then echo "Dry run: not uploaded."; exit 0; fi

"$GMOD_BIN/gmpublish.exe" update -addon "$GMA" -id "$ITEM_ID" "${ICON[@]}" -changes "$CHANGES"
TAG="workshop-$(date -u +%Y%m%d-%H%M)"
git tag "$TAG"
echo "Published $(git rev-parse --short HEAD) as $TAG. Push the tag: git push origin $TAG"
