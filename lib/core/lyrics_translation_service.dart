import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Translates lyric lines into Chinese with a deliberately loose hand: the goal
/// is something readable as lyrics, not a word-for-word gloss.
class LyricsTranslationService {
  static final Map<String, List<String>> _mem = {};
  static SharedPreferences? _prefs;

  static Future<SharedPreferences> get _p async =>
      _prefs ??= await SharedPreferences.getInstance();

  static String _key(List<String> lines) {
    final joined = lines.join('\n');
    var hash = 0x811c9dc5;
    for (final code in joined.codeUnits) {
      hash = (hash ^ code) * 0x01000193 & 0xFFFFFFFF;
    }
    return 'tr::${lines.length}::$hash';
  }

  /// Coarse script detection for lyric text.
  ///
  /// Returns a source language code suitable for [translate], or null when the
  /// lyrics are already Chinese (nothing to translate). Japanese is checked
  /// before Chinese because kana is the only reliable discriminator: kanji alone
  /// is shared between the two scripts.
  static String? detectSource(List<String> lines) {
    if (lines.isEmpty) return null;
    var latin = 0, han = 0, kana = 0, hangul = 0;
    var cyrillic = 0, thai = 0, arabic = 0, devanagari = 0, hebrew = 0;
    for (final l in lines) {
      for (final r in l.runes) {
        if (r >= 0x3040 && r <= 0x30FF) {
          kana++; // Japanese kana
        } else if (r >= 0xAC00 && r <= 0xD7AF) {
          hangul++; // Korean
        } else if (r >= 0x4E00 && r <= 0x9FFF) {
          han++;
        } else if (r >= 0x0E00 && r <= 0x0E7F) {
          thai++; // Thai
        } else if (r >= 0x0600 && r <= 0x06FF) {
          arabic++; // Arabic / Persian / Urdu
        } else if (r >= 0x0590 && r <= 0x05FF) {
          hebrew++; // Hebrew
        } else if (r >= 0x0900 && r <= 0x097F) {
          devanagari++; // Hindi
        } else if (r >= 0x0400 && r <= 0x04FF) {
          cyrillic++; // Russian / Ukrainian / Bulgarian
        } else if ((r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A)) {
          latin++;
        }
      }
    }
    // Script wins over Latin whenever a non-Latin script dominates.
    if (kana >= 8 && kana >= han ~/ 3) return 'ja';
    if (hangul >= 8) return 'ko';
    if (thai >= 8) return 'th';
    if (arabic >= 8) return 'ar';
    if (hebrew >= 8) return 'he';
    if (devanagari >= 8) return 'hi';
    if (cyrillic >= 8) return 'ru';
    // Chinese vs English must be decided by dominance, not by the mere
    // presence of Han characters. Many English tracks carry a few Chinese
    // characters in the title line (e.g. "Calvin Harris (加尔文·哈里斯)") or
    // as a translated artist name; the old `han > 0 => Chinese` rule silently
    // skipped machine translation for every such song.
    // Conservative: mixed Chinese/English lyrics are still Chinese lyrics.
    // A few Han characters in an otherwise English song are tolerated (titles
    // and credits are stripped upstream), but two lines of real Chinese mean
    // there is nothing to translate.
    final hanLines = lines
        .where((l) => l.runes.any((r) => r >= 0x4E00 && r <= 0x9FFF))
        .length;
    if (han >= 20 && (hanLines >= 2 || han > latin)) return null; // Chinese
    if (latin > han * 6 && han <= 12 && latin > 60) return 'en';
    return null;
  }

  /// Kept for call sites that only care whether translation is worth trying.
  static bool looksEnglish(List<String> lines) => detectSource(lines) != null;

  /// Drops every cached machine translation so lyrics get re-translated after
  /// a lyric-cache clear (translations are keyed by lyric text, so stale ones
  /// would otherwise survive a lyric refresh).
  static Future<int> clearAllCache() async {
    _mem.clear();
    final prefs = await _p;
    final keys = prefs.getKeys().where((k) => k.startsWith('tr::')).toList();
    for (final k in keys) {
      await prefs.remove(k);
    }
    return keys.length;
  }

  /// Returns one translated string per input line, aligned by index.
  ///
  /// [sourceLang] is auto-detected when omitted.
  static Future<List<String>?> translate(
    List<String> lines, {
    String? sourceLang,
  }) async {
    if (lines.isEmpty) return null;
    final lang = sourceLang ?? detectSource(lines);
    if (lang == null) return null;
    final k = _key(lines) + '::' + lang;
    if (_mem.containsKey(k)) return _mem[k];

    final prefs = await _p;
    final cached = prefs.getString(k);
    if (cached != null && cached.isNotEmpty) {
      final list = cached.split('\u0001');
      _mem[k] = list;
      return list;
    }

    List<String>? result = await _viaGoogleBatch(lines, lang);
    result ??= await _viaMyMemory(lines, lang);
    if (result == null) return null;

    final polished = result.map(_polish).toList(growable: false);
    _mem[k] = polished;
    if (polished.every((s) => s.trim().isEmpty)) {
      _mem.remove(k);
      return null;
    }
    // A partial translation (e.g. MyMemory hit its failure threshold) must not
    // be persisted: the next play should get another chance to fill the gaps.
    var partial = false;
    for (var i = 0; i < polished.length && i < lines.length; i++) {
      if (lines[i].trim().isNotEmpty && polished[i].trim().isEmpty) {
        partial = true;
        break;
      }
    }
    if (!partial) await prefs.setString(k, polished.join('\u0001'));
    return polished;
  }

  /// gtx accepts many q parameters in a single GET; fastest path when reachable.
  static Future<List<String>?> _viaGoogleBatch(
      List<String> lines, String sourceLang) async {
    const chunk = 20;
    final out = <String>[];
    for (var i = 0; i < lines.length; i += chunk) {
      final end = (i + chunk) > lines.length ? lines.length : i + chunk;
      final part = lines.sublist(i, end);
      final qs = part.map((l) => 'q=${Uri.encodeQueryComponent(l)}').join('&');
      final uri = Uri.parse(
        'https://translate.googleapis.com/translate_a/single'
        '?client=gtx&sl=$sourceLang&tl=zh-CN&dt=t&$qs',
      );
      try {
        final r = await http
            .get(uri, headers: {'User-Agent': 'Mozilla/5.0'})
            .timeout(const Duration(seconds: 3));
        if (r.statusCode != 200) return null;
        final decoded = jsonDecode(utf8.decode(r.bodyBytes));
        final got = _extractGoogle(decoded, part.length);
        if (got.length != part.length) return null;
        out.addAll(got);
      } catch (_) {
        return null;
      }
    }
    return out;
  }

  static List<String> _extractGoogle(dynamic decoded, int expected) {
    if (decoded is List && decoded.length >= expected) {
      final texts = <String>[];
      var ok = true;
      for (final item in decoded) {
        final t = _googleText(item);
        if (t == null) {
          ok = false;
          break;
        }
        texts.add(t);
      }
      if (ok && texts.length == expected) return texts;
    }
    final single = _googleText(decoded);
    if (single != null && expected == 1) return [single];
    return const [];
  }

  static String? _googleText(dynamic payload) {
    try {
      final segments = payload[0] as List;
      final buf = StringBuffer();
      for (final seg in segments) {
        buf.write((seg as List).first as String);
      }
      final s = buf.toString().trim();
      return s.isEmpty ? null : s;
    } catch (_) {
      return null;
    }
  }

  /// MyMemory reaches mainland China without a proxy; slower but reliable.
  static Future<List<String>?> _viaMyMemory(
      List<String> lines, String sourceLang) async {
    final out = List<String?>.filled(lines.length, null);
    var cursor = 0;
    var failures = 0;

    Future<void> worker() async {
      while (true) {
        final i = cursor;
        cursor++;
        if (i >= lines.length) return;
        if (failures >= 4) return;
        final text = lines[i];
        if (text.trim().isEmpty) {
          out[i] = '';
          continue;
        }
        try {
          final uri = Uri.https('api.mymemory.translated.net', '/get', {
            'q': text,
            'langpair': '$sourceLang|zh-CN',
            // A contact e-mail lifts MyMemory's anonymous quota substantially
            // (5000 -> ~50000 chars/day). Without it, a shared IP burns the
            // daily allowance quickly and every later lookup returns a warning
            // string instead of a translation.
            'de': 'noveli.music@users.noreply.github.com',
          });
          final r = await http
              .get(uri, headers: {'User-Agent': 'MusicApp/1.0'})
              .timeout(const Duration(seconds: 6));
          if (r.statusCode != 200) {
            failures++;
            continue;
          }
          final m = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
          // When the daily quota is exhausted MyMemory answers 200 with a
          // "MYMEMORY WARNING: YOU USED ALL AVAILABLE..." string in
          // translatedText. That is not a translation — treat it as a failure
          // so callers know the source is down instead of caching the warning.
          if (m['quotaFinished'] == true) {
            failures++;
            continue;
          }
          final data = m['responseData'];
          if (data is Map && data['translatedText'] is String) {
            final s = (data['translatedText'] as String).trim();
            final upper = s.toUpperCase();
            if (s.isEmpty ||
                upper.contains('QUERY LENGTH LIMIT') ||
                upper.contains('MYMEMORY WARNING') ||
                upper.contains('YOU USED ALL AVAILABLE')) {
              failures++;
              continue;
            }
            out[i] = s;
          }
        } catch (e) {
          failures++;
          debugPrint('translate failed: $e');
        }
      }
    }

    await Future.wait(List.generate(6, (_) => worker()));
    if (out.every((e) => e == null)) return null;
    return List.generate(lines.length, (i) => out[i] ?? '');
  }

  static final _trailingPeriod = RegExp(r'[。.]+$');

  /// Small pass to make machine output read more like lyric subtitles:
  /// drop sentence-final full stops, tidy punctuation and spacing.
  static String _polish(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return s;
    s = s.replaceAll(RegExp(r'\s+'), ' ');
    s = s.replaceAll(_trailingPeriod, '');
    s = s.replaceAll('，。', '，');
    s = s.replaceAll(RegExp(r'^[，。；、]+'), '');
    s = s.replaceAll(',', '，');
    return s.trim();
  }
}
