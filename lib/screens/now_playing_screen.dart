import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/artwork_service.dart';
import '../core/cloud_store.dart';
import '../core/lyrics_store.dart';
import '../core/native_api.dart';
import '../core/player_controller.dart';
import '../models/track.dart';
import '../theme/app_theme.dart';
import '../widgets/album_art.dart';
import 'queue_sheet.dart';
import 'lyrics_view.dart';
import 'lyric_share_sheet.dart';
import 'eq_sheet.dart';
import 'output_device_sheet.dart';

class NowPlayingScreen extends StatefulWidget {
  const NowPlayingScreen({super.key});
  @override
  State<NowPlayingScreen> createState() => _NowPlayingScreenState();
}

class _NowPlayingScreenState extends State<NowPlayingScreen> {
  Color? _tint;
  String? _tintFor;
  bool _showLyrics = false;
  /// Landscape-only: minimal transport is hidden during playback and revealed
  /// by tapping the bottom 28% band; it auto-hides after 5 s of no input.
  bool _landscapeControlsVisible = false;
  /// 横屏控制条横向停靠：跟随唤起时点击的横向位置。
  Alignment _landscapeControlsAlign = Alignment.bottomCenter;
  /// 底部唤起带占屏幕高度的比例。
  static const double _landscapeTapBand = 0.28;
  Timer? _landscapeHideTimer;
  bool _landscapeChromeHidden = false;
  double? _swipeStartX;
  double? _swipeLastX;

  /// Hide the status/nav bars for true fullscreen landscape playback.
  void _hideLandscapeChrome() {
    if (_landscapeChromeHidden) return;
    _landscapeChromeHidden = true;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  void _showLandscapeChrome() {
    _landscapeChromeHidden = false;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  void _toggleLandscapeControls(double dx) {
    final w = MediaQuery.sizeOf(context).width;
    final tapped = dx < w / 3
        ? Alignment.bottomLeft
        : (dx > w * 2 / 3 ? Alignment.bottomRight : Alignment.bottomCenter);
    _landscapeHideTimer?.cancel();
    _showLandscapeChrome();
    setState(() {
      _landscapeControlsVisible = true;
      _landscapeControlsAlign = tapped;
    });
    _landscapeHideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) {
        setState(() => _landscapeControlsVisible = false);
        _hideLandscapeChrome();
      }
    });
  }

  @override
  void dispose() {
    _landscapeHideTimer?.cancel();
    // Never leave the app stuck in immersive mode after leaving the player.
    if (_landscapeChromeHidden) _showLandscapeChrome();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerController>();
    final track = player.current;
    if (track == null) {
      return const Scaffold(body: SizedBox.shrink());
    }
    _maybeTint(track);
    // Kick off a single lyric fetch that both this screen's inline line and the
    // full lyric view share. This MUST run before the landscape branch — an
    // early return here left the landscape lyrics stale after a track change.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<LyricsStore>().load(track);
    });
    if (MediaQuery.orientationOf(context) == Orientation.landscape) {
      return _buildLandscape(context, player, track);
    }
    // Rotated back to portrait without leaving the player: restore system bars.
    if (_landscapeChromeHidden) {
      _showLandscapeChrome();
      _landscapeHideTimer?.cancel();
      _landscapeControlsVisible = false;
      _landscapeControlsAlign = Alignment.bottomCenter;
    }
    final tint = _tint ?? const Color(0xFF2C2C2E);
    final size = MediaQuery.of(context).size;
    final cover = (size.width - 64).clamp(120.0, 360.0);

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // blurred album backdrop
          AnimatedContainer(
            duration: const Duration(milliseconds: 600),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color.lerp(tint, Colors.black, 0.34)!,
                  Color.lerp(tint, Colors.black, 0.76)!,
                  Colors.black,
                ],
                stops: const [0.0, 0.55, 1.0],
              ),
            ),
          ),
          Positioned(
            top: -80,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Opacity(
                opacity: 0.42,
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 60, sigmaY: 60),
                  child: Center(child: AlbumArt(track: track, size: size.width * 0.9, radius: 0)),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                // The top bar (status bar + song/album name) always stays: fully
                // immersive lyrics lost the sense of "which song is this".
                _topBar(context, track),
                Expanded(
                  child: GestureDetector(
                    onTap: () =>
                        setState(() => _showLyrics = !_showLyrics),
                    behavior: HitTestBehavior.opaque,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 320),
                      child: _showLyrics
                          ? NowPlayingLyrics(
                              track: track,
                              fadeColor: Colors.black,
                              key: ValueKey('l-${track.key}'),
                            )
                          : _coverView(context, track, cover, player),
                    ),
                  ),
                ),
                // Controls always stay visible — no idle auto-hide.
                _bottomControls(context, player, track),
              ],
            ),
          ),
        ],
      ),
      backgroundColor: Colors.black,
    );
  }

  /// Landscape player: no top bar, no four-icon row. Two modes chosen in
  /// Settings; the transport is hidden until the bottom 28% band is tapped.
  Widget _buildLandscape(
    BuildContext context,
    PlayerController player,
    Track track,
  ) {
    final tint = _tint ?? const Color(0xFF2C2C2E);
    final immersive = player.landscapeMode == 0;
    final size = MediaQuery.sizeOf(context);
    // True fullscreen only while the transport is hidden. Calling this on
    // EVERY rebuild made the system bars flash: edgeToEdge (on tap) was
    // immediately overwritten by immersiveSticky on the next frame.
    if (!_landscapeControlsVisible) _hideLandscapeChrome();

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Album-derived tint across the WHOLE landscape canvas — the
          // old gradient ended in pure black, leaving the lyric half flat.
          AnimatedContainer(
            duration: const Duration(milliseconds: 600),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(tint, Colors.black, 0.18)!,
                  Color.lerp(tint, Colors.black, 0.45)!,
                  // Even the darkest corner keeps a visible hint of the cover.
                  Color.lerp(tint, Colors.black, 0.72)!,
                ],
                stops: const [0.0, 0.5, 1.0],
              ),
            ),
          ),
          Positioned(
            top: -120,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Opacity(
                opacity: 0.32,
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 70, sigmaY: 70),
                  child: Center(
                    child: AlbumArt(track: track, size: size.width * 0.6, radius: 0),
                  ),
                ),
              ),
            ),
          ),

          // No SafeArea: immersive mode means edge-to-edge, no status bar.
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTapUp: (d) {
                // 已显示：点屏幕任意空白处都收起，不再限定下方带。
                // 歌词行有自己的 GestureDetector，点歌词仍然是跳转，不会误收起。
                if (_landscapeControlsVisible) {
                  _landscapeHideTimer?.cancel();
                  setState(() => _landscapeControlsVisible = false);
                  _hideLandscapeChrome();
                  return;
                }
                // 未显示：仍然只有下方带能唤起。
                final h = MediaQuery.sizeOf(context).height;
                if (d.localPosition.dy < h * (1 - _landscapeTapBand)) return;
                _toggleLandscapeControls(d.localPosition.dx);
              },
              // Right-to-left swipe skips next. Use DRAG DISTANCE, not just
              // velocity: a slow deliberate swipe has primaryVelocity == 0 and
              // never fired before.
              onHorizontalDragStart: (d) {
                _swipeStartX = d.globalPosition.dx;
                _swipeLastX = d.globalPosition.dx;
              },
              onHorizontalDragUpdate: (d) => _swipeLastX = d.globalPosition.dx,
              onHorizontalDragEnd: (d) {
                final start = _swipeStartX;
                final last = _swipeLastX;
                _swipeStartX = null;
                _swipeLastX = null;
                final movedLeft = (start != null && last != null) ? start - last : 0.0;
                final v = d.primaryVelocity ?? 0;
                if (movedLeft > 60 || v < -250) player.next();
              },
              child: immersive
                // Mode 1: lyrics fill the whole screen, centred.
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(12, 24, 12, 36),
                    child: NowPlayingLyrics(
                      track: track,
                      fadeColor: Colors.black,
                      centered: true,
                      key: ValueKey('ll-${track.key}'),
                    ),
                  )
                // Mode 2: title/artist ABOVE the cover on the left, lyrics right.
                : Row(
                    children: [
                      SizedBox(
                        width: size.width * 0.34,
                        // viewPadding.left accounts for the punch-hole camera
                        // in landscape; keep both title and cover right of it.
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            math.max(20.0, MediaQuery.viewPaddingOf(context).left + 12),
                            24,
                            8,
                            24,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                track.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: Colors.white70,
                                ),
                              ),
                              const SizedBox(height: 12),
                              // Same left edge as the title — no centring.
                              AlbumArt(
                                track: track,
                                size: math.min(
                                  size.height * 0.56,
                                  size.width * 0.26,
                                ),
                                radius: 14,
                              ),
                            ],
                          ),
                        ),
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(8, 24, 20, 36),
                          child: NowPlayingLyrics(
                            track: track,
                            fadeColor: Colors.black,
                            key: ValueKey('lr-${track.key}'),
                          ),
                        ),
                      ),
                    ],
                  ),
            ),
          ),

          if (_landscapeControlsVisible)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(
                top: false,
                bottom: false,
                left: false,
                right: false,
                child: Padding(
                  // 左右必须对称：viewPadding 在横屏打孔屏上左右不相等，
                  // 用它会让左侧控件被推得更靠里，与右侧视觉不对齐。
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                  child: Align(
                    alignment: _landscapeControlsAlign,
                    // heightFactor 必须写，否则 Align 又会扩张到整屏高度，
                    // 重新变成「垂直居中压在歌词上」。
                    heightFactor: 1.0,
                    child: _landscapeControls(player),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Compact centred transport capsule: prev/play/next only, no progress bar
  /// and no full-width black panel. The dark background hugs the buttons.
  Widget _landscapeControls(PlayerController player) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xD91C1C1E),
        borderRadius: BorderRadius.circular(28),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 20,
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            iconSize: 26,
            onPressed: player.prev,
            icon: const Icon(Icons.skip_previous_rounded, color: Colors.white),
          ),
          const SizedBox(width: 8),
          IconButton(
            iconSize: 30,
            onPressed: player.toggle,
            icon: Icon(
              player.playing
                  ? Icons.pause_circle_filled_rounded
                  : Icons.play_circle_fill_rounded,
              size: 52,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            iconSize: 26,
            onPressed: player.next,
            icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
          ),
        ],
      ),
    );
  }

  Future<void> _maybeTint(Track track) async {
    if (_tintFor == track.album) return;
    _tintFor = track.album;
    Color? c;
    if (track.albumId.isNotEmpty) {
      final bytes = await NativeApi.albumArt(track.albumId);
      if (bytes != null) {
        c = await ArtworkService.dominantColor(MemoryImage(bytes));
      }
    }
    if (c == null) {
      final url = await ArtworkService.resolveUrl(track.album, track.artist);
      if (url != null) {
        c = await ArtworkService.dominantColor(NetworkImage(url));
      }
    }
    if (!mounted) return;
    setState(() => _tint = c ?? const Color(0xFF2C2C2E));
  }

  Widget _topBar(BuildContext context, Track track) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 30, color: Colors.white),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          Expanded(
            child: Column(
              children: [
                // The song + artist are printed once, big, under the artwork.
                // Up here we only show the album, which would otherwise be
                // repeated nowhere else on the screen.
                Text(
                  track.album,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.1,
                    color: Colors.white70,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.more_horiz_rounded, color: Colors.white),
            onPressed: () => showModalBottomSheet(
              context: context,
              backgroundColor: const Color(0xFF1C1C1E),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
              ),
              builder: (_) => _moreSheet(context, track),
            ),
          ),
        ],
      ),
    );
  }

  Widget _moreSheet(BuildContext outerContext, Track track) {
    // 用 sheet 自己的 StatefulBuilder 驱动刷新：这里若用捕获的外部 context
    // 去 watch provider，通知只会让播放页重建，不会重建已弹出的 sheet，
    // 于是开关点了当下不变化，关掉重开才看到新状态。
    return StatefulBuilder(
      builder: (context, setSheet) {
        final player = context.read<PlayerController>();
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
          ListTile(
            leading: const Icon(Icons.queue_music_rounded, color: Colors.white),
            title: const Text('播放队列', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              showModalBottomSheet(
                context: context,
                isScrollControlled: true,
                backgroundColor: Colors.transparent,
                builder: (_) => const QueueSheet(),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.graphic_eq_rounded, color: Colors.white),
            title: const Text('均衡器', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              showModalBottomSheet(
                context: context,
                isScrollControlled: true,
                backgroundColor: const Color(0xFF1C1C1E),
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                ),
                builder: (_) => const EqSheet(),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.translate_rounded, color: Colors.white),
            title: const Text('双语歌词', style: TextStyle(color: Colors.white)),
            trailing: Switch(
              value: context.read<LyricsStore>().showTranslation,
              activeThumbColor: context.darkAccent,
              onChanged: (v) {
                context.read<LyricsStore>().showTranslation = v;
                setSheet(() {});
              },
            ),
          ),
          ListTile(
            leading: const Icon(Icons.share_rounded, color: Colors.white),
            title: const Text('分享歌词', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              final lyrics = context.read<LyricsStore>();
              final pos = player.position + lyrics.offsetMs;
              final text = lyrics.lineAt(Duration(milliseconds: pos))?.text ??
                  (lyrics.lyrics?.synced.isNotEmpty == true
                      ? lyrics.lyrics!.synced.first.text
                      : '');
              if (text.trim().isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('当前歌曲暂无可分享的歌词')),
                );
                return;
              }
              showLyricShareSheet(context, track: track, lyric: text);
            },
          ),
          ListTile(
            leading: const Icon(Icons.tune_rounded, color: Colors.white),
            title: const Text('歌词校准', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              _showLyricOffsetSheet(outerContext);
            },
          ),
          ListTile(
            leading: const Icon(Icons.screen_lock_portrait_rounded, color: Colors.white),
            title: const Text('播放时常亮', style: TextStyle(color: Colors.white)),
            subtitle: const Text('播放时不熄屏，暂停后自动恢复', style: TextStyle(color: Colors.white54, fontSize: 12)),
            trailing: Switch(
              value: player.keepAwakeEnabled,
              activeThumbColor: context.darkAccent,
              onChanged: (v) {
                player.setKeepAwake(v);
                setSheet(() {});
              },
            ),
          ),
          ListTile(
            leading: const Icon(Icons.bedtime_rounded, color: Colors.white),
            title: const Text('睡眠定时', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              _sleepSheet(outerContext);
            },
          ),
          ListTile(
            leading: Icon(
              context.read<CloudStore>().isLiked(track)
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
              color: Colors.white,
            ),
            title: Text(
              context.read<CloudStore>().isLiked(track) ? '取消收藏' : '收藏',
              style: const TextStyle(color: Colors.white),
            ),
            onTap: () async {
              final cloud = context.read<CloudStore>();
              if (!cloud.loggedIn) {
                Navigator.pop(context);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('请先登录网易云')),
                );
                return;
              }
              final wasLiked = cloud.isLiked(track);
              final ok = await cloud.toggleLike(track);
              // await 之后 sheet 可能已被用户关闭：只在它还挂载时关掉它，
              // SnackBar 用一直存活的播放页 context 显示。
              if (context.mounted) Navigator.pop(context);
              if (ok && outerContext.mounted) {
                ScaffoldMessenger.of(outerContext).showSnackBar(
                  SnackBar(
                    content: Text(wasLiked ? '已取消收藏' : '已添加到我喜欢'),
                    duration: const Duration(seconds: 2),
                  ),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.info_outline_rounded, color: Colors.white),
            title: const Text('音质与文件信息', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              _infoDialog(outerContext, track, player.decoder);
            },
          ),
        ],
      ),
    );
      },
    );
  }

  void _showLyricOffsetSheet(BuildContext context) {
    final store = context.read<LyricsStore>();
    final currentTitle = context.read<PlayerController>().current?.title ?? '当前歌曲';
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('歌词校准',
                    style: TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w700, color: Colors.white)),
                const SizedBox(height: 4),
                Text('仅对《$currentTitle》生效 · 歌词比声音快就往负调，慢了就往正调',
                    style: const TextStyle(fontSize: 12, color: Colors.white38)),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final d in [-1000, -250, -50])
                      OutlinedButton(
                        onPressed: () {
                          store.setOffsetMs(store.offsetMs + d);
                          setSheet(() {});
                        },
                        child: Text(d == -1000 ? '−1s' : d == -250 ? '−0.25s' : '−0.05s',
                            style: const TextStyle(color: Colors.white)),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Center(
                  child: Text(
                    (store.offsetMs > 0 ? '+' : '') + (store.offsetMs / 1000).toStringAsFixed(2) + ' 秒',
                    style: TextStyle(fontSize: 15, color: context.darkAccent),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final d in [50, 250, 1000])
                      OutlinedButton(
                        onPressed: () {
                          store.setOffsetMs(store.offsetMs + d);
                          setSheet(() {});
                        },
                        child: Text(d == 50 ? '+0.05s' : d == 250 ? '+0.25s' : '+1s',
                            style: const TextStyle(color: Colors.white)),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Center(
                  child: TextButton(
                    onPressed: () {
                      store.resetOffsetMs();
                      setSheet(() {});
                    },
                    child: const Text('重置'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _sleepSheet(BuildContext context) {
    final player = context.read<PlayerController>();
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final m in [0, 15, 30, 45, 60, 90])
              ListTile(
                title: Text(m == 0 ? '关闭定时' : '$m 分钟后停止',
                    style: const TextStyle(color: Colors.white)),
                trailing: player.sleepRemaining > 0 && m == 0
                    ? const Icon(Icons.check, color: Colors.white)
                    : null,
                onTap: () {
                  player.sleepRemaining = m * 60 * 1000;
                  context.read<PlayerController>().setSleep(m);
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _infoDialog(BuildContext context, Track t, String decoder) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1C1C1E),
        title: Text(t.title, style: const TextStyle(color: Colors.white)),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _kv('编码', t.codec.isEmpty ? '未知' : t.codec),
              _kv('采样率', t.sampleRate > 0 ? '${t.sampleRate} Hz' : '未知'),
              _kv('位深', t.bitDepth > 0 ? '${t.bitDepth} bit' : '未知'),
              _kv('声道', t.channels > 0 ? '${t.channels}' : '未知'),
              _kv('音质标签', t.qualityLabel.isEmpty ? '未知' : t.qualityLabel),
              _kv('大小', '${(t.size / 1024 / 1024).toStringAsFixed(1)} MB'),
              _kv('路径', t.folder),
              _kv('解码管线', decoder.isEmpty ? 'ExoPlayer 硬解' : decoder),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.only(bottom: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 76,
              child: Text(k, style: const TextStyle(fontSize: 12.5, color: Colors.white54)),
            ),
            Expanded(
              child: Text(v, style: const TextStyle(fontSize: 12.5, color: Colors.white)),
            ),
          ],
        ),
      );

  Widget _coverView(BuildContext context, Track track, double size, PlayerController player) {
    return Column(
      key: const ValueKey('cover'),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        AnimatedScale(
          duration: const Duration(milliseconds: 350),
          scale: player.playing ? 1.0 : 0.94,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.55),
                  blurRadius: 40,
                  offset: const Offset(0, 20),
                ),
              ],
            ),
            child: AlbumArt(track: track, size: size, radius: 14),
          ),
        ),
        const SizedBox(height: 30),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 23,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                        // Tight tracking on large type is what separates a
                        // polished headline from default Flutter text.
                        letterSpacing: -0.8,
                        height: 1.15,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        color: context.darkAccent.withValues(alpha: 0.9),
                        fontWeight: FontWeight.w500,
                        letterSpacing: -0.1,
                      ),
                    ),
                  ],
                ),
              ),
              if (track.qualityLabel.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    track.bitDepth > 16 || track.sampleRate > 48000 ? 'Hi-Res' : track.codec,
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.3,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 28),
          child: _InlineLyricLine(),
        ),
      ],
    );
  }

  Widget _bottomControls(BuildContext context, PlayerController player, Track track) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ValueListenableBuilder<int>(
            valueListenable: player.positionMs,
            builder: (_, position, __) {
              final progress = player.duration <= 0
                  ? 0.0
                  : (position / player.duration).clamp(0.0, 1.0);
              final elapsed = Duration(milliseconds: position < 0 ? 0 : position);
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    ),
                    child: Slider(
                      value: progress,
                      onChanged: (v) => player.seekToFraction(v),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '${elapsed.inMinutes}:${elapsed.inSeconds.remainder(60).toString().padLeft(2, '0')}',
                          style: const TextStyle(fontSize: 11, color: Colors.white54),
                        ),
                        Text('-${_remaining(player, position)}',
                            style: const TextStyle(fontSize: 11, color: Colors.white54)),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                iconSize: 26,
                onPressed: player.prev,
                icon: const Icon(Icons.skip_previous_rounded, color: Colors.white),
              ),
              IconButton(
                iconSize: 30,
                onPressed: player.toggle,
                icon: Icon(
                  player.playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded,
                  size: 62,
                  color: Colors.white,
                ),
              ),
              IconButton(
                iconSize: 26,
                onPressed: player.next,
                icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              // Order (left → right): 输出设备 · 播放顺序 · 播放列表 · 歌词切换
              IconButton(
                iconSize: 20,
                color: Colors.white70,
                tooltip: '输出设备',
                onPressed: () => showModalBottomSheet(
                  context: context,
                  backgroundColor: const Color(0xFF1C1C1E),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                  ),
                  builder: (_) => const OutputDeviceSheet(),
                ),
                icon: const Icon(Icons.speaker_rounded, color: Colors.white70),
              ),
              // One button cycles playback mode: 顺序 → 列表循环 → 单曲循环 → 随机.
              IconButton(
                iconSize: 21,
                tooltip: _modeLabel(player),
                onPressed: player.cyclePlaybackMode,
                icon: Icon(_modeIcon(player), color: _modeActive(player) ? context.darkAccent : Colors.white70),
              ),
              IconButton(
                iconSize: 20,
                color: Colors.white70,
                tooltip: '播放队列',
                onPressed: () => showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  builder: (_) => const QueueSheet(),
                ),
                icon: const Icon(Icons.queue_music_rounded, color: Colors.white70),
              ),
              // Explicit switch between artwork and lyrics — no more hunting for
              // a blank area to tap.
              IconButton(
                iconSize: 21,
                tooltip: _showLyrics ? '显示封面' : '显示歌词',
                onPressed: () => setState(() => _showLyrics = !_showLyrics),
                icon: Icon(
                  _showLyrics ? Icons.image_rounded : Icons.lyrics_rounded,
                  color: _showLyrics ? context.darkAccent : Colors.white70,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  IconData _modeIcon(PlayerController p) {
    if (p.shuffle) return Icons.shuffle_rounded;
    if (p.repeat == 1) return Icons.repeat_one_rounded;
    return Icons.repeat_rounded;
  }

  bool _modeActive(PlayerController p) => p.shuffle || p.repeat != 0;

  String _modeLabel(PlayerController p) {
    if (p.shuffle) return '随机播放';
    if (p.repeat == 1) return '单曲循环';
    if (p.repeat == 2) return '列表循环';
    return '顺序播放';
  }

  String _remaining(PlayerController p, int position) {
    final rem = (p.duration - position).clamp(0, 1 << 31);
    final d = Duration(milliseconds: rem);
    return '${d.inMinutes}:${d.inSeconds.remainder(60).toString().padLeft(2, '0')}';
  }
}

/// One live lyric line under the artwork, bilingual when a translation exists.
class _InlineLyricLine extends StatelessWidget {
  const _InlineLyricLine();

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerController>();
    final store = context.watch<LyricsStore>();
    return ValueListenableBuilder<int>(
      valueListenable: player.positionMs,
      builder: (_, pos, __) => _lineFor(pos, store),
    );
  }

  Widget _lineFor(int pos, LyricsStore store) {
    final pair = store.lineAt(Duration(milliseconds: pos + store.offsetMs));

    // Always occupy exactly the same box, whatever the state. A placeholder with
    // a different height made the artwork jump when the first line arrived.
    const double slotHeight = 48;
    if (store.loading && store.lyrics == null) {
      return const SizedBox(height: slotHeight);
    }
    if (pair == null || pair.text.trim().isEmpty) {
      return const SizedBox(height: slotHeight);
    }

    final sub = pair.translation.trim();
    final showSub = sub.isNotEmpty && sub != pair.text.trim();

    return SizedBox(
      height: slotHeight,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 260),
        // Fade only: layout stays fixed so nothing above it can shift.
        transitionBuilder: (child, animation) =>
            FadeTransition(opacity: animation, child: child),
        child: Column(
          key: ValueKey('${pair.text}|${showSub ? 1 : 0}'),
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              pair.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 15,
                height: 1.25,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.3,
                color: Colors.white,
              ),
            ),
            if (showSub) ...[
              const SizedBox(height: 2),
              Text(
                sub,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.3,
                  letterSpacing: 0.1,
                  color: Colors.white.withValues(alpha: 0.5),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
