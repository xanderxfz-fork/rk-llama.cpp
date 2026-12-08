#!/usr/bin/env bash
# Install the out-of-tree Rockchip RKNPU driver on a mainline kernel (6.18+).
# Wraps antonioacg/rknpu-rk3588: device-tree overlay + DKMS module.
# Run as root. Reboot after install, then run with --verify.

set -euo pipefail

UPSTREAM="https://github.com/antonioacg/rknpu-rk3588.git"
REF_DEFAULT="deaea9e0b935992391a9c7ddfff7725973d353c2"
SRC_DEFAULT="/opt/rknpu-rk3588"

DTB_TARGET="${DTB_TARGET:-}"
SRC="${RKNPU_SRC:-$SRC_DEFAULT}"
REF="${RKNPU_REF:-$REF_DEFAULT}"
INSTALL_DEPS=0
INSTALL_HOOK=0
VERIFY_ONLY=0
KVER="$(uname -r)"

log()  { printf '[rknpu] %s\n' "$*"; }
warn() { printf '[rknpu] WARNING: %s\n' "$*" >&2; }
die()  { printf '[rknpu] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: sudo $0 [options]

Installs the vendor rknpu driver on a mainline RK3588(S) kernel.
Reboot after install, then verify with --verify.

Options:
  --dtb PATH        Board DTB (default: detect from dietpiEnv.txt / armbianEnv.txt)
  --src DIR         Checkout directory (default: $SRC_DEFAULT)
  --ref REF         rknpu-rk3588 git ref (default: tested commit $REF_DEFAULT)
  --install-deps    Install missing build dependencies with apt
  --install-hook    Re-apply the overlay after kernel upgrades
  --verify          Only run post-reboot checks
  --force           Skip the "already merged without backup" guard
  -h, --help        Show this help

Environment:
  DTB_TARGET, RKNPU_SRC, RKNPU_REF
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dtb)          DTB_TARGET="$2"; shift 2 ;;
        --src)          SRC="$2"; shift 2 ;;
        --ref)          REF="$2"; shift 2 ;;
        --install-deps) INSTALL_DEPS=1; shift ;;
        --install-hook) INSTALL_HOOK=1; shift ;;
        --verify)       VERIFY_ONLY=1; shift ;;
        --force)        FORCE=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)              die "unknown option: $1 (try --help)" ;;
    esac
done
FORCE="${FORCE:-0}"

require_root() {
    [ "$(id -u)" -eq 0 ] || die "must run as root"
}

check_board() {
    local compat
    compat="$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)"
    case "$compat" in
        *rockchip,rk3588*) ;;
        *) warn "device tree does not look like RK3588(S); continuing anyway" ;;
    esac
}

detect_dtb() {
    if [ -n "$DTB_TARGET" ]; then
        printf '%s\n' "$DTB_TARGET"
        return 0
    fi
    local env fdt cand
    for env in /boot/dietpiEnv.txt /boot/armbianEnv.txt; do
        [ -f "$env" ] || continue
        fdt="$(sed -n 's/^fdtfile=//p' "$env" | tail -1 | tr -d '"')"
        [ -n "$fdt" ] || continue
        for cand in "/boot/dtb/$fdt" "/boot/dtb/rockchip/$fdt"; do
            [ -f "$cand" ] && { printf '%s\n' "$cand"; return 0; }
        done
    done
    return 1
}

install_deps() {
    local pkgs=(dkms patch device-tree-compiler cpp git)
    command -v apt-get >/dev/null 2>&1 || die "--install-deps needs apt-get"
    log "installing build dependencies"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
    if [ ! -d "/lib/modules/$KVER/build/include" ]; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y "linux-headers-$KVER"
    fi
}

check_tools() {
    local missing=() t
    for t in git cpp dtc fdtoverlay fdtput make gcc patch dkms; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        if [ "$INSTALL_DEPS" -eq 1 ]; then
            install_deps
        else
            die "missing tools: ${missing[*]} (rerun with --install-deps)"
        fi
    fi
    if [ ! -d "/lib/modules/$KVER/build/include" ]; then
        if [ "$INSTALL_DEPS" -eq 1 ]; then
            install_deps
        else
            die "kernel headers not found for $KVER (install linux-headers-$KVER or rerun with --install-deps)"
        fi
    fi
}

check_dtb_state() {
    [ -f "$DTB_TARGET" ] || die "DTB not found: $DTB_TARGET"
    local has_vendor=0
    if dtc -I dtb -O dts "$DTB_TARGET" 2>/dev/null | grep -q 'rockchip,rk3588-rknpu'; then
        has_vendor=1
        if [ ! -f "$DTB_TARGET.bak" ]; then
            if [ "$FORCE" -ne 1 ]; then
                die "$DTB_TARGET already has the vendor node but $DTB_TARGET.bak is missing; restore the original DTB first (or pass --force)"
            fi
            warn "no pristine backup; the current DTB will be used as the base"
        fi
    fi
    if [ "$has_vendor" -eq 1 ] && [ -f "$DTB_TARGET.bak" ] && \
       dtc -I dtb -O dts "$DTB_TARGET.bak" 2>/dev/null | grep -q 'rockchip,rk3588-rknpu'; then
        if [ "$FORCE" -ne 1 ]; then
            die "$DTB_TARGET.bak already has the vendor node; it is not a pristine backup. Restore the original DTB from the kernel package first (or pass --force)"
        fi
        warn "backup already contains the vendor node; rollback would not restore the mainline DTB"
    fi
}

checkout_src() {
    if [ -e "$SRC" ] && [ ! -d "$SRC/.git" ]; then
        die "$SRC exists but is not a git checkout"
    fi
    if [ ! -d "$SRC/.git" ]; then
        log "cloning $UPSTREAM -> $SRC"
        git clone "$UPSTREAM" "$SRC"
    fi
    log "checking out $REF"
    git -C "$SRC" fetch --all --tags --prune
    git -C "$SRC" checkout "$REF"
    git -C "$SRC" submodule update --init --recursive ref/rknpu-module
}

write_config() {
    log "writing module autoload and rocket blacklist"
    printf 'rknpu\n' > /etc/modules-load.d/rknpu.conf
    printf 'blacklist rocket\n' > /etc/modprobe.d/blacklist-rocket.conf
    if command -v update-initramfs >/dev/null 2>&1; then
        update-initramfs -u
    else
        warn "update-initramfs not found; rebuild the initramfs manually if needed"
    fi
}

install_hook() {
    local hook=/etc/kernel/postinst.d/zz-rknpu-overlay
    log "installing kernel postinst hook at $hook"
    cat > "$hook" <<EOF
#!/bin/sh
# Re-apply the RKNPU DT overlay after a kernel upgrade.
set -u
version="\${1:-}"
src=$(printf '%q' "$SRC")
[ -n "\$version" ] || exit 0
[ -x "\$src/scripts/apply-overlay.sh" ] || exit 0
fdt=""
for env in /boot/dietpiEnv.txt /boot/armbianEnv.txt; do
    [ -f "\$env" ] || continue
    fdt="\$(sed -n 's/^fdtfile=//p' "\$env" | tail -1 | tr -d '"')"
    [ -n "\$fdt" ] && break
done
[ -n "\$fdt" ] || exit 0
dtb=""
for cand in "/boot/dtb-\$version/\$fdt" "/boot/dtb-\$version/rockchip/\$fdt"; do
    [ -f "\$cand" ] && { dtb="\$cand"; break; }
done
[ -n "\$dtb" ] || exit 0
[ -d "/lib/modules/\$version/build/include" ] || exit 0
DTB_TARGET="\$dtb" KHEADERS="/lib/modules/\$version/build" \\
    "\$src/scripts/apply-overlay.sh" >> /var/log/rknpu-overlay.log 2>&1 || true
exit 0
EOF
    chmod 0755 "$hook"
}

verify() {
    local fail=0
    log "kernel: $KVER"

    if [ -r /sys/module/rknpu/version ]; then
        log "module version: $(cat /sys/module/rknpu/version)"
    else
        warn "rknpu module is not loaded"
        fail=1
    fi

    if [ -r /sys/kernel/debug/rknpu/version ]; then
        log "driver version: $(cat /sys/kernel/debug/rknpu/version)"
    else
        warn "debugfs version not readable (module missing or debugfs not mounted)"
        fail=1
    fi

    if ls /sys/class/drm/renderD*/device/uevent >/dev/null 2>&1 && \
       grep -qi 'rknpu' /sys/class/drm/renderD*/device/uevent 2>/dev/null; then
        log "vendor render node: $(grep -li 'rknpu' /sys/class/drm/renderD*/device/uevent | sed 's#/device/uevent##')"
    else
        warn "no vendor rknpu render node found"
        fail=1
    fi

    if ls -d /sys/class/devfreq/*npu* >/dev/null 2>&1; then
        log "npu devfreq: $(ls -d /sys/class/devfreq/*npu* | tr '\n' ' ')"
    else
        warn "npu devfreq not found"
        fail=1
    fi

    if ls /sys/bus/platform/drivers/rocket/*npu* >/dev/null 2>&1; then
        warn "rocket is still bound to an NPU node"
        fail=1
    else
        log "rocket is not bound to the NPU"
    fi

    log "recent kernel log:"
    dmesg 2>/dev/null | grep -iE 'rknpu|rocket' | tail -20 || true

    if [ "$fail" -ne 0 ]; then
        die "verification failed"
    fi
    log "verification passed"
}

main() {
    require_root
    check_board

    if [ "$VERIFY_ONLY" -eq 1 ]; then
        verify
        exit 0
    fi

    check_tools
    DTB_TARGET="$(detect_dtb)" || die "could not detect the board DTB; pass --dtb PATH"
    log "board DTB: $DTB_TARGET"
    log "kernel headers: /lib/modules/$KVER/build"
    check_dtb_state

    checkout_src

    log "applying device-tree overlay"
    DTB_TARGET="$DTB_TARGET" KHEADERS="/lib/modules/$KVER/build" \
        "$SRC/scripts/apply-overlay.sh"

    log "installing rknpu via DKMS"
    "$SRC/scripts/install-dkms.sh"

    write_config
    [ "$INSTALL_HOOK" -eq 1 ] && install_hook

    log "done. reboot to activate the overlay and module."
    log "after reboot: sudo $0 --verify"
}

main "$@"
