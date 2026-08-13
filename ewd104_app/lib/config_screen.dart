import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'ble.dart';

class ConfigScreen extends StatefulWidget {
  final Connection connection;
  final String address;
  final String initialName;
  const ConfigScreen(
      {super.key,
      required this.connection,
      required this.address,
      required this.initialName});
  @override
  State<ConfigScreen> createState() => _ConfigScreenState();
}

class _ConfigScreenState extends State<ConfigScreen> {
  late final Connection c = widget.connection;
  final _name = TextEditingController();
  final _mac = TextEditingController();
  final _sc = TextEditingController();
  final _adsC = TextEditingController(text: '1');
  final _adsI = TextEditingController(text: '1000');
  final List<TextEditingController> _beacon =
      List.generate(5, (_) => TextEditingController());
  final _free = TextEditingController();
  final _authKey = TextEditingController();
  int? _mode, _power;
  String _fb = '';
  Guid? _otaChannel;
  String? _otaFileName;
  int _otaDone = 0, _otaTotal = 0;

  @override
  void initState() {
    super.initState();
    _syncFromParams();
    _otaChannel = c.otaChannelGuids.isEmpty ? null : c.otaChannelGuids.first;
    c.addListener(_onConn);
  }

  void _onConn() {
    if (mounted) setState(() {});
  }

  void _syncFromParams() {
    _name.text = valOf(c.params['name']);
    _mac.text = valOf(c.params['mac']);
    _sc.text = valOf(c.params['sensorcycle']);
    final ads = valOf(c.params['ads']).split(',');
    if (ads.length >= 2) {
      _adsC.text = ads[0];
      _adsI.text = ads[1];
    }
    final bc = valOf(c.params['beacon']).split(',');
    for (int i = 0; i < 5; i++) {
      _beacon[i].text = i < bc.length ? bc[i] : '';
    }
    _mode = int.tryParse(valOf(c.params['mode']));
    _power = int.tryParse(valOf(c.params['power']));
  }

  @override
  void dispose() {
    c.removeListener(_onConn);
    for (final x in [
      _name, _mac, _sc, _adsC, _adsI, ..._beacon, _free, _authKey
    ]) {
      x.dispose();
    }
    super.dispose();
  }

  Future<void> _refresh() async {
    c.params = await c.readAll();
    _syncFromParams();
    setState(() {});
  }

  Future<void> _send(String cmd) async {
    try {
      final lines = await c.at(cmd);
      setState(() => _fb = lines.join(' | ').isEmpty ? '(无应答)' : lines.join(' | '));
    } catch (e) {
      setState(() => _fb = '错误: $e');
    }
  }

  Future<void> _setField(String field) async {
    String cmd;
    switch (field) {
      case 'name':
        if (_name.text.runes.length > 11) {
          setState(() => _fb = '名字超过 11 字节!');
          return;
        }
        cmd = 'AT+NAME=${_name.text}';
        break;
      case 'mode':
        cmd = 'AT+MODE=$_mode';
        break;
      case 'power':
        cmd = 'AT+POWER=$_power';
        break;
      case 'ads':
        cmd = 'AT+ADS=${_adsC.text},${_adsI.text}';
        break;
      case 'sc':
        cmd = 'AT+SENSORCYCLE=${_sc.text}';
        break;
      case 'beacon':
        cmd = 'AT+BEACON=${_beacon.map((e) => e.text).join(',')}';
        break;
      case 'mac':
        cmd = 'AT+MAC=${_mac.text}';
        break;
      default:
        return;
    }
    await _send(cmd);
    if (_fb.contains('+OK')) await _refresh();
  }

  Future<void> _doReset(bool restore) async {
    final cmd = restore ? 'AT+RESTORE' : 'AT+RESET';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(restore ? '恢复出厂?' : '复位?'),
        content: Text(restore ? '所有参数回到默认,设备将复位。' : '设备将复位。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('确定')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await c.at(cmd, wait: const Duration(milliseconds: 500));
    } catch (_) {}
    await c.disconnect();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _startOta() async {
    if (_otaChannel == null) {
      setState(() => _fb = '未找到 OTA 通道');
      return;
    }
    final path = (await FilePicker.pickFiles(type: FileType.any))?.files.single.path;
    if (path == null) return;
    final bytes = await File(path).readAsBytes();
    setState(() {
      _otaFileName = path.split('/').last;
      _otaDone = 0;
      _otaTotal = bytes.length;
    });
    try {
      await c.ota(bytes, _otaChannel!, (done, total) {
        if (mounted) setState(() { _otaDone = done; _otaTotal = total; });
      });
    } catch (e) {
      setState(() => _fb = 'OTA 失败: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = valOf(c.params['name']).isEmpty ? widget.initialName : valOf(c.params['name']);
    return Scaffold(
      appBar: AppBar(
        title: Text(name, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(onPressed: _refresh, icon: const Icon(Icons.refresh)),
          IconButton(
              onPressed: () async {
                await c.disconnect();
                if (mounted) Navigator.pop(context);
              },
              icon: const Icon(Icons.link_off)),
        ],
      ),
      body: Column(children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            children: [
              Text(
                  'MAC ${valOf(c.params['mac'])}  · 版本 ${valOf(c.params['version'])}  · RSSI ${valOf(c.params['rssi'])}',
                  style: const TextStyle(color: Colors.grey, fontSize: 12)),
              const SizedBox(height: 8),
              _row(
                label: '设备名称',
                trailing: ElevatedButton(
                    onPressed: () => _setField('name'), child: const Text('写入')),
                child: TextField(
                  controller: _name,
                  decoration: _dec('${_name.text.runes.length}/11'),
                ),
              ),
              _row(
                label: 'Beacon 模式',
                trailing: ElevatedButton(
                    onPressed: () => _setField('mode'), child: const Text('写入')),
                child: DropdownButtonFormField<int>(
                  value: _mode,
                  decoration: _dec(null),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('iBeacon')),
                    DropdownMenuItem(value: 1, child: Text('UID')),
                    DropdownMenuItem(value: 2, child: Text('URL')),
                    DropdownMenuItem(value: 3, child: Text('TLM')),
                    DropdownMenuItem(value: 4, child: Text('EID')),
                  ],
                  onChanged: (v) => setState(() => _mode = v),
                ),
              ),
              _row(
                label: '发射功率',
                trailing: ElevatedButton(
                    onPressed: () => _setField('power'), child: const Text('写入')),
                child: DropdownButtonFormField<int>(
                  value: _power,
                  decoration: _dec(null),
                  items: [
                    for (int i = 0; i <= 8; i++)
                      DropdownMenuItem(value: i, child: Text('$i dBm')),
                  ],
                  onChanged: (v) => setState(() => _power = v),
                ),
              ),
              _row(
                label: '广播间隔(ms)',
                trailing: ElevatedButton(
                    onPressed: () => _setField('ads'), child: const Text('写入')),
                child: Row(children: [
                  SizedBox(
                    width: 110,
                    child: DropdownButtonFormField<String>(
                      value: _adsC.text,
                      decoration: _dec('连接'),
                      items: const [
                        DropdownMenuItem(value: '1', child: Text('可连接')),
                        DropdownMenuItem(value: '0', child: Text('不可连接')),
                      ],
                      onChanged: (v) => setState(() => _adsC.text = v ?? '1'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: TextField(controller: _adsI, decoration: _dec('间隔'), keyboardType: TextInputType.number)),
                ]),
              ),
              _row(
                label: '传感器周期',
                trailing: ElevatedButton(
                    onPressed: () => _setField('sc'), child: const Text('写入')),
                child: TextField(
                    controller: _sc, decoration: _dec('广播周期数'), keyboardType: TextInputType.number),
              ),
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(left: 80),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (int i = 0; i < 5; i++)
                      SizedBox(
                        width: i == 4 ? 180 : 60,
                        child: TextField(
                          controller: _beacon[i],
                          decoration: _dec(['公司', 'Major', 'Minor', 'RSSI', 'UUID'][i]),
                        ),
                      ),
                  ],
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: ElevatedButton(
                      onPressed: () => _setField('beacon'),
                      child: const Text('写入 BEACON')),
                ),
              ),
              _row(
                label: '设备 MAC',
                trailing: ElevatedButton(
                    onPressed: () => _setField('mac'), child: const Text('写入')),
                child: TextField(controller: _mac, decoration: _dec(null)),
              ),
              const Divider(height: 24),
              // 自由 AT
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _free,
                    decoration: _dec('自由 AT,如 AT+EDDYSTONE=URL,01,07,baidu'),
                    onSubmitted: (v) => _send(v),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton(onPressed: () => _send(_free.text), child: const Text('发送')),
              ]),
              const SizedBox(height: 8),
              // 鉴权
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _authKey,
                    decoration: _dec('鉴权密钥(若开启鉴权先写)'),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: () async {
                    try { await c.writeAuth(_authKey.text); setState(() => _fb = '已写鉴权密钥'); }
                    catch (e) { setState(() => _fb = '鉴权失败: $e'); }
                  },
                  child: const Text('写入鉴权'),
                ),
              ]),
              const SizedBox(height: 8),
              if (_fb.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(_fb, style: const TextStyle(color: Colors.lightGreenAccent, fontSize: 12, fontFamily: 'monospace')),
                ),
              // 复位 / 恢复
              Row(children: [
                ElevatedButton(onPressed: () => _doReset(false), child: const Text('复位')),
                const SizedBox(width: 8),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                  onPressed: () => _doReset(true),
                  child: const Text('恢复出厂'),
                ),
              ]),
              const Divider(height: 24),
              // OTA
              Text('OTA 升级',
                  style: TextStyle(color: Colors.grey.shade300, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                  child: Text(_otaFileName ?? '未选择固件',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13)),
                ),
                const SizedBox(width: 8),
                DropdownButton<Guid>(
                  value: _otaChannel,
                  items: [
                    for (final g in c.otaChannelGuids)
                      DropdownMenuItem(value: g, child: Text(guidShort(g))),
                  ],
                  onChanged: (v) => setState(() => _otaChannel = v),
                ),
                const SizedBox(width: 8),
                ElevatedButton(onPressed: _startOta, child: const Text('开始升级')),
              ]),
              if (_otaTotal > 0) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(value: _otaDone / _otaTotal),
                const SizedBox(height: 4),
                Text('$_otaDone / $_otaTotal 字节  (${_otaDone * 100 ~/ _otaTotal}%)',
                    style: const TextStyle(fontSize: 12)),
              ],
              const SizedBox(height: 12),
            ],
          ),
        ),
        const Divider(height: 1),
        SizedBox(height: 160, child: const LogPanel()),
      ]),
    );
  }

  Widget _row({required String label, required Widget child, Widget? trailing}) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        SizedBox(width: 72, child: Text(label, style: const TextStyle(color: Colors.grey, fontSize: 13))),
        const SizedBox(width: 8),
        Expanded(child: child),
        if (trailing != null) ...[const SizedBox(width: 8), trailing],
      ]),
    );
  }

  InputDecoration _dec(String? hint) =>
      InputDecoration(hintText: hint, isDense: true, border: const OutlineInputBorder());
}
