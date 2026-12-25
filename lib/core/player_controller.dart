import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/track.dart';
import 'native_api.dart';

/// Result of re-resolving the current track's URL, e.g. after a quality change.
/// Only [unavailable] should make the caller roll back the setting; [aborted]
/// covers transient/off-path cases (network hiccup, widget gone, track already
/// switched) that must not overwrite what the user picked.
enum UrlRefreshResult { ok, unavailable, aborted }

class PlayerController extends ChangeNotifier {
  List<Track> queue = const [];
  int index = 0;
  bool playing = false;
  bool buffering = false;
  int position = 0;
  int duration = 0;
  int repeat = 0; // 0 off, 1 one, 2 all
  bool shuffle = false;
  double volume = 1.0;
  bool ready = false;
  int sleepRemaining = 0;
  String decoder = '';

  /// Keep the screen on while a song is playing. Persisted; the actual wake
  /// lock follows `playing && keepAwakeEnabled` so pausing lets the screen
  /// dim/lock again and resuming re-acquires it automatically.
  bool keepAwakeEnabled = false;
  bool _keepAwakeApplied = false;

  /// Landscape player layout: 0 = immersive lyrics, 1 = cover left + lyrics
  /// right. Persisted; only used by the landscape branch of NowPlayingScreen.
  int landscapeMode = 0;
  static const _landscapeModePref = 'landscape_player_mode';

  Future<void> setLandscapeMode(int value) async {
    if (value != 0 && value != 1) return;
    landscapeMode = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_landscapeModePref, value);
    } catch (_) {}
  }

  /// Smooth position for the progress bar / inline lyric, kept separate from
  /// ChangeNotifier so a vsync tick no longer rebuilds the entire widget tree.
  final ValueNotifier<int> positionMs = ValueNotifier<int>(0);

  /// Injected by CloudStore: resolves a song id to a fresh playable URL.
  /// A callback avoids a circular import (CloudStore already holds us).
  Future<String?> Function(int id)? _urlResolver;
  void attachUrlResolver(Future<String?> Function(int id) resolver) =>
      _urlResolver = resolver;

  /// Injected by CloudStore: rebuilds a restored queue of expired placeholders
  /// at the same index. Called from refresh() on cold start.
  Future<void> Function(List<Track> restored, int index)? _staleQueueHandler;
  void attachStaleQueueHandler(
    Future<void> Function(List<Track> restored, int index) handler,
  ) => _staleQueueHandler = handler;

  /// Injected by CloudStore: records the track the user actually listened to.
  /// playAll() only remembers the tapped song; songs reached by auto-advance
  /// never hit playOne()/playAll(), so recording on track change is what makes
  /// a fully listened queue show up in "最近播放".
  void Function(Track track)? _trackChangedHandler;
  void attachTrackChangedHandler(void Function(Track track) handler) =>
      _trackChangedHandler = handler;

  /// Injected by CloudStore: native playback errors (decode/network) arrive
  /// as an event and are surfaced through playError → SnackBar/banner.
  void Function(String message)? _playbackErrorHandler;
  void attachPlaybackErrorHandler(void Function(String message) handler) =>
      _playbackErrorHandler = handler;

  /// Injected by CloudStore: asks for the next batch of playable tracks when
  /// playback nears the end of the loaded segment. Plan B keeps the native
  /// queue free of netease:// placeholders; this is how it grows on demand.
  Future<void> Function()? _queueExtendHandler;
  void attachQueueExtendHandler(Future<void> Function() handler) =>
      _queueExtendHandler = handler;

  /// Total songs in the source playlist (may exceed the loaded queue). Used
  /// by the queue sheet to show "已加载 N / 共 M 首" without an index mapping.
  int Function()? _totalCountProvider;
  void attachTotalCountProvider(int Function() provider) =>
      _totalCountProvider = provider;
  int get totalCount => _totalCountProvider?.call() ?? queue.length;

  /// Full logical queue (all songs) shown by the queue sheet. Falls back to
  /// the native queue when no cloud playlist is attached (e.g. cold restore).
  List<Track> Function()? _displayQueueProvider;
  void attachDisplayQueueProvider(List<Track> Function() provider) =>
      _displayQueueProvider = provider;
  List<Track> get displayQueue => _displayQueueProvider?.call() ?? queue;

  /// Absolute index of the current song inside [displayQueue]; -1 unknown.
  int Function()? _displayIndexProvider;
  void attachDisplayIndexProvider(int Function() provider) =>
      _displayIndexProvider = provider;
  int get displayIndex => _displayIndexProvider?.call() ?? index;

  int _lastResolvedIndex = -1;
  int _lastNotifiedIndex = -1;
  bool _resolving = false;
  bool _rehydrating = false;
  /// A failed resolve must not be retried on every 500 ms native tick. Remember
  /// which song failed and when; retry that same song at most once per cooldown
  /// window, but reset immediately when the user switches tracks.
  String? _failedResolveId;
  DateTime? _failedResolveAt;
  static const _resolveCooldown = Duration(seconds: 30);
  /// Set when a stale https link (403/404) must be re-resolved even though its
  /// uri is not a netease:// placeholder. Cleared once that id is resolved.
  String? _forceStaleId;

  StreamSubscription? _sub;
  Timer? _pollTimer;
  Ticker? _vsync;
  /// Sub-millisecond remainder of the vsync clock. Truncating dt.inMilliseconds
  /// on a 120 Hz screen loses ~0.33 ms every frame ≈ 40 ms per second, which is
  /// exactly the 1–2 s lyric drift seen after a few minutes of playback.
  double _clockRemainderMs = 0;
  bool _disposed = false;

  Track? get current =>
      (index >= 0 && index < queue.length) ? queue[index] : null;

  double get progress =>
      duration <= 0 ? 0 : (position / duration).clamp(0.0, 1.0);

  /// Toggle from the now-playing menu. Persists the preference and immediately
  /// applies the wake lock to the current playback state.
  Future<void> setKeepAwake(bool on) async {
    keepAwakeEnabled = on;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('keep_awake_enabled', on);
    _syncKeepAwake();
  }

  void _syncKeepAwake() {
    final shouldKeep = keepAwakeEnabled && playing;
    if (shouldKeep == _keepAwakeApplied) return;
    _keepAwakeApplied = shouldKeep;
    NativeApi.setKeepAwake(shouldKeep);
  }

  Future<void> init() async {
    _sub = NativeApi.events.listen(_onEvent);
    final prefs = await SharedPreferences.getInstance();
    keepAwakeEnabled = prefs.getBool('keep_awake_enabled') ?? false;
    landscapeMode = prefs.getInt(_landscapeModePref) ?? 0;
    await refresh();
    if (_disposed) return;
    _syncKeepAwake();
    // Position advances on the vsync clock, not on a fixed-interval timer: the
    // old 100ms timer made the progress bar and the lyric highlight move in
    // visible 10 Hz steps, which read as stutter even on a 120 Hz panel.
    var lastTick = Duration.zero;
    _vsync = Ticker((elapsed) {
      final dt = elapsed - lastTick;
      lastTick = elapsed;
      if (!playing || dt <= Duration.zero) return;
      _clockRemainderMs += dt.inMicroseconds / 1000.0;
      final step = _clockRemainderMs.floor();
      _clockRemainderMs -= step;
      position += step;
      if (duration > 0 && position > duration) position = duration;
      // Only the widgets that show time care about this tick.
      positionMs.value = position;
    })..start();

    // The native side is still the source of truth; re-sync twice a second.
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (playing) _pollPosition();
    });
  }

  Future<void> refresh() async {
    final s = await NativeApi.state();
    _apply(s);
    // After a cold start the native restore converts expired http direct links
    // into netease:// placeholders and skips prepare(). Detect that queue here
    // and ask CloudStore to re-resolve + rebuild it at the same index.
    if (_rehydrating || _staleQueueHandler == null || !ready || queue.isEmpty) return;
    final hasPlaceholder =
        queue.any((t) => t.source == 'netease' && t.uri.startsWith('netease://'));
    if (!hasPlaceholder) return;
    _rehydrating = true;
    try {
      await _staleQueueHandler!(List<Track>.from(queue), index);
    } finally {
      _rehydrating = false;
    }
  }

  /// Resolves the current item when its uri is a placeholder left by an
  /// expired cloud link or by playAll's lazy queue. [force] also covers the
  /// restore path where index did not change but the queue was just loaded.
  Future<void> _ensurePlayable({bool force = false}) async {
    if (_resolving || _urlResolver == null || !ready) return;
    final t = current;
    if (t == null || t.source != 'netease') return;
    // Normally only placeholders need resolving — an already playable https
    // url is left alone so refreshes don't hit the network. But force=true is
    // also used for an EXPIRED https link (403/404 stale event), which must be
    // re-resolved. Distinguish by id match on the stale path via _forceStaleId.
    final needsUrl = t.uri.startsWith('netease://') || _forceStaleId == t.id;
    if (!needsUrl) return;
    if (!force && index == _lastResolvedIndex) return;
    // Failure cooldown: after a failed resolve, skip retries for the same song
    // until the window elapses. A different song resets it immediately.
    if (_failedResolveId != t.id && _failedResolveAt != null) {
      _failedResolveId = null;
      _failedResolveAt = null;
    }
    if (!force && _failedResolveId == t.id && _failedResolveAt != null) {
      final elapsed = DateTime.now().difference(_failedResolveAt!);
      if (elapsed < _resolveCooldown) return;
    }
    _resolving = true;
    try {
      final url = await _urlResolver!(int.tryParse(t.id) ?? 0);
      if (!mounted) return;
      final cur = current;
      if (cur == null || cur.id != t.id) {
        _forceStaleId = null; // switched away; forget the stale target
        return;
      }
      if (url == null) {
        // Mark as failed so the 500 ms ticker stops hammering the API.
        _failedResolveId = t.id;
        _failedResolveAt = DateTime.now();
        return;
      }
      // Keep Dart's queue in sync, then hot-swap the native item in place so
      // position and play/pause state survive.
      queue = List<Track>.from(queue)
        ..[index] = cur.withUri(url);
      await NativeApi.replaceCurrentUri(url);
      _lastResolvedIndex = index;
      _failedResolveId = null;
      _failedResolveAt = null;
      _forceStaleId = null;
      notifyListeners();
    } catch (_) {
      // Network/transport failure: same cooldown applies, do not retry every
      // tick. A manual skip or the cooldown window will try again.
      _failedResolveId = t.id;
      _failedResolveAt = DateTime.now();
    } finally {
      _resolving = false;
    }
  }

  bool get mounted => !_disposed;

  /// A failed resolve must not be retried on every 500 ms ticker, but an
  /// explicit user action (play/next/prev/seek) is an immediate retry request —
  /// clear the cooldown so it takes effect right away instead of "点半天没反应".
  void _clearResolveCooldown() {
    _failedResolveId = null;
    _failedResolveAt = null;
    _lastResolvedIndex = -1;
  }

  /// Re-resolve the current song's URL after a quality change and hot-swap it
  /// in place, so switching quality takes effect on the song already playing
  /// instead of only on the next one. Tri-state so the caller only rolls back
  /// the chosen quality on a genuine "unavailable", not on a network blip or
  /// because the user already skipped to another track mid-request.
  Future<UrlRefreshResult> refreshCurrentUrl() async {
    final t = current;
    if (_urlResolver == null || t == null || t.source != 'netease') {
      return UrlRefreshResult.aborted;
    }
    String? url;
    try {
      url = await _urlResolver!(int.tryParse(t.id) ?? 0);
    } catch (_) {
      // Network/transport failure is transient — never treat it as "this
      // quality is unavailable for the song".
      return UrlRefreshResult.aborted;
    }
    if (!mounted) return UrlRefreshResult.aborted;
    final cur = current;
    if (cur == null || cur.id != t.id) return UrlRefreshResult.aborted;
    if (url == null) return UrlRefreshResult.unavailable;
    queue = List<Track>.from(queue)..[index] = cur.withUri(url);
    await NativeApi.replaceCurrentUri(url);
    notifyListeners();
    return UrlRefreshResult.ok;
  }

  Future<void> _pollPosition() async {
    final s = await NativeApi.state();
    _apply(s, light: true);
  }

  void _onEvent(Map<String, dynamic> e) {
    final type = e['type'];
    if (type == 'state') {
      final s = e['state'];
      if (s is Map) _apply(Map<String, dynamic>.from(s));
    } else if (type == 'sleep') {
      sleepRemaining = (e['remainingMs'] as num?)?.toInt() ?? 0;
      notifyListeners();
    } else if (type == 'error') {
      final message = e['message']?.toString();
      if (message != null && message.isNotEmpty) {
        _playbackErrorHandler?.call(message);
      }
    } else if (type == 'stale') {
      // An https direct link expired (403/404) after a long pause. Re-resolve
      // this same song at full force, bypassing the failure cooldown.
      final id = e['id']?.toString();
      final cur = current;
      if (id != null && cur != null && cur.id == id) {
        _forceStaleId = id;
        _clearResolveCooldown();
        _ensurePlayable(force: true);
      }
    }
  }

  void _apply(Map<String, dynamic> s, {bool light = false}) {
    if (_disposed) return;
    if (s['ready'] != true) {
      if (ready) {
        ready = false;
        notifyListeners();
      }
      return;
    }
    ready = true;
    playing = s['playing'] == true;
    _syncKeepAwake();
    buffering = s['buffering'] == true;
    final nativePosition = (s['position'] as num?)?.toInt() ?? position;
    // The native clock is authoritative. Old code ignored any difference below
    // 1.5 s, so once the local clock drifted the lyrics stayed 1–2 s late for
    // the rest of the song. Correct real drift, but ignore small *backwards*
    // noise from late event delivery.
    final drift = nativePosition - position;
    if (!playing || drift > 80 || drift < -250) {
      position = nativePosition;
      _clockRemainderMs = 0;
    }
    positionMs.value = position;
    duration = (s['duration'] as num?)?.toInt() ?? 0;
    index = (s['index'] as num?)?.toInt() ?? 0;
    repeat = (s['repeat'] as num?)?.toInt() ?? 0;
    shuffle = s['shuffle'] == true;
    volume = (s['volume'] as num?)?.toDouble() ?? 1.0;
    sleepRemaining = (s['sleepRemaining'] as num?)?.toInt() ?? 0;
    decoder = (s['decoder'] ?? '').toString();
    if (!light) {
      final q = s['queue'];
      if (q is List) {
        final parsed = q
            .whereType<Map>()
            .map((m) => Track.fromMap(m))
            .where((t) => t.uri.isNotEmpty || t.title.isNotEmpty)
            .toList(growable: false);
        // The native queue is authoritative for playback order, but the native
        // Track model has no coverUrl/source — those only exist in Dart. Merge
        // them back by id so cloud tracks keep their artwork on the player page.
        final byId = <String, Track>{for (final t in queue) t.id: t};
        queue = parsed
            .map((t) {
              final local = byId[t.id];
              if (local == null ||
                  (local.coverUrl.isEmpty && local.source.isEmpty)) {
                return t;
              }
              return t.withArtworkFrom(local);
            })
            .toList(growable: false);
        if (queue.isNotEmpty && index >= queue.length) index = 0;
      }
    }
    notifyListeners();
    if (!light) {
      // Record every song the user reaches (including auto-advance), but not
      // the initial cold-start restore. playAll/playOne already remember the
      // tapped song, so only notify when the index actually moved.
      if (index != _lastNotifiedIndex) {
        final changed = _lastNotifiedIndex != -1 && !_rehydrating;
        _lastNotifiedIndex = index;
        if (changed) {
          final t = current;
          if (t != null) _trackChangedHandler?.call(t);
        }
      }
      // Skipping to a lazily-resolved placeholder: resolve its URL on demand.
      _ensurePlayable();
      // Plan B: the native queue holds only playable https items. When we get
      // within two songs of the end of the loaded segment, ask CloudStore to
      // resolve + append the next batch BEFORE ExoPlayer prefetches a
      // placeholder and raises a false "播放失败".
      if (queue.isNotEmpty && index >= queue.length - 2) {
        _maybeExtendQueue();
      }
    }
  }

  bool _extending = false;
  Future<void> _maybeExtendQueue() async {
    if (_extending || _queueExtendHandler == null || _rehydrating) return;
    _extending = true;
    try {
      await _queueExtendHandler!();
    } catch (_) {
      // An exhausted playlist or a network hiccup is not a playback error.
    } finally {
      _extending = false;
    }
  }

  Future<void> playTracks(
    List<Track> tracks,
    int startIndex, {
    bool autoPlay = true,
  }) async {
    if (tracks.isEmpty) return;
    final start = startIndex.clamp(0, tracks.length - 1);
    queue = List<Track>.from(tracks);
    index = start;
    position = 0;
    positionMs.value = 0;
    duration = tracks[start].duration;
    notifyListeners();
    await NativeApi.play(tracks, start, autoPlay: autoPlay);
  }

  Future<void> toggle() async {
    // Pressing play on a song whose resolve previously failed is an explicit
    // retry: drop the cooldown and resolve now instead of waiting 30 s.
    _clearResolveCooldown();
    await _ensurePlayable();
    await NativeApi.playPause();
  }

  Future<void> pause() => NativeApi.pause();

  Future<void> next() async {
    // The new track's index arrives via the native state event; clearing here
    // lets that event's _ensurePlayable() retry immediately.
    _clearResolveCooldown();
    await NativeApi.next();
  }

  Future<void> prev() async {
    _clearResolveCooldown();
    await NativeApi.prev();
  }
  Future<void> seek(int ms) async {
    _clearResolveCooldown();
    position = ms < 0 ? 0 : ms;
    positionMs.value = position;
    notifyListeners();
    await NativeApi.seek(position);
    await _ensurePlayable();
  }

  Future<void> seekToFraction(double f) =>
      seek((duration * f.clamp(0.0, 1.0)).round());

  /// Cycles 顺序 → 列表循环 → 单曲循环 → 随机 → 顺序…
  ///
  /// Repeat and shuffle were two separate buttons; folding them into one control
  /// keeps the function row readable and matches how people actually think about
  /// "playback mode".
  Future<void> cyclePlaybackMode() async {
    if (shuffle) {
      shuffle = false;
      repeat = 0;
    } else if (repeat == 0) {
      repeat = 2;
    } else if (repeat == 2) {
      repeat = 1;
    } else {
      repeat = 0;
      shuffle = true;
    }
    notifyListeners();
    await NativeApi.setShuffle(shuffle);
    await NativeApi.setRepeatMode(repeat);
  }

  Future<void> cycleRepeat() async {
    repeat = (repeat + 1) % 3;
    notifyListeners();
    await NativeApi.setRepeatMode(repeat);
  }

  Future<void> toggleShuffle() async {
    shuffle = !shuffle;
    notifyListeners();
    await NativeApi.setShuffle(shuffle);
  }

  Future<void> setVolume(double v) async {
    volume = v;
    notifyListeners();
    await NativeApi.setVolume(v);
  }

  Future<void> addToQueue(List<Track> tracks, {bool playNext = false}) async {
    await NativeApi.queueAdd(tracks, playNext: playNext);
    await refresh();
  }

  Future<void> removeAt(int i) async {
    await NativeApi.queueRemove(i);
    await refresh();
  }

  Future<void> move(int from, int to) async {
    final list = List<Track>.from(queue);
    if (from < 0 || from >= list.length || to < 0 || to > list.length) return;
    final item = list.removeAt(from);
    list.insert(to > from ? to - 1 : to, item);
    queue = list;
    notifyListeners();
    await NativeApi.queueMove(from, to);
    await refresh();
  }

  Future<void> setSleep(int minutes) async {
    sleepRemaining = minutes * 60 * 1000;
    notifyListeners();
    await NativeApi.sleepTimer(minutes);
  }

  Future<void> jumpTo(int i) async {
    _clearResolveCooldown();
    index = i;
    notifyListeners();
    await NativeApi.playAt(i);
    await _ensurePlayable();
  }

  String get positionText => _fmt(position);
  String get durationText => _fmt(duration);

  static String _fmt(int ms) {
    final d = Duration(milliseconds: ms < 0 ? 0 : ms);
    final m = d.inMinutes;
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  void dispose() {
    _disposed = true;
    if (_keepAwakeApplied) NativeApi.setKeepAwake(false);
    _sub?.cancel();
    _pollTimer?.cancel();
    _vsync?.dispose();
    positionMs.dispose();
    super.dispose();
  }
}