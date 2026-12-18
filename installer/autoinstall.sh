#!/usr/bin/env bash
# 自動裝機:雙 NVMe 條帶化(RAID 0),納推理系統,記號,重啟。
# 佈局:雙盤同型(1T 各一),故不測速,直接條帶化。
#   盤一:ESP 一G(條帶之外,可引導)+ 餘為數據分區。
#   盤二:全為數據分區。
#   兩數據分區合為一 btrfs,數據 raid0、元數據 raid1,標 nixos,約 2T。
#   子卷 @ 為根,@models 為模型(/var/lib/models),@timemachine 為備份(/srv/timemachine)。
#   單盤時亦同佈局(單設備 btrfs),無條帶。
# 重裝時若已有 nixos 之 btrfs 且含 @models/@timemachine,則留之(護模型與備份),僅重建 @。
# 條帶化之代價:任一盤壞則全卷失;然系統可由 ISO 重裝,模型可重下,故為可受之家用取捨。
# 安全性:此棒以 USB 啟則抹所啟機器之內置盤;復啟亦重裝,故勿留棒於機。@models 留之,僅重建 @。
# 復裝:徑啟此棒即重裝,無須鍵盤亦無須參數。
set -euo pipefail

MARKER="cw56-inference-installed"  # 記號檔名,置於 ESP 根
MNT="$(mktemp -d)"
LOG="/tmp/autoinstall.log"
T1=/dev/tty1
log() { echo "[autoinstall] $*" | tee -a "$LOG"; }
# 顯於屏,俾實機無串口亦能自診
say() { { echo; echo "============== CW56-INFERENCE =============="; echo "$*"; echo "=============================================="; echo; } >"$T1" 2>/dev/null || true; }
# 誌存於棒之 EFIBOOT 小分區(3M vfat),裝後可於他機讀之
save_log() {
  mkdir -p /run/sticklog
  if mount -t vfat -o rw /dev/disk/by-label/EFIBOOT /run/sticklog 2>/dev/null; then
    cp -f "$LOG" /run/sticklog/autoinstall.log 2>/dev/null || true
    sync; umount /run/sticklog 2>/dev/null || true
  fi
}
die() { log "FATAL: $*"; save_log; say "INSTALL FAILED: $* — log: EFIBOOT/autoinstall.log on the stick"; sleep 86400; exit 1; }
# 凡敗必有誌:set -e 之下,任何一步之敗皆顯其行與其命
trap 'die "step failed at line $LINENO: $BASH_COMMAND"' ERR
# 刪子卷及其子子卷(由深及淺),並將其誤寫入誌。徑刪每敗之故有二:子卷含子子卷,或子卷為預設子卷(預設者不可刪)。故先清子子卷,再復預設為頂層(5),方刪之。敗則返 1。
delete_subvol_tree() {
  local top="$1" sub="$2" child
  while IFS= read -r child; do
    [ -n "$child" ] || continue
    log "deleting child subvolume $child"
    btrfs subvolume delete "$top/$child" 2>&1 | tee -a "$LOG" || return 1
  done < <(btrfs subvolume list -o "$top/$sub" 2>/dev/null | awk '{print $NF}' | sort -r)
  btrfs subvolume set-default 5 "$top" 2>&1 | tee -a "$LOG" || true
  btrfs subvolume delete "$top/$sub" 2>&1 | tee -a "$LOG" || return 1
  return 0
}

# --- 0. 工具預檢:缺則早敗,免半途 ---
for t in lsblk blkid partx blockdev awk sgdisk mkfs.vfat mkfs.btrfs btrfs mount umount nixos-install efibootmgr wipefs; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done
modprobe btrfs 2>/dev/null || true

# --- 0b. 固件之態:誌之;若為舊 BIOS,則所裝 systemd-boot 不能啟,當明告 ---
if [ -d /sys/firmware/efi ]; then FW=UEFI; else FW=LEGACY; fi
log "firmware boot mode: $FW"
[ "$FW" = LEGACY ] && say "CW56-INFERENCE: firmware is LEGACY BIOS — the installed system needs UEFI; continuing, see log" || true

# --- 1. 擇盤:非 USB 傳輸之整盤 ---
find_disks() {
  lsblk -dnpo NAME,TRAN,RM,TYPE -P | awk '
    {
      n=""; t=""; rm=""; ty="";
      for (i=1;i<=NF;i++) {
        k=$i; sub(/=.*/,"",k); v=$i; sub(/^[^=]*=/,"",v); gsub(/"/,"",v);
        if (k=="NAME") n=v; else if (k=="TRAN") t=v;
        else if (k=="RM") rm=v; else if (k=="TYPE") ty=v;
      }
      if (ty=="disk" && t!="usb") {
        if (n ~ /\/(nbd|loop|zram|zd)/) next;
        if (n ~ /mmcblk[0-9]+(boot[01]|rpmb)$/) next;   # eMMC 之 boot/rpmb 非盤,勿取
        print n;
      }
    }'
}
DISKS=()
for attempt in $(seq 1 30); do
  log "lsblk: $(lsblk -drnpo NAME,TRAN,RM,TYPE | tr '\n' '|')"
  mapfile -t DISKS < <(find_disks)
  [ "${#DISKS[@]}" -gt 0 ] && break
  log "no candidate disk yet (attempt $attempt/30) — waiting 3s"
  say "CW56-INFERENCE: searching for internal disk (attempt $attempt/30)…"
  sleep 3
done
[ "${#DISKS[@]}" -gt 0 ] || die "no internal disk found after 90s (want NVMe/SATA, non-USB)"
log "candidate disks: ${DISKS[*]}"

# NVMe 依名排序;雙盤同型,故不測速,直接條帶化。誌型號以核(異型則警而不止)。
NVME=()
for d in "${DISKS[@]}"; do case "$d" in *nvme*) NVME+=("$d");; esac; done
IFS=$'\n' NVME=($(sort <<<"${NVME[*]}")); unset IFS
[ "${#NVME[@]}" -ge 1 ] || die "no NVMe disk found (want two identical 1TB NVMe)"
MODELS=()
for d in "${NVME[@]}"; do
  m="$(lsblk -dno MODEL "$d" 2>/dev/null | tr -s ' ')"
  MODELS+=("$m")
  log "nvme $d model: $m serial: $(lsblk -dno SERIAL "$d" 2>/dev/null)"
done
if [ "${#NVME[@]}" -ge 2 ]; then
  if [ "${MODELS[0]}" != "${MODELS[1]}" ]; then
    log "WARNING: NVMe models differ (${MODELS[0]} vs ${MODELS[1]}) — striping anyway; stripe width is limited by the smaller drive"
    say "CW56-INFERENCE: NVMe models differ — striping anyway, see log"
  else
    log "NVMe models match: ${MODELS[0]} — striping both"
  fi
  ESP_DISK="${NVME[0]}"
  DATA_DISKS=("${NVME[0]}" "${NVME[1]}")
else
  log "only one NVMe present — single-device btrfs, no stripe"
  ESP_DISK="${NVME[0]}"
  DATA_DISKS=("${NVME[0]}")
fi
log "ESP disk: $ESP_DISK; data disks: ${DATA_DISKS[*]}"
say "CW56-INFERENCE: striping ${#DATA_DISKS[@]} NVMe disk(s) — installing…"

# --- 2. 已裝則重裝:凡 ESP 盤 vfat 分區查記號,見則重裝 ---
# 此棒以 USB 啟則恆重裝;主人已拔鍵盤,故不待人工確認。@models 留之,僅重建 @。
found=""
for part in $(lsblk -rnpo NAME "$ESP_DISK" | tail -n +2); do
  [ "$(blkid -s TYPE -o value "$part" 2>/dev/null || true)" = "vfat" ] || continue
  if mount -o ro -t vfat "$part" "$MNT" 2>/dev/null; then
    [ -f "$MNT/$MARKER" ] && found=1
    umount "$MNT" 2>/dev/null || true
    [ -n "$found" ] && break
  fi
done
if [ -n "$found" ]; then
  log "already installed on $ESP_DISK — reinstalling automatically (@models preserved)"
else
  log "no marker on $ESP_DISK — proceeding with install"
fi

# --- 3. 分區:盤一 ESP 一G + 數據;盤二全數據(若有) ---
P=""; case "$ESP_DISK" in *nvme*|*mmcblk*) P="p";; esac
log "partitioning $ESP_DISK (zap + GPT: ESP 1G, data rest)"
sgdisk --zap-all "$ESP_DISK"
sgdisk -n1:1M:+1G -t1:ef00 -c1:ESP "$ESP_DISK"
sgdisk -n2:0:0  -t2:8300 -c2:data "$ESP_DISK"
partx -u "$ESP_DISK" || true
ESP_PART="${ESP_DISK}${P}1"
DATA_PARTS=("${ESP_DISK}${P}2")
if [ "${#DATA_DISKS[@]}" -ge 2 ]; then
  D2="${DATA_DISKS[1]}"
  log "partitioning $D2 (zap + GPT: data all)"
  sgdisk --zap-all "$D2"
  sgdisk -n1:0:0 -t1:8300 -c1:data "$D2"
  partx -u "$D2" || true
  DATA_PARTS+=("${D2}${P}1")
fi
udevadm settle || true
sleep 2
mkfs.vfat -F32 -n ESP "$ESP_PART"
sync
blockdev --flushbufs "$ESP_PART" || true   # 除頁快取之陳,免誤探
log "data partitions: ${DATA_PARTS[*]}"

# --- 3b. 條帶卷:已有 nixos 之 btrfs 且含 @models,則留之,僅重建 @;否則新建 ---
# (分區已重劃,故舊 btrfs 之分區若在,必為新分區表所指之同一位置;blkid 以標籤認之)
KEEP_MODELS=0
KEEP_TM=0
REUSE_OK=0
if [ "$(blkid -s TYPE -o value "${DATA_PARTS[0]}" 2>/dev/null || true)" = "btrfs" ] \
   && [ "$(blkid -s LABEL -o value "${DATA_PARTS[0]}" 2>/dev/null || true)" = "nixos" ]; then
  log "existing btrfs 'nixos' found on ${DATA_PARTS[0]} — reusing volume"
  mkdir -p /run/btrfs-top
  mount -t btrfs -o subvolid=5 "${DATA_PARTS[0]}" /run/btrfs-top
  if [ -d /run/btrfs-top/@models ]; then
    log "keeping existing @models subvolume (models survive reinstall)"
    KEEP_MODELS=1
  fi
  if [ -d /run/btrfs-top/@timemachine ]; then
    log "keeping existing @timemachine subvolume (Time Machine backups survive reinstall)"
    KEEP_TM=1
  fi
  if [ -d /run/btrfs-top/@ ]; then
    log "deleting old @ (root) subvolume"
    if delete_subvol_tree /run/btrfs-top @; then
      REUSE_OK=1
    elif { [ "$KEEP_MODELS" = 1 ] && [ -n "$(ls -A /run/btrfs-top/@models 2>/dev/null)" ]; } \
      || { [ "$KEEP_TM" = 1 ] && [ -n "$(ls -A /run/btrfs-top/@timemachine 2>/dev/null)" ]; }; then
      # @ 刪不得,且 @models 有模型或 @timemachine 有備份:勿抹卷,明敗以護之(備份尤不可失)
      die "cannot delete old @ subvolume and @models/@timemachine is non-empty — refusing to wipe (see log)"
    else
      # @ 刪不得,然 @models 與 @timemachine 皆空:棄舊卷重建之,無所失
      log "@ cannot be deleted and @models/@timemachine are empty — wiping volume and recreating"
      umount /run/btrfs-top
      rmdir /run/btrfs-top 2>/dev/null || true
      KEEP_MODELS=0
      KEEP_TM=0
      REUSE_OK=0
    fi
  else
    REUSE_OK=1
  fi
  if [ "$REUSE_OK" = 1 ]; then
    [ "$KEEP_MODELS" = 0 ] && btrfs subvolume create /run/btrfs-top/@models
    [ "$KEEP_TM" = 0 ] && btrfs subvolume create /run/btrfs-top/@timemachine
    btrfs subvolume create /run/btrfs-top/@
    sync
    umount /run/btrfs-top
    rmdir /run/btrfs-top 2>/dev/null || true
  fi
fi
if [ "$REUSE_OK" = 0 ]; then
  # 旧分区或有残留文件系统签名(zap 只清分区表,不清数据区签名);先清签名,免 mkfs.btrfs 拒写
  log "wiping old filesystem signatures from ${DATA_PARTS[*]}"
  wipefs -a "${DATA_PARTS[@]}"
  if [ "${#DATA_PARTS[@]}" -ge 2 ]; then
    log "creating btrfs raid0 (data) / raid1 (metadata), label nixos, on ${DATA_PARTS[*]}"
    mkfs.btrfs -f -d raid0 -m raid1 -L nixos "${DATA_PARTS[@]}"
  else
    log "creating single-device btrfs, label nixos, on ${DATA_PARTS[0]}"
    mkfs.btrfs -f -L nixos "${DATA_PARTS[0]}"
  fi
  sync
  blockdev --flushbufs "${DATA_PARTS[@]}" || true
  mkdir -p /run/btrfs-top
  mount -t btrfs -o subvolid=5 "${DATA_PARTS[0]}" /run/btrfs-top
  btrfs subvolume create /run/btrfs-top/@
  btrfs subvolume create /run/btrfs-top/@models
  btrfs subvolume create /run/btrfs-top/@timemachine
  sync
  umount /run/btrfs-top
  rmdir /run/btrfs-top 2>/dev/null || true
fi
log "btrfs volume ready (label nixos; @models kept: $KEEP_MODELS; @timemachine kept: $KEEP_TM)"

# --- 4. 裝系統:閉環預製,不需網絡(nixos-install 恒裝於 /mnt) ---
mount -t btrfs -o subvol=@ /dev/disk/by-label/nixos /mnt
mkdir -p /mnt/boot
mount -t vfat "$ESP_PART" /mnt/boot
mkdir -p /mnt/var/lib/models
mount -t btrfs -o subvol=@models /dev/disk/by-label/nixos /mnt/var/lib/models
log "root (@) mounted at /mnt; models (@models) at /mnt/var/lib/models"
say "CW56-INFERENCE: copying system (about 1 minute)…"
nixos-install --system "$INFERENCE_SYSTEM" --no-root-passwd --no-channel-copy

# --- 5. 記號 + 引導序 + 重啟 ---
touch "/mnt/boot/$MARKER"
sync
entry="$(efibootmgr 2>/dev/null | awk '/Linux Boot Manager/ {sub(/^Boot/,"",$1); sub(/\*$/,"",$1); print $1; exit}' || true)"
if [ -n "${entry:-}" ]; then
  others="$(efibootmgr | awk -F': *' '/^BootOrder/ {print $2}' | tr -d ' ' | tr ',' '\n' | grep -vx "$entry" | paste -sd, -)"
  if [ -n "$others" ]; then
    efibootmgr -o "${entry},${others}" >/dev/null 2>&1 || log "efibootmgr reorder failed (non-fatal)"
  fi
fi
sync
umount /mnt/var/lib/models 2>/dev/null || true
umount /mnt/boot /mnt
rmdir "$MNT" 2>/dev/null || true
log "install complete — rebooting into inference box"
save_log
say "INSTALL COMPLETE — rebooting. Unplug the stick now."
systemctl reboot
