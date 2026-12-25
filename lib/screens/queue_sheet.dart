import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/cloud_store.dart';
import '../core/player_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/album_art.dart';

class QueueSheet extends StatefulWidget {
  const QueueSheet({super.key});

  @override
  State<QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends State<QueueSheet> {
  /// Compact two-line row: 60px instead of the stock 72px ListTile, so more
  /// tracks fit on screen. Fixed extent keeps "scroll to current" exact.
  static const double _rowHeight = 60;

  ScrollController? _controller;
  bool _didInitialLocate = false;

  /// Scrolls the currently playing row into view.
  void _locateCurrent({bool animate = true}) {
    final player = context.read<PlayerController>();
    final c = _controller;
    if (!mounted || c == null || !c.hasClients || player.displayQueue.isEmpty) return;
    final idx = player.displayIndex.clamp(0, player.displayQueue.length - 1);
    // Leave one row above the active one so it is not glued to the sheet header.
    final target = (idx * _rowHeight - _rowHeight).clamp(
      0.0,
      c.position.maxScrollExtent,
    );
    if (animate) {
      c.animateTo(
        target,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOut,
      );
    } else {
      c.jumpTo(target);
    }
  }

  /// The sheet animates in, so the controller may not be attached on the first
  /// frame. Retry briefly until it is, then jump once (no visible animation).
  void _tryInitialLocate(int attempt) {
    if (!mounted || _didInitialLocate || attempt > 20) return;
    final c = _controller;
    if (c == null || !c.hasClients) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _tryInitialLocate(attempt + 1));
      return;
    }
    _didInitialLocate = true;
    _locateCurrent(animate: false);
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerController>();
    final cloud = context.read<CloudStore>();
    final display = player.displayQueue;
    return DraggableScrollableSheet(
      initialChildSize: 0.56,
      minChildSize: 0.32,
      maxChildSize: 0.90,
      expand: false,
      builder: (ctx, scroll) {
        _controller = scroll;
        if (!_didInitialLocate) {
          WidgetsBinding.instance
              .addPostFrameCallback((_) => _tryInitialLocate(0));
        }
        return Container(
          decoration: const BoxDecoration(
            color: Color(0xFF141416),
            borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
          ),
          child: Column(
            children: [
              const SizedBox(height: 10),
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 8, 2),
                child: Row(
                  children: [
                    const Text('播放队列',
                        style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: Colors.white)),
                    const SizedBox(width: 10),
                    // The sheet shows the complete list; only the native
                    // player holds a small preloaded window.
                    Text('${display.length} 首',
                        style: const TextStyle(
                            fontSize: 12.5, color: Colors.white38)),
                    const Spacer(),
                    // Locate the currently playing row (also jumps back here
                    // after the user has scrolled away).
                    if (display.isNotEmpty && player.displayIndex >= 0)
                      IconButton(
                        tooltip: '定位当前播放',
                        onPressed: () => _locateCurrent(),
                        icon: Icon(Icons.my_location_rounded,
                            color: context.darkAccent),
                      ),
                    IconButton(
                      onPressed: player.toggleShuffle,
                      icon: Icon(
                        Icons.shuffle_rounded,
                        color:
                            player.shuffle ? context.darkAccent : Colors.white38,
                      ),
                    ),
                    IconButton(
                      onPressed: player.cycleRepeat,
                      icon: Icon(
                        player.repeat == 1
                            ? Icons.repeat_one_rounded
                            : Icons.repeat_rounded,
                        color: player.repeat == 0
                            ? Colors.white38
                            : context.darkAccent,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: display.isEmpty
                    ? const Center(
                        child: Text('队列是空的',
                            style: TextStyle(color: Colors.white38)),
                      )
                    : ReorderableListView.builder(
                        scrollController: scroll,
                        buildDefaultDragHandles: false,
                        padding: const EdgeInsets.only(bottom: 24),
                        itemExtent: _rowHeight,
                        itemCount: display.length,
                        onReorder: (from, to) => cloud.moveDisplay(from, to),
                        itemBuilder: (ctx, i) {
                          final t = display[i];
                          final active = i == player.displayIndex;
                          return Container(
                            key: ValueKey(t.key),
                            color: Colors.transparent,
                            child: ListTile(
                              dense: true,
                              visualDensity: VisualDensity.compact,
                              contentPadding:
                                  const EdgeInsets.symmetric(horizontal: 12),
                              onTap: () {
                                // A song outside the loaded window needs a
                                // fresh window resolved from that position.
                                cloud.playFromDisplayIndex(i);
                                Navigator.of(context).pop(); // dismiss the queue
                              },
                              leading: AlbumArt(track: t, size: 38, radius: 5),
                              title: Text(
                                t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  color: active
                                      ? context.darkAccent
                                      : Colors.white,
                                  fontWeight: active
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                              subtitle: Text(
                                t.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 12, color: Colors.white38),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ReorderableDragStartListener(
                                    index: i,
                                    child: const Padding(
                                      padding:
                                          EdgeInsets.symmetric(horizontal: 6),
                                      child: Icon(Icons.drag_handle_rounded,
                                          size: 18, color: Colors.white24),
                                    ),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.close_rounded,
                                        size: 18, color: Colors.white30),
                                    onPressed: () => cloud.removeDisplay(i),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
