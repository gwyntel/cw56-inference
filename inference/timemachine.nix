# 時光機備份:Requiem 之 Time Machine 經 SMB 落於本盒。
# 不冒 Time Capsule 之名:AFP 已為 macOS 27 所廢,正道乃 SMB3 + vfs_fruit + Bonjour 宣告。
# 備份置 @timemachine 子卷(條帶卷之內,重裝留之,如 @models);然條帶任一盤壞則備份與模型俱失,
# 故此乃便備與歷史,非唯一副本,異地之備另議。
# 首用前須行二事(見 README「Time Machine」節):建 @timemachine 子卷、設 tmbackup 之 SMB 密碼。
{ config, pkgs, lib, ... }:

let
  # 可調之參(主人在此易之即可)
  tmDir = "/srv/timemachine";        # 備份所在(@timemachine 子卷掛於此;內僅容 sparsebundle)
  tmShare = "TimeMachine";           # SMB 共享名;Avahi dk0 之 adVN 須與此一字不差
  tmMaxSize = "1000G";               # 報予 Time Machine 之上限(僅報數,不留空、不強制;Requiem 2026-12-17 已用 654Gi,此約一點五倍。sparsebundle 實可漲逾此而餓 @models/@,故須監卷用量,見 README;未開 btrfs quota,因其有性能代價且 qgroup 限額會使備份中途硬敗)
  lanSubnet = "192.168.86.0/24";     # att384 之 Nest WiFi;Requiem 與本盒同此網段方得直連發現
  requiemTailnet = "100.75.192.109"; # Requiem 之 tailnet IP(2026-12-17 tailscale status);僅此一機,非全 tailnet
in
{
  # Samba 4.22.0–4.22.5 有 bug 15926,壞 Time Machine 之 sparsebundle 改名;4.22.6 方修。
  # 版不及格則拒建,免備份默默壞於數月後。
  assertions = [
    {
      assertion = lib.versionAtLeast pkgs.samba.version "4.22.6";
      message = "samba ${pkgs.samba.version} breaks Time Machine (bug 15926); need >= 4.22.6";
    }
  ];

  # 專用戶:僅擁備份,不登入、不入 wheel。SMB 密碼另設(smbpasswd),與 Unix 密碼不通。
  # uid/gid 釘死勿改:重裝留 @timemachine,sparsebundle 權 0600 屬舊 uid;uid 若漂移,新系統讀不得舊備份。
  users.groups.tmbackup.gid = 971;
  users.users.tmbackup = {
    isSystemUser = true;
    uid = 971;
    group = "tmbackup";
    home = tmDir;
    shell = "/run/current-system/sw/bin/nologin";
    description = "Time Machine backup share owner (SMB only)";
  };

  # 備份子卷;重裝時安裝器留 @timemachine,故備份跨重裝不失(如 @models)。
  # nofail:子卷未建之舊盒先啟系統,smbd 則因下之 RequiresMountsFor 而不啟,免誤寫根子卷。
  fileSystems."${tmDir}" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [ "subvol=@timemachine" "nofail" ];
  };
  # 掛點與子卷根之權:僅 tmbackup 可入。加密之 sparsebundle 不可壓,故不開壓縮;
  # COW 留之(校驗重於速,NVMe 條帶不懼碎片),勿加 nodatacow。
  # 權不以 tmpfiles 定之:啟用之時 tmpfiles 先於掛載而行,所定者乃根子卷之掛點目錄,
  # 子卷一掛,其根仍 755 root:root,tmbackup 不得寫(2026-12-18 首部署親見,手改之)。
  # 故改置 smbd 之 ExecStartPre(見下):RequiresMountsFor 保掛載必在 smbd 啟前,
  # 次序由構而正,每啟必正其權,重裝亦然。

  services.samba = {
    enable = true;
    nmbd.enable = false;       # 無 NetBIOS;macOS 以 Bonjour 發現,徑連 445
    winbindd.enable = false;
    openFirewall = false;     # 其開 137/138/139 亦;下僅開 445
    settings = {
      global = {
        "workgroup" = "WORKGROUP";
        "server string" = "cw56-inference";
        "security" = "user";
        "map to guest" = "never";
        "guest account" = "nobody";
        # Apple 之規:SMB 3.x 且簽名必行(於服務端勒之,不改 Requiem 之 nsmb.conf)
        "server min protocol" = "SMB3_00";
        "server max protocol" = "SMB3_11";
        "server signing" = "mandatory";
        # fruit:aapl 僅全域有效(置共享內不生效,wiki 之例誤);vfs objects 置全域,
        # 免首連非 fruit 共享而全域失 AAPL。
        "vfs objects" = "catia fruit streams_xattr";
        "fruit:aapl" = "yes";
        "fruit:metadata" = "stream";
        "fruit:model" = "MacSamba";  # 不冒 Time Capsule;冒之僅易 Finder 圖示,無實益
        # 僅容 att384 之 LAN(DHCP 未釘,故留網段)與 Requiem 一機之 tailnet IP;餘皆拒
        "hosts allow" = "${lanSubnet} ${requiemTailnet} 127.0.0.1 ::1";
        "hosts deny" = "0.0.0.0/0 ::/0";
      };
      "${tmShare}" = {
        "path" = tmDir;
        "valid users" = "tmbackup";
        "public" = "no";
        "guest ok" = "no";
        "browseable" = "yes";
        "read only" = "no";
        "force user" = "tmbackup";
        "force group" = "tmbackup";
        "create mask" = "0600";
        "directory mask" = "0700";
        # fruit:time machine 自勒 durable handles 等項,勿手設之
        "fruit:time machine" = "yes";
        "fruit:time machine max size" = tmMaxSize;
        "smb encrypt" = "required";  # SMB3 傳輸加密;5825U 有 AES-NI,首備後量速再議
      };
    };
  };

  # 子卷未掛則 smbd 不啟:免備份誤落根子卷(@),重裝即失。
  systemd.services.samba-smbd.unitConfig.RequiresMountsFor = [ tmDir ];
  # 每啟 smbd 先正子卷根之權(緣由見上 tmpfiles 之戒);「+」者以 root 行之,
  # 不受服務自身權限所限。掛載既保在先,所改必子卷根,非根子卷之掛點目錄。
  systemd.services.samba-smbd.serviceConfig.ExecStartPre = [
    "+${pkgs.coreutils}/bin/chown tmbackup:tmbackup ${tmDir}"
    "+${pkgs.coreutils}/bin/chmod 0700 ${tmDir}"
  ];

  # Bonjour 宣告:_smb 與 _adisk 同名並出,Requiem 方於「加入備份磁碟」見之。
  # adVF=0x82:0x02 為 SMB,0x80 為許 Time Machine。_adisk 之 9 埠乃虛位。
  # 多播不渡 tailnet,故發現僅 LAN(att384)可行;目的地則以 MagicDNS 名錄之,異地亦備。
  services.avahi = {
    enable = true;
    openFirewall = true;      # UDP 5353
    publish.enable = true;
    publish.userServices = false;  # 用下之靜態檔,免與 Samba 自宣告重複
    extraServiceFiles.timemachine = ''
      <?xml version="1.0" standalone='no'?>
      <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
      <service-group>
        <name replace-wildcards="yes">%h</name>
        <service>
          <type>_smb._tcp</type>
          <port>445</port>
        </service>
        <service>
          <type>_adisk._tcp</type>
          <port>9</port>
          <txt-record>sys=waMa=0,adVF=0x100</txt-record>
          <txt-record>dk0=adVN=${tmShare},adVF=0x82</txt-record>
        </service>
      </service-group>
    '';
  };

  networking.firewall.allowedTCPPorts = [ 445 ];
  # UDP 5353 由 services.avahi.openFirewall 開之;來源之限在 Samba hosts allow。
}
