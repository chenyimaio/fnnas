#!/bin/bash
# Apply fnOS userspace customizations inside the mounted ROOTFS of the TF-card img.
# Runs in GitHub Actions; modifies only the ROOTFS tree, never eMMC.
#
# Version aware:
#   - 1.1.x  : needs our Mali-450 GPU status writer + JS patch (fnOS 1.1.31 has no ARM GPU UI)
#   - 1.2.x+ : official userspace has native ARM Mali support -> only patch update-check red dot + DB fixes
# Also installs fnos-webpatch.timer so patches are re-applied automatically after official system updates.
set -euo pipefail

ROOT="${1:?usage: apply-userspace.sh <rootfs-mount>}"
WWW="${ROOT}/usr/trim/www/assets"
VERSION="$(cat "${ROOT}/usr/trim/etc/version" 2>/dev/null || echo 1.1.31)"
mkdir -p "${WWW}" "${ROOT}/usr/local/sbin" "${ROOT}/etc/systemd/system"

echo "Userspace version in image: ${VERSION}"

# ---------------------------------------------------------------------------
# Common: runtime web patch script (used at build time and by timer after updates)
# ---------------------------------------------------------------------------
cat > "${ROOT}/usr/local/sbin/fnos-webpatch.sh" <<'SH'
#!/bin/bash
# Re-apply fnOS userspace patches after official system updates. Idempotent.
set -u
WWW=/usr/trim/www/assets
VER="$(cat /usr/trim/etc/version 2>/dev/null || echo 1.1.31)"
LOGTAG="fnos-webpatch"

# DB compatibility (idempotent)
HBA_PG=/etc/postgresql/15/main/pg_hba.conf
HBA_POOL=/usr/trim/config/pgbouncer/pg_hba.conf
for HBA in "$HBA_PG" "$HBA_POOL"; do
    if [ -f "$HBA" ]; then
        grep -q "^local[[:space:]]*ai_manager[[:space:]]*ai_manager[[:space:]]*trust" "$HBA" || \
            sed -i "1i local   ai_manager   ai_manager   trust" "$HBA" 2>/dev/null || true
    fi
done
if getent passwd postgres >/dev/null 2>&1 && command -v psql >/dev/null 2>&1; then
    su - postgres -s /bin/sh -c "psql -Atc \"SELECT 1 FROM pg_roles WHERE rolname='ai_manager'\"" 2>/dev/null | grep -q 1 || \
        su - postgres -s /bin/sh -c "psql -c \"CREATE ROLE ai_manager LOGIN;\"" 2>/dev/null || true
    su - postgres -s /bin/sh -c "psql -c \"GRANT CONNECT ON DATABASE ai_manager TO ai_manager;\"" 2>/dev/null || true
fi
getent group OfficialAppUsers >/dev/null 2>&1 || groupadd OfficialAppUsers 2>/dev/null || true

# GPU patch only for 1.1.x (1.2.x native ARM Mali support)
major_minor="${VER%%.*}"
minor="$(echo "${VER}" | cut -d. -f2)"
if [ "${major_minor}" = "1" ] && [ "${minor:-0}" -lt 2 ]; then
    RM_JS=""
    for cand in "${WWW}"/ResourceMonitor-*.js; do
        [ -f "$cand" ] || continue
        grep -q "resmoGpu" "$cand" && { RM_JS="$cand"; break; }
    done
    if [ -n "${RM_JS}" ]; then
        python3 - "$RM_JS" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p, 'r', encoding='utf-8').read()
s2, n1 = re.subn(r'[A-Za-z0-9_$]+\.resmoGpu\(\{\},\{timeout:1e3\}\)\.then\(',
                 "fetch('/assets/gpu_status.json?t='+Date.now(),{cache:'no-store'}).then(e=>e.json()).then(",
                 s, count=1)
s3, n2 = re.subn(r'\bls\[n\.vendorId\]', '(ls[n.vendorId]||n.vendor)', s2, count=1)
if n2 == 0:
    s3, n2 = re.subn(r'\bVe\[a\.vendorId\]', '(Ve[a.vendorId]||a.vendor)', s2, count=1)
if n1 == 1 and n2 == 1:
    open(p, 'w', encoding='utf-8').write(s3)
    print('GPU_PATCHED', p)
PY
    fi
    systemctl enable --now fnos-gpu-status.service 2>/dev/null || true
fi

# Update check red-dot disable (works for 1.1.31 and 1.2.x bundle patterns)
IDX_JS=""
for cand in "${WWW}"/index-*.js; do
    [ -f "$cand" ] || continue
    grep -q "CheckUpdateAfterSystemInit" "$cand" && { IDX_JS="$cand"; break; }
done
if [ -n "${IDX_JS}" ]; then
    python3 - "$IDX_JS" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p, 'r', encoding='utf-8').read()
orig = s
# disable auto emit function (1.1: Gdt=()=>{Va.emit("systemUpdate/...")}, 1.2: xJe=()=>{JY.emit(h$.CheckUpdateAfterSystemInit)})
s, n1 = re.subn(r'([A-Za-z0-9_$]+)=\(\)=>\{\s*[A-Za-z0-9_$]+\.emit\([^)]*CheckUpdateAfterSystemInit[^)]*\)\s*\}', r'\1=()=>{}', s, count=1)
# ignore checkUpdate result keys (1.1: jXe, 1.2: nJe)
s, n2 = re.subn(r'(Object\.keys\([A-Za-z0-9_$]+\)\.find\(([A-Za-z0-9_$]+)=>)([A-Za-z0-9_$]+)\.includes\(\2\)(\))', r'\1\3.includes(\2)&&false\4', s, count=1)
if n1 or n2:
    open(p, 'w', encoding='utf-8').write(s)
    print('UPDATE_PATCHED', p, 'trigger', n1, 'filter', n2)
PY
fi

# Reload services if running
systemctl daemon-reload 2>/dev/null || true
systemctl reload postgresql@15-main 2>/dev/null || true
systemctl reload pgbouncer 2>/dev/null || true
systemctl restart ai_manager 2>/dev/null || true
SH
chmod 755 "${ROOT}/usr/local/sbin/fnos-webpatch.sh"

# systemd service + timer for runtime re-patch (boot + every 5 minutes)
cat > "${ROOT}/etc/systemd/system/fnos-webpatch.service" <<'UNIT'
[Unit]
Description=Re-apply fnOS X88 Pro 13 userspace patches (version-aware, idempotent)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fnos-webpatch.sh
UNIT

cat > "${ROOT}/etc/systemd/system/fnos-webpatch.timer" <<'UNIT'
[Unit]
Description=Run fnos-webpatch every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true
Unit=fnos-webpatch.service

[Install]
WantedBy=timers.target
UNIT

cat > "${ROOT}/etc/systemd/system/fnos-firstboot-fixes.service" <<'UNIT'
[Unit]
Description=fnOS X88 Pro 13 boot fixes (DB compat + GPU status)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fnos-webpatch.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

# GPU status writer/writer only needed for 1.1.x
major_minor="${VERSION%%.*}"
minor="$(echo "${VERSION}" | cut -d. -f2)"
if [ "${major_minor}" = "1" ] && [ "${minor:-0}" -lt 2 ]; then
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
mkdir -p "${ROOT}/usr/trim/nginx/conf/conf.d"
cat > "${ROOT}/usr/trim/nginx/conf/conf.d/zz-fnos-gpu.conf" <<'CONF'
location = /assets/gpu_status.json {
    alias /run/fnos-gpu-status.json;
    default_type application/json;
    add_header Cache-Control "no-store";
    access_log off;
}
CONF
fi

mkdir -p "${ROOT}/etc/systemd/system/multi-user.target.wants" "${ROOT}/etc/systemd/system/timers.target.wants"
ln -sfn /etc/systemd/system/fnos-firstboot-fixes.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-firstboot-fixes.service"
ln -sfn /etc/systemd/system/fnos-webpatch.timer "${ROOT}/etc/systemd/system/timers.target.wants/fnos-webpatch.timer"
if [ "${major_minor}" = "1" ] && [ "${minor:-0}" -lt 2 ]; then
    ln -sfn /etc/systemd/system/fnos-gpu-status.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-gpu-status.service"
fi

# Run patch once inside the image tree (chroot) when possible
if command -v chroot >/dev/null 2>&1; then
    chroot "${ROOT}" /usr/local/sbin/fnos-webpatch.sh 2>/dev/null || true
fi

echo "USERSPACE_PATCH_OK version=${VERSION}"
