#!/usr/bin/env bash
# 在建置機上建 installer ISO,成後自動清舊映像殘留,免貯存膨脹。
# 用法(建置 LXC 之 root): bash build.sh
# 建後之 ISO 在 result/iso/;再拷至 pve1 寫棒。
set -euo pipefail
. /root/.nix-profile/etc/profile.d/nix.sh
cd "$(dirname "$0")"
nix --extra-experimental-features 'nix-command flakes' build \
  .#nixosConfigurations.installer.config.system.build.isoImage \
  --option sandbox false -L --print-out-paths
# 自動清舊映像殘留:刪未被引用之舊 ISO 與舊系統閉包
nix-collect-garbage
echo "--- new ISO ---"
ls -lh result/iso/
sha256sum result/iso/*.iso
