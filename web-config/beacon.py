"""EWD104-BT58 BLE 操作层:扫描 / 连接 / AT 指令 / 鉴权 / OTA。供 app.py 调用。"""
import asyncio
from bleak import BleakClient, BleakScanner

NAME_PREFIX = "EWD104-BT58"
EBYTE_SVC_PREFIX = "000001aa"  # 亿佰特标志性服务(短UUID 01AA 的 128 位展开)


# ---------------- 扫描 / 广播包解析 ----------------

def ibeacon_fields(adv):
    """adv 是 AdvertisementData。若是 iBeacon 广播,返回字段 dict;否则 None。"""
    md = adv.manufacturer_data or {}
    data = md.get(0x004C)  # Apple 公司 ID
    if data and len(data) >= 23 and data[0] == 0x02 and data[1] == 0x15:
        u = data[2:18].hex().upper()
        uuid = f"{u[0:8]}-{u[8:12]}-{u[12:16]}-{u[16:20]}-{u[20:32]}"
        return {
            "uuid": uuid,
            "major": int.from_bytes(data[18:20], "big"),
            "minor": int.from_bytes(data[20:22], "big"),
            "power": int.from_bytes(data[22:23], "big", signed=True),
        }
    return None


def is_candidate(adv):
    if (adv.local_name or "").startswith(NAME_PREFIX):
        return True
    if ibeacon_fields(adv):
        return True
    if 0x4542 in (adv.manufacturer_data or {}):  # 亿佰特厂商 ID
        return True
    return False


async def scan(timeout=12.0):
    """扫描并返回候选设备(按 RSSI 排序)。

    用回调累积收集每台设备的所有广播帧(默认 discover() 只留最后一条,
    会漏掉约每 10s 才发一次的亿佰特电量帧)。电量取自亿佰特自定义帧的末字节
    (手册 5.3:0x51=81%)。"""
    disc = {}  # address -> {name, rssi, mfr:{cid:bytes}}

    def cb(device, adv):
        md = adv.manufacturer_data or {}
        nm = adv.local_name or device.name or ""
        apple = md.get(0x004C)
        is_ib = bool(apple) and len(apple) >= 4 and apple[0] == 0x02 and apple[1] == 0x15
        if not (nm.startswith(NAME_PREFIX) or is_ib or 0x4542 in md):
            return
        rec = disc.setdefault(device.address, {"name": nm, "rssi": adv.rssi, "mfr": {}})
        if nm:
            rec["name"] = nm
        if adv.rssi is not None:
            rec["rssi"] = adv.rssi
        for cid, data in md.items():
            cur = rec["mfr"].get(cid)
            if cur is None or len(data) > len(cur):
                rec["mfr"][cid] = data  # 同公司ID保留最长(最完整)

    async with BleakScanner(cb) as _scanner:
        await asyncio.sleep(timeout)

    out = []
    for addr, rec in disc.items():
        mfr = rec["mfr"]
        # iBeacon 帧
        ib = None
        apple = mfr.get(0x004C)
        if apple and len(apple) >= 23 and apple[0] == 0x02 and apple[1] == 0x15:
            u = apple[2:18].hex().upper()
            ib = {
                "uuid": f"{u[0:8]}-{u[8:12]}-{u[12:16]}-{u[16:20]}-{u[20:32]}",
                "major": int.from_bytes(apple[18:20], "big"),
                "minor": int.from_bytes(apple[20:22], "big"),
                "power": int.from_bytes(apple[22:23], "big", signed=True),
            }
        # 电量%:亿佰特把自定义数据接在 iBeacon 帧后面(标准iBeacon为23字节,
        # 超出部分末字节即电池百分比,手册 5.3:0x51=81%)。该扩展帧约每10s发一次。
        battery = None
        if apple and len(apple) > 23:
            battery = apple[-1]
        else:
            for cid, data in mfr.items():
                if cid != 0x004C and data:
                    battery = data[-1]
                    break
        out.append({
            "address": addr,
            "name": rec["name"],
            "rssi": rec["rssi"],
            "ibeacon": ib,
            "battery": battery,
            "mfr": {f"0x{cid:04X}": data.hex().upper() for cid, data in mfr.items()},
        })
    out.sort(key=lambda x: -(x["rssi"] if x["rssi"] is not None else -999))
    return out


# ---------------- OTA 校验 ----------------

def crc16_ccitt(data: bytes, poly=0x1021, init=0xFFFF) -> int:
    """CRC-16/CCITT-FALSE。手册未给多项式,用通用默认,如升级报 crc 错需调整。"""
    crc = init
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ poly) & 0xFFFF if (crc & 0x8000) else (crc << 1) & 0xFFFF
    return crc


# ---------------- 单设备会话 ----------------

class BeaconSession:
    def __init__(self, address, log=print):
        self.address = address
        self.client = None
        self.at_char = None          # AT 配置特征值(默认 66AA)
        self._buf = []               # AT 通知缓冲
        self._log = log

    async def connect(self, require_ebyte=True):
        # macOS: 先扫描拿到设备对象再连,避免直接按地址连接时 CoreBluetooth 缓存未命中报 "not found"
        device = await BleakScanner.find_device_by_address(self.address, timeout=10.0)
        if device is None:
            raise RuntimeError(f"未扫到 {self.address}(设备可能未广播,或被别处连着)")
        self.client = BleakClient(device, timeout=12.0)
        await self.client.connect()
        services = self.client.services
        if require_ebyte and not any(s.uuid.lower().startswith(EBYTE_SVC_PREFIX) for s in services):
            await self.client.disconnect()
            raise RuntimeError("不是亿佰特信标(未发现 01AA 服务)")
        self.at_char = await self._locate_at()
        if not self.at_char:
            await self.client.disconnect()
            raise RuntimeError("未找到 AT 通道(可能已开启鉴权,或被设为不可连接)")
        self._log(f"已连接 {self.address},AT 通道={self.at_char.uuid}")
        return True

    async def _locate_at(self):
        """在所有 写+通知 特征值里找对 'AT' 回 +OK 的那个"""
        cands = [ch for s in self.client.services for ch in s.characteristics
                 if "write" in ch.properties and "notify" in ch.properties]

        def cb(sender, data):
            self._buf.append(data.decode("ascii", errors="replace"))

        for ch in cands:
            self._buf.clear()
            try:
                await self.client.start_notify(ch.uuid, cb)
            except Exception:
                continue
            try:
                await self.client.write_gatt_char(ch.uuid, b"AT", response=True)
            except Exception:
                continue
            await asyncio.sleep(1.0)
            if "+OK" in "".join(self._buf):
                return ch
            try:
                await self.client.stop_notify(ch.uuid)
            except Exception:
                pass
        return None

    async def at(self, cmd: str, wait: float = 1.0):
        """发送一条 AT 指令,返回收到的所有回应行(已 strip、去空行)"""
        if not self.at_char:
            raise RuntimeError("未连接")
        self._buf.clear()
        self._log(f">> {cmd}")
        await self.client.write_gatt_char(self.at_char.uuid, cmd.encode("ascii"), response=True)
        await asyncio.sleep(wait)
        text = "".join(self._buf)
        lines = [l.strip() for l in text.split("\n") if l.strip()]
        self._log("<< " + (" | ".join(lines) if lines else "(无应答)"))
        return lines

    async def auth(self, key: str):
        """用户鉴权:把 ASCII 密钥写进只写特征值 BBAA"""
        ch = None
        for s in self.client.services:
            for c in s.characteristics:
                if c.uuid.lower().endswith("0000bbaa-0000-1000-8000-00805f9b34fb"):
                    ch = c
        if not ch:
            raise RuntimeError("未找到鉴权特征值 BBAA")
        self._log(">> AUTH 密钥写入 BBAA")
        await self.client.write_gatt_char(ch.uuid, key.encode("ascii"), response=True)
        return True

    def is_connected(self) -> bool:
        try:
            return bool(self.client and self.client.is_connected)
        except Exception:
            return False

    async def read_char(self, uuid: str) -> bytes:
        if not self.client:
            raise RuntimeError("未连接")
        data = await self.client.read_gatt_char(uuid)
        self._log(f">> READ {uuid[-12:-8]} -> {data.hex().upper()} ({len(data)}B)")
        return data

    def list_channels(self):
        try:
            out = []
            for s in self.client.services:
                for c in s.characteristics:
                    out.append({"uuid": c.uuid, "props": list(c.properties)})
            return out
        except Exception as e:
            self._log(f"list_channels 失败(连接可能已掉线): {e}")
            return []

    async def ota(self, fw: bytes, ota_char_uuid: str, progress):
        """OTA 升级:AT+OTA → 写 preamble → 等 E108 ready → 分包发 bin"""
        if not self.at_char:
            raise RuntimeError("未连接")
        await self.at("AT+OTA")
        buf = []

        def cb(sender, data):
            buf.append(data.decode("ascii", errors="replace"))

        await self.client.start_notify(ota_char_uuid, cb)
        try:
            crc = crc16_ccitt(fw)
            preamble = f"preamble-ready:1,size:{len(fw)},crc:{crc:04x}"
            self._log(f">> OTA {preamble}")
            buf.clear()
            await self.client.write_gatt_char(ota_char_uuid, preamble.encode("ascii"), response=True)
            ready = False
            for _ in range(25):  # 最多等约 5 秒
                await asyncio.sleep(0.2)
                if "E108 ready" in "".join(buf):
                    ready = True
                    break
            self._log(f"<< OTA {'收到 E108 ready' if ready else '未收到 E108 ready(通道可能不对)'}")
            self._log(f">> 开始传输 {len(fw)} 字节 ...")
            step = 512
            for off in range(0, len(fw), step):
                chunk = fw[off:off + step]
                await self.client.write_gatt_char(ota_char_uuid, chunk, response=True)
                progress(off + len(chunk), len(fw))
                await asyncio.sleep(0.02)
            self._log(">> 传输完成,等待设备复位(LED 闪两次 = 成功)")
        finally:
            try:
                await self.client.stop_notify(ota_char_uuid)
            except Exception:
                pass

    async def disconnect(self):
        if self.client:
            try:
                await self.client.disconnect()
            except Exception:
                pass
        self._log(f"已断开 {self.address}")
