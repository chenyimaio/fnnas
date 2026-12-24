#!/bin/bash
# Apply fnOS userspace customizations inside the mounted ROOTFS of the TF-card img.
# Runs in GitHub Actions (amd64/arm64), modifies only the ROOTFS tree, never eMMC.
set -euo pipefail

ROOT="${1:?usage: apply-userspace.sh <rootfs-mount> <patch-dir>}"
PATCHDIR="${2:?usage: apply-userspace.sh <rootfs-mount> <patch-dir>}"

WWW="${ROOT}/usr/trim/www/assets"
mkdir -p "${WWW}"

# ---------------------------------------------------------------------------
# 1) GPU status writer (Mali-450 Utgard, vendor fallback for ARM)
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

# nginx override outside watch source (/usr/trim/www): avoids nginx reload loop
mkdir -p "${ROOT}/usr/trim/nginx/conf/conf.d"
cat > "${ROOT}/usr/trim/nginx/conf/conf.d/zz-fnos-gpu.conf" <<'CONF'
location = /assets/ResourceMonitor-Cqde7uyF.js {
    alias /usr/local/share/fnos-gpu/ResourceMonitor-Cqde7uyF.js;
    default_type application/javascript;
    add_header Cache-Control "no-store";
    access_log off;
}
location = /assets/gpu_status.json {
    alias /run/fnos-gpu-status.json;
    default_type application/json;
    add_header Cache-Control "no-store";
    access_log off;
}
CONF

# ---------------------------------------------------------------------------
# 2) Frontend JS patches (nginx alias serves patched copies; watch source untouched)
#    File names are auto-detected in CI by parsing index.html / lazy imports.
# ---------------------------------------------------------------------------
mkdir -p "${ROOT}/usr/local/share/fnos-gpu"

# patch ResourceMonitor module: fetch our gpu_status.json + vendor fallback
RM_JS="$(basename "$(find "${WWW}" -maxdepth 1 -name 'ResourceMonitor-*.js' | head -1)")"
if [ -n "${RM_JS}" ] && [ -f "${WWW}/${RM_JS}" ]; then
    cp "${WWW}/${RM_JS}" "${ROOT}/usr/local/share/fnos-gpu/${RM_JS}"
    python3 - "${ROOT}/usr/local/share/fnos-gpu/${RM_JS}" <<'PY'
import sys
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()
old1 = "se.resmoGpu({},{timeout:1e3})"
new1 = "fetch('/assets/gpu_status.json?t='+Date.now(),{cache:'no-store'}).then(e=>e.json())"
if old1 in s:
    s = s.replace(old1, new1, 1)
elif new1 not in s:
    raise SystemExit("GPU fetch patch target not found: " + p)
old2 = "ls[n.vendorId]"
new2 = "(ls[n.vendorId]||n.vendor)"
if old2 in s:
    s = s.replace(old2, new2, 1)
elif new2 not in s:
    raise SystemExit("GPU vendor patch target not found: " + p)
open(p, "w", encoding="utf-8").write(s)
print("PATCHED", p, len(s))
PY
    # Update nginx conf alias to detected filename
    sed -i "s|ResourceMonitor-Cqde7uyF.js|${RM_JS}|g" "${ROOT}/usr/trim/nginx/conf/conf.d/zz-fnos-gpu.conf"
fi

# patch main index module: select the one containing the update-check code
IDX_JS=""
for cand in "${WWW}"/index-*.js; do
    [ -f "${cand}" ] || continue
    if grep -q "systemUpdate/CheckUpdateAfterSystemInit" "${cand}"; then
        IDX_JS="$(basename "${cand}")"
        break
    fi
done
if [ -n "${IDX_JS}" ] && [ -f "${WWW}/${IDX_JS}" ]; then
    cp "${WWW}/${IDX_JS}" "${ROOT}/usr/local/share/fnos-gpu/${IDX_JS}"
    python3 - "${ROOT}/usr/local/share/fnos-gpu/${IDX_JS}" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()
# 1) disable automatic update check trigger after system init
s2, n1 = re.subn(r'Gdt=\(\)=>\{Va\.emit\("systemUpdate/CheckUpdateAfterSystemInit"\)\}', 'Gdt=()=>{}', s, count=1)
# 2) ignore kernel/trim/packages returned by liveupdate.check (no red dot)
s3, n2 = re.subn(r'return Object\.keys\(l\)\.find\(c=>jXe\.includes\(c\)\)\?l:null',
                 'return Object.keys(l).find(c=>jXe.includes(c)&&false)?l:null', s2, count=1)
print("UPDATE PATCH", p, "trigger", n1, "filter", n2)
if n1 != 1 or n2 != 1:
    raise SystemExit("update check patch targets not found: " + p)
open(p, "w", encoding="utf-8").write(s3)
PY
    cat >> "${ROOT}/usr/trim/nginx/conf/conf.d/zz-fnos-gpu.conf" <<CONF
location = /assets/${IDX_JS} {
    alias /usr/local/share/fnos-gpu/${IDX_JS};
    default_type application/javascript;
    add_header Cache-Control "no-store";
    access_log off;
}
CONF
fi

# ---------------------------------------------------------------------------
# 3) PostgreSQL / ai_manager DB compatibility fixes (idempotent, apply on fresh boot)
# ---------------------------------------------------------------------------
mkdir -p "${ROOT}/usr/local/sbin"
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

cat > "${ROOT}/usr/local/sbin/fnos-firstboot-fixes.sh" <<'SH'
#!/bin/bash
# Idempotent fixes applied on first boot (fresh install AND after upgrade).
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
chmod 644 "${ROOT}/usr/local/sbin/fnos-firstboot-fixes.service"

# Enable units via symlinks (chroot systemctl not runnable on host)
mkdir -p "${ROOT}/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/fnos-gpu-status.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-gpu-status.service"
ln -sfn /usr/local/sbin/fnos-firstboot-fixes.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-firstboot-fixes.service"

echo "USERSPACE_PATCH_OK"
