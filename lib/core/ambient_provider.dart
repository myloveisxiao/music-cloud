import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'artwork_service.dart';
import 'native_api.dart';
import 'player_controller.dart';
import 'theme_provider.dart';

/// Holds the "ambient" color derived from the current album cover.
///
/// Apple Music-style theming: one dominant color is extracted from the playing
/// cover and shared by the whole app — the page background gradient, the
/// generated ColorScheme and the frosted surfaces all follow it. Falls back to
/// the brand red when there is no cover or extraction fails.
class AmbientProvider extends ChangeNotifier {
  AmbientProvider(this._player, [ThemeProvider? theme]) {
    _player.addListener(_onPlayerChanged);
    if (theme != null) bindTheme(theme);
  }

  ThemeProvider? _theme;

  /// 让氛围色引擎直接跟随简洁模式开关，避免在 build 期间改状态。
  void bindTheme(ThemeProvider theme) {
    _theme = theme;
    enabled = !theme.simpleMode;
    theme.addListener(_onThemeChanged);
  }

  void _onThemeChanged() {
    final t = _theme;
    if (t != null) enabled = !t.simpleMode;
  }

  final PlayerController _player;
  Color _seed = AppColors.accent;
  String? _albumKey;
  bool _enabled = true;

  /// 简洁模式关闭联动：固定用品牌红，不再提取封面颜色。
  bool get enabled => _enabled;
  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) {
      _set(AppColors.accent);
    } else {
      // 重新对当前曲目取色。
      _albumKey = null;
      _onPlayerChanged();
    }
  }

  /// The current ambient seed color (already toned for a dark canvas).
  Color get seed => _seed;

  /// Brand red when no ambient color has been extracted yet.
  bool get isBrand => _albumKey == null;

  void _onPlayerChanged() {
    if (!_enabled) return;
    final track = _player.current;
    final key = track == null ? null : '${track.album}::${track.artist}';
    if (key == _albumKey) return;
    _albumKey = key;
    if (track == null) {
      _set(AppColors.accent);
      return;
    }
    _extract(track.album, track.artist, track.albumId);
  }

  Future<void> _extract(String album, String artist, String albumId) async {
    Color? c;
    if (albumId.isNotEmpty) {
      final bytes = await NativeApi.albumArt(albumId);
      if (bytes != null) c = await ArtworkService.dominantColor(MemoryImage(bytes));
    }
    c ??= await ArtworkService.resolveUrl(album, artist).then((url) async {
      if (url == null) return null;
      return ArtworkService.dominantColor(NetworkImage(url));
    });
    // A late result for a song the user already skipped past must not win.
    if (keyOf(album, artist) != _albumKey) return;
    if (c != null) _set(c);
  }

  String keyOf(String album, String artist) => '$album::$artist';

  void _set(Color c) {
    _seed = c;
    notifyListeners();
  }

  @override
  void dispose() {
    _player.removeListener(_onPlayerChanged);
    _theme?.removeListener(_onThemeChanged);
    super.dispose();
  }
}
