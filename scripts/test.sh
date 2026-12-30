#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
source scripts/toolchain.sh
exec swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} "$@"
