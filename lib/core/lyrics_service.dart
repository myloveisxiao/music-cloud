import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// One timed fragment of a line. For word-level ("karaoke") lyrics every
/// character carries its own start time and duration.
class LyricWord {
  final int startMs;
  final int durationMs;
  final String text;
  const LyricWord(this.startMs, this.durationMs, this.text);
}

class LyricLine {
  final Duration time;
  final String text;
  final String translated;
  /// Empty when the source only provided line-level timing.
  final List<LyricWord> words;
  const LyricLine(this.time, this.text, {this.translated = '', this.words = const []});

  bool get hasWordTiming => words.isNotEmpty;

  /// How much of the line has been sung at [positionMs], 0..1.
  double progressAt(int positionMs) {
    if (words.isEmpty) return 0;
    final end = words.last.startMs + words.last.durationMs;
    if (positionMs <= words.first.startMs) return 0;
    if (positionMs >= end) return 1;
    // Weight by sung duration so the wipe advances smoothly with the vocal.
    var done = 0;
    var total = 0;
    for (final w in words) {
      total += w.durationMs;
      final wEnd = w.startMs + w.durationMs;
      if (positionMs >= wEnd) {
        done += w.durationMs;
      } else if (positionMs > w.startMs) {
        done += positionMs - w.startMs;
      }
    }
    return total == 0 ? 0 : (done / total).clamp(0.0, 1.0);
  }
}

class Lyrics {
  final String plain;
  final List<LyricLine> synced;
  final List<String> plainTranslation;
  final bool instrumental;
  final String source;
  /// How confidently this result matches the requested track (0..1). Runtime
  /// only — not persisted, since a cached lyric was already matched once.
  final double matchScore;
  const Lyrics({
    this.plain = '',
    this.synced = const [],
    this.plainTranslation = const [],
    this.instrumental = false,
    this.source = '',
    this.matchScore = 0,
  });

  bool get hasSynced => synced.isNotEmpty;
  bool get hasBuiltinTranslation =>
      synced.any((e) => e.translated.isNotEmpty) ||
      plainTranslation.any((e) => e.trim().isNotEmpty);

  Map<String, dynamic> toJson() => {
        'plain': plain,
        'source': source,
        'instrumental': instrumental,
        'plainTranslation': plainTranslation,
        'synced': synced
            .map((e) => [
                  e.time.inMilliseconds,
                  e.text,
                  e.translated,
                  e.words
                      .map((w) => [w.startMs, w.durationMs, w.text])
                      .toList(),
                ])
            .toList(),
      };

  static Lyrics? fromJson(Map<String, dynamic> j) {
    try {
      final raw = (j['synced'] as List?) ?? const [];
      final synced = <LyricLine>[];
      for (final e in raw) {
        final row = e as List;
        final words = <LyricWord>[];
        if (row.length > 3 && row[3] is List) {
          for (final w in row[3] as List) {
            final wr = w as List;
            words.add(LyricWord(
              (wr[0] as num).toInt(),
              (wr[1] as num).toInt(),
              wr[2] as String,
            ));
          }
        }
        synced.add(LyricLine(
          Duration(milliseconds: (row[0] as num).toInt()),
          row[1] as String,
          translated: row.length > 2 ? (row[2] as String? ?? '') : '',
          words: words,
        ));
      }
      return Lyrics(
        plain: (j['plain'] as String?) ?? '',
        synced: synced,
        plainTranslation:
            ((j['plainTranslation'] as List?) ?? const []).cast<String>(),
        instrumental: j['instrumental'] == true,
        source: (j['source'] as String?) ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  int indexAt(Duration position) {
    if (synced.isEmpty) return -1;
    final ms = position.inMilliseconds;
    var lo = 0, hi = synced.length - 1, ans = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (synced[mid].time.inMilliseconds <= ms) {
        ans = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return ans;
  }
}

/// Lyric lookup. Two sources run in parallel and the better one wins:
///   * NetEase Cloud Music — best coverage for Chinese songs, and many entries
///     ship an official translation (`tlyric`) which makes external machine
///     translation unnecessary.
///   * LRCLIB — open, no key, strong for western catalogue.
class LyricsService {
  static final Map<String, Lyrics?> _cache = {};
  static SharedPreferences? _prefs;

  /// True when this track already has a persisted lyric entry.
  static Future<bool> hasCached({
    required String title,
    required String artist,
    required String album,
    required int durationMs,
  }) async {
    final k = _key(title, artist, album, durationMs ~/ 1000);
    if (_cache.containsKey(k) && _cache[k] != null) return true;
    final prefs = await _p;
    final raw = prefs.getString('lrc::$k');
    return raw != null && raw.isNotEmpty;
  }

  static Future<SharedPreferences> get _p async =>
      _prefs ??= await SharedPreferences.getInstance();

  /// Exact-second key. The old 4-second bucket made different edits of the
  /// same song share one cache entry and returned the wrong lyrics.
  ///
  /// The `v2` prefix invalidates every lyric cached by the previous matching
  /// algorithm (which blindly took the first search hit). Without bumping the
  /// cache namespace, fixing the matcher would have no visible effect on an
  /// existing library — the stale wrong lyric would keep winning the cache.
  static String _key(String t, String a, String al, int sec) =>
      'v2|${t.toLowerCase()}|${a.toLowerCase()}|${al.toLowerCase()}|$sec';

  /// [force] bypasses both cache layers and re-queries the network sources.
  static Future<Lyrics?> forceFetch({
    required String title,
    required String artist,
    required String album,
    required int durationMs,
  }) =>
      fetch(
        title: title,
        artist: artist,
        album: album,
        durationMs: durationMs,
        force: true,
      );

  static Future<Lyrics?> fetch({
    required String title,
    required String artist,
    required String album,
    required int durationMs,
    bool force = false,
  }) async {
    final k = _key(title, artist, album, durationMs ~/ 1000);
    if (!force && _cache.containsKey(k)) return _cache[k];

    // Persistent cache: lyrics are immutable, so one successful lookup per song
    // is enough — no need to hit the network again on later launches.
    final prefs = await _p;
    final cachedRaw = force ? null : prefs.getString('lrc::$k');
    if (cachedRaw != null) {
      if (cachedRaw.isEmpty) {
        // Older builds cached misses as an empty string, which permanently
        // hid lyrics for songs a source added later. Treat it as a miss and
        // drop the stale entry.
        await prefs.remove('lrc::$k');
      } else {
        Lyrics? cached;
        try {
          final decoded = jsonDecode(cachedRaw);
          if (decoded is Map<String, dynamic>) cached = Lyrics.fromJson(decoded);
        } catch (_) {
          cached = null;
        }
        if (cached != null) {
          _cache[k] = cached;
          return cached;
        }
        // Corrupted persisted entry: drop it and fall through to the network.
        await prefs.remove('lrc::$k');
      }
    }

    // All sources run in parallel and the best answer wins. This matters a lot
    // outside the Chinese catalogue: NetEase frequently answers "暂无歌词" for
    // Japanese/Korean tracks, while LRCLIB often has them.
    final results = await Future.wait<Lyrics?>([
      _netease(title, artist, durationMs)
          .timeout(const Duration(seconds: 8), onTimeout: () => null)
          .catchError((_) => null),
      _lrclib(title, artist, album, durationMs)
          .timeout(const Duration(seconds: 8), onTimeout: () => null)
          .catchError((_) => null),
      _qqmusic(title, artist, durationMs)
          .timeout(const Duration(seconds: 8), onTimeout: () => null)
          .catchError((_) => null),
    ]);

    Lyrics? best;
    var bestScore = -1;
    for (final candidate in results) {
      if (candidate == null) continue;
      final score = _score(candidate);
      if (score > bestScore) {
        bestScore = score;
        best = candidate;
      }
    }
    // Never keep a negative result in memory: the "retry" button must be able
    // to reach the network again in the same session.
    if (best != null) {
      _cache[k] = best;
      await prefs.setString('lrc::$k', jsonEncode(best.toJson()));
    } else {
      _cache.remove(k);
      await prefs.remove('lrc::$k');
    }
    return best;
  }

  /// Persists an already-parsed [Lyrics] under the same key that [fetch] and
  /// [hasCached] use. Cloud tracks get their lyrics straight from NetEase's
  /// payload (not through fetch), so they need this explicit write to share
  /// the one cache namespace and avoid re-downloading on every play.
  static Future<void> cacheLyrics(
    Lyrics lyrics, {
    required String title,
    required String artist,
    required String album,
    required int durationMs,
  }) async {
    final k = _key(title, artist, album, durationMs ~/ 1000);
    _cache[k] = lyrics;
    try {
      final prefs = await _p;
      await prefs.setString('lrc::$k', jsonEncode(lyrics.toJson()));
    } catch (_) {
      // A full/corrupt preference store must not break lyric display.
    }
  }

  /// Wipes every cached lyric (all versions) so the next play re-queries the
  /// network from scratch. Used by the "清空歌词缓存" action in settings.
  static Future<int> clearAllCache() async {
    _cache.clear();
    final prefs = await _p;
    final keys = prefs.getKeys().where((k) => k.startsWith('lrc::')).toList();
    for (final k in keys) {
      await prefs.remove(k);
    }
    return keys.length;
  }

  /// Ranks candidates: built-in translation first, then synced lines, then
  /// plain text. Ties are broken by line count so the fuller lyric wins.
  // ---------------- QQ 音乐 ----------------

  /// QQ Music covers a few gaps LRCLIB and NetEase both miss, particularly
  /// Japanese/Korean releases with Chinese translations.
  static Future<Lyrics?> _qqmusic(
      String title, String artist, int durationMs) async {
    try {
      final searchUri = Uri.https('c.y.qq.com', '/soso/fcgi-bin/client_search_cp', {
        'w': '$title $artist'.trim(),
        'format': 'json',
        'n': '10',
        't': '0',
      });
      final sr = await http.get(searchUri, headers: {
        'User-Agent': _ua,
        'Referer': 'https://y.qq.com',
      }).timeout(const Duration(seconds: 7));
      if (sr.statusCode != 200) return null;
      final sj = jsonDecode(utf8.decode(sr.bodyBytes)) as Map<String, dynamic>;
      final songs =
          (((sj['data'] as Map?)?['song'] as Map?)?['list'] as List?) ?? const [];
      if (songs.isEmpty) return null;

      // Score every candidate and keep the best-matching song instead of
      // blindly taking the first hit (which is often a cover/live/DJ edit).
      Map? picked;
      var pickedScore = 0.0;
      for (final s in songs) {
        final m = s as Map?;
        if (m == null) continue;
        final name = (m['songname'] ?? m['title'] ?? '').toString();
        final singers = ((m['singer'] as List?) ?? const [])
            .map((e) => ((e as Map)['name'] ?? '').toString())
            .join('/');
        final interval = (m['interval'] as num?)?.toInt() ?? 0; // seconds
        final sc = _matchScore(
          title: title,
          artist: artist,
          durationMs: durationMs,
          candTitle: name,
          candArtist: singers,
          candDurationMs: interval * 1000,
        );
        if (sc > pickedScore) {
          pickedScore = sc;
          picked = m;
        }
      }
      // Reject weak matches outright: better no lyric than the wrong song's.
      if (picked == null || pickedScore < 0.55) return null;
      final mid = picked['songmid']?.toString() ?? '';
      if (mid.isEmpty) return null;

      final lyricUri = Uri.https('c.y.qq.com', '/lyric/fcgi-bin/fcg_query_lyric_new.fcg', {
        'songmid': mid,
        'format': 'json',
        'nobase64': '0',
        'g_tk': '5381',
      });
      final lr = await http.get(lyricUri, headers: {
        'User-Agent': _ua,
        'Referer': 'https://y.qq.com',
      }).timeout(const Duration(seconds: 7));
      if (lr.statusCode != 200) return null;
      final raw = utf8.decode(lr.bodyBytes);
      // The endpoint wraps JSON in a MusicJsonCallback(...) shell.
      final start = raw.indexOf('{');
      final end = raw.lastIndexOf('}');
      if (start < 0 || end <= start) return null;
      final lj = jsonDecode(raw.substring(start, end + 1)) as Map<String, dynamic>;
      final lrc = _decodeB64(lj['lyric']?.toString() ?? '');
      final tr = _decodeB64(lj['trans']?.toString() ?? '');
      if (lrc.trim().isEmpty) return null;
      final lines = _parseLrc(lrc.replaceAll('&#58;', ':').replaceAll('&#46;', '.'));
      if (lines.isEmpty) return null;
      if (tr.trim().isNotEmpty) {
        final trLines = _parseLrc(tr.replaceAll('&#58;', ':').replaceAll('&#46;', '.'));
        final map = <int, String>{
          for (final t in trLines) t.time.inMilliseconds: t.text,
        };
        for (var i = 0; i < lines.length; i++) {
          final hit = map[lines[i].time.inMilliseconds];
          if (hit != null && hit.isNotEmpty) {
            lines[i] = LyricLine(lines[i].time, lines[i].text, translated: hit);
          }
        }
      }
      return Lyrics(
        synced: _stripHeader(lines, title, artist),
        plain: lines.map((e) => e.text).join('\n'),
        source: 'QQ音乐',
        matchScore: pickedScore,
      );
    } catch (_) {
      return null;
    }
  }

  static String _decodeB64(String s) {
    if (s.isEmpty) return '';
    try {
      return utf8.decode(base64.decode(s));
    } catch (_) {
      return s;
    }
  }

  /// Parses NetEase's karaoke ("yrc") payload:
  /// `[lineStart,lineDuration](charStart,charDuration,0)字(charStart,...)字...`
  ///
  /// Older payloads use JSON objects (`{"t":0,"c":[{"tx":"..."}]}`) and simply
  /// carry no per-character timing; those are ignored here and the plain LRC is
  /// used instead.
  static final _yrcLineRe = RegExp(r'\[(\d+),(\d+)\]');
  static final _yrcWordRe = RegExp(r'\((\d+),(\d+),(-?\d+)\)([^()]*)');

  static List<LyricLine> _parseYrc(String raw) {
    final out = <LyricLine>[];
    for (final rawLine in const LineSplitter().convert(raw)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final head = _yrcLineRe.matchAsPrefix(line);
      if (head == null) continue;
      final lineStart = int.parse(head.group(1)!);
      final body = line.substring(head.end);
      final words = <LyricWord>[];
      final buf = StringBuffer();
      for (final m in _yrcWordRe.allMatches(body)) {
        final text = m.group(4) ?? '';
        if (text.isEmpty) continue;
        words.add(LyricWord(int.parse(m.group(1)!), int.parse(m.group(2)!), text));
        buf.write(text);
      }
      final text = buf.toString().trim();
      if (text.isEmpty || words.isEmpty) continue;
      out.add(LyricLine(
        Duration(milliseconds: lineStart),
        text,
        words: words,
      ));
    }
    out.sort((a, b) => a.time.compareTo(b.time));
    return out;
  }

  // ---------------- Match scoring ----------------

  /// Normalises a title/artist for fuzzy comparison: lower-case, strip
  /// bracketed asides ((Live), [Remix], （中文名）), punctuation and spaces.
  static String _norm(String s) {
    var t = s.toLowerCase();
    t = t.replaceAll(RegExp(r'[\(（\[【].*?[\)）\]】]'), ' ');
    // Strip punctuation/space in several passes so we never need to escape a
    // quote inside a single raw string literal.
    t = t.replaceAll(RegExp(r'[\s\-–—_/\\|]+'), '');
    t = t.replaceAll(RegExp(r'[,，。.!！?？:：;；]+'), '');
    t = t.replaceAll(RegExp('[\'"“”‘’·・]+'), '');
    return t;
  }

  /// Similarity 0..1 between two normalised strings. Exact match wins;
  /// containment is strong; otherwise a bigram Dice coefficient.
  static double _sim(String a, String b) {
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1;
    if (a.contains(b) || b.contains(a)) {
      final shorter = a.length < b.length ? a.length : b.length;
      final longer = a.length < b.length ? b.length : a.length;
      // Long titles that merely contain a short one are weaker matches.
      return 0.6 + 0.35 * (shorter / longer);
    }
    if (a.length < 2 || b.length < 2) return 0;
    final ba = <String>{};
    for (var i = 0; i < a.length - 1; i++) {
      ba.add(a.substring(i, i + 2));
    }
    var hits = 0;
    for (var i = 0; i < b.length - 1; i++) {
      if (ba.contains(b.substring(i, i + 2))) hits++;
    }
    final total = (a.length - 1) + (b.length - 1);
    return total == 0 ? 0 : (2 * hits / total).clamp(0.0, 0.8);
  }

  /// Composite match score (0..1) for a candidate result. Title dominates;
  /// artist and duration break ties. Used both to pick the right song among
  /// search results and to rank sources, so a popular song's live/DJ/cover
  /// version can never beat the studio original.
  static double _matchScore({
    required String title,
    required String artist,
    required int durationMs,
    required String candTitle,
    required String candArtist,
    required int candDurationMs,
  }) {
    final ts = _sim(_norm(title), _norm(candTitle));
    final nt = _norm(artist);
    final nc = _norm(candArtist);
    final as = (nt.isEmpty || nc.isEmpty) ? 0.5 : _sim(nt, nc);
    double ds = 0.5;
    if (durationMs > 0 && candDurationMs > 0) {
      final d = (durationMs - candDurationMs).abs() / 1000.0;
      if (d <= 2) {
        ds = 1.0;
      } else if (d <= 5) {
        ds = 0.85;
      } else if (d <= 10) {
        ds = 0.6;
      } else if (d <= 30) {
        ds = 0.3;
      } else {
        ds = 0.0;
      }
    }
    return ts * 0.55 + as * 0.30 + ds * 0.15;
  }

  /// Drops a leading "Title - Artist" / "Artist - Title" header line that some
  /// sources emit as the first lyric. Matched against the requested values so
  /// we only remove genuine headers, never a real first line.
  static List<LyricLine> _stripHeader(
      List<LyricLine> lines, String title, String artist) {
    if (lines.isEmpty) return lines;
    final nt = _norm(title);
    final na = _norm(artist);
    final out = <LyricLine>[];
    for (var i = 0; i < lines.length; i++) {
      final text = lines[i].text;
      final n = _norm(text);
      final looksLikeHeader = i == 0 &&
          ((nt.isNotEmpty && (n.contains(nt) || n == nt)) ||
              (na.isNotEmpty && (n.contains(na) || n == na))) &&
          (text.contains('-') || text.contains('–') || text.contains('—'));
      if (looksLikeHeader) continue;
      out.add(lines[i]);
    }
    // Never strip everything.
    return out.isEmpty ? lines : out;
  }

  static int _score(Lyrics l) {
    // Match confidence MUST dominate. The old +10000 bonus for a built-in
    // translation could make a completely different song (e.g. the English
    // cover of a Chinese track) win over the correct lyric, and the app then
    // showed that wrong song's translation.
    var score = (l.matchScore * 10000).round();
    // The library comes from NetEase; favour its catalogue when two results
    // are otherwise close (worth up to 0.15 of match confidence).
    if (l.source == '网易云') score += 1500;
    if (l.hasSynced) score += 600;
    // Everything else is only a tie-breaker between equally good matches.
    if (l.hasBuiltinTranslation) score += 300;
    score += (l.hasSynced ? l.synced.length : l.plain.length ~/ 20)
        .clamp(0, 300)
        .round();
    return score;
  }

  static const _ua = 'Mozilla/5.0 (Linux; Android 14) MusicApp/1.2';

  // ---------------- NetEase Cloud Music ----------------

  // NetEase rate-limits a burst of lookups: once tripped, every request just
  // times out (6-8s each), which turns a 237-song refresh into an hour-long
  // crawl. Track consecutive misses and short-circuit to the other sources
  // for a cool-down window instead of paying the timeout on every song.
  static int _neteaseMissStreak = 0;
  static DateTime _neteaseCooldownUntil = DateTime(1970);
  static const int _neteaseCooldownSecs = 90;
  static const int _neteaseMissLimit = 5;

  static bool get _neteaseCooling =>
      DateTime.now().isBefore(_neteaseCooldownUntil);

  /// Builds Lyrics from an already-fetched NetEase lyric payload. Used by the
  /// cloud player so lyrics come from the exact song id, not a fuzzy search.
  static Lyrics? fromNeteasePayload(
    Map<String, dynamic> j, {
    required String title,
    required String artist,
  }) {
    final lrc = (j['lrc'] as Map?)?['lyric'] as String? ?? '';
    final tlyric = (j['tlyric'] as Map?)?['lyric'] as String? ?? '';
    if (lrc.trim().isEmpty || lrc.contains('暂无歌词')) return null;
    final lines = _parseLrc(lrc);
    if (lines.isEmpty) return null;
    final yrc = (j['yrc'] as Map?)?['lyric'] as String? ?? '';
    if (yrc.trim().isNotEmpty) {
      final wordLines = _parseYrc(yrc);
      if (wordLines.isNotEmpty) {
        lines
          ..clear()
          ..addAll(wordLines);
      }
    }
    final trLines = _parseLrc(tlyric);
    if (trLines.isNotEmpty) {
      final map = <int, String>{};
      for (final t in trLines) {
        map[t.time.inMilliseconds] = t.text;
      }
      for (var i = 0; i < lines.length; i++) {
        final exact = map[lines[i].time.inMilliseconds];
        if (exact != null && exact.isNotEmpty) {
          lines[i] = LyricLine(lines[i].time, lines[i].text, translated: exact);
          continue;
        }
        var bestDelta = 401;
        String bestText = '';
        for (final e in map.entries) {
          final d = (e.key - lines[i].time.inMilliseconds).abs();
          if (d < bestDelta) {
            bestDelta = d;
            bestText = e.value;
          }
        }
        if (bestText.isNotEmpty) {
          lines[i] = LyricLine(lines[i].time, lines[i].text, translated: bestText);
        }
      }
    }
    final trimmed = _stripHeader(lines, title, artist);
    return Lyrics(synced: trimmed, plain: trimmed.map((e) => e.text).join('\n'), source: '网易云');
  }

  static Future<Lyrics?> _netease(String title, String artist, int durationMs) async {
    if (_neteaseCooling) return null;
    final hit = await _neteaseSearchId(title, artist, durationMs);
    if (hit == null) {
      if (++_neteaseMissStreak >= _neteaseMissLimit) {
        _neteaseCooldownUntil =
            DateTime.now().add(const Duration(seconds: _neteaseCooldownSecs));
        _neteaseMissStreak = 0;
      }
      return null;
    }
    _neteaseMissStreak = 0;
    final id = hit.id;
    // The /v1 endpoint additionally returns `yrc`: the karaoke track where
    // every character carries its own start time and duration.
    final uri = Uri.parse(
        'https://music.163.com/api/song/lyric/v1'
        '?id=$id&lv=-1&kv=-1&tv=-1&yv=-1&rv=-1');
    final r = await http.get(uri, headers: {
      'User-Agent': _ua,
      'Referer': 'https://music.163.com',
    }).timeout(const Duration(seconds: 6));
    if (r.statusCode != 200) return null;
    final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
    final lrc = (j['lrc'] as Map?)?['lyric'] as String? ?? '';
    final tlyric = (j['tlyric'] as Map?)?['lyric'] as String? ?? '';
    if (lrc.trim().isEmpty) return null;
    // NetEase answers "暂无歌词" / "纯音乐，请欣赏" for tracks it has no lyrics
    // for; those placeholders must not shadow a real result from another source.
    if (lrc.contains('暂无歌词')) return null;

    final lines = _parseLrc(lrc);
    if (lines.isEmpty) return null;

    // Prefer character-level timing when the source provides it.
    final yrc = (j['yrc'] as Map?)?['lyric'] as String? ?? '';
    if (yrc.trim().isNotEmpty) {
      final wordLines = _parseYrc(yrc);
      if (wordLines.isNotEmpty) {
        lines
          ..clear()
          ..addAll(wordLines);
      }
    }
    final trLines = _parseLrc(tlyric);
    if (trLines.isNotEmpty) {
      // Attach each translation to the nearest timestamp.
      final map = <int, String>{};
      for (final t in trLines) {
        map[t.time.inMilliseconds] = t.text;
      }
      for (var i = 0; i < lines.length; i++) {
        final exact = map[lines[i].time.inMilliseconds];
        if (exact != null && exact.isNotEmpty) {
          lines[i] = LyricLine(lines[i].time, lines[i].text, translated: exact);
          continue;
        }
        // Fall back to the closest translation within 400ms.
        var bestDelta = 401;
        String bestText = '';
        for (final e in map.entries) {
          final d = (e.key - lines[i].time.inMilliseconds).abs();
          if (d < bestDelta) {
            bestDelta = d;
            bestText = e.value;
          }
        }
        if (bestText.isNotEmpty) {
          lines[i] = LyricLine(lines[i].time, lines[i].text, translated: bestText);
        }
      }
    }
    final trimmed = _stripHeader(lines, title, artist);
    return Lyrics(
      synced: trimmed,
      plain: trimmed.map((e) => e.text).join('\n'),
      source: '网易云',
      matchScore: hit.score,
    );
  }

  static Future<({int id, double score})?> _neteaseSearchId(
      String title, String artist, int durationMs) async {
    final variants = <String>[
      '$title $artist'.trim(),
      title,
    ];
    ({int id, double score})? best;
    for (final kw in variants) {
      if (kw.trim().isEmpty) continue;
      try {
        final r = await http
            .post(
              Uri.parse('https://music.163.com/api/search/get/web'),
              headers: {
                'User-Agent': _ua,
                'Referer': 'https://music.163.com',
                'Content-Type': 'application/x-www-form-urlencoded',
              },
              body: {
                's': kw,
                'type': '1',
                'limit': '10',
                'offset': '0',
              },
            )
            .timeout(const Duration(seconds: 6));
        if (r.statusCode != 200) continue;
        final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
        final songs = ((j['result'] as Map?)?['songs'] as List?) ?? const [];
        for (final s in songs) {
          final m = s as Map?;
          if (m == null) continue;
          final id = m['id'];
          if (id is! num) continue;
          final name = (m['name'] ?? '').toString();
          final singers = ((m['artists'] as List?) ?? const [])
              .map((e) => ((e as Map)['name'] ?? '').toString())
              .join('/');
          final dur = (m['duration'] as num?)?.toInt() ?? 0;
          final sc = _matchScore(
            title: title,
            artist: artist,
            durationMs: durationMs,
            candTitle: name,
            candArtist: singers,
            candDurationMs: dur,
          );
          if (best == null || sc > best.score) {
            best = (id: id.toInt(), score: sc);
          }
        }
        // A confident hit is enough; stop probing weaker keyword variants.
        if (best != null && best.score >= 0.75) break;
      } catch (e) {
        debugPrint('netease search failed: $e');
      }
    }
    if (best == null || best.score < 0.55) return null;
    return best;
  }

  // ---------------- LRCLIB ----------------

  static Future<Lyrics?> _lrclib(
      String title, String artist, String album, int durationMs) async {
    final got = await _lrclibGet(title, artist, album, durationMs) ??
        await _lrclibSearch(title, artist, durationMs);
    if (got == null) return null;
    // LRCLIB's exact lookup already matches track+artist+album, but its
    // search fallback can return a different edit; score it and strip any
    // header line the same way the other sources do.
    final trimmed = _stripHeader(got.synced, title, artist);
    return Lyrics(
      plain: got.plain,
      synced: trimmed,
      plainTranslation: got.plainTranslation,
      instrumental: got.instrumental,
      source: got.source,
      matchScore: got.matchScore,
    );
  }

  static Future<Lyrics?> _lrclibGet(
      String title, String artist, String album, int durationMs) async {
    try {
      final uri = Uri.https('lrclib.net', '/api/get', {
        'track_name': title,
        'artist_name': artist,
        'album_name': album,
        'duration': (durationMs / 1000).round().toString(),
      });
      final r = await http.get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 6));
      if (r.statusCode != 200) return null;
      final parsed = _fromLrclibJson(
          jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>);
      if (parsed == null) return null;
      // Exact track+artist+album+duration lookup is the strongest signal.
      return Lyrics(
        plain: parsed.plain,
        synced: parsed.synced,
        plainTranslation: parsed.plainTranslation,
        instrumental: parsed.instrumental,
        source: parsed.source,
        matchScore: 1.0,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<Lyrics?> _lrclibSearch(
      String title, String artist, int durationMs) async {
    try {
      final uri = Uri.https('lrclib.net', '/api/search', {
        'track_name': title,
        'artist_name': artist,
      });
      final r = await http.get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 6));
      if (r.statusCode != 200) return null;
      final list = jsonDecode(utf8.decode(r.bodyBytes)) as List<dynamic>;
      if (list.isEmpty) return null;
      Map<String, dynamic>? best;
      var bestScore = double.negativeInfinity;
      for (final e in list) {
        final m = e as Map<String, dynamic>;
        final d = (m['duration'] as num?)?.toDouble() ?? 0.0;
        final hasSync = (m['syncedLyrics'] as String?)?.isNotEmpty == true;
        final ms = _matchScore(
          title: title,
          artist: artist,
          durationMs: durationMs,
          candTitle: (m['trackName'] ?? '').toString(),
          candArtist: (m['artistName'] ?? '').toString(),
          candDurationMs: d.round(),
        );
        // Blend the textual/artist/time match with the sync bonus so a
        // synced wrong song can't outrank the correct plain one.
        final score = ms + (hasSync ? 0.08 : 0.0);
        if (score > bestScore) {
          bestScore = score;
          best = m;
        }
      }
      if (best == null || bestScore < 0.5) return null;
      final parsed = _fromLrclibJson(best);
      if (parsed == null) return null;
      return Lyrics(
        plain: parsed.plain,
        synced: parsed.synced,
        plainTranslation: parsed.plainTranslation,
        instrumental: parsed.instrumental,
        source: parsed.source,
        matchScore: bestScore.clamp(0.0, 1.0),
      );
    } catch (_) {
      return null;
    }
  }

  static Lyrics? _fromLrclibJson(Map<String, dynamic> j) {
    final syncedRaw = (j['syncedLyrics'] as String?) ?? '';
    final plainRaw = (j['plainLyrics'] as String?) ?? '';
    final instrumental = j['instrumental'] == true;
    final synced = _parseLrc(syncedRaw);
    if (synced.isEmpty && plainRaw.isEmpty && !instrumental) return null;
    return Lyrics(
      plain: plainRaw,
      synced: synced,
      instrumental: instrumental,
      source: 'LRCLIB',
    );
  }

  // ---------------- LRC parsing ----------------

  static final _lineRe = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
  static final _metaRe = RegExp(r'^\[[a-zA-Z]+:.*\]$');

  /// Timed lines such as "词曲 : xxx" / "制作人 : xxx" are credits, not lyrics.
  static final _creditRe = RegExp(
    r'^\s*(作词|作曲|编曲|制作人|制作|词曲|填词|谱曲|原唱|演唱|监制|混音|母带|录音|'
    r'吉他|贝斯|鼓|键盘|和声|弦乐|出品|发行|统筹|策划|文案|设计|'
    r'OP|SP|Producer|Composer|Lyricist|Arranger|Mixing|Mastering|Written|'
    r'Music|Lyrics|Produced)\s*[:：]',
    caseSensitive: false,
  );
  /// Single-character Chinese credit labels such as "词：" / "曲：".
  static final _creditShortRe = RegExp(r'^\s*(词|曲|唱)\s*[:：]');

  static List<LyricLine> _parseLrc(String raw) {
    if (raw.trim().isEmpty) return const [];
    final out = <LyricLine>[];
    for (final line in const LineSplitter().convert(raw)) {
      final t = line.trim();
      if (t.isEmpty || _metaRe.hasMatch(t)) continue;
      final matches = _lineRe.allMatches(line).toList();
      if (matches.isEmpty) continue;
      final text = line.replaceAll(_lineRe, '').trim();
      if (text.isEmpty) continue;
      if (_creditRe.hasMatch(text)) continue;
      if (_creditShortRe.hasMatch(text)) continue;
      for (final m in matches) {
        final min = int.parse(m.group(1)!);
        final sec = int.parse(m.group(2)!);
        final frac = int.parse((m.group(3) ?? '0').padRight(3, '0').substring(0, 3));
        out.add(LyricLine(
          Duration(minutes: min, seconds: sec, milliseconds: frac),
          text,
        ));
      }
    }
    out.sort((a, b) => a.time.compareTo(b.time));
    return out;
  }
}