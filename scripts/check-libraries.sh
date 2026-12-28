#!/usr/bin/env bash
# Fails when the app needs a library that isn't inside it: such an app closes at launch on a real
# device, but still runs on the Mac that built it.
#   scripts/check-libraries.sh path/to/Cinestash.app
set -euo pipefail
APP="$1"; missing=0; checked=0
while IFS= read -r binary; do
  while IFS= read -r library; do
    checked=$((checked + 1))
    file="${library#@rpath/}"
    if [ ! -e "$APP/Frameworks/$file" ] && [ ! -e "$APP/$file" ]; then
      echo "error: $(basename "$binary") needs $file, which isn't in the app"
      missing=1
    fi
  done < <(xcrun otool -L "$binary" | awk '/^\t@rpath\// {print $1}' | grep -v '/libswift' | sort -u)
done < <(find "$APP" -maxdepth 1 -type f \( -name "$(basename "$APP" .app)" -o -name '*.dylib' \); find "$APP/Frameworks" -maxdepth 2 -type f -perm -u+x 2>/dev/null)
echo "Checked $checked library links"
[ "$checked" -gt 0 ] || { echo "error: found nothing to check"; exit 1; }
exit $missing
