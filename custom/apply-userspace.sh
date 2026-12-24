#!/bin/bash
# Apply fnOS userspace customizations inside the mounted ROOTFS of the TF-card img.
# Runs in GitHub Actions; modifies only the ROOTFS tree, never eMMC.
#
# Image userspace is official trim 1.2.1202, which already has native ARM Mali GPU
# support in resource monitor.  We only:
#   - disable official update-check red dot (self-compiled kernel cannot use official updates)
#   - keep DB/pgbouncer/ai_manager compatibility fixes
#   - install a timer that re-applies patches after future official userspace updates
set -euo pipefail

ROOT="${1:?usage: apply-userspace.sh <rootfs-mount>}"
WWW="${ROOT}/usr/trim/www/assets"
VERSION="$(cat "${ROOT}/usr/trim/etc/version" 2>/dev/null || echo 1.2.1202)"
mkdir -p "${WWW}" "${ROOT}/usr/local/sbin" "${ROOT}/etc/systemd/system"

echo "Userspace version in image: ${VERSION}"

# ---------------------------------------------------------------------------
# Runtime repair script (also used at build time inside chroot)
# ---------------------------------------------------------------------------
cat > "${ROOT}/usr/local/sbin/fnos-webpatch.sh" <<'SH'
#!/bin/bash
# Re-apply fnOS userspace patches after official system updates. Idempotent.
set -u
WWW=/usr/trim/www/assets

# DB / pgbouncer / ai_manager compatibility (idempotent)
HBA_PG=/etc/postgresql/15/main/pg_hba.conf
HBA_POOL=/usr/trim/config/pgbouncer/pg_hba.conf
for HBA in "$HBA_PG" "$HBA_POOL"; do
    if [ -f "$HBA" ]; then
        grep -q "^local[[:space:]]*ai_manager[[:space:]]*ai_manager[[:space:]]*trust" "$HBA" || \
            sed -i "1i local   ai_manager   ai_manager   trust" "$HBA" 2>/dev/null || true
    fi
done
getent group OfficialAppUsers >/dev/null 2>&1 || groupadd OfficialAppUsers 2>/dev/null || true

# fnOS 1.2.1202 passes --bitmap=lockless (6.18 kernel feature); our 6.1.172 kernel
# does not support lockless bitmap, so wrap mdadm and strip that option.
if [ -f /usr/trim/bin/mdadm ] && ! grep -q "mdadm.real" /usr/trim/bin/mdadm 2>/dev/null; then
    if [ ! -f /usr/trim/bin/mdadm.real ]; then
        cp -a /usr/trim/bin/mdadm /usr/trim/bin/mdadm.real
    fi
    cat > /usr/trim/bin/mdadm <<'MDADM'
#!/bin/bash
args=()
skip=0
for a in "$@"; do
  if [ "$skip" = "1" ]; then skip=0; continue; fi
  if [ "$a" = "--bitmap=lockless" ]; then continue; fi
  if [ "$a" = "--bitmap" ]; then skip=1; continue; fi
  args+=("$a")
done
exec /usr/trim/bin/mdadm.real "${args[@]}"
MDADM
    chmod 755 /usr/trim/bin/mdadm
fi

# Disable official update-check red dot (bundles may change names after updates;
# scan all index-*.js for the update-check code and patch in place).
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
# disable auto emit function:
# 1.1: Gdt=()=>{Va.emit("systemUpdate/CheckUpdateAfterSystemInit")}
# 1.2: xJe=()=>{JY.emit(h$.CheckUpdateAfterSystemInit)}
s, n1 = re.subn(
    r'([A-Za-z0-9_$]+)=\(\)=>\{\s*[A-Za-z0-9_$]+\.emit\([^)]*CheckUpdateAfterSystemInit[^)]*\)\s*\}',
    r'\1=()=>{}', s, count=1)
# ignore checkUpdate result keys (1.1: jXe, 1.2: nJe)
s, n2 = re.subn(
    r'(Object\.keys\([A-Za-z0-9_$]+\)\.find\(([A-Za-z0-9_$]+)=>)([A-Za-z0-9_$]+)\.includes\(\2\)(\))',
    r'\1\3.includes(\2)&&false\4', s, count=1)
if n1 or n2:
    open(p, 'w', encoding='utf-8').write(s)
    print('UPDATE_PATCHED', p, 'trigger', n1, 'filter', n2)
PY
fi

systemctl daemon-reload 2>/dev/null || true
systemctl reload postgresql@15-main 2>/dev/null || true
systemctl reload pgbouncer 2>/dev/null || true
systemctl restart ai_manager 2>/dev/null || true
SH
chmod 755 "${ROOT}/usr/local/sbin/fnos-webpatch.sh"

cat > "${ROOT}/etc/systemd/system/fnos-webpatch.service" <<'UNIT'
[Unit]
Description=Re-apply fnOS X88 Pro 13 userspace patches (idempotent)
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
Description=fnOS X88 Pro 13 boot fixes (DB compat + update-check red dot)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fnos-webpatch.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

mkdir -p "${ROOT}/etc/systemd/system/multi-user.target.wants" "${ROOT}/etc/systemd/system/timers.target.wants"
ln -sfn /etc/systemd/system/fnos-firstboot-fixes.service "${ROOT}/etc/systemd/system/multi-user.target.wants/fnos-firstboot-fixes.service"
ln -sfn /etc/systemd/system/fnos-webpatch.timer "${ROOT}/etc/systemd/system/timers.target.wants/fnos-webpatch.timer"

# Apply once inside the image tree during build
if command -v chroot >/dev/null 2>&1; then
    chroot "${ROOT}" /usr/local/sbin/fnos-webpatch.sh 2>/dev/null || true
fi

echo "USERSPACE_PATCH_OK version=${VERSION}"
