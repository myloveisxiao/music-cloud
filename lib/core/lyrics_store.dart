import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/track.dart';
import 'lyrics_service.dart';
import 'lyrics_translation_service.dart';
import 'netease_api.dart';

/// Holds the lyrics of the *currently playing* track so several widgets can
/// show the same lines without refetching or re-translating them.
class LyricsStore extends ChangeNotifier {
  Lyrics? _lyrics;
  List<String>? _translation;
  bool _loading = false;
  String _trackKey = '';
  /// Calibration is per song: keyed by Track.key, persisted across restarts.
  static const _offsetsPrefKey = 'lyric_offsets_v1';
  final Map<String, int> _offsets = {};
  SharedPreferences? _prefs;
  bool _offsetsLoaded = false;
  int _offsetMs = 0;

  /// Manual lyric sync offset of the *current* song in ms
  /// (positive = lyrics appear later).
  int get offsetMs => _offsetMs;

  /// Loads saved per-song calibrations. Safe to call more than once.
  Future<void> init() async {
    if (_offsetsLoaded) return;
    try {
      _prefs = await SharedPreferences.getInstance();
      final raw = _prefs!.getString(_offsetsPrefKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            final n = v is num ? v.toInt() : int.tryParse(v.toString());
            if (n != null) _offsets[k.toString()] = n;
          });
        }
      }
    } catch (_) {
      // A corrupt preference must never block lyrics from loading.
    }
    _offsetsLoaded = true;
    if (_trackKey.isNotEmpty) {
      final saved = _offsets[_trackKey] ?? 0;
      if (saved != _offsetMs) {
        _offsetMs = saved;
        notifyListeners();
      }
    }
  }

  /// Changes the calibration of the current song only and saves it.
  Future<void> setOffsetMs(int value) async {
    if (_trackKey.isEmpty) return;
    if (_offsetMs == value && _offsets[_trackKey] == value) return;
    _offsetMs = value;
    _offsets[_trackKey] = value;
    notifyListeners();
    try {
      _prefs ??= await SharedPreferences.getInstance();
      await _prefs!.setString(_offsetsPrefKey, jsonEncode(_offsets));
    } catch (_) {
      // Keep the in-memory value even when persistence is unavailable.
    }
  }

  Future<void> resetOffsetMs() => setOffsetMs(0);
  /// Whether to show translations alongside original lyrics.
  /// Backing field is private so toggling notifies every listener (lyric page,
  /// inline line and settings switch all stay in sync without hacks).
  bool _showTranslation = true;
  bool get showTranslation => _showTranslation;
  set showTranslation(bool value) {
    if (_showTranslation == value) return;
    _showTranslation = value;
    notifyListeners();
  }

  Lyrics? get lyrics => _lyrics;
  List<String>? get translation => _translation;
  bool get loading => _loading;

  /// True when the current track's lyrics came with per-line translations,
  /// or machine translation produced usable output.
  bool get hasTranslation => _translation != null &&
      _translation!.any((e) => e.trim().isNotEmpty);

  Future<void> load(Track track) async {
    if (_trackKey == track.key && (_lyrics != null || _loading)) return;
    await _fetch(track, force: false);
  }

  /// Re-downloads lyrics for [track] even if a cached copy exists.
  /// Returns true when lyrics were found.
  Future<bool> refresh(Track track) async {
    await _fetch(track, force: true);
    return _lyrics != null;
  }

  /// Drops the in-memory lyric/translation state after the persistent caches
  /// are cleared, so the currently open song re-fetches instead of showing the
  /// old (possibly wrong) lyric.
  void clearInMemory() {
    _lyrics = null;
    _translation = null;
    _trackKey = '';
    notifyListeners();
  }

  /// Downloads and caches lyrics for a whole list of tracks.
  ///
  /// Existing cache entries are skipped unless [force]. [onProgress] receives
  /// (done, total) after every track so a settings screen can show progress.
  Future<({int found, int missing})> precacheAll(
    List<Track> tracks, {
    bool force = false,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    var found = 0;
    var missing = 0;
    final total = tracks.length;
    for (var i = 0; i < total; i++) {
      if (cancelled?.call() == true) break;
      final t = tracks[i];
      if (!force && t.duration > 0) {
        final has = await LyricsService.hasCached(
          title: t.title,
          artist: t.artist,
          album: t.album,
          durationMs: t.duration,
        );
        if (has) {
          found++;
          onProgress?.call(i + 1, total);
          continue;
        }
      }
      final l = await LyricsService.fetch(
        title: t.title,
        artist: t.artist,
        album: t.album,
        durationMs: t.duration,
        force: force,
      );
      // Warm the machine-translation cache too, so the first play is instant.
      // Fire-and-forget: a bulk refresh must not block on translation (which
      // waits out the Google timeout per song) — the lyric page translates on
      // demand anyway.
      if (l != null) {
        found++;
        if (!l.hasBuiltinTranslation && l.hasSynced) {
          final src = l.synced.map((e) => e.text).toList(growable: false);
          if (LyricsTranslationService.looksEnglish(src)) {
            // ignore: discarded_futures
            LyricsTranslationService.translate(src);
          }
        }
      } else {
        missing++;
      }
      onProgress?.call(i + 1, total);
      // Small gap so the remaining sources are not hammered back-to-back.
      if (i + 1 < total) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      // Space out network lookups: NetEase/QQ rate-limit a burst of a few
      // hundred requests and start returning empty results, which looks like
      // "no lyrics" for songs that actually have them. A short gap keeps the
      // bulk cache pass reliable.
      if (i + 1 < total) {
        await Future<void>.delayed(const Duration(milliseconds: 180));
      }
    }
    notifyListeners();
    return (found: found, missing: missing);
  }

  Future<void> _fetch(Track track, {required bool force}) async {
    await init();
    _trackKey = track.key;
    // Restore this song's own calibration before rendering any lyric line.
    _offsetMs = _offsets[track.key] ?? 0;
    _lyrics = null;
    _translation = null;
    _loading = true;
    notifyListeners();

    final myKey = track.key;
    Lyrics? l;
    try {
      if (track.source == 'netease' || track.uri.startsWith('netease://')) {
        // Cloud lyrics come straight from NetEase's payload, but still share
        // the same persisted cache as LyricsService so replays are offline and
        // instant. Check the cache first unless a forced refresh was asked.
        final cached = !force &&
            await LyricsService.hasCached(
              title: track.title,
              artist: track.artist,
              album: track.album,
              durationMs: track.duration,
            );
        if (cached) {
          l = await LyricsService.fetch(
            title: track.title,
            artist: track.artist,
            album: track.album,
            durationMs: track.duration,
          );
        } else {
          final id = int.tryParse(track.id) ?? 0;
          final payload = await NeteaseApi.lyric(id);
          l = payload == null
              ? null
              : LyricsService.fromNeteasePayload(
                  payload,
                  title: track.title,
                  artist: track.artist,
                );
          if (l != null) {
            // Write under the same key LyricsService uses, so precache/clear
            // and this on-demand path all see one consistent cache.
            await LyricsService.cacheLyrics(
              l,
              title: track.title,
              artist: track.artist,
              album: track.album,
              durationMs: track.duration,
            );
          }
        }
      } else {
        l = await LyricsService.fetch(
          title: track.title,
          artist: track.artist,
          album: track.album,
          durationMs: track.duration,
          force: force,
        );
      }
    } catch (_) {
      l = null; // A bad cache entry or offline burst must not freeze the UI.
    }
    if (_trackKey != myKey) return; // track changed while loading
    _lyrics = l;
    _loading = false;
    notifyListeners();

    if (l == null) return;
    try {
      await _translate(l);
    } catch (_) {
      _translation = null;
    }
    if (_trackKey != myKey) return;
    notifyListeners();
  }

  Future<void> _translate(Lyrics l) async {
    final src = l.hasSynced
        ? l.synced.map((e) => e.text).toList(growable: false)
        : _splitPlain(l.plain);

    if (l.hasBuiltinTranslation) {
      _translation = l.hasSynced
          ? l.synced.map((e) => e.translated).toList(growable: false)
          : List<String>.generate(
              src.length,
              (i) => i < l.plainTranslation.length ? l.plainTranslation[i] : '',
            );
      return;
    }
    if (!LyricsTranslationService.looksEnglish(src)) return;
    final tr = await LyricsTranslationService.translate(src);
    _translation = tr;
  }

  static List<String> _splitPlain(String text) => text
      .split(RegExp(r'\r\n|\r|\n'))
      .where((l) => l.trim().isNotEmpty)
      .toList(growable: false);

  /// Line pair (original, translated) at this playback position.
  ({String text, String translation})? lineAt(Duration position) {
    final l = _lyrics;
    if (l == null) return null;
    final tr = _translation;
    if (l.hasSynced) {
      final i = l.indexAt(position);
      if (i < 0) return null;
      final line = l.synced[i];
      final builtin = line.translated;
      final machine = (tr != null && i < tr.length) ? tr[i] : '';
      return (text: line.text, translation: builtin.isNotEmpty ? builtin : machine);
    }
    return null;
  }
}
