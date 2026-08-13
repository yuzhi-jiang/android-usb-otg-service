#!/usr/bin/env python3
"""
EWD104-BT58 BLE 信标 macOS 测试脚本 (Python + bleak / CoreBluetooth)

默认运行: 扫描 → 自动找出所有亿佰特信标 → 逐台连接读基本信息
直连模式: python ewd104_ble_test.py <address>   # 跳过扫描,直接连指定地址

识别策略:
  扫描阶段挑出 候选设备 = iBeacon格式(0x004C+0215) 或 名字以 EWD104-BT58 开头
  连接阶段验证 是否含 亿佰特标志性服务 01AA;不是就跳过(不误伤别人的 iBeacon)
  macOS 隐藏真实 MAC,真实 MAC 由 AT+MAC? 读出,可对照机身二维码区分多台设备

依赖:  pip install bleak
"""

import asyncio
import sys
from bleak import BleakClient, BleakScanner

NAME_PREFIX = "EWD104-BT58"
EBYTE_SERVICE_PREFIX = "000001aa"  # 亿佰特标志性服务(短 UUID 01AA 的 128 位展开前缀)

QUERIES = [
    "AT",
    "AT+NAME?",
    "AT+MAC?",
    "AT+VERSION?",
    "AT+RSSI?",
    "AT+MODE?",
    "AT+POWER?",
    "AT+ADS?",
    "AT+BEACON?",
    "AT+SENSORCYCLE?",
]


# ---------------- 扫描 / 广播包解析 ----------------

def _hex(b):
    return b.hex().upper() if b else ""


def ibeacon_fields(adv):
    """若 adv 是 iBeacon 广播,返回 (uuid, major, minor, power);否则 None"""
    md = adv.manufacturer_data or {}
    data = md.get(0x004C)
    if data and len(data) >= 23 and data[0] == 0x02 and data[1] == 0x15:
        u = data[2:18].hex().upper()
        uuid = f"{u[0:8]}-{u[8:12]}-{u[12:16]}-{u[16:20]}-{u[20:32]}"
        major = int.from_bytes(data[18:20], "big")
        minor = int.from_bytes(data[20:22], "big")
        power = int.from_bytes(data[22:23], "big", signed=True)
        return uuid, major, minor, power
    return None


def is_candidate(adv):
    """iBeacon / 名字匹配 / 亿佰特厂商ID(0x4542) 任一命中即为候选"""
    if (adv.local_name or "").startswith(NAME_PREFIX):
        return True
    if ibeacon_fields(adv):
        return True
    if 0x4542 in (adv.manufacturer_data or {}):
        return True
    return False


async def scan_candidates(timeout=8.0):
    results = await BleakScanner.discover(timeout=timeout, return_adv=True)
    items = []
    for addr, (dev, adv) in results.items():
        if not is_candidate(adv):
            continue
        items.append((addr, adv.local_name or dev.name or "", adv.rssi, adv))
    items.sort(key=lambda x: -(x[2] if x[2] is not None else -999))
    return items


# ---------------- 连接 / AT 测试 ----------------

def is_ebyte_device(client):
    return any(s.uuid.lower().startswith(EBYTE_SERVICE_PREFIX) for s in client.services)


def dump_services(client):
    for svc in client.services:
        print(f"    服务 {svc.uuid}")
        for ch in svc.characteristics:
            print(f"      特征 {ch.uuid}  [{','.join(ch.properties)}]")


def find_at_candidates(client):
    out = []
    for svc in client.services:
        for ch in svc.characteristics:
            if "write" in ch.properties and "notify" in ch.properties:
                out.append(ch)
    return out


async def locate_at_channel(client):
    candidates = find_at_candidates(client)
    inbox = []
    for ch in candidates:
        inbox.clear()

        def cb(sender, data, _inbox=inbox):
            _inbox.append(data.decode("ascii", errors="replace"))

        try:
            await client.start_notify(ch.uuid, cb)
        except Exception:
            continue
        await client.write_gatt_char(ch.uuid, b"AT", response=True)
        await asyncio.sleep(1.0)
        try:
            await client.stop_notify(ch.uuid)
        except Exception:
            pass
        if "+OK" in "".join(inbox):
            return ch
    return None


async def run_queries(client, at_ch):
    inbox = []

    def cb(sender, data):
        inbox.append(data.decode("ascii", errors="replace"))

    await client.start_notify(at_ch.uuid, cb)
    for cmd in QUERIES:
        inbox.clear()
        await client.write_gatt_char(at_ch.uuid, cmd.encode("ascii"), response=True)
        await asyncio.sleep(1.0)
        reply = " ".join(s.strip() for s in inbox) if inbox else "(无应答)"
        print(f"    {cmd:<18}-> {reply}")
    await client.stop_notify(at_ch.uuid)


async def test_one(address, label, rssi, require_ebyte):
    head = f"=== {label}  address={address}"
    if rssi is not None:
        head += f"  RSSI={rssi}"
    print(f"\n{head} ===")
    try:
        async with BleakClient(address, timeout=12.0) as client:
            if require_ebyte and not is_ebyte_device(client):
                print("  -> 不是亿佰特信标(无 01AA 服务),跳过")
                return False
            print("  已连接,服务/特征值:")
            dump_services(client)
            at_ch = await locate_at_channel(client)
            if at_ch is None:
                print("  !! 未定位到 AT 通道(可能开启鉴权或不可连接)")
                return True
            print(f"  AT 通道: {at_ch.uuid}")
            await run_queries(client, at_ch)
            return True
    except Exception as e:
        print(f"  连接/测试失败: {e}")
        return False


async def main():
    print("扫描 8 秒,寻找 EWD104-BT58 / iBeacon 候选 ...")
    items = await scan_candidates(8.0)
    if not items:
        print("未发现候选设备。请确认两台信标都已上电、靠近电脑。")
        return
    print(f"发现 {len(items)} 个候选:")
    for addr, name, rssi, adv in items:
        ib = ibeacon_fields(adv)
        tag = f"iBeacon UUID={ib[0]} major={ib[1]} minor={ib[2]} power={ib[3]}dBm" if ib else "(非iBeacon)"
        print(f"  {name!r:<20} RSSI={str(rssi):>4}  {addr}  {tag}")

    found = 0
    for addr, name, rssi, adv in items:
        ok = await test_one(addr, name or "(iBeacon)", rssi, require_ebyte=True)
        if ok:
            found += 1
    print(f"\n完成:共确认 {found} 台亿佰特信标。")


if __name__ == "__main__":
    if len(sys.argv) > 1:
        asyncio.run(test_one(sys.argv[1], "(direct)", None, require_ebyte=False))
    else:
        asyncio.run(main())
