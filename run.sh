#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ ! -x "$SCRIPT_DIR/.venv/bin/python" ]; then
  echo "未检测到虚拟环境，请先运行: ./setup.sh" >&2
  exit 1
fi

exec "$SCRIPT_DIR/.venv/bin/python" "$SCRIPT_DIR/icloud_sync.py" "$@"
