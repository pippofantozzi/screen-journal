#!/usr/bin/env bash
# Downloads the pinned WeSpeaker voice model into Resources/Models/ and verifies every file,
# so each release ships the exact model the recognition thresholds were tuned on.
set -euo pipefail
cd "$(dirname "$0")/.."

REVISION="b358f33f9e268a15aaf4aae0d4e747b82a8499e6"
BASE="https://huggingface.co/aufklarer/WeSpeaker-ResNet34-LM-CoreML/resolve/$REVISION/wespeaker.mlmodelc"
MODEL="Resources/Models/wespeaker.mlmodelc"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

while read -r checksum file; do
  mkdir -p "$STAGING/$(dirname "$file")"
  curl -fsSL "$BASE/$file" -o "$STAGING/$file"
  echo "$checksum  $STAGING/$file" | shasum -a 256 -c - >/dev/null
done <<'FILES'
bf152705e26efe04fac84bc332c395443d4b5c4cc1b2891ffd5e274e53b365b2 coremldata.bin
885d8e956a649e79a099e35acf367021c86091e321ebef26e2ad9d89c3ff757f metadata.json
e1f3d6188067607d5e91aa5004aeffb35c9f367b85628eff2e87c59ac5c379f2 model.mil
f22f984e4419ebc6682dbe6a2ce990c876144eb6e43e9e4843b92917bdcd5ba7 analytics/coremldata.bin
6dba18a57a81b1e872802ca4def29541bb7900ccff430d9b2040092cadd7d688 weights/weight.bin
FILES

rm -rf "$MODEL"
mkdir -p "$(dirname "$MODEL")"
mv "$STAGING" "$MODEL"
trap - EXIT
echo "Fetched $MODEL @ ${REVISION:0:7}"
