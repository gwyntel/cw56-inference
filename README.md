# cw56-inference

NixOS auto-install USB for a bare-metal inference box on a ChangWang CW56-58
mini PC: llama.cpp (Vulkan backend, Radeon Vega iGPU + CPU) serving models
over the tailnet, with two Embrava BlyncLights showing local status.

Pattern: cloned from `clockie-kiosk` (same auto-install ISO shape, same
Tailscale-join and BlyncLight udev/HID plumbing), but a headless inference
server instead of a Firefox kiosk, and a local status daemon instead of the
MQTT bridge.

Built and validated on pve1 (build LXC `pct 130` `nixbuild2` — disposable).

## What the box is

- **Hardware (assumed, confirm):** ChangWang CW56-58, AMD Ryzen 7 5825U
  (8C/16T, Zen 3 Cezanne, Radeon Vega 8 @ 2000MHz), 32GB DDR4-3200,
  2x M.2 NVMe. See "Assumptions" below.
- **System + KV cache:** NVMe #1 — GPT, 1G ESP + ext4 root. The llama.cpp
  KV/prompt cache lives at `/var/cache/llama-cpp`, on the root partition
  (NVMe #1).
- **Models:** NVMe #2 — single ext4 partition labeled `models`, mounted at
  `/var/lib/models`. If NVMe #2 already has a `models` filesystem, the
  installer KEEPS it (models survive a reinstall); otherwise it formats it.
  With only one NVMe present, `/var/lib/models` is a plain directory on root.
- **Inference:** `llama-server` (llama.cpp b9190, `GGML_VULKAN`, built from
  source — the binary cache has no Vulkan variant) via the NixOS
  `services.llama-cpp` module. Listens on :8080, reachable ONLY over the
  tailnet (firewall opens the port on `tailscale0` alone, never on the LAN
  ports). No model is baked in — drop a GGUF into `/var/lib/models` after
  install (e.g. `scp model.gguf inference@cw56-inference:/var/lib/models/`)
  and load it via the server API, or set `services.llama-cpp.model`.
- **Tailscale:** joins automatically at first boot — but ONLY if a reusable
  auth key is present at `tailscale/authkey` when the ISO is built. See
  `tailscale/README.md`. **No key is committed; the ISO in this repo as
  built does not contain one.** Without it the box boots un-joined and needs
  a manual `tailscale up`.
- **SSH:** `inference@cw56-inference` (agent key only; root login disabled).
- **Lights:** two BlyncLights on USB, driven by `blynclight-status`
  (local status, no MQTT). See "Lights" below.

## Disk layout (what the installer creates)

| Disk | Layout |
|---|---|
| NVMe #1 (system) | GPT: 1G ESP (`ESP`, vfat) + rest ext4 (`nixos`, root) |
| NVMe #2 (models) | GPT: single ext4 (`models`) → `/var/lib/models` |
| marker | `cw56-inference-installed` on the ESP |

Booting the stick on an already-installed machine powers it off (marker
check) instead of reinstalling — same as clockie. Force a reinstall with
kernel parameter `cw56.force=1` or by deleting the marker file. Unplug the
stick after install: if the firmware boots USB first, the machine will
reinstall instead of booting the system.

## Lights (proposed mapping — confirm with Gwyneth)

Light 0 = Tailscale / link status (`/dev/blynclight0`):
- solid green — Tailscale up AND 2+ physical links up
- solid blue — Tailscale up, only 1 link up
- solid red — Tailscale down / not joined
- amber blinking — Tailscale up but 0 links (shouldn't happen)

Light 1 = internet (`/dev/blynclight1`):
- solid green — internet reachable (TCP + DNS both work)
- solid red — internet down
- solid amber — TCP works but DNS fails (partial)

Light assignment follows hidraw enumeration order (`/dev/blynclight0`,
`/dev/blynclight1` via udev `SYMLINK+="blynclight%n"`); swap the two
physical lights to swap their roles. The daemon polls every 3s and only
writes on change. Status is read locally (`ip addr` for the tailnet IP,
`/sys/class/net/*/operstate` + `carrier` for link count, TCP connect to
1.1.1.1:443 / 8.8.8.8:443 plus a DNS lookup for internet).

## Build

```bash
# inside the build LXC (Nix single-user install, sandbox=false is deliberate:
# all artifacts are cache.nixos.org substitutes except the llama.cpp Vulkan
# build, which compiles from source; LXC user namespaces are flaky)
source /root/.nix-profile/etc/profile.d/nix.sh
nix flake check --no-build
nix build .#nixosConfigurations.installer.config.system.build.isoImage \
  --option sandbox false -L --print-out-paths
# result/iso/*.iso  (~2-3 GB)
```

Note: the first build compiles llama.cpp with Vulkan from source
(10-30 min on the 2-core builder). Subsequent builds reuse the store.

## Flash (DESTRUCTIVE — wipes the target stick; DO NOT run until Gwyneth
## confirms the target device)

```bash
dd if=cw56-inference.iso of=/dev/sdX bs=4M conv=fsync status=progress
S=$(stat -c %s cw56-inference.iso); head -c $S /dev/sdX | sha256sum; sha256sum cw56-inference.iso
```

## Install (target device)

Boot the stick (UEFI). The installer auto-detects NVMe disks (sorted by
name: first = system, second = models), partitions as above, installs
offline from the ISO-baked closure, writes the marker on the ESP, then
reboots. Install log is saved to `EFIBOOT/autoinstall.log` on the stick.

## Post-install

- SSH: `inference@cw56-inference` (agent key only; root login disabled).
- Tailscale: if no key was baked in, `tailscale up` with a fresh auth key.
- Models: `scp *.gguf inference@cw56-inference:/var/lib/models/` (the
  `inference` user owns `/var/lib/models` via the mount; use sudo if needed).
- Check the server: `curl http://cw56-inference:8080/health` over the tailnet.
- Lights: `systemctl status blynclight-status`; logs in the journal.

## Config knobs (top of `inference/configuration.nix`)

- `hostName` — default `cw56-inference` (confirm).
- `modelDir` — default `/var/lib/models`.
- `kvCtx` — llama-server context size, 8192 (drives KV-cache size).
  With 32GB RAM this is a sane default; lower it if the box has less RAM.
- `gpuLayers` — layers offloaded to the iGPU, 99 (all). Lower if a model
  doesn't fit in shared GPU memory.
- `llamaPort` — 8080.

## USB / NFS (future)

Nothing is implemented for NFS now, and nothing blocks it: `usb_storage`
and `uas` stay in the initrd, no USB ports are claimed by the system, and
the two BlyncLights use two of the five USB ports (the rest, including
Type-C, stay free). A USB disk for NFS can be added later with a mount +
`services.nfs.server` entry.

## Assumptions to confirm with Gwyneth

- Exact CPU (assumed 5825U / Vega 8), RAM (assumed 32GB), NVMe sizes.
- Hostname `cw56-inference`.
- Light color/pattern mapping above.
- Tailscale auth key: a NEW reusable key must be minted (see
  `tailscale/README.md`); clockie's key is deliberately NOT reused.
- Which NVMe slot is "system" vs "models" (installer picks by sorted
  device name; labels make the mounts stable regardless).

## Secrets

`tailscale/authkey` (tailnet join key; reusable, non-expiring) is
intentionally NOT committed. Never make this repo public while it holds a
live key. The SSH `authorized_keys` are public keys only.

## Comments policy

New comments are written in Classical Chinese (household convention).
Existing comments are never deleted or shortened.
