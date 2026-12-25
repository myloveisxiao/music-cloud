import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/artwork_service.dart';
import '../core/native_api.dart';
import '../models/track.dart';

/// Opens the Spotify-style lyric card preview. No platform logo and no direct
/// sharing: the only action is saving the rendered PNG to the local gallery.
void showLyricShareSheet(
  BuildContext context, {
  required Track track,
  required String lyric,
}) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => LyricShareSheet(track: track, lyric: lyric),
  );
}

class LyricShareSheet extends StatefulWidget {
  final Track track;
  final String lyric;

  const LyricShareSheet({
    super.key,
    required this.track,
    required this.lyric,
  });

  @override
  State<LyricShareSheet> createState() => _LyricShareSheetState();
}

class _LyricShareSheetState extends State<LyricShareSheet> {
  final _cardKey = GlobalKey();
  Uint8List? _cover;
  Color _bg = const Color(0xFF4A342E);
  bool _saving = false;
  double _fontSize = 34;
  /// Applied to the title, artist and lyric alike.
  String _fontFamily = _fonts.first.label;

  static const _fontPref = 'lyric_share_font_size';
  static const _fontFamilyPref = 'lyric_share_font_family';
  static const _fonts = <_FontChoice>[
    _FontChoice('默认', 'sans-serif'),
    _FontChoice('等宽', 'monospace'),
    // Latin glyphs use Poppins; Chinese glyphs fall back to the chosen CJK
    // face. TextStyle picks per character, so mixed text uses both.
    _FontChoice('手写', 'PoppinsShare', ['ZaiHuShare']),
    _FontChoice('楷体', 'PoppinsShare', ['KaiShare']),
  ];

  _FontChoice get _font => _fonts.firstWhere(
        (f) => f.label == _fontFamily,
        orElse: () => _fonts.first,
      );

  @override
  void initState() {
    super.initState();
    _load();
    _loadFontSize();
    _loadFontFamily();
  }

  Future<void> _loadFontFamily() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_fontFamilyPref);
      if (saved != null && _fonts.any((f) => f.label == saved) && mounted) {
        setState(() => _fontFamily = saved);
      }
    } catch (_) {}
  }

  Future<void> _setFontFamily(String label) async {
    setState(() => _fontFamily = label);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_fontFamilyPref, label);
    } catch (_) {}
  }

  Future<void> _loadFontSize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getDouble(_fontPref);
      if (saved != null && mounted) setState(() => _fontSize = saved.clamp(18.0, 46.0));
    } catch (_) {}
  }

  Future<void> _setFontSize(double value) async {
    setState(() => _fontSize = value);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_fontPref, value);
    } catch (_) {}
  }

  Future<void> _load() async {
    Uint8List? bytes;

    // Cloud tracks carry their NetEase cover URL but have no local albumId.
    // Prefer it — otherwise songs like 《冷空气》 fall through to a local lookup
    // that always misses, then to a fuzzy web match that often returns nothing.
    final cloudCover = widget.track.coverUrl;
    if (cloudCover.isNotEmpty) {
      // NetEase returns http URLs; targetSdk 37 blocks cleartext, so upgrade
      // to https (CDN supports it) exactly as the playback URL resolver does.
      final url = cloudCover.startsWith('http:')
          ? cloudCover.replaceFirst('http:', 'https:')
          : cloudCover;
      try {
        final r = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 8));
        if (r.statusCode == 200) bytes = r.bodyBytes;
      } catch (_) {}
    }

    if (bytes == null && widget.track.albumId.isNotEmpty) {
      bytes = await NativeApi.albumArt(widget.track.albumId);
    }
    if (bytes == null) {
      final url = await ArtworkService.resolveUrl(
        widget.track.album,
        widget.track.artist,
      );
      if (url != null) {
        try {
          final r = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 8));
          if (r.statusCode == 200) bytes = r.bodyBytes;
        } catch (_) {}
      }
    }
    Color? dominant;
    if (bytes != null) {
      try {
        dominant = await ArtworkService.dominantColor(MemoryImage(bytes));
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _cover = bytes;
      if (dominant != null) _bg = dominant;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    String? error;
    try {
      if (_cover != null) {
        await precacheImage(MemoryImage(_cover!), context);
      }
      final boundary = _cardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) throw StateError('卡片尚未渲染');
      // The preview is Transform-scaled to fit the screen; compensate so the
      // exported PNG is always ~1440x1600 regardless of preview size.
      final previewScale = math.min(
        1.0,
        (MediaQuery.sizeOf(context).width - 40) / 360.0,
      );
      final image = await boundary.toImage(pixelRatio: 4 / previewScale);
      final byteData = await image.toByteData(format: ImageByteFormat.png);
      if (byteData == null) throw StateError('图片生成失败');
      final bytes = byteData.buffer.asUint8List();
      final stamp = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
      final safeTitle = widget.track.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '').trim();
      final name = 'lyric_${safeTitle.isEmpty ? "card" : safeTitle}_$stamp.png';
      final path = await NativeApi.saveImage(bytes, name: name);
      if (path == null || path.isEmpty) throw StateError('系统未返回保存路径');
    } catch (e) {
      error = e.toString().replaceFirst('Exception: ', '');
    }
    if (!mounted) return;
    setState(() => _saving = false);
    Navigator.pop(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(error == null ? '歌词卡片已保存到相册' : '保存失败：$error'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final scale = math.min(1.0, (width - 40) / 360.0);
    Color shade(Color c, double f) => Color.fromRGBO(
          (c.r * 255 * f).clamp(0, 255).round(),
          (c.g * 255 * f).clamp(0, 255).round(),
          (c.b * 255 * f).clamp(0, 255).round(),
          1,
        );
    final light = shade(_bg, 1.28);
    final deep = shade(_bg, 0.42);
    final lines = widget.lyric
        .trim()
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    // 卡片至少按 2 行高度渲染：单行歌词若只有 ~200px 高，导出成 1440x800
    // 的扁图，发到 Soul 这类偏方预览框会被左右裁掉封面和歌词首尾。
    // 按 2 行算得到 252px → 导出 1440x1008（约 1.43:1），预览显示完整。
    final cardHeight = math.min(440.0, 148.0 + 52.0 * math.max(2, lines.length));
    // One or two lines look lost when pinned to the top, so centre them.
    final short = lines.length <= 2;
    final card = RepaintBoundary(
      key: _cardKey,
      child: Container(
        width: 360,
        height: cardHeight,
        // Small radius only: large rounded corners broke WeChat Moments.
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [light, _bg, deep],
            stops: const [0.0, 0.42, 1.0],
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: _cover == null
                        ? Container(
                            width: 52,
                            height: 52,
                            color: Colors.white12,
                          )
                        : Image.memory(
                            _cover!,
                            width: 52,
                            height: 52,
                            fit: BoxFit.cover,
                          ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: _font.primary,
                                fontFamilyFallback: _font.fallback,
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '歌曲 · ${widget.track.artist}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: _font.primary,
                                fontFamilyFallback: _font.fallback,
                            fontSize: 12,
                            color: Colors.white.withValues(alpha: 0.72),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: Align(
                  alignment: short ? Alignment.centerLeft : Alignment.topLeft,
                  child: SizedBox(
                    width: 312,
                    height: math.max(56.0, cardHeight - 132),
                    child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: short ? Alignment.centerLeft : Alignment.topLeft,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final text in lines)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(
                              text,
                              maxLines: 1,
                              style: TextStyle(
                                fontFamily: _font.primary,
                                fontFamilyFallback: _font.fallback,
                                fontSize: _fontSize,
                                height: 1.28,
                                fontWeight: FontWeight.w900,
                                color: Colors.white,
                                letterSpacing: -0.6,
                              ),
                            ),
                          ),
                      ],
                    ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );

    return SafeArea(
      child: Container(
        decoration: const BoxDecoration(
          color: Color(0xFF1C1C1E),
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '分享歌词',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: 360 * scale,
              height: cardHeight * scale,
              child: Transform.scale(
                scale: scale,
                alignment: Alignment.topLeft,
                child: card,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const Text(
                  '歌词字号',
                  style: TextStyle(fontSize: 12, color: Colors.white70),
                ),
                Expanded(
                  child: Slider(
                    value: _fontSize,
                    min: 18,
                    max: 46,
                    divisions: 14,
                    activeColor: const Color(0xFFFA2D48),
                    inactiveColor: Colors.white24,
                    onChanged: _setFontSize,
                  ),
                ),
                SizedBox(
                  width: 30,
                  child: Text(
                    '${_fontSize.round()}',
                    textAlign: TextAlign.right,
                    style: const TextStyle(fontSize: 12, color: Colors.white70),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                const Text(
                  '字体',
                  style: TextStyle(fontSize: 12, color: Colors.white70),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final choice in _fonts)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text(choice.label),
                              selected: _fontFamily == choice.label,
                              onSelected: (_) => _setFontFamily(choice.label),
                              selectedColor: const Color(0xFFFA2D48),
                              backgroundColor: Colors.white12,
                              labelStyle: TextStyle(
                                fontSize: 11,
                                color: _fontFamily == choice.label
                                    ? Colors.white
                                    : Colors.white70,
                              ),
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.save_alt_rounded, size: 18),
                label: Text(_saving ? '正在保存…' : '保存到相册'),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFFA2D48),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One share-font preset: [primary] renders Latin, [fallback] renders any
/// glyph the primary font lacks (e.g. Chinese in the handwritten preset).
class _FontChoice {
  const _FontChoice(this.label, this.primary, [this.fallback = const []]);

  final String label;
  final String primary;
  final List<String> fallback;
}
