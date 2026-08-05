#!/usr/bin/env bash
# scripts/ci-gates.sh — fail the build on any architectural violation.
# Enforces the SwiftFlac architectural invariants as build failures
# (spec §49.1). Run from the package root.
set -euo pipefail

# 1. No Foundation outside FLACIO.
if grep -rn --include=*.swift 'import Foundation' Sources \
   | grep -v '^Sources/FLACIO/'; then
  echo "❌ Foundation imported outside FLACIO"; exit 1
fi

# 2. Decoder and Encoder must not import each other.
if grep -rln 'import FLACEncoder' Sources/FLACDecoder 2>/dev/null; then
  echo "❌ decoder imports encoder"; exit 1
fi
if grep -rln 'import FLACDecoder' Sources/FLACEncoder 2>/dev/null; then
  echo "❌ encoder imports decoder"; exit 1
fi

# 3. No nondeterministic APIs feeding the codec.
if grep -rnE '\b(Hasher|arc4random|UUID\(\)|Date\(\))' \
   Sources/FLACPrimitives Sources/FLACModel Sources/FLACDecoder Sources/FLACEncoder 2>/dev/null; then
  echo "❌ nondeterministic API in codec path"; exit 1
fi

# 4. Every source file carries the SPDX header.
missing=$(grep -rL 'SPDX-License-Identifier: LGPL-3.0-or-later' Sources --include=*.swift 2>/dev/null || true)
if [ -n "$missing" ]; then
  echo "❌ missing SPDX header:"; echo "$missing"; exit 1
fi

echo "✅ architecture gates passed"
