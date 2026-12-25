import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/cloud_store.dart';
import '../core/netease_api.dart';
import '../models/track.dart';
import '../widgets/album_art.dart';
import '../widgets/error_banner.dart';
import '../widgets/track_info_dialog.dart';

/// Cloud-wide NetEase search. Kept independent from the "liked" page: results
/// are a temporary list and never overwrite the playing playlist snapshot.
class CloudSearchScreen extends StatefulWidget {
  const CloudSearchScreen({super.key});

  @override
  State<CloudSearchScreen> createState() => _CloudSearchScreenState();
}

class _CloudSearchScreenState extends State<CloudSearchScreen> {
  final _controller = TextEditingController();
  Timer? _debounce;
  bool _searching = false;
  String? _error;
  List<Track> _results = const [];
  String _searched = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    if (value.trim().isEmpty) {
      if (mounted) {
        setState(() {
          _results = const [];
          _searched = '';
          _error = null;
          _searching = false;
        });
      }
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 300), () => _search(value));
  }

  Future<void> _search(String keyword) async {
    if (!mounted) return;
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final rows = await NeteaseApi.search(keyword);
      if (!mounted) return;
      setState(() {
        _results = rows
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
            .toList(growable: false);
        _searched = keyword.trim();
        _searching = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _results = const [];
        _searching = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cloud = context.watch<CloudStore>();
    return Scaffold(
      appBar: AppBar(title: const Text('搜索歌曲')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _controller,
              autofocus: true,
              onChanged: _onChanged,
              decoration: InputDecoration(
                hintText: '搜索歌名、歌手（网易云）',
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                suffixIcon: _controller.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close_rounded, size: 20),
                        onPressed: () {
                          _controller.clear();
                          _onChanged('');
                        },
                      ),
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
          if (_error != null && _error!.isNotEmpty)
            ErrorBanner(message: _error!, onRetry: () => _search(_controller.text)),
          Expanded(
            child: _searching
                ? const Center(child: CircularProgressIndicator())
                : _searched.isEmpty
                    ? const Center(
                        child: Text('输入关键词搜索网易云歌曲',
                            style: TextStyle(fontSize: 14, color: Colors.grey)),
                      )
                    : _results.isEmpty
                        ? const Center(
                            child: Text('没有找到相关歌曲',
                                style: TextStyle(fontSize: 14, color: Colors.grey)),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.only(bottom: 16),
                            itemCount: _results.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1, indent: 62),
                            itemBuilder: (context, i) {
                              final t = _results[i];
                              return ListTile(
                                dense: true,
                                visualDensity: VisualDensity.compact,
                                contentPadding:
                                    const EdgeInsets.symmetric(horizontal: 12),
                                leading: AlbumArt(track: t, size: 38, radius: 5),
                                title: Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 14.5),
                                ),
                                subtitle: Text(
                                  '${t.artist} · ${t.album}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 12, color: Colors.grey),
                                ),
                                onTap: () => cloud.playOne(t),
                                trailing: TrackMoreMenu(cloud: cloud, track: t),
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }
}
