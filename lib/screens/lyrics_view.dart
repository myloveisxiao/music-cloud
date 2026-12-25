import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/lyrics_service.dart';
import '../core/lyrics_store.dart';
import '../core/player_controller.dart';
import '../models/track.dart';
import '../theme/app_theme.dart';
import 'lyric_share_sheet.dart';

class NowPlayingLyrics extends StatefulWidget {
  final Track track;
  /// 保留参数以兼容现有调用方；上下边缘淡出已改由 ShaderMask 对文字做
  /// alpha 渐变，不再用背景色盖层，故该字段目前不参与绘制。
  final Color fadeColor;
  /// Landscape immersive mode centres each lyric line; portrait/cover modes
  /// keep the left-aligned reading style.
  final bool centered;
  const NowPlayingLyrics({
    super.key,
    required this.track,
    this.fadeColor = const Color(0xFF141416),
    this.centered = false,
  });

  @override
  State<NowPlayingLyrics> createState() => _NowPlayingLyricsState();
}

class _NowPlayingLyricsState extends State<NowPlayingLyrics> {

  final ScrollController _scroll = ScrollController();
  int _lastIndex = -1;
  Lyrics? _lastLyrics;
  int _retries = 0;
  Timer? _scrollRetry;
  int? _pendingIndex;
  bool _scrollScheduled = false;
  final _keys = <int, GlobalKey>{};

  /// 歌词视口上下淡出的 alpha 渐变：只作用在文字上，与背景色无关。
  static Shader _maskShader(Rect rect) => LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: const [0.0, 0.08, 0.88, 1.0],
        colors: const [
          Colors.transparent,
          Colors.white,
          Colors.white,
          Colors.transparent,
        ],
      ).createShader(rect);

  /// Long press enters multi-select; taps then toggle lines for a share card.
  bool _selecting = false;
  final Set<int> _selected = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureLoaded());
  }

  @override
  void didUpdateWidget(covariant NowPlayingLyrics old) {
    super.didUpdateWidget(old);
    if (old.track.key != widget.track.key) {
      _resetToListTop();
      _selecting = false;
      _selected.clear();
      // Calibration is per song; LyricsStore restores it on track change.
      _keys.clear();

      _ensureLoaded();
    }
  }

  void _ensureLoaded() {
    final store = context.read<LyricsStore>();
    if (store.lyrics == null && !store.loading) {
      store.load(widget.track);
    }
  }

  @override
  void dispose() {
    _scrollRetry?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// Next/prev while the lyrics page is open used to leave the list scrolled
  /// to the old song's position until the user bounced through the cover view.
  /// Reset every bit of scroll state as soon as the track or lyric object
  /// changes.
  void _resetToListTop() {
    _scrollRetry?.cancel();
    _pendingIndex = null;
    _scrollScheduled = false;
    _lastIndex = -1;
    _retries = 0;
    if (_scroll.hasClients) {
      _scroll.jumpTo(0);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
      });
    }
  }

  void _toggleSelect(int i) {
    setState(() {
      if (!_selected.add(i)) _selected.remove(i);
    });
  }

  void _startSelect(int i) {
    setState(() {
      _selecting = true;
      _selected.clear();
      _selected.add(i);
    });
    HapticFeedback.mediumImpact();
  }

  void _exitSelect() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _shareSelected(Lyrics l) {
    if (_selected.isEmpty) return;
    final text = _selected.toList()
      ..sort();
    final lyric = text.map((i) => l.synced[i].text.trim()).join('\n');
    final track = widget.track;
    _exitSelect();
    showLyricShareSheet(context, track: track, lyric: lyric);
  }

  /// Schedules a scroll outside the build phase. The position is derived from
  /// the vsync ticker, so the move starts on the very frame the time stamp is
  /// crossed — no 500 ms native poll and no waiting before it starts.
  void _requestScroll(int index) {
    if (index < 0 || index == _lastIndex) return;
    _pendingIndex = index;
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      final i = _pendingIndex;
      _pendingIndex = null;
      if (i != null) _scrollToLine(i);
    });
  }

  /// Scrolls the active lyric line to ~38% of the viewport height.
  ///
  /// The lyric list renders every line eagerly, so the target line always has a
  /// RenderBox even when it is far off-screen — that is what makes jumping to an
  /// arbitrary playback position reliable.
  void _scrollToLine(int index) {
    if (!mounted || index < 0 || index == _lastIndex) return;
    final key = _keys[index];
    if (key == null) return;
    final ctx = key.currentContext;
    if (ctx == null || !_scroll.hasClients) {
      // Not laid out yet: retry on a timer (a post-frame callback would never
      // fire while the UI is otherwise idle).
      if (_retries++ < 40) {
        _scrollRetry?.cancel();
        _scrollRetry = Timer(
          const Duration(milliseconds: 50),
          () => _scrollToLine(index),
        );
      }
      return;
    }
    _retries = 0;
    final indexJump = (index - _lastIndex).abs();
    _lastIndex = index;
    final box = ctx.findRenderObject() as RenderBox?;
    if (box == null) return;
    final viewport = RenderAbstractViewport.of(box);
    final target = viewport.getOffsetToReveal(box, 0.38).offset;
    final clamped = target.clamp(0.0, _scroll.position.maxScrollExtent);
    final distance = (clamped - _scroll.offset).abs();
    // Short glide for ordinary line changes. Seek / first open / jumps across
    // many lines still snap, otherwise the list would scroll for seconds.
    if (_scroll.hasClients && distance < box.size.height * 2.2 && indexJump <= 3) {
      _scroll.animateTo(
        clamped,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scroll.jumpTo(clamped);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Do NOT watch PlayerController here: its native poll notifies every 500 ms
    // and rebuilt the whole lyric list on a stale position. The vsync ticker is
    // the only clock this page follows.
    final player = context.read<PlayerController>();
    final store = context.watch<LyricsStore>();
    final l = store.lyrics;
    if (!identical(l, _lastLyrics)) {
      _lastLyrics = l;
      _resetToListTop();
    }

    if (l == null) {
      if (store.loading) {
        return const Center(child: CircularProgressIndicator(color: Colors.white54));
      }
      return _empty('未找到歌词', '已尝试网易云与 LRCLIB，可联网重试');
    }
    if (l.instrumental) return _empty('纯音乐', '请欣赏');

    return ValueListenableBuilder<int>(
      valueListenable: player.positionMs,
      builder: (context, tick, _) {
        final pos = (tick + store.offsetMs).clamp(0, 1 << 31);
        final idx = l.hasSynced ? l.indexAt(Duration(milliseconds: pos)) : -1;
        if (l.hasSynced) _requestScroll(idx);

        return Column(
          children: [
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) => Stack(
                // 给歌词滚动区本身做 alpha 渐变：淡的是文字本身而非覆盖背景，
                // 因此不会在彩色渐变+模糊封面上切出水平色带，同时边缘行能
                // 柔和淡出、不再出现半截字。只包滚动区，不含多选分享栏。
                children: [
                Positioned.fill(
                child: ShaderMask(
                  // 用静态方法 tear-off 保证闭包相等，避免每帧重建 shader。
                  shaderCallback: _maskShader,
                  blendMode: BlendMode.dstIn,
                  child: ClipRect(
                child: l.hasSynced
                    ? SingleChildScrollView(
                        controller: _scroll,
                        padding: EdgeInsets.fromLTRB(
                          widget.centered ? 32 : 24,
                          // Only add top filler when there are already-sung lines
                          // above; before the first lyric the padding is tiny so the
                          // intro does not sit behind a wall of blank space.
                          idx > 0 ? constraints.maxHeight * 0.18 : 40,
                          24,
                          constraints.maxHeight * 0.42,
                        ),
                        child: Column(
                          crossAxisAlignment: widget.centered
                              ? CrossAxisAlignment.center
                              : CrossAxisAlignment.start,
                          children: [
                            for (var i = 0; i < l.synced.length; i++)
                              _line(
                                l.synced[i],
                                i,
                                i == idx,
                                i < idx,
                                store.showTranslation ? _translationForLine(l, store, i) : null,
                                idx: idx,
                                selecting: _selecting,
                                selected: _selected.contains(i),
                              ),
                          ],
                        ),
                      )
                    : SingleChildScrollView(
                        controller: _scroll,
                        padding: const EdgeInsets.fromLTRB(28, 40, 28, 120),
                        child: Text(
                          l.plain,
                          style: const TextStyle(
                            fontSize: 17,
                            height: 1.75,
                            color: Colors.white70,
                          ),
                        ),
                      ),
                ),
                ),
                 ),

                ],
              ),
            ),
          ),
            if (_selecting)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                color: const Color(0xFF1C1C1E),
                child: Row(
                  children: [
                    TextButton(
                      onPressed: _exitSelect,
                      child: const Text('取消', style: TextStyle(color: Colors.white70)),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '已选 ${_selected.length} 句',
                      style: const TextStyle(fontSize: 13, color: Colors.white54),
                    ),
                    const Spacer(),
                    FilledButton.icon(
                      onPressed: _selected.isEmpty ? null : () => _shareSelected(l),
                      icon: const Icon(Icons.share_rounded, size: 16),
                      label: Text('分享歌词 (${_selected.length})'),
                      style: FilledButton.styleFrom(
                        backgroundColor: context.darkAccent,
                        // 深底面板的强调色是浅粉红，配白字对比度不足；
                        // 用深色方案对应的 onPrimary（深红）才清晰。
                        foregroundColor: context.darkOnAccent,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  String? _translationForLine(Lyrics l, LyricsStore store, int i) {
    final builtin = l.synced[i].translated;
    if (builtin.isNotEmpty) return builtin;
    final tr = store.translation;
    if (tr != null && i < tr.length && tr[i].trim().isNotEmpty) return tr[i];
    return null;
  }


  /// No karaoke wipe: the active line is marked by colour/weight only.
  /// Word-level timestamps are no longer read at all, so there is nothing that
  /// can visibly trail the voice.
  Widget _lineText(LyricLine line, Color textColor) =>
      Text(line.text, style: TextStyle(color: textColor));

  Widget _line(
    LyricLine line,
    int i,
    bool active,
    bool passed,
    String? translated, {
    required int idx,
    required bool selecting,
    required bool selected,
  }) {
    final player = context.read<PlayerController>();
    // 网易云式按距离衰减：当前行浅红最亮，其余行按距离变暗；已唱/未唱同一套，
    // 不再用三档颜色。前奏(idx<0)时第一行按距离 0 处理，避免整页同亮无焦点。
    final effectiveIdx = idx < 0 ? 0 : idx;
    final distance = (i - effectiveIdx).abs();
    final alpha = switch (distance) {
      0 => 1.0,
      1 => 0.55,
      2 => 0.42,
      3 => 0.32,
      _ => 0.22,
    };
    // 当前行沿用原来的浅红，其余行保持按距离衰减的白色。
    final textColor = selected
        ? context.darkAccent
        : active
        ? const Color(0xFFFF415F)
        : Colors.white.withValues(alpha: alpha);
    final subColor = selected
        ? context.darkAccent.withValues(alpha: 0.75)
        : active
        ? const Color(0xFFFF415F).withValues(alpha: 0.75)
        : Colors.white.withValues(alpha: alpha * 0.72);
    return Container(
      key: _keys.putIfAbsent(i, () => GlobalKey()),
      decoration: BoxDecoration(
        color: selected ? context.darkAccent.withValues(alpha: 0.20) : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
      // The row height is driven by the *inactive* size, so a line turning
      // active changes only its colour/weight, never the layout — that is what
      // keeps scrolling stable while the highlight moves.
      child: GestureDetector(
        onTap: () {
          if (selecting) {
            _toggleSelect(i);
            return;
          }
          HapticFeedback.selectionClick();
          final off = context.read<LyricsStore>().offsetMs;
          // Seeking a lyric line should behave like a normal player seek: if
          // the track is paused, resume so the user hears the line they picked.
          player.seek(line.time.inMilliseconds - off);
          if (!player.playing) player.toggle();
        },
        onLongPress: () {
          HapticFeedback.mediumImpact();
          if (selecting) {
            _toggleSelect(i);
          } else {
            _startSelect(i);
          }
        },
        child: Column(
          crossAxisAlignment: widget.centered
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
          children: [
            // 用 AnimatedScale 做当前行放大（不改 fontSize，避免整列重排抖动）。
            AnimatedScale(
              scale: active && !selected ? 1.07 : 1.0,
              duration: const Duration(milliseconds: 300),
              alignment: widget.centered ? Alignment.center : Alignment.centerLeft,
              child: Column(
                crossAxisAlignment: widget.centered
                    ? CrossAxisAlignment.center
                    : CrossAxisAlignment.start,
                children: [
                  AnimatedDefaultTextStyle(
                    duration: const Duration(milliseconds: 300),
                    style: TextStyle(
                      fontSize: 23,
                      height: 1.3,
                      letterSpacing: active ? -0.9 : -0.3,
                      fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                      color: textColor,
                    ),
                    child: _lineText(line, textColor),
                  ),
                  if (translated != null && translated.trim().isNotEmpty) ...[
                    const SizedBox(height: 3),
                    AnimatedDefaultTextStyle(
                      duration: const Duration(milliseconds: 300),
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.4,
                        letterSpacing: 0.1,
                        fontWeight: FontWeight.w400,
                        color: subColor,
                      ),
                      child: Text(translated),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _empty(String title, String sub) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.lyrics_outlined, size: 46, color: Colors.white24),
            const SizedBox(height: 12),
            Text(title, style: const TextStyle(fontSize: 16, color: Colors.white70)),
            const SizedBox(height: 6),
            Text(sub, style: const TextStyle(fontSize: 12, color: Colors.white38)),
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: () {
                final store = context.read<LyricsStore>();
                store.refresh(widget.track); // bypass cache, actually re-query
              },
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('重试'),
            ),
          ],
        ),
      );
}
