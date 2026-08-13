"""EWD104-BT58 Web 配置工具后端。

运行: ./venv/bin/python app.py   然后浏览器访问 http://localhost:8000
"""
import asyncio
import json
import time
from collections import deque
from datetime import datetime
from pathlib import Path

from bleak import BleakScanner
from fastapi import FastAPI, WebSocket, WebSocketDisconnect, HTTPException, UploadFile, File, Form
from fastapi.responses import FileResponse

import beacon
from beacon import BeaconSession

app = FastAPI(title="EWD104-BT58 配置工具")

INDEX = Path(__file__).parent / "static" / "index.html"

sessions: dict[str, BeaconSession] = {}   # address -> 会话(可同时连多台)
ble_lock = asyncio.Lock()                 # BLE 操作串行化(CoreBluetooth 不适合并发)
logs = deque(maxlen=500)
ws_clients: set[WebSocket] = set()
battery_cache: dict[str, int] = {}        # address -> 电量%(会话级:电量帧稀疏,抓到一次后续稳定显示)
battery_ts: dict[str, float] = {}         # address -> 电量上次"实时抓到扫描回复包"的时间戳(用于显示新鲜度)
name_cache: dict[str, str] = {}           # address -> 权威设备名(连接时 AT+NAME? 读得,覆盖 macOS 缓存的旧名)
live_devices: dict[str, dict] = {}        # address -> 最新设备信息(后台实时扫描维护)
live_wanted = False                       # 用户是否希望开启实时扫描(连接时临时暂停后据此恢复)


async def _broadcast(line: str):
    payload = json.dumps({"type": "log", "msg": line})
    dead = set()
    for ws in ws_clients:
        try:
            await ws.send_text(payload)
        except Exception:
            dead.add(ws)
    ws_clients.difference_update(dead)


def log(msg: str):
    line = f"[{datetime.now().strftime('%H:%M:%S')}] {msg}"
    logs.append(line)
    try:
        asyncio.get_running_loop().create_task(_broadcast(line))
    except RuntimeError:  # 无运行中事件循环(如启动前),仅入缓冲,不广播
        pass


# ---------------- 页面 ----------------

@app.get("/")
async def root():
    return FileResponse(INDEX)


# ---------------- REST ----------------

def _parse_apple(apple: bytes):
    """解析 Apple(0x004C)厂商数据,返回 (ibeacon, battery)"""
    if apple and len(apple) >= 23 and apple[0] == 0x02 and apple[1] == 0x15:
        u = apple[2:18].hex().upper()
        ib = {"uuid": f"{u[0:8]}-{u[8:12]}-{u[12:16]}-{u[16:20]}-{u[20:32]}",
              "major": int.from_bytes(apple[18:20], "big"),
              "minor": int.from_bytes(apple[20:22], "big"),
              "power": int.from_bytes(apple[22:23], "big", signed=True)}
        bat = apple[-1] if len(apple) > 23 else None  # 扩展帧末字节=电池%
        return ib, bat
    return None, None


def _merge_adv(addr, dev, adv):
    """把一次扫描发现的设备合并进 live_devices(名字取最新广播值,空则沿用上次)"""
    md = adv.manufacturer_data or {}
    apple = md.get(0x004C)
    nm = adv.local_name or dev.name or ""
    ib, bat = _parse_apple(apple)
    # 候选过滤(在取电量前,避免给无关设备瞎算电量):名字含 EWD104 / 是 iBeacon / 亿佰特厂商ID
    if not (nm.startswith("EWD104") or ib or 0x4542 in md or 0x1816 in md):
        return
    # 电量:macOS 合并式(apple 扩展帧末字节) 或 Windows/Linux 独立 ebyte 条目(末字节)
    if bat is None:
        for cid, data in md.items():
            if cid != 0x004C and data:
                bat = data[-1]
                break
    if bat is not None:
        bat = max(0, min(100, bat))       # 满电时 ADC 可能略超 100(如 101),夹到 0~100
    prev = live_devices.get(addr, {})
    name = name_cache.get(addr) or (nm if nm else prev.get("name", ""))  # 优先权威名,否则最新广播名
    fresh_bat = bat is not None
    if bat is None:
        bat = prev.get("battery")
    if fresh_bat:                       # 本次扫描回复包带了电量 = 实时抓到,记时间戳
        battery_cache[addr] = bat
        battery_ts[addr] = time.time()
    elif addr in battery_cache:
        bat = battery_cache[addr]
    live_devices[addr] = {
        "address": addr, "name": name, "rssi": adv.rssi,
        "ibeacon": ib, "battery": bat, "ts": time.time(),
    }


live_task = None  # 后台扫描协程


def _live_running():
    return live_task is not None and not live_task.done()


async def _live_loop():
    """后台持续扫描:循环 discover 合并结果。
    窗口取 5s:macOS 对过短的反复扫描不发扫描回复包(SCAN_RSP,含电量),
    稍长的连续窗口才能稳定拿到。比 BleakScanner.start()+回调 在 macOS 上更稳、能拿到名字。"""
    last_err = None
    while live_wanted:
        try:
            res = await BleakScanner.discover(timeout=5.0, return_adv=True)
            for addr, (dev, adv) in res.items():
                _merge_adv(addr, dev, adv)
            last_err = None
        except asyncio.CancelledError:
            raise
        except Exception as e:
            msg = str(e)
            if msg != last_err:          # 同一错误只记一次(如"蓝牙未开"),避免刷屏
                log(f"实时扫描异常(每5秒重试,蓝牙开了会自动恢复): {msg}")
                last_err = msg
            await asyncio.sleep(5)


async def _ensure_live():
    global live_task
    if live_task is None or live_task.done():
        live_task = asyncio.create_task(_live_loop())


async def _stop_live():
    global live_task
    if live_task is not None:
        live_task.cancel()
        try:
            await live_task
        except (asyncio.CancelledError, Exception):  # CancelledError 是 BaseException,需单独捕获
            pass
        live_task = None


@app.post("/api/scan/start")
async def api_scan_start():
    global live_wanted
    live_wanted = True
    await _ensure_live()
    log("实时扫描已开始")
    return {"running": True}


@app.post("/api/scan/stop")
async def api_scan_stop():
    global live_wanted
    live_wanted = False
    await _stop_live()
    log("实时扫描已停止")
    return {"running": False}


@app.get("/api/scan")
async def api_scan():
    """返回 live_devices 快照(非阻塞),剔除 30s 未见的设备;电量附带新鲜度(秒)"""
    now = time.time()
    devs = []
    for d in live_devices.values():
        if now - d.get("ts", 0) >= 30:
            continue
        dev = {k: v for k, v in d.items() if k != "ts"}
        dev["battery_age_s"] = int(now - battery_ts[d["address"]]) if d["address"] in battery_ts else None
        devs.append(dev)
    devs.sort(key=lambda x: -(x["rssi"] if x["rssi"] is not None else -999))
    running = live_task is not None and not live_task.done()
    return {"devices": devs, "running": running}


@app.post("/api/connect")
async def api_connect(payload: dict):
    address = payload.get("address")
    if not address:
        raise HTTPException(400, "缺少 address")
    resume_live = live_wanted and _live_running()
    try:
        async with ble_lock:
            if _live_running():            # 连接前暂停实时扫描,避免抢蓝牙
                await _stop_live()
            sess = sessions.get(address)
            if sess and not sess.is_connected():  # 旧连接已掉线,丢弃后重连
                log(f"{address} 旧连接已失效,重新连接")
                sessions.pop(address, None)
                try:
                    await sess.disconnect()
                except Exception:
                    pass
                sess = None
            if sess:  # 仍连着,直接重读
                params = await _read_all(sess)
                result = {"address": address, "params": params, "channels": sess.list_channels()}
            else:
                sess = BeaconSession(address, log=log)
                try:
                    await sess.connect()
                except Exception as e:
                    log(f"连接失败 {address}: {e}")
                    raise HTTPException(400, str(e))
                sessions[address] = sess
                params = await _read_all(sess)
                result = {"address": address, "params": params, "channels": sess.list_channels()}
        nm = _val(params, "name")
        if nm:
            name_cache[address] = nm            # 连接读到权威名,覆盖 macOS 缓存的旧名
        return result
    finally:
        if resume_live:                      # 连完恢复实时扫描
            await _ensure_live()


def _val(params, key):
    """从 AT 查询返回行里取值(如 ['+NAME=xxx','+OK'] -> 'xxx')"""
    for l in (params.get(key) or []):
        if l.startswith("+OK") or l.startswith("+ERR"):
            continue
        i = l.find("=")
        return l[i + 1:] if i >= 0 else l
    return ""


async def _read_all(sess: BeaconSession):
    out = {}
    for key, cmd in [
        ("name", "AT+NAME?"), ("mac", "AT+MAC?"), ("version", "AT+VERSION?"),
        ("rssi", "AT+RSSI?"), ("mode", "AT+MODE?"), ("power", "AT+POWER?"),
        ("ads", "AT+ADS?"), ("beacon", "AT+BEACON?"), ("sensorcycle", "AT+SENSORCYCLE?"),
    ]:
        try:
            out[key] = await sess.at(cmd)
        except Exception as e:
            out[key] = [f"(出错: {e})"]
    return out


@app.post("/api/disconnect")
async def api_disconnect(payload: dict):
    address = payload.get("address")
    sess = sessions.pop(address, None)
    if sess:
        async with ble_lock:
            await sess.disconnect()
    return {"ok": True}


@app.post("/api/auth")
async def api_auth(payload: dict):
    address = payload.get("address")
    key = payload.get("key", "")
    sess = sessions.get(address)
    if not sess:
        raise HTTPException(400, "设备未连接")
    async with ble_lock:
        await sess.auth(key)
    return {"ok": True}


@app.post("/api/at")
async def api_at(payload: dict):
    """自由发送任意 AT 指令"""
    address = payload.get("address")
    cmd = (payload.get("cmd") or "").strip()
    sess = sessions.get(address)
    if not sess:
        raise HTTPException(400, "设备未连接")
    if not cmd:
        raise HTTPException(400, "缺少 cmd")
    async with ble_lock:
        lines = await sess.at(cmd)
    return {"lines": lines}


@app.post("/api/read")
async def api_read(payload: dict):
    """读取指定特征值的当前值(需已连接)"""
    address = payload.get("address")
    uuid = (payload.get("uuid") or "").strip().lower()
    sess = sessions.get(address)
    if not sess or not sess.is_connected():
        raise HTTPException(400, "设备未连接")
    if not uuid:
        raise HTTPException(400, "缺少 uuid")
    async with ble_lock:
        try:
            data = await sess.read_char(uuid)
        except Exception as e:
            log(f"读取 {uuid} 失败: {e}")
            raise HTTPException(400, str(e))
    return {"hex": data.hex().upper(), "len": len(data)}


@app.post("/api/ota")
async def api_ota(address: str = Form(...), channel: str = Form(...), file: UploadFile = File(...)):
    sess = sessions.get(address)
    if not sess:
        raise HTTPException(400, "设备未连接")
    data = await file.read()
    log(f"OTA 收到固件 {file.filename} ({len(data)} 字节),通道 {channel}")

    def progress(done, total):
        pct = done * 100 // total if total else 0
        log(f"OTA {done}/{total} {pct}%")

    async with ble_lock:
        try:
            await sess.ota(data, channel, progress)
        except Exception as e:
            log(f"OTA 失败: {e}")
            raise HTTPException(400, str(e))
    return {"ok": True, "size": len(data)}


@app.get("/api/status")
async def api_status():
    return {"connected": list(sessions.keys())}


# ---------------- WebSocket:实时日志 ----------------

@app.websocket("/ws")
async def ws_endpoint(websocket: WebSocket):
    await websocket.accept()
    ws_clients.add(websocket)
    try:
        await websocket.send_text(json.dumps({"type": "hello", "connected": list(sessions.keys())}))
        for l in list(logs):
            await websocket.send_text(json.dumps({"type": "log", "msg": l}))
        while True:
            await websocket.receive_text()  # 保活,忽略上行
    except WebSocketDisconnect:
        pass
    finally:
        ws_clients.discard(websocket)


if __name__ == "__main__":
    import uvicorn
    log("服务启动: http://localhost:8001")
    uvicorn.run(app, host="127.0.0.1", port=8001, log_level="info")
