import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'ble.dart';
import 'config_screen.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'EWD104 配置',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF3B82F6),
        useMaterial3: true,
      ),
      home: const ScanScreen(),
    );
  }
}

class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});
  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    // 权限:Android 10 扫描需定位;Android 12+ 需蓝牙扫描/连接
    await [Permission.location, Permission.bluetoothScan, Permission.bluetoothConnect]
        .request();
    // 蓝牙是否开启
    try {
      final st = await FlutterBluePlus.adapterState
          .first
          .timeout(const Duration(seconds: 2));
      if (st != BluetoothAdapterState.on && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('蓝牙未开启,请先打开蓝牙')));
      }
    } catch (_) {}
    await ble.startScan();
  }

  @override
  void dispose() {
    ble.stopScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('EWD104 配置'),
        actions: [
          AnimatedBuilder(
            animation: ble,
            builder: (_, __) => TextButton.icon(
              onPressed: () => ble.scanning ? ble.stopScan() : ble.startScan(),
              icon: Icon(ble.scanning ? Icons.stop : Icons.play_arrow,
                  color: Colors.white),
              label: Text(ble.scanning ? '停止' : '扫描',
                  style: const TextStyle(color: Colors.white)),
            ),
          ),
        ],
      ),
      body: Column(children: [
        Expanded(
          child: AnimatedBuilder(
            animation: ble,
            builder: (_, __) {
              final list = ble.devices();
              if (list.isEmpty) {
                return const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('未发现设备。确认信标已上电、蓝牙已开、已授定位权限',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.grey)),
                  ),
                );
              }
              return ListView.builder(
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final b = list[i];
                  return ListTile(
                    title: Row(children: [
                      Icon(Icons.bluetooth,
                          size: 18,
                          color: b.ibeacon != null ? Colors.amber : Colors.blue),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(b.name.isEmpty ? '(无名 iBeacon)' : b.name,
                              style: const TextStyle(fontWeight: FontWeight.w600))),
                      _batteryBadge(b),
                    ]),
                    subtitle: Padding(
                      padding: const EdgeInsets.only(left: 26, top: 2),
                      child: Text(
                        '${b.address} · RSSI ${b.rssi ?? "?"}'
                        '${b.ibeacon != null ? ' · iBeacon ${b.ibeacon!['major']}/${b.ibeacon!['minor']}' : ''}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _connect(b),
                  );
                },
              );
            },
          ),
        ),
        const Divider(height: 1),
        SizedBox(height: 200, child: LogPanel()),
      ]),
    );
  }

  Widget _batteryBadge(Beacon b) {
    if (b.battery == null) {
      return const Text('电量—',
          style: TextStyle(color: Colors.grey, fontSize: 11));
    }
    String age;
    int ageS = b.batteryTs == null
        ? 9999
        : DateTime.now().difference(b.batteryTs!).inSeconds;
    if (b.batteryTs == null) {
      age = '缓存';
    } else if (ageS < 3) {
      age = '刚刚';
    } else if (ageS < 60) {
      age = '${ageS}s前';
    } else {
      age = '${ageS ~/ 60}分前';
    }
    final fresh = ageS < 15;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: fresh ? const Color(0xFF16351F) : const Color(0xFF33321A),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text('${b.battery}% · $age',
          style: TextStyle(
              color: fresh ? const Color(0xFF7EE2A8) : const Color(0xFFD8C87A),
              fontSize: 10,
              fontWeight: FontWeight.w600)),
    );
  }

  Future<void> _connect(Beacon b) async {
    log('连接 ${b.name} ...');
    try {
      final conn = await ble.connect(b.address);
      if (!mounted) {
        await conn.disconnect();
        return;
      }
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ConfigScreen(
              connection: conn, address: b.address, initialName: b.name),
        ),
      );
    } catch (e) {
      log('连接失败: $e');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('连接失败: $e')));
      }
    }
  }
}
