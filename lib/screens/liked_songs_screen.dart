import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/cloud_store.dart';
import '../core/player_controller.dart';
import '../models/track.dart';
import '../theme/app_theme.dart';
import '../widgets/album_art.dart';
import '../widgets/error_banner.dart';
import '../widgets/track_info_dialog.dart';

class LikedSongsScreen extends StatefulWidget {
  const LikedSongsScreen({super.key});

  @override
  State<LikedSongsScreen> createState() => _LikedSongsScreenState();
}

class _LikedSongsScreenState extends State<LikedSongsScreen> {
  final _searchController = TextEditingController();
  final _scrollController = ScrollController();
  CloudStore? _cloud;
  bool _searchOpen = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    // This screen stays mounted under the pushed player route. Reset the
    // search as soon as a play request opens that route, so coming back shows
    // the full list instead of a stale filtered view.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _cloud = context.read<CloudStore>();
      _cloud!.openPlayerTick.addListener(_clearSearchOnPlay);
    });
  }

  void _clearSearchOnPlay() {
    if (!mounted || (!_searchOpen && _query.isEmpty)) return;
    setState(() {
      _searchOpen = false;
      _query = '';
      _searchController.clear();
    });
  }

  @override
  void dispose() {
    _cloud?.openPlayerTick.removeListener(_clearSearchOnPlay);
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// Every row occupies exactly this many logical pixels. The scroll offset
  /// MUST use the same constant — estimating it from a different height made
  /// far-away songs (e.g. 《呼吸决定》) land hundreds of rows off target.
  static const double _rowExtent = 64.0;

  /// Locate the song currently playing. If it was filtered out, clear the
  /// query first so the target row is guaranteed to exist before scrolling.
  void _locateCurrent(List<Track> all, List<Track> visible, String? currentId) {
    if (currentId == null) return;
    var target = visible.indexWhere((t) => t.id == currentId);
    if (target < 0) {
      setState(() {
        _query = '';
        _searchController.clear();
      });
      target = all.indexWhere((t) => t.id == currentId);
      // The list is still showing filtered rows this frame. Defer the scroll
      // until after rebuild so maxScrollExtent covers the full list.
      if (target >= 0) {
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _scrollToWhenReady(target, 0));
        return;
      }
    }
    if (target >= 0) _scrollTo(target);
  }

  /// Mirrors the proven local-player locate: keep ONE row above the target so
  /// it is not glued to / hidden behind the header. Centring by half the
  /// viewport pushed early rows to offset 0 and left them off-screen.
  void _scrollTo(int row, {bool animate = true}) {
    final c = _scrollController;
    if (!mounted || !c.hasClients) return;
    final target = (row * _rowExtent - _rowExtent).clamp(
      0.0,
      c.position.maxScrollExtent,
    );
    if (animate) {
      c.animateTo(target,
          duration: const Duration(milliseconds: 360), curve: Curves.easeOut);
    } else {
      c.jumpTo(target);
    }
  }

  /// The list controller may not be attached on the first frame (e.g. right
  /// after clearing a search). Retry briefly instead of silently doing nothing.
  void _scrollToWhenReady(int row, int attempt) {
    if (!mounted || attempt > 20) return;
    if (!_scrollController.hasClients) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _scrollToWhenReady(row, attempt + 1));
      return;
    }
    _scrollTo(row);
  }

  @override
  Widget build(BuildContext context) {
    final cloud = context.watch<CloudStore>();
    final player = context.watch<PlayerController>();
    final all = cloud.liked;

    final q = _query.trim().toLowerCase();
    final visible = q.isEmpty
        ? all
        : all
            .where((t) =>
                t.title.toLowerCase().contains(q) ||
                t.artist.toLowerCase().contains(q) ||
                t.album.toLowerCase().contains(q))
            .toList(growable: false);
    final currentId = player.current?.id;

    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        title: const Text('我喜欢的音乐'),
        actions: [
          IconButton(
            tooltip: '定位当前播放',
            icon: const Icon(Icons.center_focus_strong_rounded),
            onPressed: currentId == null || all.isEmpty
                ? null
                : () => _locateCurrent(all, visible, currentId),
          ),
          IconButton(
            tooltip: _searchOpen ? '关闭搜索' : '搜索歌曲',
            icon: Icon(_searchOpen ? Icons.close_rounded : Icons.search_rounded),
            onPressed: () {
              setState(() {
                _searchOpen = !_searchOpen;
                if (!_searchOpen) {
                  _query = '';
                  _searchController.clear();
                }
              });
            },
          ),
          IconButton(
            tooltip: '刷新列表',
            icon: const Icon(Icons.autorenew_rounded),
            onPressed: () => cloud.refresh(),
          ),
        ],
      ),
      body: Column(
        children: [
          if (cloud.error != null && cloud.error!.isNotEmpty)
            ErrorBanner(message: cloud.error!, onRetry: () => cloud.refresh()),
          if (_searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: '搜索歌名 / 歌手 / 专辑',
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close_rounded, size: 20),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        ),
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        cloud.displayName,
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        q.isEmpty ? '${all.length} 首' : '${visible.length} / ${all.length} 首',
                        style: const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                    ],
                  ),
                ),
                FilledButton.icon(
                  onPressed: all.isEmpty ? null : () => cloud.playAll(),
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: const Text('播放全部'),
                  style: FilledButton.styleFrom(backgroundColor: context.accent),
                ),
              ],
            ),
          ),
          Expanded(
            child: cloud.loading && all.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : visible.isEmpty
                    ? Center(
                        child: Text(
                          q.isEmpty ? '还没有喜欢的音乐' : '没有匹配的歌曲',
                          style: const TextStyle(fontSize: 14, color: Colors.grey),
                        ),
                      )
                    : ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.only(bottom: 16),
                        itemCount: visible.length,
                        itemBuilder: (context, i) {
                          final t = visible[i];
                          return SizedBox(
                            height: _rowExtent,
                            child: Column(
                              children: [
                                Expanded(
                                  child: _row(
                                    context,
                                    cloud,
                                    t,
                                    all.indexOf(t),
                                    t.id == currentId,
                                  ),
                                ),
                                const Divider(height: 1, indent: 62),
                              ],
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }

  Widget _row(
    BuildContext context,
    CloudStore cloud,
    Track t,
    int sourceIndex,
    bool isCurrent,
  ) {
    // Match the queue sheet's compact rows so both lists scan at the same
    // density: 38px art, dense ListTile, no extra vertical padding.
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
      selected: isCurrent,
      selectedTileColor: context.accent.withValues(alpha: 0.10),
      leading: AlbumArt(track: t, size: 38, radius: 5),
      title: Text(
        t.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14.5,
          color: isCurrent ? context.accent : null,
          fontWeight: isCurrent ? FontWeight.w600 : null,
        ),
      ),
      subtitle: Text(
        '${t.artist} · ${t.album}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 12, color: Colors.grey),
      ),
      trailing: TrackMoreMenu(cloud: cloud, track: t),
      onTap: () => cloud.playAll(startIndex: sourceIndex),
    );
  }
}
