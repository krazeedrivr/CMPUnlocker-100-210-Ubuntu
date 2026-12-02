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
the branch that works on GV100. Verified working on Ubuntu 26.04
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
sudo ./install.sh --pcie-gen2 --monitoring          # + gpumon/cmp100-nvml-clock telemetry, hbm-877 boot unit (stays disabled)
sudo ./install.sh --pcie-gen2 --monitoring --hbm877 # + enable the HBM 877 MHz profile at boot (needs the UUID allow-list, see HBM-877 below)
sudo ./install.sh --manual-only      # install everything but don't enable boot services
sudo ./install.sh --debug-holders    # opt in: boot-window fd-holder debug sampler (off by default since V1.1)
```

Environment override: `CMP100_FW_SHA_STRICT=1` (known-good firmware SHAs become fail-closed).

## What it folds together

- Brazzo's `install.sh` flow (tensor unlock core) from [Brazzo978/CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210), downloaded at install time — pinned to a commit (`BRAZZO_PIN` in `install.sh`, sha256-verified) because the deploy-time patches are format-sensitive; bumping the pin is a deliberate, re-validated change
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

## HBM-877 (R580)

The installer deploys the hbm-877 boot unit (via `--monitoring`) but leaves it *disabled* until you opt in with `--hbm877`, because offset persistence is **card-dependent**:

- **Validated machine (Dec 1, 2026, driver 580.178.04, VBIOS 88.00.9D.00.00):** the NVML offset **does persist** — offset +138 → 877 MHz verified at boot by the unit's own readback and independently via `nvidia-smi` + telemetry, on both cards. Enabled with `--hbm877`.
- **An earlier test card pair under the same driver:** the offset write did not persist (readback offset=0, memory stuck at stock 810 MHz), so the unit's verification failed every boot even with the tested-platform gate lifted (`--allow-untested`).

`--hbm877` therefore requires an explicit GPU UUID allow-list (`CMP100_HBM_UUIDS` in `/etc/default/cmp100-hbm-877`) and refuses to enable boot overclocking without one. The wrapper's fail-safe reset keeps the cards clean if verification fails on a given machine, so enabling it where it doesn't persist is harmless but pointless. Expect a logged warning: the tested platform is driver 550.163.01; the wrapper runs `--allow-untested` for the R580 + same-VBIOS combination.

## Verified (GV100 CMP target, Ubuntu 26.04 kernel 7.0.0-44, R580 580.178.04)

Validated on the author's desktop workstation:

- **Cold power-on boot**: tensor unlock PASS (~5 s), pcie Gen2 retrain PASS, login screen appeared with zero greeter failures and no manual intervention
- **Warm reboot (from desktop)**: same chain PASS; the KMS/DRM restore in pcie-gen2's cleanup ran automatically before GDM started — first warm-reboot success of that patch
- multiple idempotent installer runs (re-runs exit 0; deployed scripts byte-stable across runs)

**V1 locked read-only** as of Nov 30, 2026: deployed artifact hashes and service states are recorded in `docs/V1-LOCK.md`. No further changes without a new version.

**V1.1 (Dec 1, 2026):** `--hbm877` boot-enable flag (UUID allow-list required), `--debug-holders` opt-in (sampler no longer installed unconditionally), upstream tarball pinned to commit `627cdfa9` + sha256, fail-closed drift guards on the monitoring rust patches, driver download via `curl --retry`. HBM-877 confirmed persistent on the validated machine — see its section and the V1-LOCK addendum.

**V1.2 (Dec 1, 2026):** third boot race fixed. The vendor's per-module **one-shot** `/proc/modules` guard can miss `nvidia_drm` when udev finishes loading it a beat after the unit starts cycling modules — the dependent module is then never removed and `rmmod nvidia_modeset` stays EBUSY for the whole budget (observed failed boot 22:39Z; fd-holder sampling was clean: a module dependency, not a process holding device nodes). The tensor module cycle is now a **chain retry**: each attempt stops GPU-client services, then removes `nvidia_uvm`/`nvidia_drm`/`nvidia_modeset` in dependency order before deciding whether `nvidia_modeset` is gone. pcie-gen2's multi-line loop is unchanged (it only runs after a clean tensor cycle). Deployed on the validated machine; its boot verification landed with the V1.3 reboot below.

**V1.3 (Dec 1, 2026):** the V1.2 chain retry alone was not enough on a fresh boot. Root cause of the recurring boot failure: the initial `modprobe -a` chain (core → modeset → nvidia_drm registering each GPU **serially**; a headless CMP holds `nvidia_drm` in `in processing` state ~20 s probing displays) runs concurrently with the tensor unit, and `rmmod` is EBUSY for the entire window — with or without fd holders. The tensor script now **waits for quiescence first** (every `nvidia*`/`nouveau` module in `/proc/modules` `Live` or absent, ≤90 s), then runs the chain retry; a one-line `/proc/modules` state dump is logged on failure for forensics. Expected tensor script sha256 after install: `943b2f34…`; `cmp100-pcie-gen2` remains byte-unchanged (`daf74d07…`). **Boot-verified on the validated machine (2026-12-01 18:21Z): tensor + Gen2 PASS, HBM-877 verified at 877 MHz on both CMPs, desktop healthy.**

## Credits

- **Hermes** — this consolidated release: one-shot idempotent installer, quick-install bootstrap, and the Ubuntu 26.04 desktop boot-chain fixes above (tensor/logind/GDM module handoff)
- **Brazzo** — upstream [CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210): tensor unlock core, scripts, PCIe automation (GPL v2)
- **Haru-neo** — Ubuntu patches for this card ([gist](https://gist.github.com/Haru-neo/88b7fba15acdd725a6c8c110a6f17ad8)): zstd firmware decompress, firmware-prepare boot service + SHA gate, nouveau modprobe fix
- **xrip** — [cmp50hx-unlock](https://github.com/xrip/cmp50hx-unlock) (CMP 50HX, a different card generation): quick-install bootstrap pattern and BAR0 gate-poll Gen2 reference

## License

GNU GPL v2 — the same license as Brazzo's upstream release. This installer consolidates his GPL-2 scripts at deploy time; one LICENSE file covers the whole distribution (copyleft: redistributors must keep it under GNU GPL v2).
