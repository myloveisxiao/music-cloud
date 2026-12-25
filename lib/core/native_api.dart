import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/track.dart';

/// Thin wrapper around the Android Media3/ExoPlayer bridge.
///
/// Native code can legitimately return errors (service not ready, no picker,
/// native exception). A method-channel failure must never leave a UI spinner
/// hanging, so every call has a safe fallback here.
class NativeApi {
  static const MethodChannel _ch = MethodChannel('com.emerald.music/native');
  static const EventChannel _events = EventChannel('com.emerald.music/events');

  static Future<T?> _safe<T>(Future<T?> Function() call) async {
    try {
      return await call();
    } catch (_) {
      return null;
    }
  }

  static Future<void> _safeVoid(Future<dynamic> Function() call) async {
    try {
      await call();
    } catch (_) {
      // No user-visible action: optimistic local state stays as-is.
    }
  }

  static Stream<Map<String, dynamic>> get events => _events
      .receiveBroadcastStream()
      .where((e) => e is Map)
      .map((e) => Map<String, dynamic>.from(e as Map));

  static Future<bool> ensurePermission() async =>
      await _safe(() => _ch.invokeMethod<bool>('ensurePermission')) ?? false;

  /// Opens the system folder picker. Returns the selected absolute path, or
  /// null when the user cancels or the picker is unavailable.
  static Future<String?> pickFolder() =>
      _safe(() => _ch.invokeMethod<String>('pickFolder'));

  static Future<List<Track>> scan({List<String> folders = const []}) async {
    final raw = await _safe(
          () => _ch.invokeMethod<List<dynamic>>('scan', {'folders': folders}),
        ) ??
        const [];
    return raw
        .whereType<Map>()
        .map((m) => Track.fromMap(m))
        .toList(growable: false);
  }

  /// Cached album-art bytes, previously held by LibraryController (deleted
  /// with the local-player code). Artwork is immutable for a given album id,
  /// so a process-lifetime map is safe and avoids repeated native decodes.
  static final Map<String, Uint8List?> _albumArtCache = {};

  static Future<Uint8List?> albumArt(String albumId) {
    if (albumId.isEmpty) return Future.value(null);
    final cached = _albumArtCache[albumId];
    if (cached != null || _albumArtCache.containsKey(albumId)) {
      return Future.value(cached);
    }
    return _safe(() => _ch.invokeMethod<Uint8List>('albumArt', {'albumId': albumId}))
        .then((bytes) {
      _albumArtCache[albumId] = bytes;
      return bytes;
    });
  }

  static Future<void> play(List<Track> tracks, int index, {bool autoPlay = true}) =>
      _safeVoid(
        () => _ch.invokeMethod('play', {
          'tracks': tracks.map((t) => t.toMap()).toList(),
          'index': index,
          'autoPlay': autoPlay,
        }),
      );

  /// Hot-swaps the current queue item's expired/placeholder uri with a fresh
  /// playable URL, keeping position and play/pause state intact.
  static Future<void> replaceCurrentUri(String url) => _safeVoid(
        () => _ch.invokeMethod('replaceCurrentUri', {'url': url}),
      );

  static Future<void> playPause() => _safeVoid(() => _ch.invokeMethod('playPause'));
  static Future<void> pause() => _safeVoid(() => _ch.invokeMethod('pause'));
  static Future<void> next() => _safeVoid(() => _ch.invokeMethod('next'));
  static Future<void> prev() => _safeVoid(() => _ch.invokeMethod('prev'));
  static Future<void> seek(int ms) =>
      _safeVoid(() => _ch.invokeMethod('seek', {'position': ms}));
  static Future<void> setVolume(double v) =>
      _safeVoid(() => _ch.invokeMethod('setVolume', {'volume': v}));
  static Future<void> setRepeatMode(int mode) =>
      _safeVoid(() => _ch.invokeMethod('setRepeatMode', {'mode': mode}));
  static Future<void> setShuffle(bool on) =>
      _safeVoid(() => _ch.invokeMethod('setShuffle', {'on': on}));
  static Future<void> queueAdd(List<Track> tracks, {bool playNext = false}) =>
      _safeVoid(() => _ch.invokeMethod('queueAdd', {
            'tracks': tracks.map((t) => t.toMap()).toList(),
            'playNext': playNext,
          }));
  static Future<void> queueMove(int from, int to) => _safeVoid(
        () => _ch.invokeMethod('queueMove', {'from': from, 'to': to}),
      );
  static Future<void> queueRemove(int index) =>
      _safeVoid(() => _ch.invokeMethod('queueRemove', {'index': index}));
  static Future<void> queueClear() => _safeVoid(() => _ch.invokeMethod('queueClear'));
  static Future<void> playAt(int index) =>
      _safeVoid(() => _ch.invokeMethod('playAt', {'index': index}));

  static Future<Map<String, dynamic>> state() async {
    final m = await _safe(() => _ch.invokeMethod<Map>('state'));
    return m == null ? {'ready': false} : Map<String, dynamic>.from(m);
  }

  static Future<Map<String, dynamic>> audioDevices() async {
    final m = await _safe(() => _ch.invokeMethod<Map>('audioDevices'));
    return m == null
        ? {'devices': const [], 'selectedId': 0}
        : Map<String, dynamic>.from(m);
  }

  static Future<void> selectAudioDevice(int id) =>
      _safeVoid(() => _ch.invokeMethod('selectAudioDevice', {'id': id}));

  /// Online audio cache (0 = disabled).
  static Future<void> setCacheLimit(int bytes) =>
      _safeVoid(() => _ch.invokeMethod('setCacheLimit', {'bytes': bytes}));

  static Future<void> clearCache() =>
      _safeVoid(() => _ch.invokeMethod('clearCache'));

  static Future<int> cacheSize() async {
    final v = await _safe(() => _ch.invokeMethod<int>('cacheSize'));
    return v ?? 0;
  }

  /// Saves a rendered PNG into the device gallery (Pictures/Music).
  /// Returns the MediaStore URI (Android 10+) or the file path on legacy.
  static Future<String?> saveImage(Uint8List bytes, {required String name}) =>
      _safe(() => _ch.invokeMethod<String>('saveImage', {
            'bytes': bytes,
            'name': name,
          }));

  static Future<Map<String, dynamic>> eqInfo() async {
    final m = await _safe(() => _ch.invokeMethod<Map>('eqInfo'));
    return m == null ? {'available': false} : Map<String, dynamic>.from(m);
  }

  static Future<void> eqEnabled(bool enabled) =>
      _safeVoid(() => _ch.invokeMethod('eqEnabled', {'enabled': enabled}));
  static Future<void> eqBand(int index, int level) => _safeVoid(
        () => _ch.invokeMethod('eqBand', {'index': index, 'level': level}),
      );
  static Future<void> eqPreset(int index) =>
      _safeVoid(() => _ch.invokeMethod('eqPreset', {'index': index}));
  static Future<void> sleepTimer(int minutes, {bool fade = true}) => _safeVoid(
        () => _ch.invokeMethod('sleepTimer', {'minutes': minutes, 'fade': fade}),
      );

  /// Requests a display refresh rate (0 = let the system decide).
  static Future<void> setRefreshRate(double hz) =>
      _safeVoid(() => _ch.invokeMethod('setRefreshRate', {'hz': hz}));

  static Future<Map<String, dynamic>> refreshRateInfo() async {
    final m = await _safe(() => _ch.invokeMethod<Map>('getRefreshRate'));
    return m == null
        ? {'current': 0.0, 'peak': 0.0, 'modes': const <double>[]}
        : Map<String, dynamic>.from(m);
  }

  static Future<Map<String, dynamic>> appInfo() async {
    final m = await _safe(() => _ch.invokeMethod<Map>('appInfo'));
    return m == null ? {} : Map<String, dynamic>.from(m);
  }

  static Future<void> setKeepAwake(bool on) =>
      _safeVoid(() => _ch.invokeMethod('setKeepAwake', {'on': on}));
}
