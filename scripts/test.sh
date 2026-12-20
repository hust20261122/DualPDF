#!/bin/bash
# Tests the layout engine with the Python environment the app installed
# (Settings → 排版引擎), or with $PYTHON.
set -euo pipefail
cd "$(dirname "$0")/.."
PYTHON="${PYTHON:-$HOME/Library/Application Support/DualPDF/engine-venv/bin/python3}"
[ -x "$PYTHON" ] || { echo "No layout engine yet: install it in the app (设置 → 排版引擎) or set PYTHON" >&2; exit 1; }
"$PYTHON" tests/test_engine.py "$@"
