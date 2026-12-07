#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun --sdk macosx swiftc -import-objc-header Libraries/CapyInference/CapyP2H1Inference.h \
  Apple/Mac/Models/ExactSentenceDecoder.swift Apple/Mac/Models/ChineseContextModel/ChineseInputContext.swift \
  Tests/ExactSentences.swift Libraries/CapyInference/libCapyInference.a -framework Accelerate -o "$tmp/check"
"$tmp/check" Resources/Models
lua Tests/sentence-selection.lua
