import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/track.dart';
import 'native_api.dart';
import 'netease_api.dart';
import 'player_controller.dart';

/// Holds the signed-in NetEase account and the cloud-only library.
class CloudStore extends ChangeNotifier {
  PlayerController? _player;
  void attach(PlayerController player) {
    _player = player;
    // PlayerController resolves expired/lazy cloud urls through us to avoid
    // a circular import (we already hold the controller).
    player.attachUrlResolver((id) => NeteaseApi.playUrl(id, level: quality));
    player.attachStaleQueueHandler(rehydrateQueue);
    player.attachTrackChangedHandler(_remember);
    player.attachPlaybackErrorHandler(_setError);
    player.attachQueueExtendHandler(_extendQueue);
    player.attachTotalCountProvider(() => _playlist.length);
    player.attachDisplayQueueProvider(() => _playlist);
    player.attachDisplayIndexProvider(() => _displayIndex);
  }

  /// Plan B: the native queue only ever contains playable https items. These
  /// two hold the full source list and how far into it we have loaded, so the
  /// next batch can be appended before ExoPlayer prefetches a placeholder.
  List<Track> _playlist = const [];
  int _cursor = 0;
  static const _chunkSize = 8;

  /// The full list shown by the queue sheet (all 1256 songs), while the native
  /// player only holds the loaded window of playable URLs.
  List<Track> get queueDisplay => _playlist;

  /// Absolute position of the currently playing song in [queueDisplay].
  /// Matched by id, so skipped VIP tracks do not shift the index.
  int get _displayIndex {
    final p = _player;
    final id = p?.current?.id;
    if (id == null) return -1;
    return _playlist.indexWhere((t) => t.id == id);
  }

  /// Jump to an arbitrary position in the display list. If it is outside the
  /// loaded window, resolve a fresh window starting there and rebuild native
  /// playback — the native queue itself still holds only playable URLs.
  Future<void> playFromDisplayIndex(int i) async {
    final p = _player;
    if (p == null || i < 0 || i >= _playlist.length) return;
    // Already inside the loaded window? Use the native relative index; no
    // re-resolution needed. The window starts at _windowStart and skips VIP
    // tracks, so match by track id to find the native position.
    final target = _playlist[i];
    final nativeIdx = p.queue.indexWhere((t) => t.id == target.id);
    if (nativeIdx >= 0) {
      await p.jumpTo(nativeIdx);
      return;
    }
    await playAll(startIndex: i);
  }

  /// Reorder the display list. When both ends are inside the loaded native
  /// window, use the native move so playback never stops and progress is kept.
  /// Only a cross-window drag falls back to rebuilding the window.
  Future<void> moveDisplay(int from, int to) async {
    if (from < 0 || from >= _playlist.length || to < 0 || to > _playlist.length) return;
    final p = _player;
    if (p == null) return;

    // ReorderableListView's `to` is the item's FINAL index in the full list
    // (not the old "slot before" convention). removeAt shortens the list by
    // one, so insert(to) puts it exactly at `to` — including to == length-1,
    // the last row. The old `to > from ? to - 1 : to` parked it one short.
    final movedId = _playlist[from].id;
    final nativeWindowIds = p.queue.map((t) => t.id).toSet();
    final nativeFrom = p.queue.indexWhere((t) => t.id == movedId);

    final list = List<Track>.from(_playlist);
    final item = list.removeAt(from);
    list.insert(to.clamp(0, list.length), item);
    _playlist = list;
    // ignore: discarded_futures
    _savePlaylistSnapshot();

    // Native indices are positions inside the LOADED WINDOW, which starts at
    // an arbitrary offset — full-list indices cannot be used directly. Map
    // through the window's subsequence in the reordered list instead.
    final newWindow = list.where((t) => nativeWindowIds.contains(t.id)).toList();
    final nativeTo = newWindow.indexWhere((t) => t.id == movedId);
    if (nativeFrom >= 0 && nativeTo >= 0) {
      // Both ends are in the native window: reorder in place — no rebuild, no
      // progress reset, no forced play.
      await NativeApi.queueMove(nativeFrom, nativeTo);
      notifyListeners();
      return;
    }
    // Cross-window drag: rebuild around the song that was playing.
    final anchor = list.indexWhere((t) => t.id == (p.current?.id ?? ''));
    await _rebuildAt(anchor < 0 ? 0 : anchor);
  }

  /// Remove one entry from the display list and rebuild around the current
  /// song (or the next one if the current was removed).
  Future<void> removeDisplay(int i) async {
    if (i < 0 || i >= _playlist.length) return;
    final currentId = _player?.current?.id;
    final removedCurrentId = _playlist[i].id == currentId;
    final list = List<Track>.from(_playlist)..removeAt(i);
    _playlist = list;
    // ignore: discarded_futures
    _savePlaylistSnapshot();
    if (list.isEmpty) return;
    var anchor = currentId == null ? i : list.indexWhere((t) => t.id == currentId);
    if (removedCurrentId || anchor < 0) anchor = i.clamp(0, list.length - 1);
    // If the playing song itself was removed, the anchor is a DIFFERENT song —
    // carrying its progress over would start that song mid-way. Reset to 0.
    await _rebuildAt(anchor, resetPosition: removedCurrentId);
  }

  /// Rebuild the native window from [absolute] in the display list. A rebuild
  /// tears the player down and re-prepares it, which used to reset position to
  /// 0 and force playback via playTracks(autoPlay: true) — dragging a row made
  /// the song restart and made a paused player start playing. Capture both and
  /// restore them explicitly.
  Future<void> _rebuildAt(int absolute, {bool resetPosition = false}) async {
    final p = _player;
    if (p == null || _playlist.isEmpty) return;
    final at = absolute.clamp(0, _playlist.length - 1);
    final resumePos = resetPosition ? 0 : p.position;
    final wasPlaying = p.playing;
    try {
      final playable = await _resolvedWindow(_playlist, at, window: _chunkSize);
      if (playable.isEmpty) return;
      _cursor = at + _chunkSize;
      _remember(playable[0]);
      // Prepare silently, restore the exact position, then resume ONLY if the
      // user was actually listening before the drag/removal.
      await p.playTracks(playable, 0, autoPlay: false);
      await p.seek(resumePos);
      if (wasPlaying) await p.toggle();
    } catch (_) {
      // Keep the previous playback if re-resolution failed.
    }
  }

  Map<String, dynamic>? profile;
  List<Track> liked = const [];
  final List<Track> recent = [];

  bool loading = false;
  bool loggedIn = false;
  String? error;
  String quality = 'exhigh';

  /// Bumped whenever a play request succeeds; the shell listens and opens the
  /// now-playing page so tapping a song from any list feels responsive.
  final ValueNotifier<int> openPlayerTick = ValueNotifier<int>(0);

  /// Carries the latest user-facing error so screens can show a one-off
  /// SnackBar (the persistent [error] is rendered as an inline banner).
  final ValueNotifier<String?> playError = ValueNotifier<String?>(null);

  /// Playback failures go ONLY to the one-shot SnackBar channel. Never write
  /// [error] here: that field drives the persistent red banner on the list
  /// pages, whose "retry" button calls refresh() and cannot fix a decode URL
  /// failure — leaving a banner that never clears and misleads the user.
  void _setError(String message) {
    playError.value = message;
  }

  /// Persist metadata only. Expiring https URLs are never written — the
  /// snapshot is re-resolved through the normal playUrl path on next launch.
  Future<void> _savePlaylistSnapshot() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _playlistSnapshotKey,
        _playlist.map((t) => jsonEncode(t.toMap())).toList(growable: false),
      );
    } catch (_) {}
  }

  int get uid => (profile?['userId'] as num?)?.toInt() ?? 0;
  String get displayName => (profile?['nickname'] ?? '网易云账号').toString();

  /// Whether a song is in the current account's "liked" list. Kept as a tiny
  /// linear scan first (see spec: measure before adding an id Set index).
  bool isLiked(Track t) => liked.any((x) => x.id == t.id);

  /// Like/unlike on the NetEase server, then update locally so the icon flips
  /// immediately. Returns false on rejection (-460 risk control etc.) with a
  /// one-shot message; the caller decides whether to show a SnackBar.
  Future<bool> toggleLike(Track t) async {
    if (!loggedIn) return false;
    final wasLiked = isLiked(t);
    try {
      final ok = await NeteaseApi.likeSong(int.tryParse(t.id) ?? 0, like: !wasLiked);
      if (!ok) {
        playError.value = '网易云拒绝了这个操作，请稍后重试';
        return false;
      }
    } catch (e) {
      playError.value = e.toString().replaceFirst('Exception: ', '');
      return false;
    }
    // Immutable replacement — liked is a List<Track> watched by the UI.
    liked = wasLiked
        ? liked.where((x) => x.id != t.id).toList()
        : [...liked, t];
    notifyListeners();
    // Re-sync with the cloud in the background; failure must not roll back
    // the local update the user just saw.
    // ignore: discarded_futures
    refresh(silent: true);
    return true;
  }

  static const _qualityPrefKey = 'cloud_quality';
  /// Snapshot of the full display playlist (metadata only — the uri values
  /// here are netease:// placeholders, never expiring https links).
  static const _playlistSnapshotKey = 'playlist_snapshot';

  /// Changes audio quality, persists it, and refreshes listeners.
  Future<void> setQuality(String value) async {
    if (quality == value) return;
    final previous = quality;
    quality = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_qualityPrefKey, value);
    } catch (_) {
      // Keep the in-memory value even if persistence is unavailable.
    }
    // Apply immediately to the song already playing: re-resolve its URL at the
    // new quality and hot-swap. Only a genuine "unavailable" rolls the setting
    // back; a network blip or a track that was skipped mid-request is silently
    // ignored so we never overwrite what the user just picked.
    final player = _player;
    if (player != null && player.current != null) {
      final result = await player.refreshCurrentUrl();
      if (result == UrlRefreshResult.unavailable && value != 'exhigh') {
        quality = 'exhigh';
        notifyListeners();
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(_qualityPrefKey, 'exhigh');
        } catch (_) {}
        await player.refreshCurrentUrl();
        playError.value = '当前音质不可用，已回退到极高';
      } else if (result == UrlRefreshResult.unavailable) {
        quality = previous;
        notifyListeners();
        playError.value = '当前音质不可用，已恢复原设置';
      }
      // UrlRefreshResult.aborted / ok: keep the selected quality untouched.
    }
  }

  Future<void> init() async {
    await NeteaseApi.init();
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_qualityPrefKey);
      if (saved != null && saved.isNotEmpty) quality = saved;
      // Restore the display playlist so the queue sheet is not empty after a
      // cold start where the native window's URLs are still fresh (no
      // placeholder → rehydrateQueue never runs).
      final snapshot = prefs.getStringList(_playlistSnapshotKey);
      if (snapshot != null && snapshot.isNotEmpty) {
        _playlist = snapshot
            .map((s) {
              try {
                return Track.fromMap(jsonDecode(s) as Map<String, dynamic>);
              } catch (_) {
                return null;
              }
            })
            .where((t) => t != null)
            .cast<Track>()
            .toList(growable: false);
        _cursor = 0;
      }
    } catch (_) {}
    loggedIn = NeteaseApi.isLoggedIn;
    notifyListeners();
    // Never block startup on network: with no connectivity the account/playlist
    // calls would stall for seconds and the shell would sit on the splash screen.
    // The UI renders immediately (empty list + error banner) and this refresh
    // fills the list in when the network answers.
    if (loggedIn) {
      // ignore: discarded_futures
      refresh(silent: true);
    }
  }

  Future<String?> login(String phone, String password) async {
    loading = true;
    error = null;
    notifyListeners();
    String? err;
    try {
      err = await NeteaseApi.login(phone, password);
      if (err == null) {
        loggedIn = true;
        await refresh(silent: true);
      }
    } catch (e) {
      err = e.toString();
    }
    loading = false;
    error = err;
    notifyListeners();
    return err;
  }

  /// Send an SMS verification code. Returns null on success, else error text.
  Future<String?> sendSmsCode(String phone) async {
    try {
      return await NeteaseApi.sendSmsCode(phone);
    } catch (e) {
      return e.toString().replaceFirst('Exception: ', '');
    }
  }

  /// Login with SMS code. Returns null on success, else error text.
  Future<String?> loginWithCode(String phone, String code) async {
    loading = true;
    error = null;
    notifyListeners();
    String? err;
    try {
      await NeteaseApi.verifySmsCode(phone, code);
      loggedIn = true;
      await refresh(silent: true);
    } catch (e) {
      err = e.toString().replaceFirst('Exception: ', '').replaceFirst('StateError: ', '');
    }
    loading = false;
    error = err;
    notifyListeners();
    return err;
  }

  /// Login with a cookie obtained from the official web login (WebView).
  Future<String?> loginWithWebCookie(String raw) async {
    loading = true;
    error = null;
    notifyListeners();
    String? err;
    try {
      await NeteaseApi.saveWebCookie(raw);
      loggedIn = true;
      await refresh(silent: true);
    } catch (e) {
      err = e.toString().replaceFirst('Exception: ', '').replaceFirst('StateError: ', '');
    }
    loading = false;
    error = err;
    notifyListeners();
    return err;
  }

  /// Login by QR code key. Returns null on success, else error text.
  Future<String?> loginWithQrKey(String key) async {
    loading = true;
    error = null;
    notifyListeners();
    String? err;
    try {
      final code = await NeteaseApi.qrCheck(key);
      if (code != 803) {
        err = code == 800 ? '二维码已过期' : '尚未在手机上确认登录';
      } else {
        loggedIn = true;
        await refresh(silent: true);
      }
    } catch (e) {
      err = e.toString().replaceFirst('Exception: ', '').replaceFirst('StateError: ', '');
    }
    loading = false;
    error = err;
    notifyListeners();
    return err;
  }

  Future<void> logout() async {
    await NeteaseApi.clearCookie();
    // WebView 登录的 Cookie 存在 Android 系统 CookieManager 里，与 App 自己
    // 的存储是两套。必须一并清除，否则重新进登录页会被旧凭证自动登录回去。
    try {
      await WebViewCookieManager().clearCookies();
    } catch (_) {
      // 清理失败不应阻断退出登录流程。
    }
    loggedIn = false;
    profile = null;
    liked = const [];
    recent.clear();
    // The queue panel reads _playlist, not liked — clear both or the previous
    // account's songs stay visible after logout.
    _playlist = const [];
    _cursor = 0;
    // ignore: discarded_futures
    _savePlaylistSnapshot();
    notifyListeners();
  }

  Future<void> refresh({bool silent = false}) async {
    if (!loggedIn) return;
    if (!silent) {
      loading = true;
      error = null;
      notifyListeners();
    }
    try {
      profile = await NeteaseApi.account() ?? profile;
      if (uid == 0) throw StateError('账号信息失效，请重新登录');
      final id = await NeteaseApi.likedPlaylistId(uid);
      if (id == null) throw StateError('未找到「我喜欢的音乐」歌单');
      final rows = await NeteaseApi.likedTracks(id);
      liked = rows
          .where((m) => (m['id'] as int? ?? 0) > 0)
          .map(
            (m) => Track(
              id: m['id'].toString(),
              uri: 'netease://${m['id']}',
              title: (m['title'] ?? '').toString(),
              artist: (m['artist'] ?? '').toString(),
              album: (m['album'] ?? '').toString(),
              albumId: (m['albumId'] ?? '').toString(),
              coverUrl: (m['coverUrl'] ?? '').toString(),
              source: 'netease',
              duration: (m['duration'] as num?)?.toInt() ?? 0,
              trackNo: (m['trackNo'] as num?)?.toInt() ?? 0,
              discNo: (m['discNo'] as num?)?.toInt() ?? 0,
              year: (m['year'] as num?)?.toInt() ?? 0,
            ),
          )
          .toList();
      // Cold start with no snapshot (or after a like that emptied the list):
      // seed the display queue from the freshly loaded liked list so the queue
      // sheet shows the full playlist instead of "队列是空的".
      if (_playlist.isEmpty && liked.isNotEmpty) {
        _playlist = List<Track>.from(liked);
        _cursor = 0;
        // ignore: discarded_futures
        _savePlaylistSnapshot();
      }
      error = null;
    } catch (e) {
      error = e.toString().replaceFirst('Exception: ', '');
      if (error == '账号信息失效，请重新登录') loggedIn = false;
    }
    loading = false;
    notifyListeners();
  }

  /// Resolves a playable Track (network URL) for a library Track.
  Future<Track?> _resolved(Track t) async {
    final id = int.tryParse(t.id) ?? 0;
    final url = await NeteaseApi.playUrl(id, level: quality);
    if (url == null) return null;
    return Track(
      id: t.id,
      uri: url,
      title: t.title,
      artist: t.artist,
      album: t.album,
      albumId: t.albumId,
      coverUrl: t.coverUrl,
      source: 'netease',
      duration: t.duration,
    );
  }

  Future<void> playAll({int startIndex = 0}) async {
    final player = _player;
    if (player == null || liked.isEmpty) return;
    if (startIndex < 0 || startIndex >= liked.length) return;
    loading = true;
    notifyListeners();
    try {
      // Plan B: load a chunk of playable https tracks only; the rest of the
      // 1200+ song list stays in _playlist and is appended on demand.
      // Bring a few songs from BEFORE the tapped one into the native queue so
      // "上一首" has something to go back to (the old code started the native
      // queue at the tapped song, leaving nothing before it — prev did nothing).
      const backfill = 3;
      final winStart = startIndex < backfill ? startIndex : startIndex - backfill;
      final playable = await _resolvedWindow(
        liked,
        winStart,
        window: (startIndex - winStart) + _chunkSize,
      );
      if (playable.isEmpty) throw StateError('没有可播放的歌曲（VIP 或地区限制？）');
      // Unresolvable songs are skipped by _resolvedWindow, so locate the tapped
      // song by id instead of assuming a fixed offset. If it was skipped (VIP /
      // region), fall forward to the first playable song at or AFTER the tapped
      // position — never backwards into the backfill songs.
      final clickedId = liked[startIndex].id;
      final sourcePos = <String, int>{for (var i = 0; i < liked.length; i++) liked[i].id: i};
      var start = playable.indexWhere((t) => t.id == clickedId);
      if (start < 0) {
        start = playable.indexWhere(
          (t) => (sourcePos[t.id] ?? 0) >= startIndex,
        );
      }
      if (start < 0) {
        // Only backfill songs survived — nothing at/after the tapped song.
        throw StateError('该歌曲无法播放（VIP 或地区限制？）');
      }
      _playlist = List<Track>.from(liked);
      _cursor = startIndex + _chunkSize; // 向后扩展仍按原歌单位置
      _remember(playable[start]);
      // ignore: discarded_futures
      _savePlaylistSnapshot();
      await player.playTracks(playable, start);
      openPlayerTick.value++;
    } catch (e) {
      _setError(e.toString().replaceFirst('Exception: ', ''));
      notifyListeners();
    }
    loading = false;
    notifyListeners();
  }

  /// Resolves a window of playable URLs and returns ONLY those tracks. Plan B:
  /// no netease:// placeholder is ever handed to the native queue — ExoPlayer
  /// prefetches upcoming items and a placeholder throws a false "播放失败".
  /// Unresolvable songs (VIP/region) are skipped so they don't poison playback.
  /// When the FIRST song cannot be resolved, fall back to exhigh once.
  Future<List<Track>> _resolvedWindow(
    List<Track> source,
    int startIndex, {
    int window = 8,
  }) async {
    final end = (startIndex + window).clamp(0, source.length);
    final chunk = source.sublist(startIndex, end);
    if (chunk.isEmpty) return const [];
    final urls = await NeteaseApi.playUrls(
      chunk.map((t) => int.tryParse(t.id) ?? 0).toList(),
      level: quality,
    );
    var resolved = chunk
        .map((t) {
          final url = urls[int.tryParse(t.id) ?? 0];
          return url == null ? null : t.withUri(url);
        })
        .where((t) => t != null)
        .cast<Track>()
        .toList();

    // First song unplayable: try exhigh once before giving up.
    if (resolved.isEmpty && chunk.isNotEmpty && quality != 'exhigh') {
      playError.value = '当前音质不可用，已回退到极高';
      await setQuality('exhigh');
      final retryUrls = await NeteaseApi.playUrls(
        chunk.map((t) => int.tryParse(t.id) ?? 0).toList(),
        level: quality,
      );
      resolved = chunk
          .map((t) {
            final url = retryUrls[int.tryParse(t.id) ?? 0];
            return url == null ? null : t.withUri(url);
          })
          .where((t) => t != null)
          .cast<Track>()
          .toList();
    }
    if (resolved.isEmpty) {
      throw StateError('无法获取播放地址（VIP 或地区限制？）');
    }
    return resolved;
  }

  /// Appends the next resolved batch to the native queue. Called by
  /// PlayerController when playback nears the end of the loaded segment.
  Future<void> _extendQueue() async {
    final player = _player;
    if (player == null || _playlist.isEmpty || _cursor >= _playlist.length) return;
    final batch = await _resolvedWindow(_playlist, _cursor, window: _chunkSize);
    if (batch.isEmpty) {
      // Everything left is unplayable — stop extending rather than loop.
      _cursor = _playlist.length;
      return;
    }
    _cursor += _chunkSize; // advance by source span, not by resolved count
    // shuffle reorders loaded items; insert the new batch right after current
    // so those songs are guaranteed to be reached. Otherwise append at tail.
    await NativeApi.queueAdd(batch, playNext: player.shuffle);
    notifyListeners();
  }

  /// Cold-start recovery: the native side restored a queue of expired direct
  /// links as netease:// placeholders. Re-resolve the window around [index]
  /// and rebuild the queue at the same index. Playback stays paused — a cold
  /// start must never auto-play — the user presses play to hear the song.
  Future<void> rehydrateQueue(List<Track> restored, int index) async {
    final player = _player;
    if (player == null || restored.isEmpty) return;
    final at = index.clamp(0, restored.length - 1);
    try {
      // The persisted queue is already the loaded segment (Plan B). Re-resolve
      // all of it in order — it is small — and keep [at] as the native index.
      // No placeholders are rebuilt into the native queue.
      final urls = await NeteaseApi.playUrls(
        restored.map((t) => int.tryParse(t.id) ?? 0).toList(),
        level: quality,
      );
      final rebuilt = restored
          .map((t) {
            final url = urls[int.tryParse(t.id) ?? 0];
            return url == null ? null : t.withUri(url);
          })
          .where((t) => t != null)
          .cast<Track>()
          .toList();
      if (rebuilt.isEmpty) return;
      // Source list for this session is exactly what was restored; nothing
      // further can be appended (no full-list context on cold start).
      _playlist = List<Track>.from(restored);
      _cursor = restored.length;
      // Prepare WITHOUT auto-playing: playTracks() → pause() produced a blip.
      final safeAt = at.clamp(0, rebuilt.length - 1);
      await player.playTracks(rebuilt, safeAt, autoPlay: false);
    } catch (_) {
      // Keep the restored queue intact; the per-track resolver retries later.
    }
  }

  Future<void> playOne(Track track) async {
    final player = _player;
    if (player == null) return;
    loading = true;
    notifyListeners();
    try {
      final playable = await _resolved(track);
      if (playable == null) throw StateError('无法获取播放地址（VIP 或地区限制？）');
      _remember(playable);
      await player.playTracks([playable], 0);
      openPlayerTick.value++;
    } catch (e) {
      _setError(e.toString().replaceFirst('Exception: ', ''));
    }
    loading = false;
    notifyListeners();
  }

  void _remember(Track t) {
    recent.removeWhere((e) => e.id == t.id);
    recent.insert(0, t);
    if (recent.length > 30) recent.removeLast();
    notifyListeners();
  }
}
