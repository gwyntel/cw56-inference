# CW56-58 推理盒:裸機 Vulkan 加速 CPU 推理(llama.cpp + Vega iGPU)。
# 實機:64G RAM,兩枚同型 1T NVMe 條帶化(RAID 0,btrfs)約 2T。
# 模型:Rune 26B-A4B 決策模型(IQ4_XS-dyn,8082 埠) + nomic-embed-text-v1.5 嵌入(8081 埠)。Qwen 此構建停用;SynACK 8084 埠已開,服務待模型下載完再加。
{ config, pkgs, lib, ... }:

let
  # 可調之參(主人在此易之即可,無須深讀全檔)
  hostName = "cw56-inference";   # 主機名(待主人確認)
  modelDir = "/var/lib/models";  # 模型所在(條帶卷之 @models 子卷)
  kvCtx = 65536;                 # 上下文長度,定 KV 快取之大小;turbo3 量化,64k 約等 32k q8_0 之 RAM
  gpuLayers = 99;                # 卸載至 iGPU 之層數(99 = 盡可能全卸)
  llamaPort = 8080;              # 主模型(Qwen)推理服務之埠(僅 tailnet 可達)
  embedPort = 8081;              # 嵌入(nomic)服務之埠(僅 tailnet 可達)
  runePort = 8082;               # 決策模型(Rune)服務之埠(僅 tailnet 可達)
  synackPort = 8084;
  joeyPort = 8086;  # joey-1 Q4_K_M decision model (replaces Clef)             # 決策模型(SynACK)服務之埠(僅 tailnet 可達;模型下載中,服務未加)
  runeCtx = 262144;               # Rune 上下文;取原生全長(舊判官路由限 32768 已廢,盒之 KV 足支)
  llamaHost = "0.0.0.0";         # 監聽全部介面,防火牆僅放行 tailscale0

  # 模型(Q4_K_M,皆 4-bit;來源為 Hugging Face GGUF,首啟下載):
  #   Qwen4-35B-A3B Q4_K_M:三片,共 32,897,838,496 位元組(30.6 GiB)。
  #     來源 ggml-org/Qwen4-35B-A3B-GGUF(官方 ggml-org,llama.cpp 團隊)。
  #     實測大於 21G 之理論估值,因詞表嵌入、注意力、輸出層等以高精度存之。
  #   nomic-embed-text-v1.5 Q4_K_M:單片,84,106,624 位元組(84.1 MB)。
  #     來源 nomic-ai/nomic-embed-text-v1.5-GGUF(官方 nomic-ai)。
  #   Rune 26B-A4B v3 IQ4_XS-dyn:單片,16,741,365,056 位元組(約 16.7 GiB)。
  #     來源 Livesport/rune-26b-a4b-v3-GGUF(決策模型,不生文本;SystemOne 協議在 Plexus 側)。
  #     首啟下載原檔後,嫁接決策元數據與 systemone 模板,得 systemone 本(16,741,366,144 位元組),
  #     服務用嫁接本,原檔留存不動。嫁接腳本與模板見 inference/graft_rune_systemone.py 與 rune-systemone.jinja。
  #   此構建:Rune 與 nomic 服役;Qwen 停用,首啟亦不下載,後建再啟。SynACK 待模型下載完再加。
  # 烘入規則:僅當快閃盤 >= 50G 時方烘入 ISO;現候選盤 28.7G,故首啟下載。
  qwenModel = "Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf";
  nomicModel = "nomic-embed-text-v1.5.Q4_K_M.gguf";
  runeModel = "rune-26b-a4b-v3-IQ4_XS-dyn.gguf";
  runeSystemone = "rune-26b-a4b-v3-IQ4_XS-dyn-systemone.gguf";  # SystemOne 嫁接本(原檔加決策元數據與 systemone 模板,權重不動,較原檔大 1088 位元組)
  runeSystemoneBytes = 16741366144;  # 嫁接本預期位元組(原檔 16741365056 + 1088)
  # 嫁接 Rune 為 SystemOne 決策模型:Python 攜 gguf 庫,首啟於下載後嫁接(若嫁接本已齊且大小合,則跳過)。
  runeGraftPython = pkgs.python3.withPackages (ps: [ ps.gguf ]);
  bakeModels = false;  # 候選快閃盤 28.7G < 50G,故不烘入,首啟下載

  # Qwen4 須 llama.cpp b12969+ (PR #33626,2026-12-03);nixpkgs 26.05 之 b9190 不識 qwen4exp,
  # 故覆寫原始碼為 Atomic llama.cpp TurboQuant 分支(master,建置號 14209,2026-12-08)。
  # 此分支供 TurboQuant KV 快取(turbo3 約 3.25 位元,約 4.9 倍壓縮),Vulkan 亦可用;
  # 預建二進位之 Vulkan 後端於 NixOS 不見 GPU,故須自源編譯,方得正統 Vulkan 整合。
  # 其網頁 UI 在頂層 ui/,且改為選配(LLAMA_BUILD_UI,預設 OFF)。
  # 本盒僅用 API,故跳過 npm UI 建置:空 npm deps、剔除 npmConfigHook、preConfigure 不跑 npm。
  # 版號用建置號 14209:build-info.cpp 以 LLAMA_BUILD_NUMBER 為整數字面量,
  # 語義版號會編譯失敗(too many decimal points)。COMMIT 亦以此分支之雜湊代之(tarball 無此檔)。
  llamaVulkan = (pkgs.llama-cpp.override { vulkanSupport = true; }).overrideAttrs (old: {
    version = "14209";
    src = pkgs.fetchFromGitHub {
      owner = "AtomicBot-ai";
      repo = "atomic-llama-cpp-turboquant";
      rev = "e51872ed89671f713dd159e023896d9d85d185c0";
      hash = "sha256-2IAI9RVjjr/33r2fW7j0sXn7TC3/y4Kx8rh50cKRvX8=";
    };
    npmDeps = pkgs.runCommand "llama-cpp-14209-npm-deps-empty" { } "mkdir -p $out";
    # npmConfigHook 亦會 pushd tools/ui 並校對 package-lock.json,故自 nativeBuildInputs 剔除之;
    # 本盒不建 UI,無需 npm。
    nativeBuildInputs = pkgs.lib.filter (x: x != pkgs.npmHooks.npmConfigHook) old.nativeBuildInputs;
    preConfigure = ''
      prependToVar cmakeFlags "-DLLAMA_BUILD_COMMIT:STRING=e51872ed89671f713dd159e023896d9d85d185c0"
    '';
    cmakeFlags = old.cmakeFlags ++ [
      (pkgs.lib.cmakeBool "LLAMA_BUILD_UI" false)
    ];
  });

  # 首啟下載模型(Rune 單片,驗大小,斷點續傳;已齊則即退)。
  # Qwen 與 nomic 之下載行留為註解,後建再啟時取消註解即可。
  # 須直連網際網路(LAN 之 DHCP,非經 Speedify)。
  modelDownload = pkgs.writeShellScript "model-download" ''
    set -euo pipefail
    MODEL_DIR="${modelDir}"
    BASE_QWEN="https://huggingface.co/ggml-org/Qwen4-35B-A3B-GGUF/resolve/main"
    BASE_NOMIC="https://huggingface.co/nomic-ai/nomic-embed-text-v1.5-GGUF/resolve/main"
    BASE_RUNE="https://huggingface.co/Livesport/rune-26b-a4b-v3-GGUF/resolve/main"
    CURL="${pkgs.curl}/bin/curl"
    mkdir -p "$MODEL_DIR"
    download() { # $1=網址 $2=目的 $3=預期位元組
      local url="$1" dest="$2" want="$3"
      local tmp="$dest.part"
      if [ -f "$dest" ] && [ "$(${pkgs.coreutils}/bin/stat -c %s "$dest")" = "$want" ]; then
        echo "have $dest ($want bytes)"
        return 0
      fi
      echo "downloading $dest ($want bytes)..."
      "$CURL" -L --fail --retry 3 -C - -o "$tmp" "$url"
      got="$(${pkgs.coreutils}/bin/stat -c %s "$tmp")"
      [ "$got" = "$want" ] || { echo "size mismatch for $dest: got $got, want $want"; exit 1; }
      ${pkgs.coreutils}/bin/mv "$tmp" "$dest"
      chown llama:llama "$dest"
    }
    # build11 停用:Qwen 三片與 nomic 不下載(服務亦停),後建再啟。
    # download "$BASE_QWEN/Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf" "$MODEL_DIR/Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf" 10948032
    # download "$BASE_QWEN/Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf" "$MODEL_DIR/Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf" 27989660224
    # download "$BASE_QWEN/Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf" "$MODEL_DIR/Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf" 4897230240
    # download "$BASE_NOMIC/${nomicModel}" "$MODEL_DIR/${nomicModel}" 84106624
    download "$BASE_RUNE/${runeModel}" "$MODEL_DIR/${runeModel}" 16741365056
    # 嫁接 SystemOne:原檔加決策元數據(gemma4.decision.type=openjev,溫度 2.0)與 systemone 模板,權重不動。
    # 若嫁接本已齊且大小合,則跳過(重裝留 @models,故多半已齊)。
    if [ -f "$MODEL_DIR/${runeSystemone}" ] && [ "$(${pkgs.coreutils}/bin/stat -c %s "$MODEL_DIR/${runeSystemone}")" = "${toString runeSystemoneBytes}" ]; then
      echo "have $MODEL_DIR/${runeSystemone} (${toString runeSystemoneBytes} bytes)"
    else
      echo "grafting SystemOne $MODEL_DIR/${runeSystemone}..."
      ${runeGraftPython}/bin/python ${./graft_rune_systemone.py} "$MODEL_DIR/${runeModel}" ${./rune-systemone.jinja} "$MODEL_DIR/${runeSystemone}"
      got="$(${pkgs.coreutils}/bin/stat -c %s "$MODEL_DIR/${runeSystemone}")"
      [ "$got" = "${toString runeSystemoneBytes}" ] || { echo "graft size mismatch: got $got, want ${toString runeSystemoneBytes}"; exit 1; }
      chown llama:llama "$MODEL_DIR/${runeSystemone}"
    fi
    echo "all models present in $MODEL_DIR"
  '';

  # Speedify 黏合 VPN:取官方 .deb 包之(專有軟體,見 pkgs/speedify.nix)
  # 僅允此一專有包,不開全部 allowUnfree
  speedify = pkgs.callPackage ../pkgs/speedify.nix { };

  # Speedify 守護行程之起停(仿其 .deb 之 SpeedifyStartup/Shutdown.sh)
  speedifyStart = pkgs.writeShellScript "speedify-start" ''
    set -euo pipefail
    mkdir -p /var/lib/speedify/logs /var/lib/speedify/.keys
    ln -sf ${speedify}/share/speedify/cacert.pem /var/lib/speedify/cacert.pem
    ln -sf ${speedify}/share/speedify/default.conf /var/lib/speedify/default.conf
    cd /var/lib/speedify
    pkill -f "speedify -d" || true
    sleep 1
    ${speedify}/share/speedify/speedify -d logs -k .keys &
  '';
  speedifyStop = pkgs.writeShellScript "speedify-stop" ''
    set -euo pipefail
    cd /var/lib/speedify
    ${speedify}/bin/speedify_cli daemon exit || true
    sleep 1
    pkill -f "speedify -d" || true
    sleep 1
    pkill -9 -f "speedify -d" || true
  '';
in
{
  # 僅允 Speedify 此一專有包(其餘 unfree 仍禁)
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "speedify" ];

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

  # Speedify 所需核心模組:tcp_bbr(其啟動腳本所載)、tun(隧道介面)
  boot.kernelModules = [ "tcp_bbr" "tun" ];
  # Speedify 跨多介面選路,故關反向路徑過濾(其 DisableRpFilter.sh 之意)
  boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 0;
  boot.kernel.sysctl."net.ipv4.conf.default.rp_filter" = 0;

  # btrfs 須於 initrd 可用,否則條帶根掛不上
  boot.initrd.supportedFilesystems = [ "btrfs" ];
  boot.supportedFilesystems = [ "btrfs" ];

  # 檔案系統:條帶卷(標 nixos)之子卷 @ 為根,@models 為模型;ESP 獨立於條帶之外
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [ "subvol=@" ];
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/ESP";
    fsType = "vfat";
    options = [ "fmask=0077" "dmask=0077" ];
  };
  # 模型子卷;重裝時安裝器留 @models,故模型跨重裝不失
  fileSystems."${modelDir}" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [ "subvol=@models" "nofail" ];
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

  # 免密 sudo:輪組之員無須密碼即可 sudo,俾遠程施管
  security.sudo.wheelNeedsPassword = false;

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

  # One-time key: delete /etc/tailscale/authkey after the first successful
  # join (a used one-time key is dead server-side; deleting the live file is
  # a second layer). Runs on every boot; the file is re-created by activation
  # and deleted again, so it never sits on disk outside boot.
  systemd.services.tailscale-authkey-cleanup = lib.mkIf (builtins.pathExists ../tailscale/authkey) {
    description = "Delete one-time Tailscale auth key after first successful join";
    after = [ "tailscale-autoconnect.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "tailscale-authkey-cleanup" ''
        for i in 1 2 3 4 5 6; do
          if ${pkgs.tailscale}/bin/tailscale status >/dev/null 2>&1; then
            ${pkgs.coreutils}/bin/rm -f /etc/tailscale/authkey
            exit 0
          fi
          ${pkgs.coreutils}/bin/sleep 5
        done
        exit 1
      '';
    };
  };

  ############ 模型:首啟下載(未烘入 ISO,因快閃盤 28.7G < 50G) ############
  systemd.services.model-download = {
    description = "Download Rune 26B-A4B GGUF on first boot";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = modelDownload;
    };
  };

  ############ 推理:llama.cpp(Vulkan) ############
  # llama.cpp v1.1.1(Vulkan 後端,GGML_VULKAN),由源編譯(快取無此變體)
  # KV 快取置於 /var/cache/llama-cpp,即條帶卷之根子卷
  # build11:Qwen 服務停用,後建再啟;Rune 服務見下(llama-rune)。
#   services.llama-cpp = {
#     enable = true;
#     package = llamaVulkan;
#     model = "${modelDir}/${qwenModel}";
#     modelsDir = modelDir;
#     host = llamaHost;
#     port = llamaPort;
#     openFirewall = false;  # 防火牆另以介面限之(見下)
#     extraFlags = [
#       "-c" (toString kvCtx)
#       "-ngl" (toString gpuLayers)
#       "--cache-type-k" "turbo3"
#       "--cache-type-v" "turbo3"
#     ];
#   };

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
  # build11:Qwen 之 systemd 覆寫隨服務停用。
#   systemd.services.llama-cpp = {
#     after = [ "model-download.service" ];
#     requires = [ "model-download.service" ];
#     serviceConfig = {
#       DynamicUser = lib.mkForce false;
#       User = "llama";
#       Group = "llama";
#       MemoryDenyWriteExecute = lib.mkForce false;
#     };
#   };

  # 嵌入:第二 llama-server 實例,nomic Q4_K_M,常駐(熱備),僅供嵌入端點
  # 端點:POST http://cw56-inference:8081/v1/embeddings(亦 /embedding)
  # build11 曾停用;2026-12-10 再啟(Mac 之嵌入請求有掉,盒補位)。
  systemd.services.llama-embeddings = {
    description = "llama-server embeddings (nomic-embed-text-v1.5, hot)";
    wantedBy = [ "multi-user.target" ];
    after = [ "model-download.service" "network-online.target" ];
    requires = [ "model-download.service" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${llamaVulkan}/bin/llama-server -m ${modelDir}/${nomicModel} --embedding --port ${toString embedPort} --host ${llamaHost} --alias nomic-embed-text-v1.5 --pooling mean -c 32768 -b 8192 -ub 8192 --rope-scaling yarn --rope-freq-scale 0.25 --yarn-orig-ctx 2048 --jinja -np 4 --sleep-idle-seconds 900";
      User = "llama";
      Group = "llama";
      DynamicUser = false;
      MemoryDenyWriteExecute = false;
      Restart = "always";
      RestartSec = "5";
      WorkingDirectory = modelDir;
    };
  };
  # Rune:決策模型 llama-server 實例,與 nomic 嵌入並列服役
  # 端點:llama-server 於 8082 埠,服 systemone 嫁接本;SystemOne 決策協議由 Plexus 側實現。
  # Rune 不生文本;其輸出為選項字母之對數概率,由判官協議讀之。
  # build11:全原生上下文 262144,單槽(-np 1),去 --swa-full,閒置 15 分鐘眠(--sleep-idle-seconds 900)。
  systemd.services.llama-rune = {
    description = "llama-server decision model (Rune 26B-A4B v3, IQ4_XS-dyn)";
    wantedBy = [ "multi-user.target" ];
    after = [ "model-download.service" "network-online.target" ];
    requires = [ "model-download.service" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${llamaVulkan}/bin/llama-server -m ${modelDir}/${runeSystemone} --alias Surogate/Rune-26B-A4B --port ${toString runePort} --host ${llamaHost} -c ${toString runeCtx} -ngl ${toString gpuLayers} --cache-type-k turbo3 --cache-type-v turbo3 -fa on -b 16384 -ub 16384 --jinja -np 1 --sleep-idle-seconds 900";
      User = "llama";
      Group = "llama";
      DynamicUser = false;
      MemoryDenyWriteExecute = false;
      Restart = "always";
      RestartSec = "5";
      WorkingDirectory = modelDir;
    };
  };



  # 防火牆:推理埠僅 tailnet 可達(不開於 LAN 四口)
  # 開 nomic 8081、Rune 8082、SynACK 8084;Qwen 8080 隨服務停用。SynACK 服務未加,唯埠先開。

  systemd.services.llama-joey = {
    description = "llama-server decision model (joey-1 Q4_K_M, SystemOne)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${llamaVulkan}/bin/llama-server -m ${modelDir}/joey-1-Q4_K_M.gguf --mmproj ${modelDir}/mmproj-joey-1-Q8_0.gguf --alias joey-1 --port ${toString joeyPort} --host ${llamaHost} -c 16384 -b 8192 -ub 8192 -ngl ${toString gpuLayers} -fa on --jinja -np 1 --sleep-idle-seconds 900";
      User = "llama"; Group = "llama"; DynamicUser = false;
      MemoryDenyWriteExecute = false; Restart = "always"; RestartSec = "5";
      WorkingDirectory = modelDir;
    };
  };

  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ embedPort runePort synackPort joeyPort ];

  ############ Speedify:黏合 VPN(四口 i226 之多鏈路) ############
  # 專有軟體,取官方 .deb(17.3.0-12956)以 autoPatchelf 包之。
  # 登入為裝後之步:首啟後以 speedify_cli activationcode 取連結,
  # 主人於瀏覽器開之即登入;再以 speedify_cli startupconnect on 使開機自連。
  # 登入態存於 /var/lib/speedify/.keys,跨重啟不失。
  environment.systemPackages = [ speedify ];

  systemd.services.speedify = {
    description = "Speedify bonding VPN daemon";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "forking";
      ExecStart = speedifyStart;
      ExecStop = speedifyStop;
      Restart = "on-failure";
      RestartSec = "5";
      TimeoutStartSec = "30";
      TimeoutStopSec = "30";
      StateDirectory = "speedify";
      WorkingDirectory = "/var/lib/speedify";
    };
  };

  ############ 燈:一盞 Blynclight 顯 Bondi 關之態 ############
  # 燈一留於 clockie 作車充狀態燈,本盒不碰;本盒僅燈二(Bondi 專用)。
  # 燈號(Gwyneth 於 2026-12-10 確認,2026-12-19 增垃圾日閒置色,映 Bondi 之 Speedify):
  #   黃恆亮 = Bondi 已連線,1 條鏈路啟用,且下次收運含回收(Recycling)
  #   紫恆亮 = Bondi 已連線,1 條鏈路啟用,且下次收運不含回收(垃圾/庭院週)
  #   綠恆亮 = Bondi 已連線,1 條鏈路啟用,但收運資料過期/取不到(失效安全)
  #   藍恆亮 = Bondi 已連線,2+ 條鏈路啟用
  #   琥珀恆亮 = Bondi 已連線但網際網路不通,或帳戶超量(OVERLIMIT),或鏈路數讀不到
  #   琥珀閃爍 = Bondi 連線中(connecting / auto-connecting / logging in)
  #   紅恆亮 = Bondi 未連線(logged out / disconnecting / unknown),或 Bondi 無回應(SSH 不通/鑰匙未備),或已連線但 0 條鏈路
  #   燈滅 = 燈未接上,或寫入 HID 失敗
  # 狀態來源:經 SSH 至 Bondi(root@100.127.8.57)行 speedify_cli;鑰匙見 blynclight_status.py 頂。
  # 收運閒置色來源:ReCollect 公開日曆 API(El Dorado Disposal WC-4030,免認證,
  # 與 HA recollect_waste 同源),6 小時刷新、快取於 /var/lib/blynclight,失效退回綠。
  # 垃圾色僅週二/週三顯示,其餘日子 1 鏈路閒置色為綠。
  # Embrava Blynclight Standard (2c0d:0001)、Plus(舊,2c0d:000c)、Plus(新,2c0d:0010) 及 Mini (21a7:1018)
  # 編號符號連結:/dev/blynclightN(依 hidraw 之序);服務以 VID/PID 自尋,勿寫死編號
  users.groups.blynclight = { };
  users.users.blynclight = {
    isSystemUser = true;
    group = "blynclight";
    description = "Blynclight device group (status daemon runs as root)";
  };

  services.udev.extraRules = ''
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="2c0d", ATTRS{idProduct}=="0001", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="2c0d", ATTRS{idProduct}=="000c", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="2c0d", ATTRS{idProduct}=="0010", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="21a7", ATTRS{idProduct}=="1018", SYMLINK+="blynclight%n", MODE="0660", GROUP="blynclight"
  '';

  environment.etc."blynclight/blynclight_status.py".source = ./blynclight_status.py;

  systemd.services.blynclight-status = {
    description = "BlyncLight Bondi gateway status light (single light)";
    wantedBy = [ "multi-user.target" ];
    after = [ "speedify.service" ];
    wants = [ "speedify.service" ];
    # 以 root 行之:須 SSH 至 Bondi,又須寫 HID。鑰匙見 blynclight_status.py 頂之 TODO。
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python /etc/blynclight/blynclight_status.py";
      Restart = "always";
      RestartSec = "3";
      StateDirectory = "blynclight";
    };
    environment = {
      BONDI_HOST = "100.127.8.57";
      BONDI_USER = "root";
      BONDI_SSH_KEY = "/var/lib/blynclight/bondi_key";
      BONDI_SSH = "${pkgs.openssh}/bin/ssh";
      RECOLLECT_PLACE_ID = "3E6C4786-E6FC-11E8-B864-D2D0B33ECFC0";
      RECOLLECT_SERVICE_ID = "253";
    };
  };

  ############ 維護 ############
  services.fstrim.enable = true;      # NVMe 週期 trim
  services.timesyncd.enable = true;   # 時鐘要準

  system.stateVersion = "26.05";
}
