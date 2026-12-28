#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "=== Installing vidrift (Termux) ==="
if ! command -v fzf >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  pkg update -y
  pkg install -y fzf jq
fi
install -m 755 "$SCRIPT_DIR/vidrift" "$PREFIX/bin/vidrift"
echo "Installed! Run: vidrift (or vidrift -c to resume)"
