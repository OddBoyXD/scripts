# VPS Setup & 1-Click Restore (`vps-setup/`)

Complete backup of all custom VPS-only monitoring wrappers, native `LD_PRELOAD` `/proc` shim, `tmux` status bar (`sb-status`), and Altare `restart` helper.

> **Security:** Zero API keys, tokens, or server IDs are stored in this folder. Fill in `/etc/altare-vps.env` after restoring.

## 1-Click Restore on Any Fresh Altare VPS
```bash
git clone --depth 1 https://github.com/OddBoyXD/scripts.git /tmp/scripts
bash /tmp/scripts/vps-setup/install.sh
rm -rf /tmp/scripts
```

## What's Included
- **`lib/vps_proc_shim.c`** — Lightweight `LD_PRELOAD` shim intercepting `/proc/meminfo`, `/proc/cpuinfo`, `/proc/uptime`, and `/proc/loadavg` from cgroup v2 so native **`htop`**, **`free`**, and **`uptime`** show only your VPS (not the host node).
- **`lib/vps_stats.py`** — Shared cgroup v2 reader (`memory.max`, `cpu.max`, cached `15 GiB` disk quota, container uptime).
- **`bin/free`**, **`bin/htop`**, **`bin/uptime`** — Launch real `/usr/bin/*` binaries with `vps_proc_shim.so` *(pass `--host` for raw host node view)*.
- **`bin/df`**, **`bin/nproc`**, **`bin/neofetch`** *(+ `fastfetch` / `screenfetch` symlinks)* — VPS-only views.
- **`bin/sb-status`** — Live `tmux` usage bar for OpenCode providers (`SB1`, `SB2`, `QTM 20M`, `SYB 5M`, `M-1214`, `M-1017`, `HMS`, `FreePI`, `TokenHarbor`).
- **`bin/restart`** — Clean Altare server restart wrapper reading `ALTARE_TOKEN` & `ALTARE_SERVER_ID` from `/etc/altare-vps.env` (`restart --check` for status).
- **`config/tmux.conf`** — Saved `tmux` config.
