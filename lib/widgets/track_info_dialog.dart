import 'package:flutter/material.dart';

import '../core/cloud_store.dart';
import '../models/track.dart';
import '../theme/app_theme.dart';
import 'album_art.dart';

String _fmtDuration(int ms) {
  if (ms <= 0) return '未知';
  final s = (ms ~/ 1000) % 60;
  final m = (ms ~/ 60000) % 60;
  final h = ms ~/ 3600000;
  final mm = h > 0 ? m.toString().padLeft(2, '0') : m.toString();
  return h > 0
      ? '$h:$mm:${s.toString().padLeft(2, '0')}'
      : '$mm:${s.toString().padLeft(2, '0')}';
}

/// Cloud tracks have no local file / real audio parameters, so show only the
/// metadata NetEase actually provides, grouped like the old local-player info
/// page. No fabricated bitrate, no network lookup.
void showTrackInfo(BuildContext context, Track t) {
  final base = <MapEntry<String, String>>[
    MapEntry('歌曲名', t.title.isEmpty ? '未知' : t.title),
    MapEntry('歌手', t.artist.isEmpty ? '未知' : t.artist),
    MapEntry('专辑', t.album.isEmpty ? '未知' : t.album),
    MapEntry('时长', _fmtDuration(t.duration)),
  ];
  if (t.trackNo > 0) {
    base.add(MapEntry('音轨', t.discNo > 0 ? '${t.discNo}-${t.trackNo}' : '${t.trackNo}'));
  }
  if (t.year > 0) base.add(MapEntry('年份', '${t.year}'));
  if (t.genre.isNotEmpty) base.add(MapEntry('流派', t.genre));

  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('歌曲信息'),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              AlbumArt(track: t, size: 120, radius: 12),
              const SizedBox(height: 12),
              Text(
                t.title,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 2),
              Text(
                t.artist,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text('歌曲信息',
                    style: TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w700, color: Colors.grey)),
              ),
              const SizedBox(height: 4),
              for (final r in base) _kv(r.key, r.value),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
      ],
    ),
  );
}

Widget _kv(String k, String v) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 84,
            child: Text(k, style: const TextStyle(fontSize: 12.5, color: Colors.grey)),
          ),
          Expanded(
            child: Text(v, style: const TextStyle(fontSize: 12.5, height: 1.4)),
          ),
        ],
      ),
    );

/// Single overflow button replacing the old two visible icons (heart + info)
/// in list rows, so tapping a row can't accidentally hit a small icon.
class TrackMoreMenu extends StatelessWidget {
  const TrackMoreMenu({
    super.key,
    required this.cloud,
    required this.track,
  });

  final CloudStore cloud;
  final Track track;

  @override
  Widget build(BuildContext context) {
    final liked = cloud.isLiked(track);
    return PopupMenuButton<String>(
      tooltip: '更多',
      icon: const Icon(Icons.more_vert_rounded),
      onSelected: (value) async {
        if (value == 'info') {
          showTrackInfo(context, track);
          return;
        }
        if (!cloud.loggedIn) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('请先登录网易云')),
          );
          return;
        }
        final wasLiked = liked;
        final ok = await cloud.toggleLike(track);
        if (ok && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(wasLiked ? '已取消收藏' : '已添加到我喜欢'),
              duration: const Duration(seconds: 2),
            ),
          );
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem<String>(
          value: 'like',
          child: Row(
            children: [
              Icon(
                liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                size: 18,
                color: liked ? context.accent : null,
              ),
              const SizedBox(width: 12),
              Text(liked ? '取消收藏' : '收藏'),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'info',
          child: Row(
            children: [
              Icon(Icons.info_outline_rounded, size: 18),
              SizedBox(width: 12),
              Text('歌曲信息'),
            ],
          ),
        ),
      ],
    );
  }
}
