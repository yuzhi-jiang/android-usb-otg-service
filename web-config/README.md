# EWD104-BT58 Web 配置工具

本地 Python(bleak)服务 + 网页,用于快捷配置亿佰特 EWD104-BT58 系列蓝牙信标:
扫描、连接、读取/修改参数、复位/恢复出厂、OTA 升级、鉴权,带实时 AT 日志。
可同时连接并管理多台设备。任意浏览器可用(Chrome/Safari/Edge)。

## 运行

### macOS
```bash
cd web-config
python3 -m venv venv
./venv/bin/pip install -r requirements.txt
./venv/bin/python app.py
```

### Windows
```cmd
cd web-config
python -m venv venv
venv\Scripts\pip install -r requirements.txt
venv\Scripts\python app.py
```

浏览器打开 <http://localhost:8001>(端口在 `app.py` 末尾 `uvicorn.run(..., port=8001)` 改)

## 使用流程

1. 打开页面**自动开始实时扫描**,设备列表每秒刷新(名字/RSSI/电量实时)
2. 点某台 **连接并读取** → 出现配置面板(NAME/MAC/MODE/POWER/ADS/BEACON/加密/鉴权…)
3. 改参数 → 点对应 **写入**;或用 **自由 AT** 发任意指令(如 `AT+EDDYSTONE=...`)
4. **OTA 升级**:选固件 .bin → 选通道(默认 77AA,收不到 E108 ready 改 88AA)→ 开始升级,看进度条
5. 若设备开了鉴权,先在"用户鉴权"写密钥,再发 AT

## 电量读取(重要,平台差异)

电量在信标的**扫描回复包(SCAN_RSP)**里(手册 5.3,末字节=电池%),工具自动解析并显示新鲜度(`97% · 刚刚` / `Ns前` / `缓存`):

- **Windows / Linux**:**稳定**。扫描回复包正常投递,电量能持续读到;且**直接显示真实 MAC**,识别设备最省事。**推荐在 Windows 上跑。**
- **macOS**:**不稳定**。macOS CoreBluetooth 会把设备缓存、之后基本不再投递 SCAN_RSP,电量"时有时无"。这是 macOS 系统限制,软件绕不过。Mac 上靠首次发现的运气 + 会话级缓存撑着。

> 想要"边当 iBeacon 边稳定读电量",需要设备把电量放进 ADV 广播包的固件(问亿佰特),或读 Eddystone-TLM(但 `AT+MODE=3` 会让设备暂时不再是 iBeacon,见手册 5.2.9/5.2.14)。

## 说明 / 已知限制

- macOS 隐藏真实 MAC,面板 MAC 由 `AT+MAC?` 读出(对照机身二维码区分设备);Windows 直接显示真实 MAC
- BLE 操作在后端串行执行(同一时刻一个);OTA 期间其他操作会排队
- OTA 的 CRC16 手册未给多项式,代码按通用 CCITT-FALSE 计算;若设备报 crc 错,需在 `beacon.crc16_ccitt` 调整
- 服务仅监听 127.0.0.1,只能本机访问;如需远程访问改 `app.py` 的 host(注意安全)

## 文件

- `beacon.py` — BLE 操作层(扫描/连接/AT/鉴权/OTA)
- `app.py` — FastAPI 后端(REST + WebSocket + 后台实时扫描 + 电量解析(Mac/Win 通用))
- `static/index.html` — 配置界面
