#!/bin/bash
# Apply fnOS userspace customizations inside the mounted ROOTFS of the TF-card img.
# Runs in GitHub Actions; modifies only the ROOTFS tree, never eMMC.
#
# Strategy (verified on real X88 Pro 13 hardware):
#   - Patch the JS source files directly in /usr/trim/www/assets (works reliably).
#   - Write gpu_status.json to /run (NOT /usr/trim/www/assets) so nginx's file
#     watcher does NOT enter a reload loop; serve it via nginx conf.d alias.
set -euo pipefail

ROOT="${1:?usage: apply-userspace.sh <rootfs-mount> <patch-dir>}"
WWW="${ROOT}/usr/trim/www/assets"
mkdir -p "${WWW}"

# ---------------------------------------------------------------------------
# 1) GPU status writer (Mali-450 Utgard)
# ---------------------------------------------------------------------------
cat > "${ROOT}/usr/local/sbin/fnos-gpu-status.py" <<'PY'
#!/usr/bin/env python3
import json, os, re, time

OUT = "/run/fnos-gpu-status.json"
LOAD = "/sys/class/devfreq/ff700000.gpu/load"
FREQ = "/sys/class/devfreq/ff700000.gpu/cur_freq"
GPU_MEM = "/sys/kernel/debug/mali/gpu_memory"


def read(path):
    try:
        with open(path, "r") as f:
            return f.read().strip()
    except Exception:
        return ""


def get_busy():
    m = re.match(r"\s*(\d+(?:\.\d+)?)", read(LOAD))
    if m:
        try:
            return max(0.0, min(100.0, float(m.group(1))))
        except Exception:
            pass
    return 0.0


def get_freq():
    try:
        return int(read(FREQ))
    except Exception:
        return 0


def get_mem():
    s = read(GPU_MEM)
    used = total = 0
    m = re.search(r"Mali mem usage:\s*(\d+)", s)
    if m:
        used = int(m.group(1))
    m = re.search(r"Mali mem limit:\s*(\d+)", s)
    if m:
        total = int(m.group(1))
    if total <= 0:
        used = 0
    return total, used, max(total - used, 0)


def write_json(obj):
    tmp = OUT + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, separators=(",", ":"))
        f.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, OUT)


def main():
    while True:
        busy, freq = get_busy(), get_freq()
        total, used, free = get_mem()
        payload = {"data": {"num": 1, "gpu": [{
            "index": 0, "vendor": "ARM", "vendorId": 0,
            "device": "Mali-450 MP2", "busy": round(busy, 2),
            "ram": {"total": total, "used": used, "free": free},
            "engine": {}, "freq": freq,
        }]}}
        try:
            write_json(payload)
        except Exception as e:
            print("write error:", e, flush=True)
        time.sleep(0.5)


if __name__ == "__main__":
    main()
PY
chmod 755 "${ROOT}/usr/local/sbin/fnos-gpu-status.py"

cat > "${ROOT}/etc/systemd/system/fnos-gpu-status.service" <<'UNIT'
[Unit]
Description=fnOS Mali GPU status writer for resource monitor
After=local-fs.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/sbin/fnos-gpu-status.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 "${ROOT}/etc/systemd/system/fnos-gpu-status.service"

# nginx alias ONLY for /assets/gpu_status.json (from /run, outside www watch tree)
mkdir -p "${ROOT}/usr/trim/nginx/conf/conf.d"
cat > "${ROOT}/usr/trim/nginx/conf/conf.d/zz-fnos-gpu.conf" <<'CONF'
location = /assets/gpu_status.json {
    alias /run/fnos-gpu-status.json;
    default_type application/json;
    add_header Cache-Control "no-store";
    access_log off;
}
CONF

# ---------------------------------------------------------------------------
# 2) Patch ResourceMonitor JS IN PLACE (both 1.1.31 and 1.2.1202 patterns)
# ---------------------------------------------------------------------------
RM_JS=""
for cand in "${WWW}"/ResourceMonitor-*.js; do
    [ -f "${cand}" ] || continue
    if grep -q "resmoGpu" "${cand}"; then
        RM_JS="$(basename "${cand}")"
        break
    fi
done
if [ -n "${RM_JS}" ]; then
    python3 - "${WWW}/${RM_JS}" <<'PY'
import sys
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()
# 1.1.31: se.resmoGpu({},{timeout:1e3}).then(a=>{...})
# 1.2.1202: b.resmoGpu({},{timeout:1e3}).then(
import re
s2, n1 = re.subn(r'[A-Za-z0-9_$]+\.resmoGpu\(\{\},\{timeout:1e3\}\)\.then\(',
                 "fetch('/assets/gpu_status.json?t='+Date.now(),{cache:'no-store'}).then(e=>e.json()).then(",
                 s, count=1)
# vendor fallback: 1.1.31 uses ls[n.vendorId], 1.2.1202 uses Ve[a.vendorId]
s3, n2 = re.subn(r'\bls\[n\.vendorId\]', '(ls[n.vendorId]||n.vendor)', s2, count=1)
if n2 == 0:
    s3, n2 = re.subn(r'\bVe\[a\.vendorId\]', '(Ve[a.vendorId]||a.vendor)', s2, count=1)
print("GPU PATCH", p, "fetch", n1, "vendor", n2, "len", len(s3))
if n1 != 1 or n2 != 1:
    raise SystemExit("GPU patch targets not found: " + p)
open(p, "w", encoding="utf-8").write(s3)
PY
fi

# ---------------------------------------------------------------------------
# 3) Patch main index JS IN PLACE: disable update-check red dot
# ---------------------------------------------------------------------------
IDX_JS=""
for cand in "${WWW}"/index-*.js; do
    [ -f "${cand}" ] || continue
    if grep -q "systemUpdate/CheckUpdateAfterSystemInit" "${cand}"; then
        IDX_JS="$(basename "${cand}")"
        break
    fi
done
if [ -n "${IDX_JS}" ]; then
    python3 - "${WWW}/${IDX_JS}" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()
# 1) disable automatic update check trigger after system init
s2, n1 = re.subn(r'Gdt=\(\)=>\{Va\.emit\("systemUpdate/CheckUpdateAfterSystemInit"\)\}', 'Gdt=()=>{}', s, count=1)
# 2) ignore kernel/trim/packages returned by liveupdate.check (no red dot)
s3, n2 = re.subn(r'return Object\.keys\(l\)\.find\(c=>jXe\.includes\(c\)\)\?l:null',
                 'return Object.keys(l).find(c=>jXe.includes(c)&&false)?l:null', s2, count=1)
print("UPDATE PATCH", p, "trigger", n1, "filter", n2, "len", len(s3))
if n1 != 1 or n2 != 1:
    raise SystemExit("update check patch targets not found: " + p)
open(p, "w", encoding="utf-8").write(s3)
PY
fi

# ---------------------------------------------------------------------------
# 4) PostgreSQL / ai_manager DB compatibility (first-boot idempotent service)
# ---------------------------------------------------------------------------
cat > "${ROOT}/usr/local/sbin/fnos-firstboot-fixes.sh" <<'SH'
#!/bin/bash
set -u
HBA_PG=/etc/postgresql/15/main/pg_hba.conf
HBA_POOL=/usr/trim/config/pgbouncer/pg_hba.conf
for HBA in "$HBA_PG" "$HBA_POOL"; do
    [ -f "$HBA" ] || continue
    cp -a "$HBA" "${HBA}.fnosbak" 2>/dev/null || true
    if ! grep -q "^local[[:space:]]*ai_manager[[:space:]]*ai_manager[[:space:]]*trust" "$HBA"; then
        sed -i "1i local   ai_manager   ai_manager   trust" "$HBA"
    fi
done
if getent passwd postgres >/dev/null 2>&1 && command -v psql >/dev/null 2>&1; then
    sudo -u postgres psql -Atc "SELECT 1 FROM pg_roles WHERE rolname='ai_manager'" 2>/dev/null | grep -q 1 || \
        sudo -u postgres psql -c "CREATE ROLE ai_manager LOGIN;" 2>/dev/null || true
    sudo -u postgres psql -c "GRANT CONNECT ON DATABASE ai_manager TO ai_manager;" 2>/dev/null || true
fi
if ! getent group OfficialAppUsers >/dev/null 2>&1; then
    groupadd OfficialAppUsers 2>/dev/null || true
fi
systemctl daemon-reload 2>/dev/null || true
systemctl enable --now fnos-gpu-status.service 2>/dev/null || true
systemctl reload postgresql@15-main 2>/dev/null || true
systemctl reload pgbouncer 2>/dev/null || true
systemctl restart ai_manager 2>/dev/null || true
SH
chmod 755 "${ROOT}/usr/local/sbin/fnos-firstboot-fixes.sh"

cat > "${ROOT}/usr/local/sbin/fnos-firstboot-fixes.service" <<'UNIT'
[Unit]
Description=fnOS X88 Pro 13 first-boot fixes (DB compat + GPU status)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fnos-firstboot-fixes.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 "${ROOT}/usr/local/sbin/fnos-firstboot-fixes.service"

mkdir -p "${ROOT}/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/fnos-gpu-status.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-gpu-status.service"
ln -sfn /usr/local/sbin/fnos-firstboot-fixes.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-firstboot-fixes.service"

echo "USERSPACE_PATCH_OK RM=${RM_JS:-none} IDX=${IDX_JS:-none}"
