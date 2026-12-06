# 安裝介質:最小安裝 ISO + 自動裝機(離線,推理閉環內藏)。
{ config, pkgs, lib, inference, ... }:

{
  # 僅允 Speedify 此一專有包(推理閉環含之)
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "speedify" ];

  # 推理閉環烘入 ISO 商店,離線可裝
  system.extraDependencies = [ inference.config.system.build.toplevel ];

  # 序列埠觀察(VM 測試用;實機無礙)
  boot.kernelParams = [ "console=tty0" "console=ttyS0,115200n8" ];

  # 儲存驅動須在 initrd 內可用,否則實機 NVMe 不見而誤報無盤
  boot.initrd.availableKernelModules = [
    "nvme" "sd_mod" "ahci" "usb_storage" "uas" "xhci_pci" "igc"
  ];
  # btrfs 須於安裝介質可用(條帶卷之建立與掛載)
  boot.initrd.supportedFilesystems = [ "btrfs" ];

  # 壓縮等級降之:預設 zstd -19 於 4G 之建機上觸 OOM 而見 mksquashfs 被殺;
  # zstd -6 記憶體足而 ISO 僅略大,建機 4G 可成。
  isoImage.squashfsCompression = "zstd -Xcompression-level 6";

  environment.systemPackages = with pkgs; [
    gptfdisk      # sgdisk
    dosfstools    # mkfs.vfat
    btrfs-progs   # mkfs.btrfs, btrfs 子卷
    efibootmgr
    util-linux    # lsblk, blkid, partx, mount, umount
    gawk          # awk
    nixos-install-tools
  ];

  systemd.services.autoinstall = {
    description = "CW56-58 inference box auto-install to NVMe storage";
    wantedBy = [ "multi-user.target" ];
    after = [ "multi-user.target" ];
    environment.INFERENCE_SYSTEM = toString inference.config.system.build.toplevel;
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      Environment = [ "PATH=/run/current-system/sw/bin" ];
      ExecStart = "${pkgs.bash}/bin/bash ${./autoinstall.sh}";
    };
  };
}
