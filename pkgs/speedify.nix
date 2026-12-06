# Speedify 黏合 VPN(專有軟體):取 Debian 套件庫之 .deb,解包並修補。
# 來源:Speedify 官方 apt 庫 http://apt.connectify.me/ (套件 speedify)。
# 版本 17.3.0-12956(amd64),SHA256 見 apt 庫 Packages 索引(2026-12-06)。
# 上游無 NixOS 套件,故以 autoPatchelf 包之;僅取 CLI 版(無 speedifyui)。
{ lib
, stdenv
, fetchurl
, dpkg
, autoPatchelfHook
, makeWrapper
, libnetfilter_conntrack
, libnfnetlink
, libmnl
, iptables
, nftables
, iproute2
, procps
, net-tools
, kmod
}:

stdenv.mkDerivation rec {
  pname = "speedify";
  version = "17.3.0-12956";

  src = fetchurl {
    url = "http://apt.connectify.me/pool/main/s/speedify/speedify_${version}_amd64.deb";
    sha256 = "943eb58b79789714d4bd34de848068ff21cf8005034ae7736e42479834122aab";
  };

  nativeBuildInputs = [ dpkg autoPatchelfHook makeWrapper ];

  # 守護行程所連之庫(libnetfilter_conntrack 及其 libnfnetlink、libmnl)
  # 加 stdenv.cc.cc.lib:兩執行檔皆連 libgcc_s.so.1,autoPatchelf 須之
  buildInputs = [ libnetfilter_conntrack libnfnetlink libmnl stdenv.cc.cc.lib ];

  unpackPhase = ''
    dpkg-deb -x "$src" .
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/share/speedify" "$out/bin" "$out/share/doc/speedify"
    cp -r usr/share/speedify/* "$out/share/speedify/"
    cp usr/share/doc/speedify/changelog.gz "$out/share/doc/speedify/" 2>/dev/null || true
    cp usr/share/speedify/SpeedifyCLI.html "$out/share/doc/speedify/" 2>/dev/null || true
    ln -s "$out/share/speedify/speedify" "$out/bin/speedify"
    ln -s "$out/share/speedify/speedify_cli" "$out/bin/speedify_cli"
    runHook postInstall
  '';

  # 守護行程於運行時呼叫 iptables/nft/ip 等工具(管理隧道之路由與規則),
  # 故為其 PATH 補之;tcp_bbr 與 tun 由系統核心模組載入,不由其呼 modprobe。
  postFixup = ''
    wrapProgram "$out/share/speedify/speedify" \
      --prefix PATH : "${lib.makeBinPath [ iptables nftables iproute2 procps net-tools kmod ]}"
  '';

  meta = with lib; {
    description = "Speedify bonding VPN (proprietary, repackaged from the official .deb)";
    homepage = "https://speedify.com";
    license = licenses.unfree;
    platforms = [ "x86_64-linux" ];
    mainProgram = "speedify_cli";
  };
}
