import 'package:provider/provider.dart';
import 'package:flutter/material.dart';

import '../core/player_controller.dart';
import '../core/theme_provider.dart';
import '../screens/now_playing_screen.dart';
import '../theme/app_theme.dart';
import 'album_art.dart';
import 'glass_card.dart';

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerController>();
    final track = player.current;
    if (track == null) return const SizedBox.shrink();
    final simple = context.select<ThemeProvider, bool>((t) => t.simpleMode);
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: () => Navigator.of(context).push(
        PageRouteBuilder(
          pageBuilder: (_, anim, __) => const NowPlayingScreen(),
          transitionsBuilder: (_, anim, __, child) {
            final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
            return SlideTransition(
              position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(curved),
              child: FadeTransition(opacity: curved, child: child),
            );
          },
          transitionDuration: const Duration(milliseconds: 380),
        ),
      ),
      child: Container(
        height: 62,
        margin: const EdgeInsets.fromLTRB(10, 6, 10, 6),
        child: simple
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: AppRadius.large,
                ),
                child: _miniRow(context, track, player, scheme),
              )
            : GlassCard(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                borderRadius: AppRadius.large,
                opacity: 0.14,
                child: _miniRow(context, track, player, scheme),
              ),
      ),
    );
  }

  Widget _miniRow(BuildContext context, track, PlayerController player, ColorScheme scheme) {
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        AlbumArt(track: track, size: 46, radius: 7),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.titleSmall,
              ),
              const SizedBox(height: 2),
              Text(
                track.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
        IconButton(
          iconSize: 30,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: () => context.read<PlayerController>().toggle(),
          icon: Icon(
            player.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
            size: 32,
            color: scheme.primary,
          ),
        ),
        IconButton(
          iconSize: 26,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: () => context.read<PlayerController>().next(),
          icon: Icon(Icons.skip_next_rounded, size: 28, color: scheme.onSurface),
        ),
      ],
    );
  }
}

class MiniProgress extends StatelessWidget {
  const MiniProgress({super.key});
  @override
  Widget build(BuildContext context) {
    final p = context.watch<PlayerController>();
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<int>(
      valueListenable: p.positionMs,
      builder: (_, position, __) {
        final progress = p.duration <= 0
            ? 0.0
            : (position / p.duration).clamp(0.0, 1.0);
        return SizedBox(
          height: 10,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                height: 2,
                width: double.infinity,
                color: scheme.onSurface.withValues(alpha: 0.12),
                child: FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: progress.clamp(0.0001, 1.0),
                  child: Container(color: scheme.primary),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
