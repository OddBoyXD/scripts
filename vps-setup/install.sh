#!/usr/bin/env bash
set -euo pipefail

# 1-Click VPS Restore Script (Altare / cgroup v2 containers)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== Installing VPS-only monitoring & utilities ==="
mkdir -p /usr/local/bin /usr/local/lib

# 1. Install helper lib
install -m 644 "$SCRIPT_DIR/lib/vps_stats.py" /usr/local/lib/vps_stats.py

# 2. Build LD_PRELOAD proc shim (temporarily installs gcc, then cleans up)
if ! command -v gcc >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends gcc libc6-dev
  CLEAN_GCC=1
else
  CLEAN_GCC=0
fi

gcc -shared -fPIC -O2 -o /usr/local/lib/vps_proc_shim.so "$SCRIPT_DIR/lib/vps_proc_shim.c" -ldl

if [[ "$CLEAN_GCC" == "1" ]]; then
  DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq gcc libc6-dev >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get autoremove -y -qq >/dev/null 2>&1 || true
  apt-get clean >/dev/null 2>&1 || true
fi

# 3. Install wrappers & tools
for f in free df nproc uptime htop neofetch sb-status restart; do
  install -m 755 "$SCRIPT_DIR/bin/$f" "/usr/local/bin/$f"
done
ln -sf /usr/local/bin/neofetch /usr/local/bin/fastfetch
ln -sf /usr/local/bin/neofetch /usr/local/bin/screenfetch

# 4. Install tmux config & permanent root@OddBoyXD prompt
if [[ -f "$SCRIPT_DIR/config/tmux.conf" ]]; then
  install -m 644 "$SCRIPT_DIR/config/tmux.conf" /root/.tmux.conf
fi
if [[ -f "$SCRIPT_DIR/config/vps-prompt.sh" ]]; then
  install -m 644 "$SCRIPT_DIR/config/vps-prompt.sh" /etc/profile.d/vps-prompt.sh
  if ! grep -q "vps-prompt.sh" /root/.bashrc 2>/dev/null; then
    printf "\n# Permanent root@OddBoyXD prompt\n[ -f /etc/profile.d/vps-prompt.sh ] && . /etc/profile.d/vps-prompt.sh\n" >> /root/.bashrc
  fi
fi

# 5. Remind about restart env (never hardcoded in repo)
if [[ ! -f /etc/altare-vps.env ]]; then
  cat > /etc/altare-vps.env << 'EOF'
# Fill in your Altare credentials for the `restart` command:
ALTARE_TOKEN=""
ALTARE_SERVER_ID=""
EOF
  chmod 600 /etc/altare-vps.env
  echo "Created /etc/altare-vps.env — fill in ALTARE_TOKEN & ALTARE_SERVER_ID for `restart`."
fi

echo "=== Done! Test with: free -h && df -h / && uptime && nproc && neofetch ==="
