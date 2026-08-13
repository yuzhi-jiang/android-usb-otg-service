import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

// ---------------- UUID ----------------
final Guid atCharGuid = Guid('000066aa-0000-1000-8000-00805f9b34fb');
final Guid otaCharGuid77 = Guid('000077aa-0000-1000-8000-00805f9b34fb');
final Guid otaCharGuid88 = Guid('000088aa-0000-1000-8000-00805f9b34fb');
final Guid authCharGuid = Guid('0000bbaa-0000-1000-8000-00805f9b34fb');

/// 提取 Guid 的 16 位短码(如 77AA / 88AA),兼容 flutter_blue_plus 的短/长两种 toString 格式
String guidShort(Guid g) {
  final s = g.toString().toUpperCase().replaceAll('-', '');
  return s.length >= 8 ? s.substring(4, 8) : s;
}

// ---------------- 日志 ----------------
class AppLog extends ChangeNotifier {
  final List<String> lines = [];
  void add(String s) {
    lines.add('[${DateTime.now().toIso8601String().substring(11, 19)}] $s');
    if (lines.length > 500) lines.removeRange(0, lines.length - 500);
    notifyListeners();
  }
}
final AppLog appLog = AppLog();
void log(String s) => appLog.add(s);

// ---------------- 解析 ----------------
Map<String, dynamic>? parseIBeacon(List<int> d) {
  if (d.length >= 23 && d[0] == 0x02 && d[1] == 0x15) {
    String hex(List<int> xs) =>
        xs.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join();
    final u = hex(d.sublist(2, 18));
    return {
      'uuid':
          '${u.substring(0, 8)}-${u.substring(8, 12)}-${u.substring(12, 16)}-${u.substring(16, 20)}-${u.substring(20, 32)}',
      'major': (d[18] << 8) | d[19],
      'minor': (d[20] << 8) | d[21],
      'power': d[22].toSigned(8),
    };
  }
  return null;
}

int? parseBattery(Map<int, List<int>> md) {
  final apple = md[0x004c];
  if (apple != null && apple.length > 23) return apple.last.clamp(0, 100);
  for (final cid in md.keys) {
    if (cid != 0x004c) {
      final d = md[cid]!;
      if (d.isNotEmpty) return d.last.clamp(0, 100);
    }
  }
  return null;
}

bool isCandidate(String name, Map<String, dynamic>? ib, Map<int, List<int>> md) {
  return name.startsWith('EWD104') ||
      ib != null ||
      md.containsKey(0x4542) ||
      md.containsKey(0x1816);
}

String valOf(List<String>? lines) {
  for (final l in lines ?? const []) {
    if (l.startsWith('+OK') || l.startsWith('+ERR')) continue;
    final i = l.indexOf('=');
    return i >= 0 ? l.substring(i + 1) : l;
  }
  return '';
}

// ---------------- 设备模型 ----------------
class Beacon {
  final String address;
  String name;
  int? rssi;
  Map<String, dynamic>? ibeacon;
  int? battery;
  DateTime? batteryTs;
  DateTime lastSeen = DateTime.now();
  Beacon({required this.address, this.name = ''});
}

// ---------------- 服务 ----------------
class BleService extends ChangeNotifier {
  final Map<String, Beacon> _devs = {};
  bool scanning = false;
  StreamSubscription? _sub;

  List<Beacon> devices() {
    final now = DateTime.now();
    final list = _devs.values
        .where((b) => now.difference(b.lastSeen).inSeconds < 30)
        .toList();
    list.sort((a, b) => (b.rssi ?? -999).compareTo(a.rssi ?? -999));
    return list;
  }

  Future<void> startScan() async {
    if (scanning) return;
    _devs.clear();
    notifyListeners();
    _sub = FlutterBluePlus.scanResults.listen(_onResults);
    await FlutterBluePlus.startScan();
    scanning = true;
    notifyListeners();
    log('实时扫描已开始');
  }

  Future<void> stopScan() async {
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    await _sub?.cancel();
    _sub = null;
    scanning = false;
    notifyListeners();
    log('实时扫描已停止');
  }

  void _onResults(List<ScanResult> results) {
    final now = DateTime.now();
    bool changed = false;
    for (final r in results) {
      final md = r.advertisementData.manufacturerData;
      final name = r.advertisementData.localName ?? r.device.platformName;
      final ib = parseIBeacon(md[0x004c] ?? const []);
      if (!isCandidate(name, ib, md)) continue;
      final b = _devs[r.device.remoteId.str] ??
          Beacon(address: r.device.remoteId.str, name: name);
      if (name.isNotEmpty) b.name = name;
      b.rssi = r.rssi;
      if (ib != null) b.ibeacon = ib;
      b.lastSeen = now;
      final fb = parseBattery(md);
      if (fb != null) {
        b.battery = fb;
        b.batteryTs = now;
      }
      _devs[b.address] = b;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  Future<Connection> connect(String deviceId) async {
    final dev = BluetoothDevice.fromId(deviceId);
    await dev.connect(
        license: License.nonprofit, timeout: const Duration(seconds: 15));
    final c = Connection(dev);
    await c.setup();
    return c;
  }
}

final BleService ble = BleService();

// ---------------- 单设备连接 ----------------
class Connection extends ChangeNotifier {
  final BluetoothDevice device;
  List<BluetoothService> services = [];
  BluetoothCharacteristic? _atChar;
  StreamSubscription? _atSub;
  final List<int> _buf = [];
  bool _busy = false;
  Map<String, List<String>> params = {};

  Connection(this.device);

  List<Guid> get otaChannelGuids {
    final out = <Guid>[];
    for (final s in services) {
      for (final c in s.characteristics) {
        if (c.uuid == otaCharGuid77 || c.uuid == otaCharGuid88) out.add(c.uuid);
      }
    }
    return out;
  }

  Future<void> setup() async {
    log('连接 ${device.remoteId.str} ...');
    services = await device.discoverServices();
    for (final s in services) {
      for (final c in s.characteristics) {
        if (c.properties.write && c.properties.notify) {
          try {
            await c.setNotifyValue(true);
            if (await _probe(c, 'AT')) {
              _atChar = c;
              break;
            }
            await c.setNotifyValue(false);
          } catch (_) {}
        }
      }
      if (_atChar != null) break;
    }
    if (_atChar == null) {
      log('未找到 AT 通道');
      throw Exception('未找到 AT 通道(可能开启鉴权/不可连接)');
    }
    _atSub = _atChar!.onValueReceived.listen((v) => _buf.addAll(v));
    params = await readAll();
    log('已连接,AT 通道 ${_atChar!.uuid},参数读取完成');
    notifyListeners();
  }

  Future<bool> _probe(BluetoothCharacteristic c, String cmd) async {
    final List<int> b = [];
    final sub = c.onValueReceived.listen((v) => b.addAll(v));
    try {
      await c.write(utf8.encode(cmd), withoutResponse: false);
      await Future.delayed(const Duration(seconds: 1));
      return utf8.decode(b, allowMalformed: true).contains('+OK');
    } catch (_) {
      return false;
    } finally {
      await sub.cancel();
    }
  }

  Future<List<String>> at(String cmd,
      {Duration wait = const Duration(seconds: 1)}) async {
    if (_atChar == null) throw Exception('未连接');
    while (_busy) await Future.delayed(const Duration(milliseconds: 50));
    _busy = true;
    try {
      _buf.clear();
      log('>> $cmd');
      await _atChar!.write(utf8.encode(cmd), withoutResponse: false);
      await Future.delayed(wait);
      final text = utf8.decode(_buf, allowMalformed: true);
      final lines =
          text.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
      log('<< ${lines.isEmpty ? '(无应答)' : lines.join(' | ')}');
      return lines;
    } finally {
      _busy = false;
    }
  }

  Future<Map<String, List<String>>> readAll() async {
    final out = <String, List<String>>{};
    const cmds = <(String, String)>[
      ('name', 'AT+NAME?'), ('mac', 'AT+MAC?'), ('version', 'AT+VERSION?'),
      ('rssi', 'AT+RSSI?'), ('mode', 'AT+MODE?'), ('power', 'AT+POWER?'),
      ('ads', 'AT+ADS?'), ('beacon', 'AT+BEACON?'), ('sensorcycle', 'AT+SENSORCYCLE?'),
    ];
    for (final (k, c) in cmds) {
      try {
        out[k] = await at(c);
      } catch (_) {
        out[k] = [];
      }
    }
    return out;
  }

  Future<void> writeAuth(String key) async {
    BluetoothCharacteristic? c;
    for (final s in services) {
      for (final ch in s.characteristics) {
        if (ch.uuid == authCharGuid) {
          c = ch;
          break;
        }
      }
    }
    if (c == null) throw Exception('未找到鉴权特征 BBAA');
    log('>> AUTH 密钥写入 BBAA');
    await c.write(utf8.encode(key), withoutResponse: false);
  }

  Future<void> ota(List<int> firmware, Guid otaGuid,
      void Function(int done, int total) progress) async {
    BluetoothCharacteristic? oc;
    for (final s in services) {
      for (final ch in s.characteristics) {
        if (ch.uuid == otaGuid) {
          oc = ch;
          break;
        }
      }
      if (oc != null) break;
    }
    if (oc == null) throw Exception('未找到 OTA 通道');
    await at('AT+OTA');
    await oc.setNotifyValue(true);
    final List<int> b = [];
    final sub = oc.onValueReceived.listen((v) => b.addAll(v));
    try {
      final crc = _crc16(firmware);
      final preamble = utf8.encode(
          'preamble-ready:1,size:${firmware.length},crc:${crc.toRadixString(16).padLeft(4, '0')}');
      log('>> OTA ${utf8.decode(preamble)}');
      b.clear();
      await oc.write(preamble, withoutResponse: false);
      bool ready = false;
      for (int i = 0; i < 25; i++) {
        await Future.delayed(const Duration(milliseconds: 200));
        if (utf8.decode(b, allowMalformed: true).contains('E108 ready')) {
          ready = true;
          break;
        }
      }
      log('OTA ready=$ready');
      for (int off = 0; off < firmware.length; off += 512) {
        final end = (off + 512 > firmware.length) ? firmware.length : off + 512;
        final chunk = firmware.sublist(off, end);
        await oc.write(Uint8List.fromList(chunk), withoutResponse: false);
        progress(off + chunk.length, firmware.length);
        await Future.delayed(const Duration(milliseconds: 20));
      }
      log('OTA 传输完成,等待设备复位(LED 闪两次=成功)');
    } finally {
      await sub.cancel();
    }
  }

  int _crc16(List<int> data, {int poly = 0x1021, int init = 0xffff}) {
    int crc = init;
    for (final b in data) {
      crc ^= b << 8;
      for (int i = 0; i < 8; i++) {
        crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ poly) & 0xffff : (crc << 1) & 0xffff;
      }
    }
    return crc;
  }

  Future<void> disconnect() async {
    await _atSub?.cancel();
    try {
      await device.disconnect();
    } catch (_) {}
    log('已断开 ${device.remoteId.str}');
  }
}

// ---------------- 日志面板 ----------------
class LogPanel extends StatefulWidget {
  final double height;
  const LogPanel({super.key, this.height = 200});
  @override
  State<LogPanel> createState() => _LogPanelState();
}

class _LogPanelState extends State<LogPanel> {
  final ScrollController _ctrl = ScrollController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appLog,
      builder: (_, __) {
        final ls = appLog.lines;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_ctrl.hasClients) _ctrl.jumpTo(_ctrl.position.maxScrollExtent);
        });
        return Container(
          color: const Color(0xFF0B0D11),
          child: ls.isEmpty
              ? const Center(child: Text('日志', style: TextStyle(color: Colors.grey, fontSize: 12)))
              : ListView.builder(
                  controller: _ctrl,
                  padding: const EdgeInsets.all(8),
                  itemCount: ls.length,
                  itemBuilder: (_, i) {
                    final l = ls[i];
                    final color = l.contains('>>')
                        ? const Color(0xFF7AA2FF)
                        : (l.contains('<<') ? const Color(0xFF8AA68A) : Colors.grey);
                    return Text(l,
                        style: TextStyle(
                            fontSize: 11, color: color, fontFamily: 'monospace'));
                  },
                ),
        );
      },
    );
  }
}
