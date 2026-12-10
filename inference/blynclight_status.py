#!/usr/bin/env python3
# BlyncLight 狀態燈:讀取 Speedify 黏合 VPN 狀態,驅動一盞燈。
# 單燈(Speedify 專用),燈一留於 clockie 作車充狀態燈,本盒不碰。
# 燈號(Gwyneth 於 2026-12-10 確認):
#   綠恆亮 = Speedify 已連線,1 條鏈路啟用,網際網路通
#   藍恆亮 = Speedify 已連線,2+ 條鏈路啟用,網際網路通
#   琥珀恆亮 = Speedify 已連線但網際網路不通,或帳戶超量(OVERLIMIT),或鏈路數讀不到
#   琥珀閃爍 = Speedify 連線中(connecting / auto-connecting / logging in)
#   紅恆亮 = Speedify 未連線(logged out / disconnecting / unknown),或守護行程無回應,或已連線但 0 條鏈路
#   燈滅 = 燈未接上,或寫入 HID 失敗
# 狀態來源:
#   speedify_cli state        -> {"state": "CONNECTED"} 等
#   speedify_cli stats 1      -> JSON 陣列串,取 connection_stats 中 connected:true 之數
#   TCP 連線 1.1.1.1:443       -> 經 Speedify 隧道之網際網路(其設預設路由)
# HID 協定(Embrava,9 位元組輸出報告,無報告 ID):
#   byte0=0x00, byte1=R, byte2=B, byte3=G, byte4=0x08(亮)/0x09(滅),
#   byte5=0x00, byte6=0x94, byte7=0xff, byte8=0x22
# 每 3 秒輪詢一次,狀態改變才寫燈;閃爍以 1 秒為週期。
import json
import os
import socket
import stat
import subprocess
import sys
import time

HID_DEV = os.environ.get("BLYNCLIGHT_DEV", "/dev/blynclight0")
SPEEDIFY_CLI = os.environ.get("SPEEDIFY_CLI", "/run/current-system/sw/bin/speedify_cli")
STATE_DIR = "/var/lib/blynclight"
POLL_INTERVAL = 3.0
BLINK_INTERVAL = 1.0

# (R, B, G) —— 注意 HID 順序為 R、B、G,非 R、G、B
GREEN = (0x00, 0x00, 0xFF)
BLUE = (0x00, 0xFF, 0x00)
AMBER = (0xFF, 0x00, 0xA5)
RED = (0xFF, 0x00, 0x00)


def hid_report(rgb, on):
    r, b, g = rgb
    return bytes([0x00, r, b, g, 0x08 if on else 0x09, 0x00, 0x94, 0xFF, 0x22])


def write_light(rgb, on=True):
    # 燈未接上時,/dev/blynclight0 不存;徑開寫會在 /dev 生一尋常檔,
    # 致 udev 後不能建符號連結,且寫入永沉於檔中而燈不亮。故先驗其為字符設備。
    try:
        mode = os.stat(HID_DEV).st_mode
    except OSError:
        return False
    if not stat.S_ISCHR(mode):
        return False
    try:
        with open(HID_DEV, "wb") as f:
            f.write(hid_report(rgb, on))
        return True
    except OSError:
        return False


def run_cli(*args, timeout=10):
    """執行 speedify_cli,回傳其 stdout;失敗回傳 None。"""
    try:
        p = subprocess.run(
            [SPEEDIFY_CLI, *args],
            capture_output=True, text=True, timeout=timeout,
            cwd="/var/lib/speedify",
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if p.returncode != 0:
        return None
    return p.stdout


def speedify_state():
    out = run_cli("state")
    if out is None:
        return None
    try:
        return json.loads(out).get("state")
    except (json.JSONDecodeError, AttributeError):
        return None


def active_links():
    """以 speedify_cli stats 1 計 connected:true 之連線數;失敗回傳 None。"""
    out = run_cli("stats", "1", timeout=15)
    if out is None:
        return None
    count = 0
    seen = False
    for chunk in out.split("\n\n"):
        chunk = chunk.strip()
        if not chunk:
            continue
        try:
            kind, payload = json.loads(chunk)
        except (json.JSONDecodeError, ValueError):
            continue
        if kind != "connection_stats":
            continue
        seen = True
        for conn in payload.get("connections", []):
            if conn.get("connected"):
                count += 1
    return count if seen else None


def internet_up():
    """經隧道 TCP 連線 1.1.1.1:443;3 秒逾時。"""
    try:
        s = socket.create_connection(("1.1.1.1", 443), timeout=3)
        s.close()
        return True
    except OSError:
        return False


def decide():
    """回傳 (rgb, blink)；blink 為 True 時以 BLINK_INTERVAL 閃爍。"""
    state = speedify_state()
    if state is None:
        return RED, False  # 守護行程無回應
    if state in ("CONNECTING", "AUTO_CONNECTING", "LOGGING_IN"):
        return AMBER, True
    if state == "OVERLIMIT":
        return AMBER, False
    if state != "CONNECTED":
        return RED, False  # LOGGED_OUT / DISCONNECTING / UNKNOWN
    links = active_links()
    if not internet_up():
        return AMBER, False
    if links is None:
        return AMBER, False  # 連線且通網,鏈路數讀不到,未知以琥珀示意
    if links >= 2:
        return BLUE, False
    if links == 1:
        return GREEN, False
    return RED, False  # 已連線但 0 條鏈路,未黏合


def main():
    os.makedirs(STATE_DIR, exist_ok=True)
    current = None  # (rgb, blink)
    blink_on = True
    last_blink = time.monotonic()
    warned_missing = False
    while True:
        rgb, blink = decide()
        now = time.monotonic()
        if (rgb, blink) != current:
            current = (rgb, blink)
            blink_on = True
            last_blink = now
            if not write_light(rgb, True) and not warned_missing:
                print(f"blynclight: no HID device at {HID_DEV} — light not connected?", file=sys.stderr, flush=True)
                warned_missing = True
        elif blink and now - last_blink >= BLINK_INTERVAL:
            blink_on = not blink_on
            last_blink = now
            write_light(rgb, blink_on)
        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()
