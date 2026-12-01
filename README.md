# CMPUnlocker-100-210-Ubuntu

One idempotent installer + boot services for Brazzo's [CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210),
targeting GV100 CMP cards (PCI ID `10de:1d84`) on **Ubuntu 26.04 LTS workstations** with the
*proprietary* NVIDIA kernel module, R580 or R610 branch. The driver comes from pinned
NVIDIA `.run` files instead of apt — one file contains both module types and
the installer flag `-M proprietary` selects the proprietary kernel module:

| branch | build   | URL |
|--------|---------|-----|
| R580 | `580.178.04` | https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run |
| R610 | `610.57.04` | https://us.download.nvidia.com/XFree86/Linux-x86_64/610.57.04/NVIDIA-Linux-x86_64-610.57.04.run |

Brazzo's tensor unlock targets the proprietary driver: his tested path installs
stock apt/dkms proprietary drivers, and NVIDIA notes Volta is not supported by
the open kernel-module flavor (`docs/DEBIAN13-TENSOR-ONESHOT.md`). R580 is the
default branch — verified working on Ubuntu 26.04 (kernel 7.0) with a GV100 CMP
combo (GTX 1050 Ti + 2× CMP 100-210).

(610.57.04 is exactly the version Ubuntu 26.04's apt repos ship.)

> **Target platform:** Ubuntu 26.04 **workstations** (desktops) — *not* headless
> systems. Brazzo's upstream flow assumes a headless box; this repo adds the
> boot-chain fixes that desktop GPU clients (`systemd-logind`, `gdm3`,
> `plymouthd`) require during the module cycle. A headless machine can install
> fine too, but it does not need those patches.

## Quick install

One-liner for a fresh Ubuntu 26.04 workstation (runs under sudo; fetches this
repo's tarball and runs every stage):

```bash
curl -fsSL https://raw.githubusercontent.com/krazeedrivr/CMPUnlocker-100-210-Ubuntu/main/install.sh | sudo bash
```

The validated configuration on the author's machine also holds PCIe Gen2 — add
that flag through `sudo bash -s --`:

```bash
curl -fsSL https://raw.githubusercontent.com/krazeedrivr/CMPUnlocker-100-210-Ubuntu/main/install.sh | sudo bash -s -- --pcie-gen2
```

## Usage (local run)

Clone this repo and run the installer from it:

```bash
sudo ./install.sh                          # R580 proprietary driver + tensor unlock, services enabled at boot
sudo ./install.sh --nvidia-version=610     # use the R610 branch instead (pinned build 610.57.04)
sudo ./install.sh --nvidia-version=auto    # keep whatever NVIDIA driver is already loaded (else default R580)
sudo ./install.sh --pcie-gen2              # also install the volatile Gen2 retrain helper
sudo ./install.sh --monitoring             # also build/install gpumon + hbm-877 tools (needs rust)
sudo ./install.sh --src-dir=/path/to/checkout --manual-only   # offline source, no boot enablement
sudo ./install.sh --nvidia-url=URL         # download a different .run file instead of the pinned one
```

Environment overrides: `CMP100_NVIDIA_VERSION`, `CMP100_SRC_DIR` (a checkout of
this repo or of Brazzo's upstream layout), `CMP100_NV_RUN_URL` (same as
`--nvidia-url=`), `CMP100_FW_SHA_STRICT=1` (known-good firmware SHAs become
fail-closed).

## What it folds together

- Brazzo's `install.sh` flow (tensor unlock core) from
  [Brazzo978/CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210)
- Haru-neo's Ubuntu patches ([gist](https://gist.github.com/Haru-neo/88b7fba15acdd725a6c8c110a6f17ad8)):
  decompress zstd-compressed NVIDIA firmware, `cmp100-firmware-prepare` boot
  service + known-good firmware SHA gate, `modprobe --config /dev/null nouveau`,
  and `setpci COMMAND=0x06:0x06` after every PCI unbind (busybox devmem needs
  memory-space BAR access)
- optional stages from Brazzo's `install-pcie-guest.sh` / `install-monitoring.sh`

## Driver stage details

The installer downloads the pinned `.run`, verifies it with its own integrity
check (`--check`), unloads any loaded NVIDIA modules, and installs it with:

```bash
./NVIDIA-Linux-x86_64-<build>.run --silent -M proprietary --disable-nouveau --no-x-check
```

Flag verification (from the actual installer's `--advanced-options`):

- `--silent` implies `--ui=none --no-questions` — license and overwrite prompts
  take their defaults, so re-runs over an existing install are silent.
- `-M proprietary` / `--kernel-module-type=proprietary` selects the *proprietary*
  kernel module from the same `.run` (it is also the default; there is no separate
  `-open.run`). Brazzo's unlock targets the proprietary driver — NVIDIA notes
  Volta is not supported by the open kernel-module flavor.
- `--disable-nouveau` aliases nouveau off via modprobe config.
- `--no-x-check` lets it proceed even if an X server is running.

Before installing, any NVIDIA driver apt packages of other branches
(`nvidia-driver-*-open` + their subpackages) are removed so the flat `.run`
install doesn't conflict with them; DKMS registration keeps the module building
across kernel updates.

## Idempotency / self-heal

Safe to re-run at any time. Every stage checks current state and only acts when
needed:

- driver stage is a no-op if the loaded proprietary driver already matches the
  pinned build (an *open* module of the same version triggers a reinstall — Brazzo's
  unlock requires proprietary); it converges (reinstalls) if the same branch is on a
  different build, and removes other branches' apt packages before installing
- stock firmware snapshot drift-checks against live firmware; on change (e.g.
  driver upgrade) refreshes stock + payloads so the unlocker stays consistent

## Boot-chain fixes (Ubuntu desktop)

The upstream flow assumes a headless box with an apt-installed driver. On a
desktop Ubuntu 26.04 machine with our `.run`-installed driver, the boot chain
(tensor-unlock → pcie-gen2 → hbm-877) needed these additional patches, all
applied idempotently by `apply_ubuntu_patches()` / installer stages:

- **Retry loops on module unload**: udev opens freshly created GPU device nodes
  right after module load and transient fds outlast a one-shot `modprobe -r`.
  tensor-unlock retries ~20s (40 × 0.5s); pcie-gen2 retries ~90s (90 × 1s).
- **`rmmod` instead of `modprobe -r` in both module loops**: plain `modprobe -r nvidia_uvm` cascates through kernel deps — tensor-unlock leaves only core+uvm loaded, so unloading uvm dragged the orphaned core nvidia module down with it and `/sys/bus/pci/drivers/nvidia` disappeared before pcie's sysfs unbind could run. Ubuntu 26.04's kmod (34.x) has no `--no-deps` flag ("unrecognized option" on every attempt), so the loops use `rmmod`: kernel-level single-module removal with no dep cascade (verified empirically: core survives, module frees cleanly).
- **Driver-load wait before muting**: pcie-gen2 polls up to 90s for
  `/sys/bus/pci/drivers/nvidia` after tensor-unlock's module cycle (persistenced
  reloads it ~12–30s later).
- **GPU client holders stopped/restarted around both units** (`ExecStartPre` /
  `ExecStop`): systemd-logind, gdm3 and plymouthd all hold nvidia device nodes;
  stopping persistenced releases the NVML refs so modules can unload.
- **KMS/DRM restore in pcie-gen2's cleanup**: tensor-unlock's module handoff
  reloads only `nvidia_uvm`, leaving `nvidia_drm` + `nvidia_modeset` unloaded —
  no `/dev/dri` cards, so GDM crash-looped "No GPUs found". The pcie unit
  re-probes both modules after its module-reload loop and before it restores the
  GPU client services, so the login screen appears without manual intervention.
- **Stale CMP 50HX modprobe configs removed**: `clean_stale_cmp50hx()` deletes
  `/etc/modprobe.d/cmp-unlock.conf` and `/etc/modprobe.d/cmp50hx-unlock.conf`
  (old-driver-generation leftovers that set `options nvidia cmp50_rebar_size=8`,
  a param only the old TU102 open modules define — it must not reach the new
  GV100 cards).
- **GPU client services re-stopped on every unload attempt** (boot race): at boot,
  gpu-manager/udev restarts `nvidia-persistenced` during the retry window and it
  pins `nvidia_modeset` past the whole budget — a single stop before the loop is
  not enough. Both module-unload loops now stop persistenced/powerd/gpu-manager on
  every attempt, so a mid-window restart cannot pin the module long enough to exhaust retries.

## HBM-877 status (R580)

The `--monitoring` stage installs the hbm-877 boot unit but leaves it *disabled*:
under driver 580.178.04 the NVML VF-offset write does not persist on these CMPs
(live readback after applying offset 138 shows offset=0, memory clock stays at
stock 810 MHz), so Brazzo's verification fails every boot even with the tested-
platform gate lifted (`--allow-untested`). The wrapper's fail-safe reset keeps
the cards clean; re-enable `cmp100-hbm-877.service` when HBM support is revisited.

## Verified (GV100 CMP target, Ubuntu 26.04 kernel 7.0.0-44, R580 580.178.04)

Validated on the author's desktop workstation:

- **Cold power-on boot**: tensor unlock PASS (~5 s), pcie Gen2 retrain PASS,
  login screen appeared with zero greeter failures and no manual intervention
- **Warm reboot (from desktop)**: same chain PASS; the KMS/DRM restore in
  pcie-gen2's cleanup ran automatically before GDM started — first warm-reboot
  success of that patch
- multiple idempotent installer runs (`--pcie-gen2 --monitoring` full-flag
  re-runs exit 0; deployed scripts byte-stable across runs)

**V1 locked read-only** as of Nov 30, 2026: deployed artifact hashes and service
states are recorded in `docs/V1-LOCK.md`. No further changes without a new version.

## Credits

- **Brazzo** — upstream [CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210):
  tensor unlock core, scripts, PCIe automation (GPL v2)
- **Haru-neo** — Ubuntu patches for this card ([gist](https://gist.github.com/Haru-neo/88b7fba15acdd725a6c8c110a6f17ad8)):
  zstd firmware decompress, firmware-prepare boot service + SHA gate, nouveau modprobe fix
- **xrip** — [cmp50hx-unlock](https://github.com/xrip/cmp50hx-unlock) (CMP 50HX, a different card generation):
  quick-install bootstrap pattern and BAR0 gate-poll Gen2 reference

## License

GNU GPL v2 — the same license as Brazzo's upstream release. Since this repo's
scripts are derived from his GPL-2 code, one LICENSE file covers the whole
distribution (copyleft: redistributors must keep it under GNU GPL v2).
