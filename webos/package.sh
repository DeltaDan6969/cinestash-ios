#!/bin/sh
# Builds the .ipk for LG TVs. Needs Node and LG's tool: npm i -g @webos-tools/cli
set -e
cd "$(dirname "$0")"
OUT="${1:-dist}"
STAGE="$(mktemp -d)"
mkdir -p "$STAGE/app" "$OUT"
cp -R appinfo.json index.html icon.png largeIcon.png splash.png css js "$STAGE/app/"
ares-package "$STAGE/app" services/com.cinestash.tv.service -o "$OUT"
rm -rf "$STAGE"
ls -la "$OUT"
