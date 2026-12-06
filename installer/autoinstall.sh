#!/usr/bin/env bash
# 自動裝機:擇 NVMe 雙盤,淨之,分之,納推理系統,記號,重啟。
# 系統盤(NVMe 首盤):GPT,ESP 一G,餘 ext4 根。
# 模型盤(NVMe 次盤):GPT,單一 ext4,標 models;已有 models 標者不抹(護模型)。
# 僅一 NVMe 時,模型置於根分區之 /var/lib/models(目錄)。
# 安全性:此棒以 USB 啟則抹所啟機器之內置盤;裝成之後,復啟則見記號而止,免復抹之環。
# 復裝之法:核心參數加 cw56.force=1,或先去 ESP 之記號檔。
set -euo pipefail

MARKER="cw56-inference-installed"  # 記號檔名,置於系統盤 ESP 根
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

# --- 0. 工具預檢:缺則早敗,免半途 ---
for t in lsblk blkid partx blockdev awk sgdisk mkfs.vfat mkfs.ext4 mount umount nixos-install efibootmgr; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done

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

# NVMe 依名排序;首盤為系統,次盤為模型;無 NVMe 則取首盤為系統
NVME=()
for d in "${DISKS[@]}"; do case "$d" in *nvme*) NVME+=("$d");; esac; done
IFS=$'\n' NVME=($(sort <<<"${NVME[*]}")); unset IFS
if [ "${#NVME[@]}" -ge 1 ]; then
  SYS="${NVME[0]}"
  if [ "${#NVME[@]}" -ge 2 ]; then MODEL_DISK="${NVME[1]}"; else MODEL_DISK=""; fi
else
  SYS="${DISKS[0]}"
  MODEL_DISK=""
fi
log "system disk: $SYS"
log "models disk: ${MODEL_DISK:-none (models will live on the root partition)}"
say "CW56-INFERENCE: system disk $SYS — installing…"

# --- 2. 已裝則止:凡系統盤 vfat 分區查記號(cw56.force 可越) ---
if ! grep -q 'cw56.force' /proc/cmdline; then
  found=""
  for part in $(lsblk -rnpo NAME "$SYS" | tail -n +2); do
    [ "$(blkid -s TYPE -o value "$part" 2>/dev/null || true)" = "vfat" ] || continue
    if mount -o ro -t vfat "$part" "$MNT" 2>/dev/null; then
      [ -f "$MNT/$MARKER" ] && found=1
      umount "$MNT" 2>/dev/null || true
      [ -n "$found" ] && break
    fi
  done
  if [ -n "$found" ]; then
    log "already installed on $SYS — powering off. Unplug this USB stick, then power on."
    save_log
    say "ALREADY INSTALLED on $SYS — powering off. Unplug the stick, then power on."
    systemctl poweroff
    sleep 600; exit 0
  fi
  log "no marker on $SYS — proceeding with install"
else
  log "cw56.force on cmdline — marker check skipped"
fi

# --- 3. 分區系統盤:GPT;ESP 一G;餘 ext4 ---
P=""; case "$SYS" in *nvme*|*mmcblk*) P="p";; esac
log "partitioning system disk (zap + GPT: ESP 1G, root ext4)"
sgdisk --zap-all "$SYS"
sgdisk -n1:1M:+1G -t1:ef00 -c1:ESP "$SYS"
sgdisk -n2:0:0  -t2:8300 -c2:nixos "$SYS"
partx -u "$SYS" || true
udevadm settle || true
sleep 2
P1="${SYS}${P}1"; P2="${SYS}${P}2"
mkfs.vfat -F32 -n ESP "$P1"
mkfs.ext4 -F -L nixos "$P2"
sync
blockdev --flushbufs "$P1" "$P2" || true   # 除頁快取之陳,免誤探

# --- 3b. 模型盤:已有 models 標者不抹;否則 GPT 單一 ext4 ---
MODEL_PART=""
if [ -n "$MODEL_DISK" ]; then
  MP=""; case "$MODEL_DISK" in *nvme*|*mmcblk*) MP="p";; esac
  existing=""
  for part in $(lsblk -rnpo NAME "$MODEL_DISK" | tail -n +2); do
    if [ "$(blkid -s LABEL -o value "$part" 2>/dev/null || true)" = "models" ]; then
      existing="$part"; break
    fi
  done
  if [ -n "$existing" ]; then
    log "models disk $MODEL_DISK already has a 'models' filesystem ($existing) — keeping it"
    MODEL_PART="$existing"
  else
    log "partitioning models disk $MODEL_DISK (zap + GPT: single ext4, label models)"
    sgdisk --zap-all "$MODEL_DISK"
    sgdisk -n1:0:0 -t1:8300 -c1:models "$MODEL_DISK"
    partx -u "$MODEL_DISK" || true
    udevadm settle || true
    sleep 2
    MODEL_PART="${MODEL_DISK}${MP}1"
    mkfs.ext4 -F -L models "$MODEL_PART"
    sync
    blockdev --flushbufs "$MODEL_PART" || true
  fi
fi

# --- 4. 裝系統:閉環預製,不需網絡(nixos-install 恒裝於 /mnt) ---
mount -t ext4 "$P2" /mnt
mkdir -p /mnt/boot
mount -t vfat "$P1" /mnt/boot
if [ -n "$MODEL_PART" ]; then
  mkdir -p /mnt/var/lib/models
  mount -t ext4 "$MODEL_PART" /mnt/var/lib/models
  log "models mounted at /mnt/var/lib/models ($MODEL_PART)"
else
  mkdir -p /mnt/var/lib/models
  log "no separate models disk — /var/lib/models will be a directory on root"
fi
say "CW56-INFERENCE: copying system to $SYS (about 1 minute)…"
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
if [ -n "$MODEL_PART" ]; then umount /mnt/var/lib/models 2>/dev/null || true; fi
umount /mnt/boot /mnt
rmdir "$MNT" 2>/dev/null || true
log "install complete — rebooting into inference box"
save_log
say "INSTALL COMPLETE — rebooting. Unplug the stick now."
systemctl reboot
