#!/usr/bin/env python3
"""本機狀態 -> 雙 Embrava Blynclight(無 MQTT,純本機探測)。

燈零(Tailscale/鏈路):
  綠常亮 = Tailscale 已入網,且通路 >= 2 條
  藍常亮 = Tailscale 已入網,僅通路 1 條
  紅常亮 = Tailscale 未入網
  琥珀閃爍 = Tailscale 已入網,然通路 0 條(異常)
燈壹(網際網路):
  綠常亮 = 網際網路可達(TCP + DNS 皆通)
  紅常亮 = 網際網路不通
  琥珀常亮 = TCP 通而 DNS 不通(部分可達)

規約(已驗):9 位元組 HID 輸出報告,無報告識別碼。
  位元組0=0x00,位元組1=R,位元組2=B,位元組3=G,位元組4=0x08(開)/0x09(關),
  位元組5=0x00,位元組6=0x94,位元組7=0xff,位元組8=0x22
"""
import os
import socket
import subprocess
import time

# ---------------- 設定(環境變數可覆) ----------------
HID0 = os.environ.get("HID0", "/dev/blynclight0")   # 燈零:Tailscale/鏈路
HID1 = os.environ.get("HID1", "/dev/blynclight1")   # 燈壹:網際網路
POLL = float(os.environ.get("POLL_INTERVAL", "3"))  # 探測間隔(秒);閃爍亦以此為週期
INET_HOSTS = [("1.1.1.1", 443), ("8.8.8.8", 443)]
DNS_NAME = "example.com"

# 色(R,G,B)
GREEN = (0, 255, 0)
BLUE = (0, 0, 255)
RED = (255, 0, 0)
AMBER = (255, 165, 0)
OFF = (0, 0, 0)


def report(r=0, g=0, b=0, on=True):
    flag = 0x08 if on else 0x09
    return bytes([0x00, r & 0xFF, b & 0xFF, g & 0xFF, flag, 0x00, 0x94, 0xFF, 0x22])


_cur = {}  # 每燈上次寫入之 (r,g,b,on),免重複寫


def write_light(dev, r, g, b, on=True):
    if on and (r, g, b) == (0, 0, 0):
        on = False
    if _cur.get(dev) == (r, g, b, on):
        return
    try:
        fd = os.open(dev, os.O_WRONLY)
        try:
            os.write(fd, report(r, g, b, on))
        finally:
            os.close(fd)
    except FileNotFoundError:
        return  # 燈未插,靜默略過
    except OSError as e:
        print(f"{dev}: write failed: {e}", flush=True)
        return
    _cur[dev] = (r, g, b, on)


# ---------------- 本機探測 ----------------
def tailscale_up():
    """tailscale0 介面存且有 100.64/10 之地址,即已入網。"""
    try:
        out = subprocess.run(
            ["ip", "-4", "-o", "addr", "show", "dev", "tailscale0"],
            capture_output=True, text=True, timeout=5,
        ).stdout
    except Exception:
        return False
    return " 100." in out


def link_count():
    """計實體乙太網介面中載波通者(除 lo、tailscale0、虛擬介面)。"""
    n = 0
    base = "/sys/class/net"
    try:
        ifaces = os.listdir(base)
    except OSError:
        return 0
    for iface in ifaces:
        if iface in ("lo", "tailscale0"):
            continue
        # 實體介面方有 device 連結;虛擬者(網橋、veth、docker)無之
        if not os.path.exists(os.path.join(base, iface, "device")):
            continue
        try:
            with open(os.path.join(base, iface, "operstate")) as f:
                state = f.read().strip()
            with open(os.path.join(base, iface, "carrier")) as f:
                carrier = f.read().strip()
        except OSError:
            continue
        if state == "up" and carrier == "1":
            n += 1
    return n


def internet_status():
    """返 'up' | 'partial' | 'down'。"""
    tcp_ok = False
    for host, port in INET_HOSTS:
        try:
            with socket.create_connection((host, port), timeout=5):
                tcp_ok = True
                break
        except OSError:
            continue
    if not tcp_ok:
        return "down"
    try:
        socket.getaddrinfo(DNS_NAME, 443, proto=socket.IPPROTO_TCP)
        return "up"
    except OSError:
        return "partial"


# ---------------- 主循環 ----------------
def main():
    blink_phase = False
    while True:
        ts = tailscale_up()
        links = link_count()
        net = internet_status()

        # 燈零:Tailscale/鏈路
        if not ts:
            c0, blink0 = RED, False
        elif links >= 2:
            c0, blink0 = GREEN, False
        elif links == 1:
            c0, blink0 = BLUE, False
        else:
            c0, blink0 = AMBER, True

        # 燈壹:網際網路
        if net == "up":
            c1, blink1 = GREEN, False
        elif net == "down":
            c1, blink1 = RED, False
        else:
            c1, blink1 = AMBER, False

        blink_phase = not blink_phase
        for dev, color, blink in ((HID0, c0, blink0), (HID1, c1, blink1)):
            if blink and blink_phase:
                write_light(dev, 0, 0, 0, on=False)
            else:
                write_light(dev, *color, on=True)

        print(
            f"tailscale={'up' if ts else 'down'} links={links} "
            f"internet={net} light0={c0}{' blink' if blink0 else ''} "
            f"light1={c1}",
            flush=True,
        )
        time.sleep(POLL)


if __name__ == "__main__":
    main()
