# CW56-58 推理盒:裸機 Vulkan 加速 CPU 推理(llama.cpp + Vega iGPU)。
{ config, pkgs, lib, ... }:

let
  # 可調之參(主人在此易之即可,無須深讀全檔)
  hostName = "cw56-inference";   # 主機名(待主人確認)
  modelDir = "/var/lib/models";  # 模型所在(NVMe 第二盤)
  kvCtx = 8192;                  # 上下文長度,定 KV 快取之大小(RAM 32G 之預設)
  gpuLayers = 99;                # 卸載至 iGPU 之層數(99 = 盡可能全卸)
  llamaPort = 8080;              # 推理服務之埠(僅 tailnet 可達)
  llamaHost = "0.0.0.0";         # 監聽全部介面,防火牆僅放行 tailscale0
in
{
  ############ 基礎 ############
  networking.hostName = hostName;
  networking.networkmanager.enable = true;  # 四口 i226 皆 DHCP,路由度量自排
  time.timeZone = "America/Los_Angeles";
  i18n.defaultLocale = "en_US.UTF-8";

  # UEFI 引導
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # 序列埠並留觀察(實機無礙)
  boot.kernelParams = [ "console=tty0" "console=ttyS0,115200n8" ];

  # 檔案系統:以標籤定位(安裝器已標 nixos / ESP / models)
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/ESP";
    fsType = "vfat";
    options = [ "fmask=0077" "dmask=0077" ];
  };
  # 模型盤(NVMe 第二盤);nofail 使單盤之機亦能啟動(模型目錄空置而已)
  fileSystems."${modelDir}" = {
    device = "/dev/disk/by-label/models";
    fsType = "ext4";
    options = [ "nofail" ];
  };

  # 實機所需固件(Vega iGPU、i226 皆需)
  hardware.enableRedistributableFirmware = true;
  # 顯卡:Mesa RADV(Vulkan 驅動,供 llama.cpp 之 Vulkan 後端)
  hardware.graphics.enable = true;

  # 內盤所須之 initrd 驅動:NVMe、SATA、USB、i226(igc)
  boot.initrd.availableKernelModules = [
    "nvme" "sd_mod" "ahci" "usb_storage" "uas" "xhci_pci" "igc"
  ];

  # 用戶:僅鑰匙 SSH;root 不許登入
  users.groups.inference = { };
  users.users.inference = {
    isNormalUser = true;
    group = "inference";
    extraGroups = [ "video" "render" "networkmanager" "wheel" ];
    openssh.authorizedKeys.keyFiles = [ ../ssh/authorized_keys ];
  };

  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
    settings.PermitRootLogin = "no";
  };

  # tailnet 自動入網:鑰匙須主人另鑄,置於 tailscale/authkey 再重建 ISO
  # (無鑰匙時此機關機仍啟,唯未入網,須手動 tailscale up)
  services.tailscale.enable = true;
  services.tailscale.authKeyFile =
    lib.mkIf (builtins.pathExists ../tailscale/authkey) "/etc/tailscale/authkey";
  environment.etc."tailscale/authkey" =
    lib.mkIf (builtins.pathExists ../tailscale/authkey) {
      source = ../tailscale/authkey;
    };

  ############ 推理:llama.cpp(Vulkan) ############
  # llama.cpp b9190(Vulkan 後端,GGML_VULKAN),由源編譯(快取無此變體)
  # KV 快取置於 /var/cache/llama-cpp,即 NVMe 第一盤之根分區
  services.llama-cpp = {
    enable = true;
    package = pkgs.llama-cpp.override { vulkanSupport = true; };
    modelsDir = modelDir;
    host = llamaHost;
    port = llamaPort;
    openFirewall = false;  # 防火牆另以介面限之(見下)
    extraFlags = [
      "-c" (toString kvCtx)
      "-ngl" (toString gpuLayers)
    ];
  };

  # 靜態用戶供 GPU 存取:模組預設 DynamicUser 無 video/render 組,
  # 不能開 /dev/dri;又 Vulkan 著色器編譯需可寫可執行之記憶體,
  # 故亦關 MemoryDenyWriteExecute(模組預設為真,會壞著色器編譯)
  users.groups.llama = { };
  users.users.llama = {
    isSystemUser = true;
    group = "llama";
    extraGroups = [ "video" "render" ];
    description = "llama.cpp server (Vulkan)";
  };
  systemd.services.llama-cpp.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = "llama";
    Group = "llama";
    MemoryDenyWriteExecute = lib.mkForce false;
  };

  # 防火牆:推理埠僅 tailnet 可達(不開於 LAN 四口)
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ llamaPort ];

  ############ 燈:雙 Blynclight 顯本機之態 ############
  # Embrava Blynclight Standard (2c0d:000c)、Plus (2c0d:0010) 及 Mini (21a7:1018)
  # 編號符號連結:/dev/blynclight0、/dev/blynclight1(依 hidraw 之序)
  users.groups.blynclight = { };
  users.users.blynclight = {
    isSystemUser = true;
    group = "blynclight";
    description = "Blynclight local status daemon";
  };

  services.udev.extraRules = ''
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="2c0d", ATTRS{idProduct}=="000c", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="2c0d", ATTRS{idProduct}=="0010", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="21a7", ATTRS{idProduct}=="1018", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
  '';

  environment.etc."blynclight/blynclight_status.py".source = ./blynclight_status.py;

  systemd.services.blynclight-status = {
    description = "BlyncLight local status lights (Tailscale/links/internet)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "tailscaled.service" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      User = "blynclight";
      Group = "blynclight";
      ExecStart = "${pkgs.python3}/bin/python /etc/blynclight/blynclight_status.py";
      Restart = "always";
      RestartSec = "3";
      StateDirectory = "blynclight";
    };
  };

  ############ 維護 ############
  services.fstrim.enable = true;      # NVMe 週期 trim
  services.timesyncd.enable = true;   # 時鐘要準

  system.stateVersion = "26.05";
}
