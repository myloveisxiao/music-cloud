import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/cloud_store.dart';
import '../core/player_controller.dart';
import '../core/theme_provider.dart';
import '../models/track.dart';
import '../theme/app_theme.dart';
import '../widgets/album_art.dart';
import '../widgets/error_banner.dart';
import '../widgets/glass_card.dart';
import 'cloud_search_screen.dart';

/// Apple Music-style home: a large featured cover, then horizontally scrolling
/// recents and a grid of liked songs, all on frosted surfaces that sit on top
/// of the app-wide ambient gradient.
class CloudHomeScreen extends StatelessWidget {
  const CloudHomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final cloud = context.watch<CloudStore>();
    // 只在换歌时重建 Hero，不要被 500ms 的 position tick 带着整页重建。
    final heroTrack = context.select<PlayerController, Track?>((p) => p.current);
    final simple = context.select<ThemeProvider, bool>((t) => t.simpleMode);
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final recent = cloud.recent;
    final liked = cloud.liked;
    // Hero = 当前正在播放的歌曲，与底部迷你播放器一致。冷启动恢复队列后
    // 也指向同一首，不再拿喜欢列表第一首冒充「正在聆听」。
    final hero = heroTrack;

    return SafeArea(
      bottom: false,
      child: CustomScrollView(
        slivers: [
          if (cloud.error != null && cloud.error!.isNotEmpty)
            SliverToBoxAdapter(
              child: ErrorBanner(message: cloud.error!, onRetry: () => cloud.refresh()),
            ),
          // Greeting + actions
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('立即聆听', style: text.headlineMedium),
                        const SizedBox(height: 2),
                        Text(
                          '你好，${cloud.displayName}',
                          style: text.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '搜索网易云歌曲',
                    icon: const Icon(Icons.search_rounded),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const CloudSearchScreen(),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    icon: const Icon(Icons.refresh_rounded),
                    onPressed: () => cloud.refresh(),
                  ),
                ],
              ),
            ),
          ),
          // Hero: big featured cover card
          if (hero != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                child: _HeroCard(
                  track: hero,
                  simple: simple,
                  onTap: () {
                    final i = liked.indexWhere((t) => t.id == hero.id);
                    if (i >= 0) {
                      cloud.playAll(startIndex: i);
                    } else {
                      cloud.playOne(hero);
                    }
                  },
                ),
              ),
            ),
          // Recents
          if (recent.isNotEmpty) ...[
            _Title('最近播放'),
            SliverToBoxAdapter(
              child: SizedBox(
                height: 118,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  itemCount: recent.length.clamp(0, 12),
                  separatorBuilder: (_, __) => const SizedBox(width: 14),
                  itemBuilder: (_, i) => SizedBox(
                    width: 84,
                    child: GestureDetector(
                      onTap: () => cloud.playOne(recent[i]),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          AlbumArt(track: recent[i], size: 84, radius: AppRadius.sm),
                          const SizedBox(height: 6),
                          Text(
                            recent[i].title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.labelMedium,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
          // Liked songs grid
          _Title('我喜欢的音乐'),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 2.6,
              ),
              delegate: SliverChildBuilderDelegate(
                (_, i) {
                  final t = liked[i];
                  return _LikedTile(
                    track: t,
                    simple: simple,
                    onTap: () => cloud.playAll(startIndex: i),
                  );
                },
                childCount: liked.length.clamp(0, 20),
              ),
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      ),
    );
  }
}

class _HeroCard extends StatelessWidget {
  final Track track;
  final bool simple;
  final VoidCallback onTap;
  const _HeroCard({required this.track, required this.simple, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final art = ClipRRect(
      borderRadius: AppRadius.large,
      child: AlbumArt(track: track, size: 120, radius: AppRadius.lg),
    );
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('正在聆听', style: text.labelMedium?.copyWith(color: scheme.primary)),
        const SizedBox(height: 6),
        Text(
          track.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: text.titleLarge,
        ),
        const SizedBox(height: 4),
        Text(
          track.artist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ],
    );
    final content = Row(
      children: [
        art,
        const SizedBox(width: 16),
        Expanded(child: info),
        const Icon(Icons.play_circle_filled_rounded, size: 40),
        const SizedBox(width: 8),
      ],
    );
    return GestureDetector(
      onTap: onTap,
      child: simple
          ? Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.surfaceContainer,
                borderRadius: AppRadius.large,
              ),
              child: content,
            )
          : GlassCard(
              padding: const EdgeInsets.all(12),
              borderRadius: AppRadius.large,
              child: content,
            ),
    );
  }
}

class _LikedTile extends StatelessWidget {
  final Track track;
  final bool simple;
  final VoidCallback onTap;
  const _LikedTile({required this.track, required this.simple, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final content = Row(
      children: [
        ClipRRect(
          borderRadius: const BorderRadius.horizontal(left: Radius.circular(AppRadius.md)),
          child: AlbumArt(track: track, size: 62, radius: 0),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            track.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.titleSmall,
          ),
        ),
        const Icon(Icons.play_arrow_rounded, size: 18),
        const SizedBox(width: 6),
      ],
    );
    // 列表格子不用 BackdropFilter：二十多个实时模糊层会拖慢滚动，
    // 半透明 surface 已经能表达磨砂层次，模糊只在 Hero/MiniPlayer 保留。
    return InkWell(
      borderRadius: AppRadius.medium,
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: scheme.surface.withValues(alpha: simple ? 0.45 : 0.22),
          borderRadius: AppRadius.medium,
          border: Border.all(color: scheme.onSurface.withValues(alpha: 0.08)),
        ),
        child: content,
      ),
    );
  }
}

class _Title extends StatelessWidget {
  final String text;
  const _Title(this.text);

  @override
  Widget build(BuildContext context) => SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
          child: Text(text, style: Theme.of(context).textTheme.titleLarge),
        ),
      );
}
