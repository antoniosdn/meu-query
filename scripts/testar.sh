#!/bin/bash
# Compila e testa o núcleo contra um servidor temporário em 127.0.0.1.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product querycheck
BIN="$(swift build --show-bin-path)/querycheck"
D="$(mktemp -d /tmp/querycheck.XXXXXX)"; PID=
trap '[ -n "$PID" ] && kill "$PID" 2>/dev/null; rm -rf "$D"' EXIT
python3 scripts/servidor_teste.py > "$D/porta" & PID=$!
for _ in $(seq 50); do [ -s "$D/porta" ] && break; sleep 0.1; done
CHECK_DIR="$D" CHECK_PORT="$(cat "$D/porta")" "$BIN"
