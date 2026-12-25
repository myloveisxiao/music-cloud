import 'package:flutter/material.dart';

import '../core/native_api.dart';
import '../theme/app_theme.dart';

class OutputDeviceSheet extends StatefulWidget {
  const OutputDeviceSheet({super.key});

  @override
  State<OutputDeviceSheet> createState() => _OutputDeviceSheetState();
}

class _OutputDeviceSheetState extends State<OutputDeviceSheet> {
  List<Map<String, dynamic>> _devices = const [];
  int _selected = 0;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final m = await NativeApi.audioDevices();
    final list = (m['devices'] as List<dynamic>? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    if (!mounted) return;
    setState(() {
      _devices = list;
      _selected = (m['selectedId'] as num?)?.toInt() ?? 0;
      _loading = false;
    });
  }

  IconData _icon(String type) {
    switch (type) {
      case 'speaker':
        return Icons.speaker_rounded;
      case 'earpiece':
        return Icons.phone_in_talk_rounded;
      case 'wired':
        return Icons.headphones_rounded;
      case 'usb':
        return Icons.usb_rounded;
      case 'bluetooth':
        return Icons.bluetooth_audio_rounded;
      case 'hearing_aid':
        return Icons.hearing_rounded;
      case 'hdmi':
        return Icons.tv_rounded;
      default:
        return Icons.volume_up_rounded;
    }
  }

  String _label(Map<String, dynamic> d) {
    final name = (d['name'] as String? ?? '').trim();
    switch (d['type']) {
      case 'speaker':
        return name.isNotEmpty ? '扬声器 · $name' : '手机扬声器';
      case 'earpiece':
        return '听筒';
      case 'wired':
        return name.isNotEmpty ? '有线耳机 · $name' : '有线耳机';
      case 'usb':
        return name.isNotEmpty ? 'USB 音频 · $name' : 'USB 音频设备';
      case 'bluetooth':
        return name.isNotEmpty ? '蓝牙 · $name' : '蓝牙设备';
      case 'hearing_aid':
        return name.isNotEmpty ? '助听器 · $name' : '助听器';
      case 'hdmi':
        return 'HDMI';
      case 'aux':
        return '音频线输出';
      default:
        return name.isNotEmpty ? name : '音频设备';

    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
            child: Row(
              children: [
                const Icon(Icons.speaker_rounded, size: 18, color: Colors.white70),
                const SizedBox(width: 8),
                const Text(
                  '输出设备',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Colors.white),
                ),
                const Spacer(),
                IconButton(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh_rounded, size: 18, color: Colors.white38),
                ),
              ],
            ),
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: CircularProgressIndicator(color: Colors.white38)),
            )
          else if (_devices.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28, horizontal: 20),
              child: Text('没有检测到可用的输出设备',
                  style: TextStyle(color: Colors.white38, fontSize: 13)),
            )
          else
            ..._devices.map((d) {
              final id = (d['id'] as num?)?.toInt() ?? 0;
              final selected = _selected == id;
              return ListTile(
                leading: Icon(
                  _icon(d['type'] as String? ?? ''),
                  color: selected ? context.darkAccent : Colors.white60,
                ),
                title: Text(
                  _label(d),
                  style: TextStyle(
                    fontSize: 14.5,
                    color: selected ? context.darkAccent : Colors.white,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                trailing: selected
                    ? Icon(Icons.check_rounded, color: context.darkAccent, size: 20)
                    : null,
                onTap: () async {
                  Navigator.of(context).pop();
                  await NativeApi.selectAudioDevice(id);
                },
              );
            }),
          ListTile(
            leading: const Icon(Icons.auto_mode_rounded, color: Colors.white38),
            title: const Text('自动（跟随系统）',
                style: TextStyle(fontSize: 14, color: Colors.white60)),
            trailing: _selected == 0
                ? Icon(Icons.check_rounded, color: context.darkAccent, size: 20)
                : null,
            onTap: () async {
              Navigator.of(context).pop();
              await NativeApi.selectAudioDevice(0);
            },
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
