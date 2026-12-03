#!/bin/bash
# Release build signed with a local Apple Development identity, so macOS TCC grants
# (Accessibility, Automation) survive rebuilds. An ad-hoc linker signature changes
# identity on every build and silently drops them.
#
# Override the identity with CODESIGN_IDENTITY="<name or SHA-1>".
set -euo pipefail

cd "$(dirname "$0")/.."

identity="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [ -z "$identity" ]; then
  echo "No Apple Development signing identity found; set CODESIGN_IDENTITY." >&2
  exit 1
fi

swift build -c release
codesign --force --options runtime --identifier com.mathieux51.LogicProMCP \
  --sign "$identity" .build/release/LogicProMCP
codesign --verify --verbose .build/release/LogicProMCP
echo "Signed with: $identity"
