# CMPUnlocker-100-210-Ubuntu

One idempotent installer + boot services for Brazzo's [CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210),
targeting GV100 CMP cards (PCI ID `10de:1d84`) on **Ubuntu 26.04 LTS workstations** with the
*proprietary* NVIDIA kernel module, R580 branch. The driver comes from a pinned NVIDIA `.run` file
instead of apt — one file contains both module types and the installer flag `-M proprietary` selects
the proprietary kernel module:

| branch | build   | URL |
|--------|---------|-----|
| R580 | `580.178.04` | https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run |

Brazzo's tensor unlock targets the proprietary driver: his tested path installs
stock apt/dkms proprietary drivers, and NVIDIA notes Volta is not supported by
the open kernel-module flavor (Brazzo upstream docs: DEBIAN13-TENSOR-ONESHOT.md). R580 is pinned because it is
the branch that works on GV100 — R610 does not support GV100. Verified working on Ubuntu 26.04
(kernel 7.0) with a GV100 CMP combo (GTX 1050 Ti + 2× CMP 100-210).

> **Target platform:** Ubuntu 26.04 **workstations** (desktops) — *not* headless
> systems. Brazzo's upstream flow assumes a headless box; this repo adds the
> boot-chain fixes that desktop GPU clients (`systemd-logind`, `gdm3`,
> `plymouthd`) require during the module cycle. A headless machine can install
> fine too, but it does not need those patches.

## Quick install

One-liner for a fresh Ubuntu 26.04 workstation (runs under sudo; downloads Brazzo's upstream repo tarball directly from GitHub and runs every stage):

```bash
curl -fsSL https://raw.githubusercontent.com/krazeedrivr/CMPUnlocker-100-210-Ubuntu/main/install.sh | sudo bash -s -- --pcie-gen2
```

This installs the tensor unlock plus the PCIe Gen2 retrain helper — the validated configuration on this card.

## Usage (local run)

Clone this repo and run the installer from it:

```bash
sudo ./install.sh                    # R580 proprietary driver + tensor unlock, services enabled at boot
sudo ./install.sh --pcie-gen2        # also install the volatile Gen2 retrain helper
sudo ./install.sh --manual-only      # install everything but don't enable boot services
```

Environment override: `CMP100_FW_SHA_STRICT=1` (known-good firmware SHAs become fail-closed).

## What it folds together

- Brazzo's `install.sh` flow (tensor unlock core) from [Brazzo978/CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210), downloaded at install time
- Haru-neo's Ubuntu patches ([gist](https://gist.github.com/Haru-neo/88b7fba15acdd725a6c8c110a6f17ad8)): decompress zstd-compressed NVIDIA firmware, `cmp100-firmware-prepare` boot service + known-good firmware SHA gate, `modprobe --config /dev/null nouveau`, and `setpci COMMAND=0x06:0x06` after every PCI unbind (busybox devmem needs memory-space BAR access)
- the PCIe Gen2 retrain stage from Brazzo's `install-pcie-guest.sh`

## Driver stage details

The installer downloads the pinned `.run`, verifies it with its own integrity check (`--check`), unloads any loaded NVIDIA modules, and installs it with:

```bash
./NVIDIA-Linux-x86_64-<build>.run --silent -M proprietary --disable-nouveau --no-x-check
```

Flag verification (from the actual installer's `--advanced-options`):

- `--silent` implies `--ui=none --no-questions` — license and overwrite prompts take their defaults, so re-runs over an existing install are silent.
- `-M proprietary` / `--kernel-module-type=proprietary` selects the *proprietary* kernel module from the same `.run` (it is also the default; there is no separate `-open.run`). Brazzo's unlock targets the proprietary driver — NVIDIA notes Volta is not supported by the open kernel-module flavor.
- `--disable-nouveau` aliases nouveau off via modprobe config.
- `--no-x-check` lets it proceed even if an X server is running.

Before installing, any NVIDIA driver apt packages of other branches (`nvidia-driver-*-open` + their subpackages) are removed so the flat `.run` install doesn't conflict with them; DKMS registration keeps the module building across kernel updates.

## Idempotency / self-heal

Safe to re-run at any time. Every stage checks current state and only acts when needed:

- driver stage is a no-op if the loaded proprietary driver already matches the pinned build (an *open* module of the same version triggers a reinstall — Brazzo's unlock requires proprietary); it converges (reinstalls) if the same branch is on a different build, and removes other branches' apt packages before installing
- stock firmware snapshot drift-checks against live firmware; on change (e.g. driver upgrade) refreshes stock + payloads so the unlocker stays consistent

## Boot-chain fixes (Ubuntu desktop)

The upstream flow assumes a headless box with an apt-installed driver. On a desktop Ubuntu 26.04 machine with our `.run`-installed driver, the boot chain (tensor-unlock → pcie-gen2 → hbm-877) needed these additional patches, all applied idempotently by `apply_ubuntu_patches()` / installer stages:

- **Retry loops on module unload**: udev opens freshly created GPU device nodes right after module load and transient fds outlast a one-shot `modprobe -r`. tensor-unlock retries ~20s (40 × 0.5s); pcie-gen2 retries ~90s (90 × 1s).
- **`rmmod` instead of `modprobe -r` in both module loops**: plain `modprobe -r nvidia_uvm` cascates through kernel deps — tensor-unlock leaves only core+uvm loaded, so unloading uvm dragged the orphaned core nvidia module down with it and `/sys/bus/pci/drivers/nvidia` disappeared before pcie's sysfs unbind could run. Ubuntu 26.04's kmod (34.x) has no `--no-deps` flag ("unrecognized option" on every attempt), so the loops use `rmmod`: kernel-level single-module removal with no dep cascade (verified empirically: core survives, module frees cleanly).
- **Driver-load wait before muting**: pcie-gen2 polls up to 90s for `/sys/bus/pci/drivers/nvidia` after tensor-unlock's module cycle (persistenced reloads it ~12–30s later).
- **GPU client holders stopped/restarted around both units** (`ExecStartPre` / `ExecStop`): systemd-logind, gdm3 and plymouthd all hold nvidia device nodes; stopping persistenced releases the NVML refs so modules can unload.
- **KMS/DRM restore in pcie-gen2's cleanup**: tensor-unlock's module handoff reloads only `nvidia_uvm`, leaving `nvidia_drm` + `nvidia_modeset` unloaded — no `/dev/dri` cards, so GDM crash-looped "No GPUs found". The pcie unit re-probes both modules after its module-reload loop and before it restores the GPU client services, so the login screen appears without manual intervention.
- **GPU client services re-stopped on every unload attempt** (boot race): at boot, gpu-manager/udev restarts `nvidia-persistenced` during the retry window and it pins `nvidia_modeset` past the whole budget — a single stop before the loop is not enough. Both module-unload loops now stop persistenced/powerd/gpu-manager on every attempt, so a mid-window restart cannot pin the module long enough to exhaust retries.

## HBM-877 status (R580)

The installer deploys the hbm-877 boot unit but leaves it *disabled*: under driver 580.178.04 the NVML VF-offset write does not persist on these CMPs (live readback after applying offset 138 shows offset=0, memory clock stays at stock 810 MHz), so Brazzo's verification fails every boot even with the tested-platform gate lifted (`--allow-untested`). The wrapper's fail-safe reset keeps the cards clean; re-enable `cmp100-hbm-877.service` when HBM support is revisited.

## Verified (GV100 CMP target, Ubuntu 26.04 kernel 7.0.0-44, R580 580.178.04)

Validated on the author's desktop workstation:

- **Cold power-on boot**: tensor unlock PASS (~5 s), pcie Gen2 retrain PASS, login screen appeared with zero greeter failures and no manual intervention
- **Warm reboot (from desktop)**: same chain PASS; the KMS/DRM restore in pcie-gen2's cleanup ran automatically before GDM started — first warm-reboot success of that patch
- multiple idempotent installer runs (re-runs exit 0; deployed scripts byte-stable across runs)

**V1 locked read-only** as of Nov 30, 2026: deployed artifact hashes and service states are recorded in `docs/V1-LOCK.md`. No further changes without a new version.

## Credits

- **Hermes** — this consolidated release: one-shot idempotent installer, quick-install bootstrap, and the Ubuntu 26.04 desktop boot-chain fixes above (tensor/logind/GDM module handoff)
- **Brazzo** — upstream [CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210): tensor unlock core, scripts, PCIe automation (GPL v2)
- **Haru-neo** — Ubuntu patches for this card ([gist](https://gist.github.com/Haru-neo/88b7fba15acdd725a6c8c110a6f17ad8)): zstd firmware decompress, firmware-prepare boot service + SHA gate, nouveau modprobe fix
- **xrip** — [cmp50hx-unlock](https://github.com/xrip/cmp50hx-unlock) (CMP 50HX, a different card generation): quick-install bootstrap pattern and BAR0 gate-poll Gen2 reference

## License

GNU GPL v2 — the same license as Brazzo's upstream release. This installer consolidates his GPL-2 scripts at deploy time; one LICENSE file covers the whole distribution (copyleft: redistributors must keep it under GNU GPL v2).
