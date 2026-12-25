import 'package:flutter/material.dart';

import '../core/native_api.dart';
import '../theme/app_theme.dart';

class EqSheet extends StatefulWidget {
  const EqSheet({super.key});

  @override
  State<EqSheet> createState() => _EqSheetState();
}

class _EqSheetState extends State<EqSheet> {
  Map<String, dynamic>? _info;
  final Map<int, int> _levels = {};
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final info = await NativeApi.eqInfo();
    final bands = (info['bands'] as List<dynamic>? ?? const []);
    for (final b in bands) {
      final m = b as Map;
      _levels[(m['index'] as num).toInt()] = (m['level'] as num).toInt();
    }
    if (!mounted) return;
    setState(() {
      _info = info;
      _enabled = info['enabled'] == true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    if (info == null) {
      return const SizedBox(
        height: 220,
        child: Center(child: CircularProgressIndicator(color: Colors.white38)),
      );
    }
    if (info['available'] != true) {
      return const SizedBox(
        height: 220,
        child: Center(
          child: Text('当前设备或音频输出不支持均衡器',
              style: TextStyle(color: Colors.white54)),
        ),
      );
    }
    final bands = (info['bands'] as List<dynamic>).cast<Map<dynamic, dynamic>>();
    final presets = (info['presets'] as List<dynamic>? ?? const []).cast<Map<dynamic, dynamic>>();

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text('均衡器',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: Colors.white)),
                const Spacer(),
                Switch(
                  value: _enabled,
                  activeThumbColor: context.darkAccent,
                  onChanged: (v) async {
                    setState(() => _enabled = v);
                    await NativeApi.eqEnabled(v);
                  },
                ),
              ],
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 190,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: bands.map((b) {
                  final idx = (b['index'] as num).toInt();
                  final center = (b['center'] as num).toInt();
                  final min = (b['min'] as num).toInt();
                  final max = (b['max'] as num).toInt();
                  final level = _levels[idx] ?? 0;
                  return Expanded(
                    child: Column(
                      children: [
                        Text('${level}',
                            style: const TextStyle(fontSize: 10, color: Colors.white38)),
                        Expanded(
                          child: RotatedBox(
                            quarterTurns: 3,
                            child: Slider(
                              min: min.toDouble(),
                              max: max.toDouble(),
                              divisions: (max - min).clamp(1, 30),
                              value: level.toDouble().clamp(min.toDouble(), max.toDouble()),
                              activeColor: context.darkAccent,
                              onChanged: _enabled
                                  ? (v) {
                                      setState(() => _levels[idx] = v.round());
                                      NativeApi.eqBand(idx, v.round());
                                    }
                                  : null,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          center >= 1000
                              ? '${(center / 1000).toStringAsFixed(0)}k'
                              : '$center',
                          style: const TextStyle(fontSize: 9.5, color: Colors.white38),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),
            const SizedBox(height: 14),
            const Text('预设', style: TextStyle(fontSize: 12, color: Colors.white54)),
            const SizedBox(height: 8),
            SizedBox(
              height: 34,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: presets.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (ctx, i) {
                  final p = presets[i];
                  return ActionChip(
                    label: Text('${p['name']}',
                        style: const TextStyle(fontSize: 12, color: Colors.white70)),
                    backgroundColor: Colors.white10,
                    onPressed: () async {
                      await NativeApi.eqPreset((p['index'] as num).toInt());
                      await _load();
                      if (!_enabled) {
                        setState(() => _enabled = true);
                        await NativeApi.eqEnabled(true);
                      }
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
