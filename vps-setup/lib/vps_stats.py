#!/usr/bin/env python3
"""Read real container cgroup v2 stats for Altare NewVps (never host totals)."""
import json, math, os, subprocess, time

DISK_TOTAL_BYTES = 15 * 1024 * 1024 * 1024  # 15 GiB Altare plan quota
DISK_CACHE_FILE = "/tmp/.vps_disk_cache.json"
DISK_CACHE_TTL = 300  # 5 minutes

def _read_text(path, default=""):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return f.read().strip()
    except Exception:
        return default

def get_memory():
    max_s = _read_text("/sys/fs/cgroup/memory.max", "4294967296")
    total = 4 * 1024**3 if max_s in ("max", "") else int(max_s)
    cur = int(_read_text("/sys/fs/cgroup/memory.current", "0") or 0)
    stat = {}
    for line in _read_text("/sys/fs/cgroup/memory.stat").splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].isdigit():
            stat[parts[0]] = int(parts[1])
    file_cache = stat.get("file", 0)
    anon = stat.get("anon", cur)
    kernel = stat.get("kernel", 0)
    buff_cache = file_cache
    used = min(total, max(0, cur - file_cache))
    free = max(0, total - cur)
    avail = max(0, total - used)
    shmem = stat.get("shmem", 0)
    sw_max_s = _read_text("/sys/fs/cgroup/memory.swap.max", "0")
    sw_total = 0 if sw_max_s in ("max", "") else int(sw_max_s)
    sw_used = int(_read_text("/sys/fs/cgroup/memory.swap.current", "0") or 0)
    sw_free = max(0, sw_total - sw_used)
    return {
        "total": total, "used": used, "free": free,
        "shared": shmem, "buff_cache": buff_cache, "available": avail,
        "raw_current": cur, "anon": anon, "kernel": kernel,
        "swap_total": sw_total, "swap_used": sw_used, "swap_free": sw_free,
    }

def get_cpu():
    raw = _read_text("/sys/fs/cgroup/cpu.max", "175000 100000").split()
    if len(raw) == 2 and raw[0] != "max":
        quota, period = int(raw[0]), max(1, int(raw[1]))
        cores_float = quota / period
    else:
        cores_float = 1.75
    return {
        "cores_float": cores_float,
        "cores_int": max(1, math.ceil(cores_float)),
        "percent_max": int(round(cores_float * 100)),
    }

def get_disk(force_refresh=False):
    if not force_refresh and os.path.exists(DISK_CACHE_FILE):
        try:
            d = json.load(open(DISK_CACHE_FILE, "r", encoding="utf-8"))
            if time.time() - d.get("ts", 0) < DISK_CACHE_TTL and "used" in d:
                used = int(d["used"])
                avail = max(0, DISK_TOTAL_BYTES - used)
                pct = min(100, int(round((used / DISK_TOTAL_BYTES) * 100)))
                return {"total": DISK_TOTAL_BYTES, "used": used, "avail": avail, "pct": pct}
        except Exception:
            pass
    try:
        out = subprocess.check_output(
            ["du", "-skx", "/root", "/home", "/tmp", "/var", "/usr", "/opt", "/etc"],
            stderr=subprocess.DEVNULL, text=True, timeout=20,
        )
        used_kb = sum(int(line.split()[0]) for line in out.splitlines() if line.split() and line.split()[0].isdigit())
        used = used_kb * 1024
    except Exception:
        used = 0
    try:
        tmp = DISK_CACHE_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"ts": time.time(), "used": used}, f)
        os.replace(tmp, DISK_CACHE_FILE)
    except Exception:
        pass
    avail = max(0, DISK_TOTAL_BYTES - used)
    pct = min(100, int(round((used / DISK_TOTAL_BYTES) * 100))) if DISK_TOTAL_BYTES else 0
    return {"total": DISK_TOTAL_BYTES, "used": used, "avail": avail, "pct": pct}

def fmt_bytes(b, si=False):
    base = 1000.0 if si else 1024.0
    units = ["B", "K", "M", "G", "T"] if si else ["B", "Ki", "Mi", "Gi", "Ti"]
    v = float(b)
    for u in units:
        if abs(v) < base or u == units[-1]:
            if u == "B":
                return f"{int(v)}B"
            return f"{v:.1f}{u}" if v < 10 else f"{int(round(v))}{u}"
        v /= base

def get_uptime_str():
    try:
        with open("/proc/stat") as f:
            pass
        # Use PID 1 start time from /proc/1/stat
        with open("/proc/uptime") as f:
            sec = int(float(f.read().split()[0]))
        try:
            clk = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
            st = int(open("/proc/1/stat").read().split(")")[1].split()[19])
            sec = max(0, int(float(open("/proc/uptime").read().split()[0]) - st / clk))
        except Exception:
            pass
        d, rem = divmod(sec, 86400)
        h, rem = divmod(rem, 3600)
        m, _ = divmod(rem, 60)
        parts = []
        if d: parts.append(f"{d}d")
        if h: parts.append(f"{h}h")
        parts.append(f"{m}m")
        return " ".join(parts)
    except Exception:
        return "N/A"
