#!/bin/bash
# One-time setup on a Mac: generates Cinestash.xcodeproj and opens it in Xcode.
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    echo "Installing XcodeGen with Homebrew…"
    brew install xcodegen
  else
    echo "Please install Homebrew (https://brew.sh) or XcodeGen, then run this again."
    exit 1
  fi
fi

if [ ! -f Config/Secrets.xcconfig ]; then
  cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig
  echo "Created Config/Secrets.xcconfig – fill in your keys (see README)."
fi

xcodegen generate
open Cinestash.xcodeproj
