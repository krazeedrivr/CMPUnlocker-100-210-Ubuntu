# V1 Lock — CMPUnlocker-100-210-Ubuntu (read-only)

Locked: **Mon Nov 30, 2026** — after final validation on cold power-on and warm-reboot boots. From this point the deployed configuration is considered **V1, read-only**: no further changes without a new version number.

## Deployed artifact hashes (sha256) — validated machine

| Artifact | Hash | Location |
|---|---|---|
| Installer (`install.sh`) | `4c83c441208bd3cd26ec797607c114aebd5b037db79c41ac0cd04ea5c31512ea` | deployed on the validated machine (local copy: this repo's `install.sh`) |
| Tensor unlock script (patched at deploy) | `31432cf73cae9da1ca0f5291bf4f075270401dd463d99e4526dae55b7f5402b8` | `/usr/local/sbin/cmp100-tensor-unlock` |
| PCIe Gen2 script (patched at deploy) | `3eef2f6442ba4147d3fd0cdd47e39d47dee079ae9d7e433b71a78a01ba6610ed` | `/usr/local/sbin/cmp100-pcie-gen2` |

Note: this repo's public `install.sh` differs from the locked copy in source fetching (it downloads Brazzo's upstream repo tarball directly rather than shipping a vendored copy), the header comment block, and it drops the `clean_stale_cmp50hx()` stage; deploy behavior is otherwise byte-identical. The scripts fetched at deploy time are Brazzo's pristine upstream files — all Ubuntu patches are applied at deploy time by the installer, never stored in this repo.

## Locked service states

- `cmp100-tensor-unlock.service`: **enabled** at boot
- `cmp100-pcie-gen2.service`: **enabled** at boot
- `cmp100-hbm-877.service`: **disabled** (parked — NVML VF-offset write not persisting under R580)

## Locked driver state

NVIDIA proprietary kernel module, R580 branch build **580.178.04**, installed from
the pinned `.run` (`-M proprietary --disable-nouveau`).

## Validation status (final)

- Cold power-on boot: tensor-unlock "unlock and NVIDIA handoff PASS" (~5 s), pcie-gen2 Gen2 retrain PASS, login screen appeared with zero greeter failures — no manual intervention
- Warm reboot from the desktop: same chain PASS; pcie-gen2's KMS/DRM restore (`modprobe nvidia_modeset` + `nvidia_drm`) ran automatically in its cleanup before GDM started, so `/dev/dri` cards existed when the greeter came up — first warm-reboot success of that patch
- Multiple idempotent installer runs: full-flag re-runs exit 0, deployed scripts byte-stable across runs

## Addendum — V1.1 (Dec 1, 2026)

The V1 record above stays as the historical lock. Post-lock changes, all on the repo side unless noted:

- **`cmp100-hbm-877.service` is now ENABLED on the validated machine** (Dec 1, 2026, outside the V1 lock): the NVML offset **does persist** under 580.178.04 on this card pair — offset +138 → 877 MHz verified at boot by the unit's own readback and independently via `nvidia-smi` + `cmp100-nvml-clock telemetry`, both cards. The earlier "not persisting" observation is retained as a card-dependent failure mode (see README HBM-877 section), not a general R580 limitation.
- Installer (V1.1): `--hbm877` boot-enable flag (refuses without the `CMP100_HBM_UUIDS` allow-list), `--debug-holders` opt-in (fd-holder sampler no longer installed/enabled unconditionally), upstream tarball pinned to commit `627cdfa9` with sha256 gate, fail-closed drift guards on the monitoring rust source patches, driver `.run` download via `curl -fL --retry 3` (was `wget -q`).
- `--nvidia-url=` / `CMP100_NV_RUN_URL` remain implemented but **untested** — not documented as supported.

## Addendum — V1.2 (Dec 1, 2026)

Boot race #3 fix (observed failed boot 2026-12-01 22:39Z, tensor rc=1 `cannot unload nvidia_modeset after retries`): the vendor's per-module one-shot `/proc/modules` guard missed `nvidia_drm` loading ~1s after the tensor unit began its module cycle (kernel log: GPU 01 `[drm] Loading driver` at 16:39:29 local, unit retry window 16:39:28–16:39:50), so the dependent module was never removed and `rmmod nvidia_modeset` stayed EBUSY for the whole budget. fd-holder sampling clean (`(none)`) — module dependency, not a process. The installer's tensor patch stage now replaces the guarded outer block with a chain retry (per attempt: co-stop GPU clients, then remove uvm/drm/modeset in dependency order; break when `/sys/module/nvidia_modeset` is gone). pcie-gen2's multi-line loop intentionally unchanged.

- Post-patch tensor script hash updated: `f3ec34629d1359204594d55fad40974dda2a45ae8f1493ecefc4e0bf03fa52e0` (deployed on the validated machine).
- pcie-gen2 output hash unchanged: `daf74d077efeae3340d5835385816772868fd23303f30d8f1be6819fe6ea4913`.

- Verified locally: full patch chain on Brazzo's pristine scripts is idempotent and byte-reproduces both deployed scripts; both pass `bash -n`.
- V1.3 addendum (observed failed boot 2026-12-01 23:57Z, same `cannot unload nvidia_modeset after retries` signature **with the V1.2 chain retry in place**): the deeper race is the boot-time `modprobe -a` chain itself — core → modeset → nvidia_drm, whose init registers GPUs **serially** and a headless CMP keeps nvidia_drm in `in processing` state ~20 s (kernel log: GPU 01 initialized 17:57:18, GPU 03 `[drm] … Initialized` only at 17:57:38, nvidia_uvm loaded 17:57:39 — i.e. modules-load was still mid-chain when the tensor unit started and died at :38). `rmmod` is EBUSY for that entire window regardless of fd holders. Fix: the tensor script first **waits for quiescence** — loop up to 45×2 s until no `nvidia*`/`nouveau` line in `/proc/modules` is in a non-`Live` state — then runs the chain retry; on failure it now logs a one-line `/proc/modules` state dump before dying.
- Post-V1.3 tensor script hash: `943b2f347711be7ae8f8e4e8e0c603e7d91e5f5bba45a884ef5d8978d852bc91` (deployed on the validated machine; supersedes the `f3ec3462…` expectation above). pcie-gen2 still byte-unchanged (`daf74d07…`).
- V1.4 addendum (2026-12-04): Ubuntu unattended-upgrade moved the apt driver 580.178.04 -> 580.196.07, so the pinned-build no-op missed and `driver_stage()` ran for the first time: it removed the apt 580 packages (its own stage, apt history 17:28), then the pinned .run **refused** — `/var/log/nvidia-installer.log`: `nvidia-uvm appears already loaded … (Answer: Abort installation)` (silent mode defaults that sanity prompt to ABORT while a desktop session pins the modules). Machine left with **zero NVIDIA driver**: units failed "must start bound to nvidia", GDM black. Fix: driver_stage now fully unloads the stack (stops gdm + kills /dev/nvidia* holders when modules are pinned) before the .run — the 580-era nvidia-installer has NO force/skip-busy option, so the prompt must never fire. Recovery for the driver-less state: re-run the quick-install one-liner (converges cleanly when nothing is loaded).
- Boot verification: **confirmed on the validated machine** (fresh boot 2026-12-01 18:21Z): all four units `active`; tensor PASS with clean Nouveau handoff for both CMPs; pcie-gen2 PASS + cleanup; HBM-877 applied offset +138 and **verified at 877 MHz on both cards** (`nvidia-smi clocks.current.memory = 877 MHz` live readback); 4 nvidia modules, 3 `/dev/dri` cards, greeter healthy. Deployed tensor script hash re-checked `943b2f34…`.
