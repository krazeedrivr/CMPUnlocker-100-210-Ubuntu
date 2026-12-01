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
