#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: bash scripts/release.sh <version> [release-notes]"
  echo "Example: bash scripts/release.sh 1.0.1 '新增某功能'"
  exit 1
fi

VER="${1#v}"
TAG="v${VER}"
NOTES="${2:-Release ${TAG}}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> Bumping version to ${VER}..."
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VER}" desktop/Info.plist
CUR_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" desktop/Info.plist 2>/dev/null || echo "1")
NEXT_BUILD=$((CUR_BUILD + 1))
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${NEXT_BUILD}" desktop/Info.plist
node -e '
const fs = require("fs");
const p = JSON.parse(fs.readFileSync("package.json", "utf8"));
p.version = process.argv[1];
fs.writeFileSync("package.json", JSON.stringify(p, null, 2) + "\n");
' "$VER"

echo "==> Building macOS .app & .dmg..."
bash desktop/build_mac.sh

echo "==> Deploying Cloudflare Workers..."
npx wrangler deploy

echo "==> Committing & pushing ${TAG}..."
git add -A
git commit -m "release: ${TAG} ${NOTES}" || true
git tag -f "$TAG"
git push origin main
git push -f origin "$TAG"

echo "==> Publishing GitHub Release ${TAG}..."
DMG="dist/Qianwen-Multimodal-Studio-macOS.dmg"
if gh release view "$TAG" >/dev/null 2>&1; then
  gh release upload "$TAG" "$DMG" --clobber
else
  gh release create "$TAG" "$DMG" --title "Qianwen Multimodal Studio ${TAG}" --notes "$NOTES"
fi

echo "RELEASE_OK: ${TAG}"
