#!/bin/bash
# Sign nested runtime code before it is sealed into the Search resource bundle.
set -euo pipefail
runtime="${1:?runtime directory required}"
identity="${2:?signing identity required}"
if [[ ! -x "$runtime/RetraceRerankerHelper" ]]; then
  echo "Missing packaged Ettin helper. Run scripts/build_ettin_runtime.py first." >&2
  exit 1
fi
while IFS= read -r -d '' binary; do
  if /usr/bin/file -b "$binary" | /usr/bin/grep -q 'Mach-O'; then
    /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$binary"
  fi
done < <(/usr/bin/find "$runtime" -type f -print0)
while IFS= read -r -d '' framework; do
  /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$framework"
done < <(/usr/bin/find "$runtime" -depth -type d -name '*.framework' -print0)
/usr/bin/codesign --verify --strict "$runtime/RetraceRerankerHelper"
