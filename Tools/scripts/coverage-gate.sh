#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# Evaluate existing evidence only. Never discover unrelated build products or run tests.
exec python3 -B Tools/scripts/coverage-gate.py "$@"
