#!/bin/bash
# =============================================================================
# CmpUnlocker-100-210 — idempotent installer for Ubuntu 26.04 LTS
# Target: GV100 CMP cards (PCI ID 10de:1d84) + NVIDIA *proprietary* kernel module,
#         R580 branch from a pinned NVIDIA .run file (R610 does not support GV100):
#           R580 -> 580.178.04   https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run
#         (a single .run contains both module types; -M proprietary selects the proprietary one)
#   Brazzo's tensor unlock targets the proprietary driver: his tested path installs
#   stock apt/dkms proprietary drivers and warns "Volta is not supported by NVIDIA's
#   open kernel-module flavor" (Brazzo upstream docs: DEBIAN13-TENSOR-ONESHOT.md).
#
# This script folds together:
#   - Brazzo978/CmpUnlocker-100-210 install.sh        (tensor unlock core)
#   - Haru-neo's Ubuntu patches (gist 88b7fba...):
#       * decompress Ubuntu's zstd-compressed NVIDIA firmware (.bin.zst -> .bin)
#       * cmp100-firmware-prepare boot service + known-good firmware SHA gate
#       * modprobe --config /dev/null nouveau (Ubuntu aliases nouveau off)
#       * setpci COMMAND=0x06:0x06 after each PCI unbind (busybox devmem needs
#         memory-space BAR access, which the driver's removal leaves disabled)
#   - optional stages from install-pcie-guest.sh / install-monitoring.sh
#
# Idempotent: safe to re-run at any time. Every stage checks current state and
# only acts when needed; re-runs refresh firmware drift and rebuild payloads so
# a driver/firmware package upgrade self-heals without manual steps.
#
# Quick install (Ubuntu 26.04 workstation) — downloads Brazzo's upstream repo tarball from GitHub and runs the full installer under sudo:
#   curl -fsSL https://raw.githubusercontent.com/krazeedrivr/CMPUnlocker-100-210-Ubuntu/main/install.sh | sudo bash -s -- --pcie-gen2
#
# Usage (root):
#   sudo ./install.sh                     # R580 proprietary driver + tensor unlock, services enabled at boot
#   sudo ./install.sh --pcie-gen2         # also install the volatile Gen2 retrain helper
#   sudo ./install.sh --pcie-gen2 --monitoring          # + gpumon/cmp100-nvml-clock telemetry, hbm-877 boot unit (stays disabled)
#   sudo ./install.sh --pcie-gen2 --monitoring --hbm877 # + enable the HBM 877 MHz profile at boot (explicit UUID allow-list required)
#   sudo ./install.sh --manual-only       # install everything but don't enable boot services
#   sudo ./install.sh --debug-holders     # opt in: boot-window fd-holder sampler (debug builds only; off by default)
# Environment overrides: CMP100_FW_SHA_STRICT=1 (make known-good firmware SHAs fail instead of warn)
# =============================================================================

set -Eeuo pipefail

# ------------------------------------------------------------------ config --
REPO_URL="https://github.com/Brazzo978/CmpUnlocker-100-210"
# Upstream pinned to a commit (V1.1): the unlocker seds are format-sensitive, so main HEAD drift must be a
# deliberate bump (re-verify patches, recompute checksum). NOTE: a commit-pinned codeload tarball is NOT
# byte-identical to the refs/heads/main one — recompute TARBALL_SHA256 together with BRAZZO_PIN.
BRAZZO_PIN="627cdfa967bf5b907a1919117f0061e0ebc9a144"   # upstream main @ 2026-09-25
TARBALL_URL="https://codeload.github.com/Brazzo978/CmpUnlocker-100-210/tar.gz/${BRAZZO_PIN}"  # direct tarball host (github /archive URLs can serve HTML behind some proxies)
TARBALL_SHA256="1687e60bd2533c5b611787c8e3490da41c6a97fd90cb2090a70407585f20c343"

NV_TARGET=580            # 580 | 610 | auto (default: R580 — verified on Ubuntu 26.04 + GV100 CMP cards)
USE_PCIE_GEN2=false
USE_MONITORING=false
USE_HBM877=false         # enable cmp100-hbm-877 at boot (requires --monitoring + UUID allow-list in /etc/default/cmp100-hbm-877)
USE_DEBUG_HOLDERS=false  # opt in to the boot-window fd-holder debug sampler (was unconditional until V1.1)
MANUAL_ONLY=false        # install everything, but do not enable boot services
SRC_DIR=""               # local checkout; empty = fetch tarball from GitHub
NV_RUN_URL=""            # empty = pinned .run URL for NV_TARGET; override with --nvidia-url= or CMP100_NV_RUN_URL

STATE_DIR=/var/lib/cmp100-unlocker          # tensor unlock state (stock + manifest)
PCIE_STATE_DIR=/var/lib/cmp100-pcie         # pcie helper state (separate, per upstream design)
LIB_DIR=/usr/lib/cmp100-unlocker            # payloads + kernel hook
PCIE_LIB_DIR=/usr/lib/cmp100-pcie

FW_FECS="/lib/firmware/nvidia/gv100/gr/fecs_sig.bin"
FW_BL="/lib/firmware/nvidia/gv100/acr/bl.bin"
FW_UCODE="/lib/firmware/nvidia/gv100/acr/ucode_load.bin"

# Known-good firmware digests (Haru-neo's gist; from linux-firmware-nvidia-graphics
# 20250410 on Ubuntu 24.04). Default: warn-only, because each Ubuntu release ships
# a different firmware revision. CMP100_FW_SHA_STRICT=1 makes them fail-closed.
KNOWN_GOOD_FECS="e332d5b47e8c4a5da769139e29dfe717dc31b9cd0db0beed1e7fd3c1dca62dd5"
KNOWN_GOOD_BL="79c38f9d9203c49d7b01b0b8a4eeac4a210e88242eab321cb7db33ffdc4f3d6e"
KNOWN_GOOD_UCODE="d3395dfec6a6c8aaefde633bbd1872f54b33cd5edbeccf0ca633c3c844d301d5"

KERNEL="$(uname -r)"
TMP_WORK=""
DRIVER_REBOOT_NEEDED=false

# ------------------------------------------------------------------ args ----
while [[ $# -gt 0 ]]; do
    case "$1" in
        --nvidia-version=*) NV_TARGET="${1#*=}" ;;
        --nvidia-url=*)     NV_RUN_URL="${1#*=}" ;;
        --pcie-gen2)        USE_PCIE_GEN2=true ;;
        --monitoring)       USE_MONITORING=true ;;
        --hbm877)           USE_HBM877=true ;;
        --debug-holders)    USE_DEBUG_HOLDERS=true ;;
        --manual-only)      MANUAL_ONLY=true ;;
        --src-dir=*)        SRC_DIR="${1#*=}" ;;
        -h|--help)          sed -n '2,36p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 1 ;;
    esac
    shift
done
NV_TARGET="${CMP100_NVIDIA_VERSION:-$NV_TARGET}"
SRC_DIR="${CMP100_SRC_DIR:-$SRC_DIR}"
NV_RUN_URL="${CMP100_NV_RUN_URL:-$NV_RUN_URL}"

# ---------------------------------------------------------------- helpers ---
say() { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
sha_of() { sha256sum "$1" | cut -d' ' -f1; }

TMP_WORK="$(mktemp -d /tmp/cmpunlocker-install.XXXXXX)"
cleanup() { rm -rf -- "$TMP_WORK"; }
trap cleanup EXIT

# ---------------------------------------------------------------- preflight --
[[ $EUID -eq 0 ]] || die "run as root (sudo ./install.sh ...)"

DISTRO="$(. /etc/os-release && echo "${ID} ${VERSION_ID}")"
if [[ "$DISTRO" != "ubuntu 26.04" ]]; then
    warn "this installer is written for Ubuntu 26.04 — detected '$DISTRO'. Continuing, but verify driver package names."
fi

export DEBIAN_FRONTEND=noninteractive
apt_install() { apt-get install -y "$@"; }

say "preflight: base tools"
APT_TOOLS=(busybox zstd pciutils git curl python3 make gcc)
if $USE_MONITORING; then APT_TOOLS+=(rustc libc6-dev libncurses-dev libcurl4-gnutls-dev libjson-c-dev libsystemd-dev); fi
for t in "${APT_TOOLS[@]}"; do
    command -v "$(basename "$t")" >/dev/null 2>&1 || apt_install "$t"
done

say "preflight: kernel headers for $KERNEL"
if [[ ! -d "/lib/modules/$KERNEL/build" ]]; then
    say "installing linux-headers-$KERNEL"
    apt_install "linux-headers-$KERNEL" || true
    [[ -d "/lib/modules/$KERNEL/build" ]] || die "kernel build dir /lib/modules/$KERNEL/build still missing — install headers for the running kernel first"
fi

for command in sha256sum zstd setpci busybox modprobe modinfo flock make python3 systemctl; do
    command -v "$command" >/dev/null 2>&1 || die "missing required command: $command (apt package not installed?)"
done

# ------------------------------------------------------------------- source --
fetch_source() {
    if [[ -n "$SRC_DIR" ]]; then
        [[ -d "$SRC_DIR/src" && -f "$SRC_DIR/scripts/cmp100-tensor-unlock" ]] || die "--src-dir=$SRC_DIR does not look like a CmpUnlocker-100-210 checkout"
        SRC_ROOT="$SRC_DIR"
    else
        say "fetching source from $TARBALL_URL"
        local tarball="${TMP_WORK}/repo.tar.gz"
        curl -fL --retry 3 --connect-timeout 30 -o "$tarball" "$TARBALL_URL" || die "could not download repo (use --src-dir for offline installs)"
        printf '%s  %s\n' "$TARBALL_SHA256" "$tarball" | sha256sum -c --status - \
            || die "upstream tarball checksum mismatch for pinned commit ${BRAZZO_PIN} — upstream content changed under a pinned URL? If bumping the pin deliberately, recompute TARBALL_SHA256"
        mkdir -p "${TMP_WORK}/src"
        tar -xzf "$tarball" -C "${TMP_WORK}/src"
        SRC_ROOT="$(find "${TMP_WORK}/src" -maxdepth 1 -type d -name 'CmpUnlocker-100-210-*' | head -n1)"
        [[ -d "$SRC_ROOT/src" && -f "$SRC_ROOT/scripts/cmp100-tensor-unlock" ]] || die "repo tarball layout unexpected (Brazzo upstream checkout missing: src/ + scripts/cmp100-tensor-unlock)"
    fi
}

# ------------------------------------------------------- firmware decompress --
decompress_firmware() {
    local f missing=0
    # GV100 firmware (gr/fecs + acr) is shipped by Ubuntu's shared package
    # linux-firmware-nvidia-graphics, which the driver stage does not remove. If it
    # isn't present on a machine without apt firmware, fetch it before failing.
    if [[ ! -f "$FW_FECS" && ! -f "${FW_FECS}.zst" ]] && command -v apt-get >/dev/null 2>&1; then
        say "GV100 firmware not found — installing linux-firmware-nvidia-graphics via apt"
        DEBIAN_FRONTEND=noninteractive apt-get install -y linux-firmware-nvidia-graphics \
            || die "apt install of linux-firmware-nvidia-graphics failed"
    fi
    for f in "$FW_FECS" "$FW_BL" "$FW_UCODE"; do
        if [[ ! -f "$f" && -f "${f}.zst" ]]; then
            say "decompressing firmware: ${f}.zst -> $f"
            zstd -dcf "${f}.zst" > "$f"
            chmod 644 "$f"
        fi
    done
    for f in "$FW_FECS" "$FW_BL" "$FW_UCODE"; do
        [[ -f "$f" ]] || die "missing firmware: $f (and no ${f}.zst) — the NVIDIA .run driver stage should have installed it, or apt linux-firmware-nvidia-graphics is needed"
    done

    # Known-good digest gate. Warn by default; fail when CMP100_FW_SHA_STRICT=1,
    # because the unpacked bytes must be valid GV100 firmware for the hook work.
    local strict="${CMP100_FW_SHA_STRICT:-0}" f sha
    check_sha() {
        local file="$1" expected="$2" label="$3"
        sha="$(sha_of "$file")"
        if [[ "$sha" != "$expected" ]]; then
            if [[ "$strict" == "1" ]]; then die "${label} firmware digest mismatch (got ${sha:0:16}..., expected ${expected:0:16}...)"
            else warn "${label} firmware differs from known-good digest (Ubuntu ships newer revisions by default — strict gate off)"; fi
        fi
    }
    check_sha "$FW_FECS"   "$KNOWN_GOOD_FECS"   "fecs_sig"
    check_sha "$FW_BL"     "$KNOWN_GOOD_BL"     "acr/bl"
    check_sha "$FW_UCODE"  "$KNOWN_GOOD_UCODE"  "acr/ucode_load"
}

# ------------------------------------------------------------ driver stage ---
detect_loaded_driver() {
    LOADED_VERSION="" LOADED_BRANCH="" LOADED_OPEN=false
    if [[ -f /proc/driver/nvidia/version ]]; then
        local line ver
        line="$(cat /proc/driver/nvidia/version)"
        ver="$(awk '{print $NF}' <<<"$line" | sed 's/Release.*//')"
        # The version field sits after "for x86_64"; pull the dotted triple.
        LOADED_VERSION="$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$line" | head -n1)"
        [[ -n "$LOADED_VERSION" ]] && { LOADED_BRANCH="${LOADED_VERSION%%.*}"; }
        # set -E safe: a bare 'grep -q ... && X=' would kill the script when there is
        # no match — which is exactly the case for a proprietary driver.
        if grep -q 'Open Kernel Module' <<<"$line"; then LOADED_OPEN=true; fi
    fi
}

meta_installed() {  # $1 = package name; prints version or nothing
    dpkg-query -W -f '${Version}' "$1" 2>/dev/null || true
}

installed_packages_for_branch() {  # $1 = branch number; lists installed driver pkgs of that branch (excl. shared firmware)
    dpkg-query -W -f '${Package}\n' 2>/dev/null \
        | grep -E '^(nvidia-driver-|linux-modules-nvidia-|nvidia-kernel-common-|nvidia-compute-utils-|xserver-xorg-video-nvidia-|nvidia-firmware-)' \
        | grep -E -- "(^|-)($1)(-|$)" \
        || true
}

driver_stage() {
    say "driver stage (target: proprietary R${NV_TARGET} pinned NVIDIA .run)"
    detect_loaded_driver

    # Flat top-level modules in /lib/modules/$KERNEL are the signature of a manual
    # NVIDIA .run installer; Ubuntu apt driver packages live under kernel/nvidia-<branch>/.
    local flat_run_modules=""
    flat_run_modules="$(find "/lib/modules/$KERNEL" -maxdepth 1 -name 'nvidia*.ko*' | sort || true)"

    if [[ "$NV_TARGET" == "auto" ]]; then
        if [[ -n "${LOADED_VERSION:-}" && "${LOADED_BRANCH:-}" =~ ^(580|610)$ ]]; then
            NV_TARGET="$LOADED_BRANCH"
            say "auto: keeping currently loaded R${NV_TARGET} driver branch (converging to the pinned build)"
        else
            NV_TARGET=580
            say "auto: no R580/R610 driver detected — defaulting to R580 proprietary (verified combo on Ubuntu 26.04 + GV100 CMP cards)"
        fi
    else
        [[ "$NV_TARGET" =~ ^[0-9]+$ ]] || die "--nvidia-version must be 580, 610 or auto (got '$NV_TARGET')"
    fi

    # Pinned driver builds (verified against us.download.nvidia.com; integrity is
    # re-checked with '.run --check' after every download).
    local run_url build=""
    case "$NV_TARGET" in
        580) run_url="https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run"; build="580.178.04" ;;
        610) run_url="https://us.download.nvidia.com/XFree86/Linux-x86_64/610.57.04/NVIDIA-Linux-x86_64-610.57.04.run"; build="610.57.04" ;;
        *)   die "pinned .run builds are known for 580 and 610 (got '${NV_TARGET}'; use --nvidia-url= to override)" ;;
    esac
    if [[ -n "$NV_RUN_URL" ]]; then
        run_url="$NV_RUN_URL"
        build="$(basename "${run_url%%\?*}")"; build="${build#NVIDIA-Linux-x86_64-}"; build="${build%.run}"
        say "using custom driver URL: ${run_url} (pinned build ${build})"
    fi

    local run_file="${TMP_WORK}/$(basename "${run_url%%\?*}")"
    # Already on the exact pinned proprietary build? No-op. (An *open* module of the
    # same version still triggers a reinstall — Brazzo's unlock requires proprietary.)
    if [[ "$LOADED_OPEN" == "false" && "${LOADED_BRANCH:-}" == "$NV_TARGET" && "${LOADED_VERSION:-}" == "$build" ]]; then
        say "driver stage no-op: R${NV_TARGET} proprietary ${build} already loaded (pinned target)"
        DRIVER_REBOOT_NEEDED=false
        return 0
    fi

    if $LOADED_OPEN && [[ "${LOADED_BRANCH:-}" == "$NV_TARGET" ]]; then
        warn "loaded open R${NV_TARGET} ${LOADED_VERSION:-?} differs from pinned ${build} — reinstalling the pinned .run to converge"
    fi

    # Remove NVIDIA driver apt packages of any branch so they don't conflict with the flat install.
    local old_pkgs="" b p meta_now
    for b in $(dpkg-query -W -f '${Package}\n' 2>/dev/null | grep -E '^nvidia-driver-[0-9]+(-open)?$' | sed 's/^nvidia-driver-\([0-9]\+\).*/\1/' | sort -u); do
        [[ "$b" == "$NV_TARGET" ]] && continue
        p="$(installed_packages_for_branch "$b")"
        old_pkgs+=$'\n'"$p"
    done
    # Check both the proprietary and open apt packages of the target branch.
    meta_now="$(meta_installed "nvidia-driver-${NV_TARGET}")"
    [[ -z "$meta_now" ]] && meta_now="$(meta_installed "nvidia-driver-${NV_TARGET}-open")"
    if [[ -n "$meta_now" && "${LOADED_VERSION:-}" != "$build" ]]; then
        p="$(installed_packages_for_branch "$NV_TARGET")"
        old_pkgs+=$'\n'"$p"
        say "loaded driver differs from pinned ${build} — removing target-branch apt packages too"
    fi

    if [[ "$old_pkgs" != "" ]]; then
        say "removing previous driver packages:"; printf '   %s\n' $old_pkgs
        # shellcheck disable=SC2086
        apt-get remove -y $old_pkgs || warn "some old driver packages could not be removed — continue, verify after reboot"
    fi

    if [[ "$flat_run_modules" != "" && "${LOADED_VERSION:-}" != "$build" ]]; then
        warn "existing NVIDIA .run modules detected in /lib/modules/$KERNEL — installer will replace them:"; printf '   %s\n' $flat_run_modules
    fi

    say "downloading driver: ${run_url}"
    curl -fL --retry 3 --connect-timeout 30 -o "$run_file" "${run_url}" || die "driver .run download failed (offline? use --nvidia-url= or pre-stage the file)"
    chmod +x "$run_file"

    say "verifying archive integrity (.run --check)"
    "$run_file" --check || die "NVIDIA .run failed its integrity check — delete ${run_file} and re-run"

    # Fully unload loaded NVIDIA modules before the .run: the 580-era nvidia-installer
    # has NO force/skip-busy option, and a loaded nvidia_uvm under --silent resolves
    # its sanity prompt to ABORT, which (observed 2026-12-04) leaves the machine with
    # NO driver at all — apt packages already removed, .run refused, black desktop.
    # While a desktop session is up, X pins the modules, so stop the GPU clients first
    # (same contract as the boot scripts). Reboot re-raises the greeter; the driver
    # swap needs a reboot anyway (DRIVER_REBOOT_NEEDED is set).
    local m
    for m in nvidia_uvm nvidia_drm nvidia_modeset nvidia; do modprobe -r "$m" 2>/dev/null || true; done
    if grep -qE '^nvidia' /proc/modules; then
        say "stopping GPU clients holding the old driver in memory"
        systemctl stop gdm.service 2>/dev/null || true
        fuser -k /dev/nvidia* 2>/dev/null || true
        sleep 3
        for m in nvidia_uvm nvidia_drm nvidia_modeset nvidia; do modprobe -r "$m" 2>/dev/null || true; done
    fi

    say "installing driver (silent, proprietary kernel module)"
    # --silent implies --ui=none --no-questions (accepts license + overwrite defaults);
    # -M proprietary selects the proprietary kernel module (Brazzo's unlock targets it —
    # NVIDIA docs note Volta is not supported by the open kernel-module flavor);
    # --disable-nouveau aliases nouveau off; --no-x-check lets it proceed even if an
    # X server is running (we stopped the GPU clients above for the module sanity).
    "$run_file" --silent -M proprietary --disable-nouveau --no-x-check \
        || die "NVIDIA .run installer failed — see /var/log/nvidia-installer.log"
    rm -f "$run_file"

    # Activate: load the module if nothing is loaded, verify the branch took.
    modprobe nvidia 2>/dev/null || true
    detect_loaded_driver
    if [[ "${LOADED_VERSION:-}" == "$build" ]]; then
        say "driver active: ${LOADED_VERSION} (proprietary)"
        DRIVER_REBOOT_NEEDED=false
    elif [[ -n "${LOADED_VERSION:-}" && "${LOADED_BRANCH:-}" != "$NV_TARGET" ]]; then
        say "new R${NV_TARGET} proprietary driver installed — REBOOT required to activate it (old R${LOADED_BRANCH} still loaded)"
        DRIVER_REBOOT_NEEDED=true
    else
        say "driver installed; module not yet bound — will load at next boot or 'modprobe nvidia'"
        DRIVER_REBOOT_NEEDED=true
    fi
}

# ------------------------------------------------------- firmware + payloads --
snapshot_stock() {  # $1 = state dir, $2..$4 = live fw files (fecs bl ucode)
    local state_dir="$1"
    install -d -o root -g root -m 0755 "$state_dir/stock"
    if [[ ! -f "$state_dir/stock/fecs_sig.bin" ]]; then
        say "capturing stock firmware snapshot in $state_dir/stock"
        install -m 0644 "$FW_FECS"   "$state_dir/stock/fecs_sig.bin"
        install -m 0644 "$FW_BL"     "$state_dir/stock/bl.bin"
        install -m 0644 "$FW_UCODE"  "$state_dir/stock/ucode_load.bin"
    else
        # Drift check: if the live firmware changed since the snapshot (e.g. driver
        # package upgrade), refresh stock + payloads so the unlocker stays consistent.
        local pair name live drift=false
        for pair in "fecs_sig:$FW_FECS" "bl:$FW_BL" "ucode_load:$FW_UCODE"; do
            name="${pair%%:*}"; live="${pair#*:}"
            if [[ "$(sha_of "$state_dir/stock/${name}.bin")" != "$(sha_of "$live")" ]]; then drift=true; fi
        done
        if $drift; then
            warn "firmware drift detected (driver/firmware package updated?) — refreshing stock snapshot + payloads"
            install -m 0644 "$FW_FECS"   "$state_dir/stock/fecs_sig.bin"
            install -m 0644 "$FW_BL"     "$state_dir/stock/bl.bin"
            install -m 0644 "$FW_UCODE"  "$state_dir/stock/ucode_load.bin"
        else
            say "stock firmware unchanged — snapshot consistent with live firmware"
        fi
    fi
}

build_payloads() {  # $1 = stock dir, $2 = output dir
    python3 "${SRC_ROOT}/tools/build_payloads.py" \
        --fecs "$1/stock/fecs_sig.bin" \
        --bl   "$1/stock/bl.bin" \
        --ucode "$1/stock/ucode_load.bin" \
        --output "$2"
}

build_hook() {  # builds into SRC_ROOT/src; prints .ko path
    make -C "$SRC_ROOT/src" >/dev/null || die "kernel hook build failed (make)"
    [[ -f "${SRC_ROOT}/src/gv100_nouveau_acr_hook.ko" ]] || die "built hook not found: src/gv100_nouveau_acr_hook.ko"
    modinfo -F vermagic "${SRC_ROOT}/src/gv100_nouveau_acr_hook.ko" | grep -Fq "$KERNEL" \
        || die "hook vermagic does not match running kernel $KERNEL — rebuild after the next kernel update"
}

# ------------------------------------------------------- Ubuntu script patching --
apply_ubuntu_patches() {  # $1 = script path (patched in place)
    local s="$1"
    [[ -f "$s" ]] || die "script to patch not found: $s"
    if grep -q '^modprobe nouveau$' "$s"; then
        sed -i 's|^modprobe nouveau$|modprobe --config /dev/null nouveau|' "$s"
    fi
    # Ubuntu aliases nouveau off; a plain modprobe would fail at boot.
    grep -q 'modprobe --config /dev/null nouveau' "$s" || die "Ubuntu patch failed: no 'modprobe --config /dev/null nouveau' line in $s (repo drift?)"

    # After every PCI unbind, restore memory-space + bus-master so busybox devmem works. Guarded by grep -A1 so a re-run on an
    # already patched script sees the setpci line directly after the printf and skips (byte-idempotent; the sed address only
    # matches the bare unbind lines — Brazzo's `|| true` variants are left alone).
    if [ "$(grep -A1 'printf .%s. .\$bdf. > /sys/bus/pci/drivers/nvidia/unbind$' "$s" | grep -c 'COMMAND=0x06')" -eq 0 ]; then
        sed -i '/printf .%s. .\$bdf. > \/sys\/bus\/pci\/drivers\/nvidia\/unbind$/a\    setpci -s "$bdf" COMMAND=0x06:0x06 || true' "$s"
    fi
    if [ "$(grep -A1 'printf .%s. .\$bdf. > /sys/bus/pci/drivers/nouveau/unbind$' "$s" | grep -c 'COMMAND=0x06')" -eq 0 ]; then
        sed -i '/printf .%s. .\$bdf. > \/sys\/bus\/pci\/drivers\/nouveau\/unbind$/a\    setpci -s "$bdf" COMMAND=0x06:0x06 || true' "$s"
    fi
    grep -q 'setpci -s "\$bdf" COMMAND=0x06:0x06 || true' "$s" || die "Ubuntu patch failed: no setpci restore line in $s (repo drift?)"

    # At boot, udev opens the freshly created GPU device nodes right after module load and transient fds
    # outlast tens of seconds; a one-shot modprobe -r races them. Give tensor-unlock the same retry loop as
    # pcie-gen2, with generous budgets (tensor ~20s, pcie ~90s). All three seds are idempotent upgrades: they
    # only match the specific previous budget and rewrite it forward.
    if grep -q 'modprobe -r "\$module" || die "cannot unload \$module; stop GPU clients first"' "$s"; then
        sed -i 's@modprobe -r "\$module" || die "cannot unload \$module; stop GPU clients first"@for attempt in $(seq 1 40); do if modprobe -r "$module" 2>/dev/null; then break; fi; sleep 0.5; done; [[ -d /sys/module/$module ]] \&\& die "cannot unload $module after retries; stop GPU clients first"@' "$s"
    fi
    sed -i 's@for attempt in $(seq 1 15); do if modprobe -r@for attempt in $(seq 1 40); do if modprobe -r@' "$s"
    sed -i 's@for attempt in $(seq 1 25); do@for attempt in $(seq 1 90); do@' "$s"
    sed -i 's|for attempt in $(seq 1 10); do|for attempt in $(seq 1 90); do|' "$s"
    grep -q 'seq 1 40); do\|seq 1 90); do' "$s" || die "Ubuntu patch failed: retry loop not found in $s (repo drift?)"

    # Plain `modprobe -r` cascades through kernel module deps: tensor-unlock leaves only core+uvm loaded, so when pcie-gen2's
    # loop unloads nvidia_uvm the orphaned core nvidia module is dragged down with it and /sys/bus/pci/drivers/nvidia
    # disappears before apply_signed_write() can run. Ubuntu 26.04's kmod (34.x) has no --no-deps flag ("unrecognized
    # option" on every attempt), so use `rmmod`: kernel-level single-module removal with no dep processing; EBUSY while
    # held, which the retry loop handles. Both seds are idempotent upgrades: they only match plain-modprobe or the
    # previously patched --no-deps lines (neither matches an already-rmmod line).
    sed -i 's|if modprobe -r --no-deps "\$module" 2>/dev/null; then|if rmmod "$module" 2>/dev/null; then|' "$s"
    sed -i 's|if modprobe -r "\$module" 2>/dev/null; then|if rmmod "$module" 2>/dev/null; then|' "$s"

    # Ubuntu desktop box: tensor-unlock unloads the nvidia modules and persistenced/udev reloads them ~20-30s later;
    # pcie-gen2's sysfs driver_override/unbind/bind ops require /sys/bus/pci/drivers/nvidia to exist. Wait before
    # proceeding (pcie script only). Idempotent: skip when the marker is already present. Note: GNU sed rejects '@'
    # as an address delimiter — use '/' with plain text (slashes in appended text are literal, not delimiters).
    if grep -q '^MUTATING=1$' "$s" && ! grep -q 'MUTATING_WAIT_MARKER' "$s"; then
        sed -i '/^MUTATING=1$/a\# MUTATING_WAIT_MARKER: wait for nvidia PCI driver directory (module reload after tensor-unlock)\nfor _i in $(seq 1 90); do [[ -d /sys/bus/pci/drivers/nvidia ]] && break; sleep 1; done' "$s"
    fi

    # Boot race (observed 2026-11-30 reboot): gpu-manager/udev restarts nvidia-persistenced during the retry window and it
    # pins nvidia_modeset past the whole budget, so stopping GPU-client services once before the loop is not enough. Stop
    # them on every attempt instead: Form A rewrites tensor's one-line loop; Form B inserts a stop line into pcie's
    # multi-line loop (line-number based, targeting only the `if rmmod` line). Guarded by the unique inserted string so
    # re-runs are byte-idempotent.
    if [ "$(grep -c 'systemctl stop nvidia-persistenced nvidia-powerd gpu-manager' "$s")" -eq 0 ]; then
        sed -i 's@do if rmmod "\$module" 2>/dev/null@do systemctl stop nvidia-persistenced nvidia-powerd gpu-manager >/dev/null 2>\&1 || true; if rmmod "$module" 2>/dev/null@g' "$s"
        # || true: under the installer's `set -Eeuo pipefail`, a no-match grep in this pipeline
        # returns non-zero and kills the script (observed 2026-11-30: tensor file has the one-line
        # loop form, so the line-anchored pattern never matches there).
        line_no=$(grep -n '^ *if rmmod "\$module" 2>/dev/null; then' "$s" | head -1 | cut -d: -f1 || true)
        if [ -n "$line_no" ]; then
            sed -i "${line_no}i\\        systemctl stop nvidia-persistenced nvidia-powerd gpu-manager >/dev/null 2>&1 || true" "$s"
        fi
    fi

    # Boot race #2 (observed 2026-12-01 boot b0, FAIL rc=1): systemd-logind respawns ~1s after the unit's
    # ExecStartPre stops it (varlink socket trigger; journal: "triggering units still active") and re-holds
    # /dev/dri/cardN fds via libseat console detection for the entire retry window — nvidia_modeset stays EBUSY
    # until pcie-gen2's drop-in stops logind again, at which point the module cycle succeeds within a second.
    # So stop logind on every attempt too: upgrade both loop forms (tensor one-liner and pcie multi-line) by
    # extending the existing per-attempt stop command. Idempotent: only matches when systemd-logind is not yet
    # in the stop list; the extended string no longer contains the base pattern, so re-runs are byte-stable.
    if [ "$(grep -c 'nvidia-persistenced nvidia-powerd gpu-manager systemd-logind' "$s")" -eq 0 ] && \
        grep -q 'systemctl stop nvidia-persistenced nvidia-powerd gpu-manager >/dev/null 2>&1 || true' "$s"; then
        sed -i 's@systemctl stop nvidia-persistenced nvidia-powerd gpu-manager >/dev/null 2>\&1 || true@systemctl stop nvidia-persistenced nvidia-powerd gpu-manager systemd-logind >/dev/null 2>\&1 || true@g' "$s"
    fi

    # Boot race #3 (observed 2026-12-01 boot 22:39Z, FAIL rc=1): the retry loop above still sits inside the vendor's
    # per-module ONE-SHOT guard (if grep -q "^${module} " /proc/modules). At boot udev finishes loading nvidia_drm
    # ~1s after the tensor unit starts cycling modules: the check misses it, the dependent module is never removed,
    # and nvidia_modeset's rmmod stays EBUSY for the whole budget — holder sampling clean (none): module dependency,
    # not a process. Replace the guarded outer block (tensor form only) with a chain retry: every attempt removes
    # uvm/drm/modeset in dependency order, then decides if modeset is gone. Multi-line block, so this runs through
    # python3; no anchor match means the other script's form (pcie-gen2 multi-line loop, deliberately untouched —
    # it only runs after a clean tensor cycle). Guarded by the inserted break line: re-runs are byte-idempotent.
    if ! grep -qF '[[ -d /sys/module/nvidia_modeset ]] || break' "$s"; then
        python3 - "$s" <<'PYEOF'
import sys
p = sys.argv[1]
src = open(p).read()
old = '''for module in nvidia_uvm nvidia_drm nvidia_modeset; do
    if grep -q "^${module} " /proc/modules; then
        for attempt in $(seq 1 40); do systemctl stop nvidia-persistenced nvidia-powerd gpu-manager systemd-logind >/dev/null 2>&1 || true; if rmmod "$module" 2>/dev/null; then break; fi; sleep 0.5; done; [[ -d /sys/module/$module ]] && die "cannot unload $module after retries; stop GPU clients first"
    fi
done'''
new = '''# boot race (V1.3): the boot-time modprobe chain (core -> modeset -> nvidia_drm
# registering each GPU serially; a headless CMP keeps nvidia_drm 'in processing'
# 20+ s) runs concurrently with this unit — rmmod is EBUSY for the whole window.
# Wait for quiescence first (every nvidia*/nouveau* module Live or absent), then
# retry the whole chain per attempt in dependency order; co-stop stays per-attempt.
for _wait in $(seq 1 45); do
    bad=$(awk '$1 ~ /^(nvidia|nouveau)/ && $0 !~ / Live/ {c++} END {print c+0}' /proc/modules)
    [[ "$bad" -eq 0 ]] && break
    sleep 2
done
for attempt in $(seq 1 40); do
    systemctl stop nvidia-persistenced nvidia-powerd gpu-manager systemd-logind >/dev/null 2>&1 || true
    for module in nvidia_uvm nvidia_drm nvidia_modeset; do
        grep -q "^${module} " /proc/modules && rmmod "$module" 2>/dev/null || true
    done
    [[ -d /sys/module/nvidia_modeset ]] || break
    sleep 0.5
done
if [[ -d /sys/module/nvidia_modeset ]]; then
    say "diag: $(awk '$1 ~ /^(nvidia|nouveau)/' /proc/modules | tr '\\n' ';')"
    die "cannot unload nvidia_modeset after retries; stop GPU clients first"
fi'''
n = src.count(old)
if n == 0:
    sys.exit(0)  # other script form (pcie-gen2 multi-line loop) — intentionally not touched
assert n == 1, "ambiguous boot-race anchor: %d matches" % n
open(p, "w").write(src.replace(old, new))
PYEOF
    fi
    grep -qF '[[ -d /sys/module/nvidia_modeset ]] || break' "$s" || grep -q '^MUTATING=1$' "$s" || \
        die "Ubuntu patch failed: no boot-race chain anchor in $s (repo drift?)"

    # KMS/DRM restore (pcie-gen2 only, observed 2026-12-01 boot b4): tensor-unlock unloads nvidia_uvm/nvidia_drm/
    # nvidia_modeset and reloads ONLY nvidia_uvm; pcie's cleanup() re-probes just the modules it found loaded at its
    # start, so the DRM/KMS layer never comes back — no /dev/dri/card* nodes and GDM greeter crash-loops with
    # "No GPUs found" until something loads nvidia_drm. Restore it after the module reload loop in cleanup(). The
    # address matches only the 4-space-indented call in cleanup() (the column-0 function def does not). Guarded by
    # MUTATING_WAIT_MARKER (pcie script only) plus the inserted line itself, so re-runs are byte-idempotent.
    if grep -q 'MUTATING_WAIT_MARKER' "$s" && ! grep -q 'modprobe nvidia_modeset 2>/dev/null || recovery_failed=1' "$s"; then
        sed -i '/^    restore_services$/i\    # Restore KMS/DRM layer the module cycle took down; GDM/mutter need it.\n    modprobe nvidia_modeset 2>/dev/null || recovery_failed=1\n    modprobe nvidia_drm 2>/dev/null || recovery_failed=1' "$s"
    fi
}

install_tensor_unlocker() {
    say "tensor unlock stage"
    snapshot_stock "$STATE_DIR"
    build_payloads "$STATE_DIR" "${TMP_WORK}/payloads"
    build_hook

    install -d -o root -g root -m 0755 "$LIB_DIR/payloads"
    local p
    for p in fecs_sig.candidate-c-504.bin bl.load-candidate-c.bin ucode_load.tensor-success-lsb-restore.bin; do
        install -m 0644 "${TMP_WORK}/payloads/$p" "$LIB_DIR/payloads/"
    done
    install -m 0644 "${SRC_ROOT}/src/gv100_nouveau_acr_hook.ko" "$LIB_DIR/"

    cat > "$STATE_DIR/manifest.env" <<EOF
STOCK_FECS_SHA=$(sha_of "$STATE_DIR/stock/fecs_sig.bin")
STOCK_BL_SHA=$(sha_of "$STATE_DIR/stock/bl.bin")
STOCK_UCODE_SHA=$(sha_of "$STATE_DIR/stock/ucode_load.bin")
CUSTOM_FECS_SHA=$(sha_of "$LIB_DIR/payloads/fecs_sig.candidate-c-504.bin")
CUSTOM_BL_SHA=$(sha_of "$LIB_DIR/payloads/bl.load-candidate-c.bin")
CUSTOM_UCODE_SHA=$(sha_of "$LIB_DIR/payloads/ucode_load.tensor-success-lsb-restore.bin")
HOOK_SHA=$(sha_of "$LIB_DIR/gv100_nouveau_acr_hook.ko")
EOF
    chown root:root "$STATE_DIR/manifest.env"; chmod 0600 "$STATE_DIR/manifest.env"

    install -m 0755 "${SRC_ROOT}/scripts/cmp100-tensor-unlock" "/usr/local/sbin/.cmp100-tensor-unlock.new"
    apply_ubuntu_patches /usr/local/sbin/.cmp100-tensor-unlock.new
    mv /usr/local/sbin/.cmp100-tensor-unlock.new /usr/local/sbin/cmp100-tensor-unlock

    # Boot unit: Brazzo's tensor unit + firmware-prepare wiring (Haru-neo gist).
    cat > /etc/systemd/system/cmp100-tensor-unlock.service <<'EOF'
[Unit]
Description=Apply volatile Tensor unlock to CMP100 GV100 GPUs
After=systemd-modules-load.service nvidia-persistenced.service cmp100-firmware-prepare.service
Requires=cmp100-firmware-prepare.service
# gdm3 last: GNOME/Wayland holds nvidia_drm; Brazzo assumes a headless box. We must run before GDM starts.
Before=docker.service gdm3.service

[Service]
Type=oneshot
EnvironmentFile=-/etc/default/cmp100-unlocker
# On desktop boxes systemd-logind opens /dev/dri/cardN at boot for console detection, keeping nvidia_drm busy; stop it around the module swap and restart after. The '+' prefix keeps failure non-fatal (e.g. manual runs with an active session).
ExecStartPre=+/usr/bin/systemctl stop systemd-logind.service
# Plymouth's boot-splash daemon opens /dev/dri/cardN to draw progress and holds nvidia_drm until GDM takes over — it outlives the unlock window on desktop boxes (verified via boot-window fd-dump). Kill it; cosmetic only, GDM replaces the splash.
ExecStartPre=+/bin/sh -c 'pkill -x plymouthd || true'
ExecStart=/usr/local/sbin/cmp100-tensor-unlock
ExecStop=+/usr/bin/systemctl start systemd-logind.service
RemainAfterExit=yes
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

    if [[ ! -e /etc/default/cmp100-unlocker ]]; then
        cat > /etc/default/cmp100-unlocker <<'EOF'
# Optional: space-separated NVIDIA BDF allow-list. Empty = all 10de:1d84 devices.
# CMP100_TENSOR_BDFS="0000:01:00.0"

# Optional: workload units to stop before the transient driver handoff.
# They are restarted asynchronously only when they were active before the run.
# CMP100_TENSOR_STOP_SERVICES="my-inference.service my-monitor.service"
EOF
        chown root:root /etc/default/cmp100-unlocker; chmod 0644 /etc/default/cmp100-unlocker
    fi

    # Firmware preparation helper + boot service (decompress after every update/boot).
    cat > /usr/local/sbin/cmp100-firmware-prepare <<'EOF'
#!/bin/bash
set -eu
for f in /lib/firmware/nvidia/gv100/gr/fecs_sig.bin \
         /lib/firmware/nvidia/gv100/acr/bl.bin \
         /lib/firmware/nvidia/gv100/acr/ucode_load.bin; do
  if [ ! -f "$f" ] && [ -f "${f}.zst" ]; then
    zstd -dcf "${f}.zst" > "$f" && chmod 644 "$f"
  fi
done
EOF
    chmod 0755 /usr/local/sbin/cmp100-firmware-prepare

    cat > /etc/systemd/system/cmp100-firmware-prepare.service <<'EOF'
[Unit]
Description=Decompress GV100 firmware for cmp100-tensor-unlock
After=systemd-modules-load.service
Before=cmp100-tensor-unlock.service cmp100-pcie-gen2.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cmp100-firmware-prepare
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
}

install_pcie_helper() {
    say "PCIe Gen2 helper stage"
    install -d -o root -g root -m 0755 "$PCIE_STATE_DIR/stock" "$PCIE_LIB_DIR/payloads"
    if [[ ! -f "$PCIE_STATE_DIR/stock/fecs_sig.bin" ]]; then
        install -m 0644 "$FW_FECS"   "$PCIE_STATE_DIR/stock/fecs_sig.bin"
        install -m 0644 "$FW_BL"     "$PCIE_STATE_DIR/stock/bl.bin"
        install -m 0644 "$FW_UCODE"  "$PCIE_STATE_DIR/stock/ucode_load.bin"
    fi

    build_payloads "$PCIE_STATE_DIR" "${TMP_WORK}/pcie-payloads"
    for p in fecs_sig.candidate-c-504.bin bl.load-candidate-c.bin \
             ucode_load.pcie-policy-88610-1.bin ucode_load.pcie-vector-8872c-6.bin; do
        install -m 0644 "${TMP_WORK}/pcie-payloads/$p" "$PCIE_LIB_DIR/payloads/"
    done
    install -m 0644 "${SRC_ROOT}/src/gv100_nouveau_acr_hook.ko" "$PCIE_LIB_DIR/"

    cat > "$PCIE_STATE_DIR/manifest.env" <<EOF
STOCK_FECS_SHA=$(sha_of "$PCIE_STATE_DIR/stock/fecs_sig.bin")
STOCK_BL_SHA=$(sha_of "$PCIE_STATE_DIR/stock/bl.bin")
STOCK_UCODE_SHA=$(sha_of "$PCIE_STATE_DIR/stock/ucode_load.bin")
CUSTOM_FECS_SHA=$(sha_of "$PCIE_LIB_DIR/payloads/fecs_sig.candidate-c-504.bin")
CUSTOM_BL_SHA=$(sha_of "$PCIE_LIB_DIR/payloads/bl.load-candidate-c.bin")
PCIE_POLICY_UCODE_SHA=$(sha_of "$PCIE_LIB_DIR/payloads/ucode_load.pcie-policy-88610-1.bin")
PCIE_VECTOR_UCODE_SHA=$(sha_of "$PCIE_LIB_DIR/payloads/ucode_load.pcie-vector-8872c-6.bin")
HOOK_SHA=$(sha_of "$PCIE_LIB_DIR/gv100_nouveau_acr_hook.ko")
EOF
    chown root:root "$PCIE_STATE_DIR/manifest.env"; chmod 0600 "$PCIE_STATE_DIR/manifest.env"

    install -m 0755 "${SRC_ROOT}/scripts/cmp100-pcie-gen2" "/usr/local/sbin/.cmp100-pcie-gen2.new"
    apply_ubuntu_patches /usr/local/sbin/.cmp100-pcie-gen2.new
    mv /usr/local/sbin/.cmp100-pcie-gen2.new /usr/local/sbin/cmp100-pcie-gen2

    install -m 0644 "${SRC_ROOT}/systemd/cmp100-pcie-gen2.service" /etc/systemd/system/
    # Desktop box: systemd-logind opens /dev/dri/cardN at boot for console detection, keeping nvidia_drm busy; stop it around the module swap. Drop-in keeps Brazzo's unit intact; overwritten each run → idempotent.
    install -d -m 0755 /etc/systemd/system/cmp100-pcie-gen2.service.d
    cat > /etc/systemd/system/cmp100-pcie-gen2.service.d/logind.conf <<'EOF'
[Service]
ExecStartPre=+/usr/bin/systemctl stop systemd-logind.service
# Plymouth's boot-splash daemon holds /dev/dri/cardN until GDM takes over; it outlives the unlock window (verified via boot-window fd-dump). Kill it — cosmetic only.
ExecStartPre=+/bin/sh -c 'pkill -x plymouthd || true'
ExecStop=+/usr/bin/systemctl start systemd-logind.service
EOF
    # Desktop box: GDM/Wayland holds nvidia_drm; this must run before GDM starts (Brazzo assumes a headless box). Idempotent: skip if already patched.
    if ! grep -q 'gdm3.service' /etc/systemd/system/cmp100-pcie-gen2.service; then
        sed -i '/^Before=/ s|$| gdm3.service|' /etc/systemd/system/cmp100-pcie-gen2.service
    fi
    if [[ ! -e /etc/default/cmp100-pcie ]]; then
        cat > /etc/default/cmp100-pcie <<'EOF'
# Required explicit space-separated BDF allow-list (or provided by the host).
# CMP100_PCIE_BDFS="0000:01:00.0 0000:02:00.0"

# Optional workload units to stop before the transient driver handoff.
# They are restarted asynchronously only when they were active before the run.
# CMP100_PCIE_STOP_SERVICES="my-inference.service my-monitor.service"
EOF
        chown root:root /etc/default/cmp100-pcie; chmod 0644 /etc/default/cmp100-pcie
    fi
}

# ------------------------------------------------------------------ debug ---
# Boot-window holder instrumentation (debug): a Type=simple unit runs in parallel with the cmp100 units and
# samples every process fd for /dev/dri/* + /dev/nvidia* nodes every 5s for ~250s, appending to
# /var/log/cmp100/holder-dump.log. This captures WHO holds nvidia_drm during the tensor/pcie window —
# Brazzo's own report_gpu_holders only scans /dev/nvidia* and misses DRM-node holders entirely.
# Idempotent: files overwritten each run; disable with 'systemctl disable cmp100-debug-holders.service'.
install_debug_holders() {
    say "boot-window holder instrumentation (debug)"
    cat > /usr/local/sbin/.cmp100-fd-dump.new <<'EOF'
#!/usr/bin/env python3
import glob, os, sys, time

def parse_args():
    loop, interval = 50, 5
    args, i = sys.argv[1:], 0
    while i < len(args):
        if args[i] == "--loop" and i + 1 < len(args):
            loop = int(args[i + 1]); i += 2
        elif args[i] == "--interval" and i + 1 < len(args):
            interval = int(args[i + 1]); i += 2
        else:
            i += 1
    return loop, interval

def holders():
    targets = set()
    for d in ("/dev/dri", "/dev/nvidia"):
        try:
            targets.update(os.listdir(d))
        except OSError:
            pass
    out = []
    for pid in glob.glob("/proc/[0-9]*"):
        fd_dir = pid + "/fd"
        try:
            fds = os.listdir(fd_dir)
        except OSError:
            continue
        comm = "?"
        try:
            with open(pid + "/comm") as f:
                comm = f.read().strip()
        except OSError:
            pass
        for f in fds:
            try:
                t = os.readlink(os.path.join(fd_dir, f))
            except OSError:
                continue
            if t.startswith("/dev/") and t.rsplit("/", 1)[-1] in targets:
                out.append(f"pid={os.path.basename(pid)} comm={comm} dev={t}")
    return out

loop, interval = parse_args()
os.makedirs("/var/log/cmp100", exist_ok=True)
with open("/var/log/cmp100/holder-dump.log", "a") as log:
    for i in range(loop):
        ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        lines = holders()
        log.write(f"=== {ts} ===\n")
        for l in sorted(lines):
            log.write(l + "\n")
        if not lines:
            log.write("(none)\n")
        log.flush()
        if i < loop - 1:
            time.sleep(interval)
EOF
    install -m 0755 /usr/local/sbin/.cmp100-fd-dump.new /usr/local/sbin/cmp100-fd-dump
    rm -f /usr/local/sbin/.cmp100-fd-dump.new

    cat > /etc/systemd/system/cmp100-debug-holders.service <<'EOF'
[Unit]
Description=Log GPU device fd holders during boot window (debug)
After=systemd-modules-load.service systemd-udevd.service nvidia-persistenced.service

[Service]
Type=simple
ExecStart=/bin/sh -c 'sleep 3; /usr/local/sbin/cmp100-fd-dump --loop 50 --interval 5'

[Install]
WantedBy=multi-user.target
EOF

    systemctl enable cmp100-debug-holders.service >/dev/null 2>&1 || true
}

install_monitoring() {
    say "monitoring stage (gpumon + hbm-877)"
    # Brazzo's documented build deps; libnvidia-ml-dev supplies /usr/include/nvml.h for gpumon.
    DEBIAN_FRONTEND=noninteractive apt-get install -y rustc build-essential \
        libnvidia-ml-dev libncurses-dev libcurl4-gnutls-dev libjson-c-dev libsystemd-dev \
        || die "apt install of monitoring build deps failed"
    # Brazzo's telemetry treats NVML_NOT_SUPPORTED as fatal on several exotic HBM/GPU-max temperature queries that our cards return;
    # make its strict get! macro tolerate NOT_SUPPORTED (fields stay 0) so read_state/telemetry keep emitting JSON. Fresh clone every run → idempotent.
    sed -i 's|macro_rules! get{($call:expr,$what:literal)=>{ck(unsafe{$call},$what)?};}|macro_rules! get{($call:expr,$what:literal)=>{if let Err(e)=ck(unsafe{$call},$what){if !e.contains("Not Supported"){return Err(e)}}}};|' "${SRC_ROOT}/tools/cmp100-nvml-clock-v2.rs"
    # Brazzo also hard-checks the HBM field's nvmlReturn against OK; NOT_SUPPORTED there aborts telemetry too — tolerate it.
    sed -i 's|if f\.nvmlReturn!=OK{return Err(format!("HBM temperature field: {} ({})",es(f.nvmlReturn),f.nvmlReturn))}|if f.nvmlReturn!=OK\&\&f.nvmlReturn!=NOT_SUPPORTED{return Err(format!("HBM temperature field: {} ({})",es(f.nvmlReturn),f.nvmlReturn))}|' "${SRC_ROOT}/tools/cmp100-nvml-clock-v2.rs"
    sed -i 's|get!(nvmlDeviceGetTemperatureThreshold(d,MEM_MAX_THRESHOLD,&mut hm),"read HBM maximum temperature");|{let r=unsafe{nvmlDeviceGetTemperatureThreshold(d,MEM_MAX_THRESHOLD,\&mut hm)};if r!=OK\&\&r!=NOT_SUPPORTED{hm=0}};|; s|get!(nvmlDeviceGetTemperatureThreshold(d,3,&mut tmax),"read GPU maximum temperature");|{let r=unsafe{nvmlDeviceGetTemperatureThreshold(d,3,\&mut tmax)};if r!=OK\&\&r!=NOT_SUPPORTED{tmax=0}};|' "${SRC_ROOT}/tools/cmp100-nvml-clock-v2.rs"
    # Drift guards: a silently-missed sed above would build a strict binary that aborts telemetry on cards
    # answering 'Not Supported' for HBM thresholds. Fail loudly instead (same pattern as apply_ubuntu_patches).
    local rs="${SRC_ROOT}/tools/cmp100-nvml-clock-v2.rs"
    grep -q 'if !e.contains("Not Supported")' "$rs" || die "upstream rust drift: 'Not Supported' tolerance sed no longer matches cmp100-nvml-clock-v2.rs — update the monitoring patches"
    grep -q 'f.nvmlReturn!=OK&&f.nvmlReturn!=NOT_SUPPORTED' "$rs" || die "upstream rust drift: HBM temperature-field tolerance sed no longer matches cmp100-nvml-clock-v2.rs — update the monitoring patches"
    grep -q 'if r!=OK&&r!=NOT_SUPPORTED{hm=0}' "$rs" || die "upstream rust drift: HBM threshold tolerance sed no longer matches cmp100-nvml-clock-v2.rs — update the monitoring patches"
    grep -q 'if r!=OK&&r!=NOT_SUPPORTED{tmax=0}' "$rs" || die "upstream rust drift: GPU threshold tolerance sed no longer matches cmp100-nvml-clock-v2.rs — update the monitoring patches"
    rustc --edition=2021 -O "${SRC_ROOT}/tools/cmp100-nvml-clock-v2.rs" \
        -o "${TMP_WORK}/cmp100-nvml-clock" -l nvidia-ml || die "rust build of cmp100-nvml-clock failed (need libnvidia-ml.so — driver compute utils?)"
    # gcc >= 15 (Ubuntu 26.04) marks fgets() with __warn_unused_result; Brazzo's (void) cast doesn't suppress it under -Werror.
    cc -O2 -std=c11 -Wall -Wextra -Wpedantic -Werror -Wno-unused-result \
        "${SRC_ROOT}/tools/gpumon_v3_llama.c" \
        -o "${TMP_WORK}/gpumon" \
        -lnvidia-ml -lncursesw -lcurl -ljson-c -lsystemd -lm || die "build of gpumon failed (dev libs missing?)"

    install -m 0755 "${TMP_WORK}/cmp100-nvml-clock" /usr/local/bin/
    install -m 0755 "${TMP_WORK}/gpumon" /usr/local/bin/
    install -m 0755 "${SRC_ROOT}/scripts/cmp100-hbm-877-boot" /usr/local/sbin/
    # Brazzo's strict gate only accepts his exact tested pair (550.163.01 driver); we run R580 with the same VBIOS,
    # and the user accepted the overclock on this platform → allow untested. Idempotent: patched lines no longer match.
    sed -i 's|--name hbm-877 >/dev/null|--name hbm-877 --allow-untested >/dev/null|; s|--name hbm-877 --apply|--name hbm-877 --allow-untested --apply|' /usr/local/sbin/cmp100-hbm-877-boot
    install -m 0644 "${SRC_ROOT}/systemd/cmp100-hbm-877.service" /etc/systemd/system/

    if [[ ! -e /etc/default/cmp100-hbm-877 ]]; then
        cat > /etc/default/cmp100-hbm-877 <<'EOF'
# Required explicit space-separated GPU UUID allow-list.
# CMP100_HBM_UUIDS="GPU-..."

# Optional: uncomment to apply one NVML power limit to every listed GPU.
# CMP100_POWER_LIMIT_WATTS=150
EOF
        chown root:root /etc/default/cmp100-hbm-877; chmod 0644 /etc/default/cmp100-hbm-877
    fi
}

# Brazzo's scripts assume headless boxes. On a desktop machine the kernel console (fbcon) binds to nvidia-drm's
# framebuffer at boot and keeps nvidia_modeset busy through the module-cycling retry window — intermittent
# "cannot unload nvidia_modeset after retries" on every other boot (V2 root cause, Nov 30: fb held 20s+ on failed
# boots, released in <1s on passing ones). fbdev=0 stops nvidia_drm exposing a console framebuffer → no fb race.
# Xorg/KMS are unaffected (they use DRM directly, not the fbdev layer). Idempotent: skips when file is present.
write_fbdev_option() {
    local f=/etc/modprobe.d/cmp100-fbdev.conf
    if [[ -f $f ]] && grep -q '^options nvidia_drm fbdev=0$' "$f"; then return 0; fi
    echo 'options nvidia_drm fbdev=0' > "$f"
    chmod 0644 "$f"
    say "wrote modprobe option: nvidia_drm fbdev=0 ($f)"
}

enable_services() {
    local u extra=""
    for u in cmp100-firmware-prepare cmp100-tensor-unlock; do systemctl enable "$u.service"; done
    if $USE_PCIE_GEN2; then systemctl enable cmp100-pcie-gen2.service; extra=" + cmp100-pcie-gen2"; fi
    if $USE_HBM877; then
        $USE_MONITORING || die "--hbm877 requires --monitoring: the clock tool and cmp100-hbm-877 unit come from that stage"
        grep -Eq '^CMP100_HBM_UUIDS="GPU-[0-9a-f-]' /etc/default/cmp100-hbm-877 2>/dev/null \
            || die "--hbm877 refuses to enable a boot overclock without an explicit allow-list: set CMP100_HBM_UUIDS=\"GPU-... GPU-...\" in /etc/default/cmp100-hbm-877 (nvidia-smi --query-gpu=gpu_uuid --format=csv,noheader) and re-run"
        systemctl enable cmp100-hbm-877.service
        extra="$extra + cmp100-hbm-877"
    fi
    say "enabled at boot: cmp100-firmware-prepare + cmp100-tensor-unlock${extra}"
}

# -------------------------------------------------------------------- main ---
exec 9> /run/cmpunlocker-install.lock
flock -n 9 || die "another install is already running (lock: /run/cmpunlocker-install.lock)"

say "CmpUnlocker-100-210 installer — Ubuntu 26.04, proprietary NVIDIA R${NV_TARGET}"
fetch_source
driver_stage               # installs the pinned .run; on fresh machines this also brings /lib/firmware/nvidia/gv100/*
write_fbdev_option          # V2: nvidia_drm fbdev=0 — stop the kernel console racing our module cycle at boot
decompress_firmware        # zstd → .bin + known-good SHA gate (must run after driver stage)
install_tensor_unlocker
if $USE_PCIE_GEN2; then install_pcie_helper; fi
if $USE_MONITORING; then install_monitoring; fi
if $USE_DEBUG_HOLDERS; then install_debug_holders; else say "debug holder sampler skipped (opt in with --debug-holders)"; fi

systemctl daemon-reload
if $MANUAL_ONLY; then
    say "manual-only mode: units installed but NOT enabled (start them with systemctl start ...)"
else
    enable_services
fi

# GPU presence check — informational, the unlocker fails closed per-device at runtime.
if lspci -d 10de:1d84 2>/dev/null | grep -q .; then
    say "detected GV100 CMP device(s): $(lspci -d 10de:1d84 | grep -c .) card(s)"
else
    warn "no 10de:1d84 (GV100) devices visible yet — the unlocker will report 'no CMP100 devices' until driver + reboot"
fi

echo
if $DRIVER_REBOOT_NEEDED; then
    echo "NEXT: REBOOT to activate the new NVIDIA driver, then:"
else
    echo "NEXT: run the unlock now (or after reboot):"
fi
echo "  sudo systemctl start cmp100-tensor-unlock.service"
echo "  sudo journalctl -u cmp100-tensor-unlock.service --no-pager"
if $USE_PCIE_GEN2; then
    echo "PCIe Gen2 helper (after GPU workloads are stopped):"
    echo "  sudo systemctl start cmp100-pcie-gen2.service"
fi
echo
say "re-run ./install.sh any time to re-sync after driver/firmware updates"
