# cw56-inference

NixOS auto-install USB for a bare-metal inference box on a ChangWang CW56-58
mini PC: llama.cpp (Vulkan backend, Radeon Vega iGPU + CPU) serving Qwen4
35B + nomic embeddings over the tailnet, with one Embrava BlyncLight showing
Speedify bonding status.

Pattern: cloned from `clockie-kiosk` (same auto-install ISO shape, same
Tailscale-join and BlyncLight udev/HID plumbing), but a headless inference
server instead of a Firefox kiosk, a local Speedify status daemon instead of
the MQTT bridge, and a btrfs RAID 0 striped volume instead of two separate
disks.

Built and validated on pve1 (build LXC `pct 130` `nixbuild2` — disposable).

## What the box is

- **Hardware (confirmed):** ChangWang CW56-58, AMD Ryzen 7 5825U (8C/16T,
  Zen 3 Cezanne, Radeon Vega 8 @ 2000MHz), **64GB DDR4-3200**, 2x identical
  1TB M.2 NVMe (same brand, same purchase — no speed difference to detect).
- **Storage: RAID 0 stripe.** The two 1TB NVMe drives are striped into one
  ~2TB btrfs volume (data raid0, metadata raid1, label `nixos`).
  - ESP (1G, vfat) lives on drive 1, OUTSIDE the stripe (you can't boot
    from RAID 0 directly).
  - Subvolume `@` = root, subvolume `@models` = `/var/lib/models`.
  - Reinstall keeps `@models` (models survive a reinstall); only `@` is
    rebuilt. With a single NVMe present, the installer falls back to a
    single-device btrfs with the same subvolume layout.
  - **Tradeoff:** RAID 0 doubles the failure domain — either drive dying
    loses the whole 2TB. Everything on the box is reinstallable /
    re-downloadable (system from this ISO, models from Hugging Face), so
    it's an acceptable homelab tradeoff. Gwyneth proposed the stripe.
  - Stripe mechanism: **btrfs raid0**, not mdadm. Reasons: a single
    `mkfs.btrfs -d raid0 -m raid1` creates the stripe (no separate array
    create + initrd assemble step); the kernel's btrfs mount scans for all
    devices by label natively; subvolumes give root/models separation in
    one volume with the models subvolume preserved across reinstalls;
    NixOS has first-class btrfs support (initrd + fileSystems subvol).
- **Inference:** `llama-server` (llama.cpp b9190, `GGML_VULKAN`, built from
  source — the binary cache has no Vulkan variant) via the NixOS
  `services.llama-cpp` module. Listens on :8080, reachable ONLY over the
  tailnet (firewall opens the port on `tailscale0` alone, never on the LAN
  ports).
- **Models (both local, both Q4_K_M 4-bit):**
  - **PRIMARY — Qwen4-35B-A3B, Q4_K_M, 3 shards, 32,897,838,496 bytes
    (30.6 GiB).** Source: `ggml-org/Qwen4-35B-A3B-GGUF` (official
    ggml-org, the llama.cpp team's repo). Files:
    `Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf` (10,948,032 B),
    `-00002-of-00003.gguf` (27,989,660,224 B),
    `-00003-of-00003.gguf` (4,897,230,240 B). Served on :8080, context
    16384. NOTE: the verified total (32.9 GB) is larger than the ~21 GB
    theoretical estimate (4.85 bits/param × 35B), because the vocab
    embedding, attention, output and router tensors are stored at higher
    precision. The download is ~33 GB, not ~21 GB.
  - **EMBEDDINGS (HOT) — nomic-embed-text-v1.5, Q4_K_M, 84,106,624 bytes
    (84.1 MB).** Source: `nomic-ai/nomic-embed-text-v1.5-GGUF` (official
    nomic-ai). Single file `nomic-embed-text-v1.5.Q4_K_M.gguf`, 768d.
    Served by a SECOND llama-server instance with `--embedding` on :8081,
    loaded at boot and kept running (hot). Endpoints:
    `POST http://cw56-inference:8081/v1/embeddings` (also `/embedding`).
    NOT routed to Plexus — both models live on the box.
  - **Delivery: download on first boot** (NOT baked into the ISO). The
    `model-download` oneshot service fetches the 4 files into
    `/var/lib/models` (resume-capable, size-verified) after
    `network-online.target`, and both llama-server instances wait for it.
    First boot downloads ~33 GB; the box is SSH-reachable throughout, and
    the model servers come up once the download finishes. Subsequent boots
    skip the download instantly.
  - **Baking rule:** bake the GGUFs into the ISO ONLY if the installer
    flash drive is >= 50 GB. The current candidate stick (SanDisk 3.2Gen1
    /dev/sdb on pve1) is 28.7 GB — UNDER the threshold — so the default is
    download-on-first-boot. If a >= 50 GB stick is provided later, switch
    to baking (set `bakeModels = true` and wire the GGUFs into the ISO;
    not implemented yet — the download path is the current design).
  - Memory: Qwen 32.9 GB + KV cache at 16k context + nomic 84 MB fits in
    64 GB with headroom. The model's native 1M context is a model
    capability, not a box capability at full length (KV cache would exceed
    RAM); the default context is 16384.
- **Tailscale:** joins automatically at first boot — but ONLY if a reusable
  auth key is present at `tailscale/authkey` when the ISO is built. See
  `tailscale/README.md`. **No key is committed; the ISO in this repo as
  built does not contain one.** Without it the box boots un-joined and needs
  a manual `tailscale up`.
- **SSH:** `inference@cw56-inference` (agent key only; root login disabled).
- **Speedify:** the bonding VPN (proprietary .deb 17.3.0-12956, repackaged
  with autoPatchelf — see `pkgs/speedify.nix`) runs as a systemd service.
  Login is a post-install step: `speedify_cli activationcode` gives a URL
  for Gwyneth to open in a browser; then `speedify_cli startupconnect on`
  for auto-connect at boot. Login state persists in
  `/var/lib/speedify/.keys`. Speedify sets the default route when
  connected; Tailscale keeps its own 100.64/10 route, so SSH over Tailscale
  works whether Speedify is up or down.
- **Light:** ONE BlyncLight on USB (light #2), driven by `blynclight-status`
  (Bondi gateway Speedify status over SSH, no MQTT). Light #1 stays on
  clockie as the car charger status light — untouched. See "Light" below.

## Disk layout (what the installer creates)

| Disk | Layout |
|---|---|
| NVMe #1 (drive 1) | GPT: 1G ESP (`ESP`, vfat) + rest btrfs data partition |
| NVMe #2 (drive 2) | GPT: single btrfs data partition |
| btrfs volume (label `nixos`) | data raid0, metadata raid1, ~2TB; subvol `@` → `/`, subvol `@models` → `/var/lib/models` |
| marker | `cw56-inference-installed` on the ESP |

Booting the stick on an already-installed machine powers it off (marker
check) instead of reinstalling — same as clockie. Force a reinstall with
kernel parameter `cw56.force=1` or by deleting the marker file. Unplug the
stick after install: if the firmware boots USB first, the machine will
reinstall instead of booting the system.

## Light

Single light (found by USB VID/PID, e.g. `/dev/blynclight4`), mirroring the
Bondi gateway's Speedify bonding state. Mapping confirmed by Gwyneth
2026-12-10, trash-day idle colors added 2026-12-19:

- solid yellow — Tue/Wed only, Bondi CONNECTED, 1 link active, next
  trash pickup includes Recycling
- solid purple — Tue/Wed only, Bondi CONNECTED, 1 link active, next
  trash pickup does not include Recycling (garbage/yard-debris week)
- solid green — Bondi CONNECTED, 1 link active, any other day, or trash
  data stale/unavailable (fail-safe). Trash colors show Tuesday and
  Wednesday only (America/Los_Angeles; pickup is Thursday)
- solid blue — Bondi CONNECTED, 2+ links active
- solid amber — Bondi CONNECTED but link count unreadable, or account
  OVERLIMIT
- amber blinking — Bondi CONNECTING / AUTO_CONNECTING / LOGGING_IN
- solid red — Bondi not connected (LOGGED_OUT / DISCONNECTING / UNKNOWN),
  Bondi unreachable over SSH, or CONNECTED with 0 links
- off — light unplugged, or HID write failed

Bondi status is read over SSH (`speedify_cli state`, `speedify_cli stats 1`
counting real uplinks). Trash data comes from the public ReCollect
calendar API for El Dorado Disposal (area WC-4030, service 253 — the same
source HA's `recollect_waste` integration uses; no HA token is stored on
this box). It refreshes at most every 6 hours (plus once when the cached
pickup day passes), retries failures after 30 minutes, caches in
`/var/lib/blynclight/trash_cache.json`, and falls back to green when the
data is stale or unavailable. Thursdays: weekly Garbage, alternating
Recycling / Yarddebris. The daemon polls Bondi every 3s and only writes
the light on change (blink period 1s). Read-only check without touching
the light: `python3 /etc/blynclight/blynclight_status.py --check` (as
root, with the service's environment).

## Build

```bash
# inside the build LXC (Nix single-user install, sandbox=false is deliberate:
# all artifacts are cache.nixos.org substitutes except the llama.cpp Vulkan
# build, which compiles from source; LXC user namespaces are flaky)
source /root/.nix-profile/etc/profile.d/nix.sh
nix flake check --no-build
nix build .#nixosConfigurations.installer.config.system.build.isoImage \
  --option sandbox false -L --print-out-paths
# result/iso/*.iso  (~2-3 GB; models are NOT baked in — see "Baking rule")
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

Boot the stick (UEFI). The installer auto-detects the two NVMe drives
(sorted by name), verifies they report the same model (warns, doesn't block,
if they differ), partitions as above, creates the btrfs raid0 volume,
installs offline from the ISO-baked closure, writes the marker on the ESP,
then reboots. Install log is saved to `EFIBOOT/autoinstall.log` on the stick.

## Post-install

- SSH: `inference@cw56-inference` (agent key only; root login disabled).
- Tailscale: if no key was baked in, `tailscale up` with a fresh auth key.
- First boot downloads the models (~33 GB) into `/var/lib/models` — watch
  `systemctl status model-download`; the llama servers start after it.
- Check the servers over the tailnet:
  `curl http://cw56-inference:8080/health` (Qwen),
  `curl http://cw56-inference:8081/health` (nomic embeddings).
- Speedify login: `speedify_cli activationcode` (open the URL in a browser),
  then `speedify_cli startupconnect on`.
- Light: `systemctl status blynclight-status`; logs in the journal.

## Config knobs (top of `inference/configuration.nix`)

- `hostName` — default `cw56-inference` (confirm).
- `modelDir` — default `/var/lib/models` (btrfs `@models` subvolume).
- `kvCtx` — Qwen context size, 16384 (drives KV-cache size). With 64GB RAM
  this is a sane default; the 1M native context is not usable at full length.
- `gpuLayers` — layers offloaded to the iGPU, 99 (all). Lower if a model
  doesn't fit in shared GPU memory.
- `llamaPort` — 8080 (Qwen chat). `embedPort` — 8081 (nomic embeddings).
- `bakeModels` — false (download on first boot). Only set true with a
  >= 50 GB flash drive (baking path not yet implemented).

## Time Machine (Requiem → this box)

`inference/timemachine.nix` makes the box a Time Machine-over-SMB
destination (Samba `vfs_fruit` + Avahi `_adisk._tcp`) for Requiem. It does
not impersonate a Time Capsule: AFP is removed in macOS 27, and a model
string would only change the Finder icon. Backups live in the
`@timemachine` subvolume mounted at `/srv/timemachine`, preserved across
reinstalls like `@models`. **RAID 0 caveat:** either NVMe dying loses the
backup with everything else — this is a convenience/history backup, not a
sole copy.

Knobs at the top of `inference/timemachine.nix`: share name
(`TimeMachine`), reported cap (`tmMaxSize`, default `1000G` — reporting
only, it reserves nothing, so keep an eye on volume usage; Requiem
used 654Gi of 926Gi on 2026-12-17, so this is ~1.5× used), and the allowed LAN
(`192.168.86.0/24`, the att384 Nest WiFi; on the tailnet only Requiem's
own IP `100.75.192.109` is allowed, not the whole CGNAT range — update
`requiemTailnet` if it ever changes). Samba < 4.22.6 refuses to build
(bug 15926 breaks Time Machine).

**Quota is reporting-only:** `tmMaxSize` reserves and enforces nothing, so
the sparsebundle can in principle grow past it and starve `@models`/root
on the shared RAID 0 volume. Watch volume usage (`btrfs filesystem usage
/`); btrfs qgroup limits were deliberately not enabled (quota accounting
costs performance, and a hard qgroup cap fails backups mid-run instead of
letting Time Machine thin its own history).

**After a reinstall:** `@timemachine` and the backups survive, and
`tmbackup`'s uid/gid are pinned (971) so ownership still matches — but
Samba's `passdb.tdb` lives in `@` and is lost, so re-run
`sudo smbpasswd -a tmbackup` before the next backup.

One-time prep on the already-installed box (fresh installs get
`@timemachine` from the installer):

```bash
# create the subvolume if missing
sudo mkdir -p /run/btrfs-top
sudo mount -t btrfs -o subvolid=5 /dev/disk/by-label/nixos /run/btrfs-top
[ -d /run/btrfs-top/@timemachine ] || sudo btrfs subvolume create /run/btrfs-top/@timemachine
sudo umount /run/btrfs-top
# rebuild/switch as usual, then set the SMB password (unique, not a login password;
# it lives in passdb.tdb, survives rebuilds but NOT reinstalls, and is a delete-my-backups credential)
sudo smbpasswd -a tmbackup
systemctl status samba-smbd avahi-daemon
sudo testparm -s
```

On Requiem, while on att384: System Settings → General → Time Machine →
Add Backup Disk → `TimeMachine`, tick **Encrypt backup** (the CLI
`tmutil setdestination` path creates an *unencrypted* destination), and
authenticate as `tmbackup`. Bonjour discovery is LAN-only; check
`tmutil destinationinfo` afterwards — if the recorded host is the
`.local` name, backups only run at home. To also back up away, the
destination must be recorded under the MagicDNS name
(`cw56-inference-1.nebulosa-bass.ts.net`, confirm with `tailscale
status`); never add the same share twice under two hostnames. First
backup wired/at home on AC power; verify with a second incremental
backup, Verify Backups (Option-click the Time Machine menu icon), and a
real file restore before trusting it.

## USB / NFS (future)

Nothing is implemented for NFS now, and nothing blocks it: `usb_storage`
and `uas` stay in the initrd, no USB ports are claimed by the system, and
the single BlyncLight uses one of the five USB ports (the rest, including
Type-C, stay free). A USB disk for NFS can be added later with a mount +
`services.nfs.server` entry.

## Assumptions to confirm with Gwyneth

- Hostname `cw56-inference`.
- Light color/pattern mapping above.
- Tailscale auth key: a NEW reusable key must be minted (see
  `tailscale/README.md`); clockie's key is deliberately NOT reused.
- Speedify login: needs her Speedify account (activation-code flow after
  first boot); no credential is baked in.
- Model sizes: Qwen Q4_K_M verified at 32.9 GB total (not ~21 GB — see
  "Models" above); nomic Q4_K_M verified at 84.1 MB (not ~70 MB).
- The >= 50 GB baking rule: current stick is 28.7 GB, so download-on-first-
  boot is the plan unless she provides a bigger stick.

## Secrets

`tailscale/authkey` (tailnet join key; reusable, non-expiring) is
intentionally NOT committed. Never make this repo public while it holds a
live key. The SSH `authorized_keys` are public keys only. No Speedify or
Plexus credential is baked in (Speedify login happens after install; the
box does not call Plexus — both models are local).

## Comments policy

New comments are written in Classical Chinese (household convention).
Existing comments are never deleted or shortened.
