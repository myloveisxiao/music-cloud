import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class ArtworkService {
  static final Map<String, String?> _mem = {};
  static SharedPreferences? _prefs;

  static Future<SharedPreferences> get _p async =>
      _prefs ??= await SharedPreferences.getInstance();

  static String _key(String album, String artist) =>
      'art::${album.toLowerCase()}::${artist.toLowerCase()}';

  static Future<String?> resolveUrl(String album, String artist) async {
    if (album.isEmpty || album == '未知专辑') return null;
    final k = _key(album, artist);
    if (_mem.containsKey(k)) return _mem[k];
    final prefs = await _p;
    final cached = prefs.getString(k);
    if (cached != null) {
      _mem[k] = cached.isEmpty ? null : cached;
      return cached.isEmpty ? null : cached;
    }
    var url = await _itunes(album, artist);
    url ??= await _deezer(album, artist);
    _mem[k] = url;
    await prefs.setString(k, url ?? '');
    return url;
  }

  static Future<String?> _itunes(String album, String artist) async {
    try {
      final uri = Uri.https('itunes.apple.com', '/search', {
        'term': '$artist $album',
        'media': 'music',
        'entity': 'album',
        'limit': '5',
      });
      final r = await http.get(uri).timeout(const Duration(seconds: 8));
      if (r.statusCode != 200) return null;
      final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
      final results = (j['results'] as List<dynamic>? ?? const []);
      if (results.isEmpty) return null;
      final wanted = album.toLowerCase();
      for (final e in results) {
        final m = e as Map<String, dynamic>;
        final artUrl = m['artworkUrl100'] as String?;
        final name = (m['collectionName'] as String? ?? '').toLowerCase();
        if (artUrl == null) continue;
        if (name == wanted || name.contains(wanted) || wanted.contains(name)) {
          return artUrl.replaceAll('100x100bb', '1200x1200bb');
        }
      }
      final firstArt = (results.first as Map<String, dynamic>)['artworkUrl100'] as String?;
      return firstArt?.replaceAll('100x100bb', '1200x1200bb');
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _deezer(String album, String artist) async {
    try {
      final uri = Uri.https('api.deezer.com', '/search/album', {'q': '$artist $album'});
      final r = await http.get(uri).timeout(const Duration(seconds: 8));
      if (r.statusCode != 200) return null;
      final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
      final data = (j['data'] as List<dynamic>? ?? const []);
      if (data.isEmpty) return null;
      final first = data.first as Map<String, dynamic>;
      return (first['cover_xl'] ?? first['cover_big']) as String?;
    } catch (_) {
      return null;
    }
  }

  static Future<Color?> dominantColor(ImageProvider provider) async {
    final completer = Completer<ui.Image>();
    final stream = provider.resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete(info.image);
      },
      onError: (e, s) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.completeError(e);
      },
    );
    stream.addListener(listener);
    try {
      final img = await completer.future.timeout(const Duration(seconds: 6));
      final data = await img.toByteData();
      if (data == null) return null;
      return _averageColor(data);
    } catch (_) {
      return null;
    }
  }

  static Color? _averageColor(ByteData data) {
    var r = 0, g = 0, b = 0, count = 0;
    final len = data.lengthInBytes;
    const step = 4 * 61;
    for (var i = 0; i + 3 < len; i += step) {
      r += data.getUint8(i);
      g += data.getUint8(i + 1);
      b += data.getUint8(i + 2);
      count++;
    }
    if (count == 0) return null;
    final c = Color.fromARGB(255, r ~/ count, g ~/ count, b ~/ count);
    final hsl = HSLColor.fromColor(c);
    return hsl
        .withSaturation((hsl.saturation * 1.4).clamp(0.0, 1.0))
        .withLightness((hsl.lightness * 0.9).clamp(0.16, 0.6))
        .toColor();
  }
}
