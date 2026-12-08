#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/bridge.h" <<'EOF'
#include "CapyUnifiedInference.h"
#include "CapyP2H1Inference.h"
#include "ChineseContextInference.h"
EOF
xcrun --sdk macosx swiftc -O -import-objc-header "$tmp/bridge.h" \
  -I Libraries/CapyInference \
  Apple/Mac/Models/ChineseContextModel/UnifiedMacModelEngine.swift \
  Apple/Mac/Models/ChineseContextModel/ChineseContextTeacher.swift \
  Apple/Mac/Models/ExactSentenceDecoder.swift Apple/Mac/Models/ChineseContextModel/ChineseInputContext.swift \
  Tests/ExactSentences.swift Libraries/CapyInference/libCapyInference.a -framework Accelerate -o "$tmp/check"
"$tmp/check" Resources/Models
lua Tests/sentence-selection.lua
