#!/bin/sh
# Builds the Cinestash app for Meta Quest (an .apk to sideload).
#   TMDB_KEY=your-key ./build.sh          → dist/Cinestash-Quest-<version>.apk
# Needs the Android SDK (ANDROID_HOME) with NDK 29.0.14206865 and CMake 3.31.6, and Java 17+.
set -e
cd "$(dirname "$0")"

# Node.js for Android, from the nodejs-mobile project (MIT licence). Too big for git, so it's
# downloaded the first time.
NODE_VERSION=18.20.4
if [ ! -f app/libnode/bin/arm64-v8a/libnode.so ]; then
  echo "Downloading Node.js for Android $NODE_VERSION…"
  TMP="$(mktemp -d)"
  curl -fsSL -o "$TMP/node.tgz" "https://registry.npmjs.org/nodejs-mobile-react-native/-/nodejs-mobile-react-native-$NODE_VERSION.tgz"
  tar xzf "$TMP/node.tgz" -C "$TMP" package/android/libnode/bin/arm64-v8a package/android/libnode/include package/LICENSE
  mkdir -p app/libnode/bin
  rm -rf app/libnode/bin/arm64-v8a app/libnode/include
  mv "$TMP/package/android/libnode/bin/arm64-v8a" app/libnode/bin/
  mv "$TMP/package/android/libnode/include" app/libnode/
  cp "$TMP/package/LICENSE" app/libnode/LICENSE
  rm -rf "$TMP"
fi

# The signing key, made once. Keep cinestash-quest.keystore and keystore.properties safe (not in
# git): later versions must be signed with the same key to install over this one.
if [ ! -f keystore.properties ]; then
  PASS="$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
  keytool -genkeypair -keystore cinestash-quest.keystore -alias cinestash -keyalg RSA -keysize 2048 \
    -validity 10000 -storepass "$PASS" -keypass "$PASS" -dname "CN=Cinestash" >/dev/null 2>&1
  printf 'storeFile=cinestash-quest.keystore\nstorePassword=%s\nkeyAlias=cinestash\nkeyPassword=%s\n' "$PASS" "$PASS" > keystore.properties
  echo "Made a new signing key: cinestash-quest.keystore (keep it, with keystore.properties)."
fi

[ -n "$TMDB_KEY" ] || echo "No TMDB_KEY set: the app will ask for one in Settings."
./gradlew -q :app:assembleRelease
VERSION="$(sed -n 's/.*versionName = "\(.*\)".*/\1/p' app/build.gradle.kts)"
mkdir -p dist
cp app/build/outputs/apk/release/app-release.apk "dist/Cinestash-Quest-$VERSION.apk"
ls -la "dist/Cinestash-Quest-$VERSION.apk"
