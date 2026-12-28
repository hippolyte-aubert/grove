#!/bin/bash
# Plays a UI script against a debug build. Usage: scripts/ui-check.sh steps.txt outdir /path/to/repo...
set -euo pipefail
STEPS="$1"; OUT="$2"; shift 2; mkdir -p "$OUT"
"$(dirname "$0")/../.build/debug/Grove" --ui-check "$STEPS" "$OUT" "$@"
