#!/usr/bin/env python3
# BlyncLight 狀態燈:讀取 Bondi 關(Speedify 黏合 VPN)之狀態,驅動一盞燈。
# 單燈(Bondi 專用),燈一留於 clockie 作車充狀態燈,本盒不碰。
# 燈號(Gwyneth 於 2026-12-10 確認):
#   綠恆亮 = Bondi 已連線,1 條鏈路啟用
#   藍恆亮 = Bondi 已連線,2+ 條鏈路啟用
#   琥珀恆亮 = Bondi 已連線但網際網路不通,或帳戶超量(OVERLIMIT),或鏈路數讀不到
#   琥珀閃爍 = Bondi 連線中(connecting / auto-connecting / logging in)
#   紅恆亮 = Bondi 未連線(logged out / disconnecting / unknown),或 Bondi 無回應(SSH 不通/鑰匙未備),或已連線但 0 條鏈路
#   燈滅 = 燈未接上,或寫入 HID 失敗
# 狀態來源(Bondi,經 SSH):
#   speedify_cli state        -> {"state": "CONNECTED"} 等
#   speedify_cli stats 1      -> JSON 陣列串,取最後一 connection_stats 樣本中之真實上行數
#   真實上行 = connected:true 且 adapter 非 speedify(虛擬隧道介面)且 connectionID 非 %proxy/%share
#   (stats 含 %proxy/%share 之子連線與 speedify 虛擬介面,皆不計;stats 1 秒可吐多樣本,取最後一樣本,勿加總)
# SSH 認證:
#   本盒以 BONDI_SSH_KEY 之鑰匙 SSH 至 Bondi(root)。鑰匙已備妥(2026-12-10, Claire):
#   /var/lib/blynclight/bondi_key;公鑰已入 Bondi 即時 authorized_keys 及
#   speedify-vm flake hosts/bondi.nix(重建後仍在)。鑰匙未備時讀取皆返 None,燈顯紅。
# HID 協定(Embrava,9 位元組輸出報告,無報告 ID):
#   byte0=0x00, byte1=R, byte2=B, byte3=G, byte4=0x08(亮)/0x09(滅),
#   byte5=0x00, byte6=0x94, byte7=0xff, byte8=0x22
# 每 3 秒輪詢一次,狀態改變才寫燈;閃爍以 1 秒為週期。
import glob
import json
import os
import stat
import subprocess
import sys
import time

# 已知 Embrava 燈之 USB VID/PID(十六進字串,小寫):
#   Standard 2c0d:0001、Plus(舊) 2c0d:000c、Plus(新,BLYNCUSB40S) 2c0d:0010、
#   Mini 21a7:1018。hidraw 編號依列舉之序而變,勿寫死 /dev/blynclight0。
EMBRAVA_IDS = {("2c0d", "0001"), ("2c0d", "000c"), ("2c0d", "0010"), ("21a7", "1018")}


def _is_char_device(path):
    try:
        return stat.S_ISCHR(os.stat(path).st_mode)
    except OSError:
        return False


def _hidraw_usb_ids(name):
    """由 /sys/class/hidraw/<name>/device 向上尋 USB 設備,回傳 (idVendor, idProduct)
    (小寫字串);尋無回傳 (None, None)。"""
    p = os.path.realpath(f"/sys/class/hidraw/{name}/device")
    while p and p != "/":
        try:
            with open(os.path.join(p, "idVendor")) as f:
                vendor = f.read().strip().lower()
            with open(os.path.join(p, "idProduct")) as f:
                product = f.read().strip().lower()
            return vendor, product
        except OSError:
            pass
        parent = os.path.dirname(p)
        if parent == p:
            break
        p = parent
    return None, None


def find_light():
    """解析燈之 HID 設備路徑;無燈回傳 None。
    順序:BLYNCLIGHT_DEV 環境變數(須為字符設備) → /dev/blynclight* →
    掃 /dev/hidraw*,按 /sys 之 idVendor/idProduct 比對已知 Embrava 燈。"""
    env = os.environ.get("BLYNCLIGHT_DEV")
    if env and _is_char_device(env):
        return env
    for path in sorted(glob.glob("/dev/blynclight*")):
        if _is_char_device(path):
            return path
    for path in sorted(glob.glob("/dev/hidraw*")):
        vendor, product = _hidraw_usb_ids(os.path.basename(path))
        if (vendor, product) in EMBRAVA_IDS:
            return path
    return None


BONDI_HOST = os.environ.get("BONDI_HOST", "100.127.8.57")
BONDI_USER = os.environ.get("BONDI_USER", "root")
BONDI_SSH_KEY = os.environ.get("BONDI_SSH_KEY", "/var/lib/blynclight/bondi_key")
BONDI_SSH = os.environ.get("BONDI_SSH", "ssh")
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
    """寫燈;成功回傳所用設備路徑,失敗回傳 False。每次寫入皆重新解析設備,
    故重插或重編號後無須重啟即拾回。徑開寫不存在之節點會在 /dev 生一尋常檔,
    致 udev 後不能建符號連結,且寫入永沉於檔中而燈不亮。故先驗其為字符設備。"""
    dev = find_light()
    if dev is None:
        return False
    try:
        with open(dev, "wb") as f:
            f.write(hid_report(rgb, on))
        return dev
    except OSError:
        return False


def run_bondi_cli(*args, timeout=15):
    """於 Bondi 執行 speedify_cli,回傳其 stdout;失敗回傳 None。
    鑰匙未備(BONDI_SSH_KEY 不存)或 SSH 不通時,ssh 以 BatchMode 徑敗,不掛起。"""
    if not os.path.isfile(BONDI_SSH_KEY):
        return None
    try:
        p = subprocess.run(
            [BONDI_SSH, "-i", BONDI_SSH_KEY, "-o", "BatchMode=yes",
             "-o", "ConnectTimeout=5", "-o", "StrictHostKeyChecking=accept-new",
             f"{BONDI_USER}@{BONDI_HOST}", "speedify_cli", *args],
            capture_output=True, text=True, timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if p.returncode != 0:
        return None
    return p.stdout


def bondi_state():
    out = run_bondi_cli("state")
    if out is None:
        return None
    try:
        return json.loads(out).get("state")
    except (json.JSONDecodeError, AttributeError):
        return None


def bondi_active_links():
    """以 Bondi 之 speedify_cli stats 1 計真實上行數;失敗回傳 None。
    取最後一 connection_stats 樣本(stats 1 秒可吐多樣本,加總會重計)。
    真實上行 = connected:true 且 adapter 非 speedify 且 connectionID 非 %proxy/%share。"""
    out = run_bondi_cli("stats", "1", timeout=20)
    if out is None:
        return None
    last = None
    for chunk in out.split("\n\n"):
        chunk = chunk.strip()
        if not chunk:
            continue
        try:
            kind, payload = json.loads(chunk)
        except (json.JSONDecodeError, ValueError):
            continue
        if kind == "connection_stats":
            last = payload
    if last is None:
        return None
    count = 0
    for conn in last.get("connections", []):
        if not conn.get("connected"):
            continue
        if conn.get("adapterID") == "speedify":
            continue
        cid = conn.get("connectionID", "")
        if cid.endswith("%proxy") or cid.endswith("%share"):
            continue
        count += 1
    return count


def decide():
    """回傳 (rgb, blink)；blink 為 True 時以 BLINK_INTERVAL 閃爍。"""
    state = bondi_state()
    if state is None:
        return RED, False  # Bondi 無回應(SSH 不通或鑰匙未備)
    if state in ("CONNECTING", "AUTO_CONNECTING", "LOGGING_IN"):
        return AMBER, True
    if state == "OVERLIMIT":
        return AMBER, False
    if state != "CONNECTED":
        return RED, False  # LOGGED_OUT / DISCONNECTING / UNKNOWN
    links = bondi_active_links()
    if links is None:
        return AMBER, False  # 連線,鏈路數讀不到,未知以琥珀示意
    if links >= 2:
        return BLUE, False
    if links == 1:
        return GREEN, False
    return RED, False  # 已連線但 0 條鏈路,未黏合


def main():
    os.makedirs(STATE_DIR, exist_ok=True)
    if not os.path.isfile(BONDI_SSH_KEY):
        print(f"blynclight: Bondi SSH key missing at {BONDI_SSH_KEY} — light shows red until set up", file=sys.stderr, flush=True)
    current = None  # (rgb, blink)
    blink_on = True
    last_blink = time.monotonic()
    warned_missing = False
    last_dev = None
    while True:
        rgb, blink = decide()
        now = time.monotonic()
        if (rgb, blink) != current:
            current = (rgb, blink)
            blink_on = True
            last_blink = now
            dev = write_light(rgb, True)
            if dev:
                if dev != last_dev:
                    print(f"blynclight: HID device at {dev}", file=sys.stderr, flush=True)
                    last_dev = dev
                warned_missing = False
            elif not warned_missing:
                print("blynclight: no HID device — light not connected?", file=sys.stderr, flush=True)
                warned_missing = True
        elif blink and now - last_blink >= BLINK_INTERVAL:
            blink_on = not blink_on
            last_blink = now
            write_light(rgb, blink_on)
        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()
