import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/cloud_store.dart';
import '../core/lyrics_service.dart';
import '../core/lyrics_store.dart';
import '../core/lyrics_translation_service.dart';
import '../core/native_api.dart';
import '../core/player_controller.dart';
import '../core/theme_provider.dart';

import 'eq_sheet.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  Map<String, dynamic> _info = {};
  Map<String, dynamic> _refresh = {};
  bool _highRefresh = false;
  bool _aboutExpanded = false;
  bool _cacheExpanded = false;
  bool _qualityExpanded = false;
  bool _landscapeExpanded = false;
  int _cacheLimit = 0;
  int _cacheUsed = 0;

  static const _cacheOptions = <int, String>{
    0: '关闭（每次在线播放）',
    1073741824: '1 GB',
    2147483648: '2 GB',
    5368709120: '5 GB',
  };

  @override
  void initState() {
    super.initState();
    NativeApi.appInfo().then((v) {
      if (mounted) setState(() => _info = v);
    });
    NativeApi.refreshRateInfo().then((v) async {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _refresh = v;
        _highRefresh = prefs.getBool('highRefresh') ?? false;
        _cacheLimit = prefs.getInt('audio_cache_limit_bytes') ?? 0;
      });
    });
    NativeApi.cacheSize().then((v) {
      if (mounted) setState(() => _cacheUsed = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cloud = context.watch<CloudStore>();
    final player = context.watch<PlayerController>();
    final dark = Theme.of(context).brightness == Brightness.dark;
    final sleepMin = player.sleepRemaining ~/ 60000;

    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 190),
        children: [
          _header('外观', dark),
          Consumer<ThemeProvider>(
            builder: (context, themeProvider, _) => SwitchListTile(
              secondary: Icon(themeProvider.isDark
                  ? Icons.dark_mode_rounded
                  : Icons.light_mode_rounded),
              title: const Text('深色主题'),
              subtitle: const Text('跟随本机设置的主题色同步切换'),
              value: themeProvider.isDark,
              onChanged: (_) => themeProvider.toggle(),
            ),
          ),
          Consumer<ThemeProvider>(
            builder: (context, themeProvider, _) => SwitchListTile(
              secondary: const Icon(Icons.auto_awesome_mosaic_rounded),
              title: const Text('简洁模式'),
              subtitle: const Text('关闭磨砂玻璃与封面变色，适合低端机省电流畅'),
              value: themeProvider.simpleMode,
              onChanged: (_) => themeProvider.toggleSimpleMode(),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.screen_rotation_rounded),
            title: const Text('横屏布局'),
            subtitle: Text(player.landscapeMode == 0 ? '沉浸歌词' : '封面 + 歌词'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => setState(() => _landscapeExpanded = !_landscapeExpanded),
          ),
          if (_landscapeExpanded) ...[
            RadioListTile<int>(
              value: 0,
              groupValue: player.landscapeMode,
              title: const Text('沉浸歌词'),
              subtitle: const Text('横屏全屏显示歌词，控件上滑唤出'),
              onChanged: (v) => player.setLandscapeMode(v ?? 0),
            ),
            RadioListTile<int>(
              value: 1,
              groupValue: player.landscapeMode,
              title: const Text('封面 + 歌词'),
              subtitle: const Text('左侧封面、右侧歌词'),
              onChanged: (v) => player.setLandscapeMode(v ?? 1),
            ),
          ],
          _header('在线与缓存', dark),
          ListTile(
            leading: const Icon(Icons.storage_rounded),
            title: const Text('在线播放缓存'),
            subtitle: Text(
              '已用 ${_fmtBytes(_cacheUsed)} · ${_cacheOptions[_cacheLimit] ?? '自定义'}',
            ),
            trailing: Icon(_cacheExpanded
                ? Icons.expand_less_rounded
                : Icons.expand_more_rounded),
            onTap: () => setState(() => _cacheExpanded = !_cacheExpanded),
          ),
          if (_cacheExpanded) ...[
            ListTile(
              leading: const Icon(Icons.download_rounded),
              title: const Text('缓存容量'),
              subtitle: Text('当前：${_cacheOptions[_cacheLimit] ?? '自定义'}'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => _cacheSheet(context),
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline_rounded),
            title: const Text('清理缓存'),
            subtitle: const Text('只清除在线播放缓存，不影响收藏和歌词'),
            onTap: () async {
              await NativeApi.clearCache();
              final v = await NativeApi.cacheSize();
              if (mounted) {
                setState(() => _cacheUsed = v);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('缓存已清理')),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.cloud_sync_rounded),
            title: const Text('更新歌词缓存'),
            subtitle: Text(
              _lyricsBusy
                  ? '正在联网获取 $_lyricsDone / $_lyricsTotal…'
                  : '为「我喜欢的音乐」（${cloud.liked.length} 首）预下载并缓存歌词',
            ),
            trailing: _lyricsBusy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.chevron_right_rounded),
            onTap: _lyricsBusy
                ? () => setState(() => _lyricsCancel = true)
                : () => _refreshLyrics(context, cloud),
          ),
          ListTile(
            leading: const Icon(Icons.manage_search_rounded),
            title: const Text('重新匹配歌词'),
            subtitle: Text(
              _lyricsBusy
                  ? '正在重新匹配 $_lyricsDone / $_lyricsTotal…'
                  : '忽略已有缓存，按歌名+歌手+时长重新匹配「我喜欢的音乐」',
            ),
            trailing: _lyricsBusy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.chevron_right_rounded),
            onTap: _lyricsBusy
                ? () => setState(() => _lyricsCancel = true)
                : () => _refreshLyrics(context, cloud, force: true),
          ),
          ListTile(
            leading: Icon(Icons.delete_sweep_rounded,
                color: Theme.of(context).colorScheme.error),
            title: Text('清空歌词缓存',
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
            subtitle: Text(
              _lyricsBusy
                  ? '正在处理 $_lyricsDone / $_lyricsTotal…'
                  : '删除本地歌词与译文，随后重新联网匹配「我喜欢的音乐」',
            ),
            trailing: _lyricsBusy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.chevron_right_rounded),
            onTap: _lyricsBusy ? null : () => _clearLyrics(context, cloud),
          ),
          ],
          const Divider(),
          _header('显示', dark),
          ListTile(
            leading: const Icon(Icons.speed_rounded),
            title: const Text('高刷新率（120Hz）'),
            subtitle: Text(
              _highRefresh
                  ? '已请求 ${_refreshHz.toStringAsFixed(0)}Hz（屏幕最高 ${(_refresh['peak'] as num? ?? 0).toStringAsFixed(0)}Hz）'
                  : '关闭时为系统默认（通常 60Hz）',
            ),
            trailing: Switch(
              value: _highRefresh,
              onChanged: (v) async {
                setState(() => _highRefresh = v);
                final prefs = await SharedPreferences.getInstance();
                await prefs.setBool('highRefresh', v);
                await _applyRefreshRate();
              },
            ),
          ),

          _header('播放', dark),
          ListTile(
            leading: const Icon(Icons.high_quality_rounded),
            title: const Text('播放音质'),
            subtitle: Text(_qualityLabel(cloud.quality)),
            trailing: Icon(_qualityExpanded
                ? Icons.expand_less_rounded
                : Icons.expand_more_rounded),
            onTap: () => setState(() => _qualityExpanded = !_qualityExpanded),
          ),
          if (_qualityExpanded) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text('切换会重新加载当前歌曲，正在播放时会短暂中断',
                  style: TextStyle(fontSize: 12, color: Colors.grey)),
            ),
            for (final q in [
              ('standard', '标准', '约 128 kbps，省流量'),
              ('higher', '较高', '约 192 kbps'),
              ('exhigh', '极高', '约 320 kbps，推荐'),
              ('lossless', '无损', 'FLAC，占用流量与缓存最多'),
            ])
              RadioListTile<String>(
                value: q.$1,
                groupValue: cloud.quality,
                title: Text(q.$2),
                subtitle: Text(q.$3),
                // Errors are surfaced by the single playError listener in
                // main.dart — do not pop a second SnackBar here.
                onChanged: (v) {
                  if (v != null) cloud.setQuality(v);
                },
              ),
          ],
          ListTile(
            leading: const Icon(Icons.bedtime_rounded),
            title: const Text('睡眠定时'),
            subtitle: Text(sleepMin > 0 ? '$sleepMin 分钟后停止' : '未开启'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => _sleepPicker(context, player),
          ),
          ListTile(
            leading: const Icon(Icons.graphic_eq_rounded),
            title: const Text('均衡器'),
            subtitle: Text(player.decoder.isEmpty ? 'ExoPlayer 硬解' : player.decoder),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => showModalBottomSheet(
              context: context,
              isScrollControlled: true,
              backgroundColor: const Color(0xFF1C1C1E),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
              ),
              builder: (_) => const EqSheet(),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.volume_up_rounded),
            title: const Text('音量'),
            subtitle: Slider(
              value: player.volume,
              onChanged: (v) => player.setVolume(v),
            ),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.info_outline_rounded),
            title: const Text('关于'),
            subtitle: const Text('版本与作者'),
            trailing: Icon(_aboutExpanded
                ? Icons.expand_less_rounded
                : Icons.expand_more_rounded),
            onTap: () => setState(() => _aboutExpanded = !_aboutExpanded),
          ),
          if (_aboutExpanded) ...[
            ListTile(
              leading: const Icon(Icons.tag_rounded),
              title: const Text('版本信息'),
              subtitle: Text(
                'v${_info['versionName'] ?? '—'} (${_info['versionCode'] ?? '—'}) · Android ${_info['release'] ?? ''}',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.person_rounded),
              title: const Text('作者'),
              subtitle: const Text('nov_e1i'),
            ),
          ],
          const Divider(),
          _header('账号', dark),
          ListTile(
            leading: const Icon(Icons.account_circle_outlined),
            title: const Text('当前账号'),
            subtitle: Text(cloud.displayName),
          ),
          ListTile(
            leading: Icon(Icons.logout_rounded,
                color: Theme.of(context).colorScheme.error),
            title: Text('退出登录',
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
            onTap: () => cloud.logout(),
          ),
        ],
      ),
    );
  }

  void _cacheSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 18, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('在线缓存容量',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 20),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '缓存已听过的在线歌曲，切歌和重听更快；按最近最少使用自动淘汰。'
                  '注意：无损音质下缓存增长较快，选大容量会重新占用手机空间。',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            ),
            const SizedBox(height: 8),
            for (final e in _cacheOptions.entries)
              RadioListTile<int>(
                value: e.key,
                groupValue: _cacheLimit,
                title: Text(e.value),
                onChanged: (v) async {
                  if (v == null) return;
                  await NativeApi.setCacheLimit(v);
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.setInt('audio_cache_limit_bytes', v);
                  // Refresh the "已用" figure in place — without this it only
                  // updated after leaving and re-entering Settings.
                  final used = await NativeApi.cacheSize();
                  if (mounted) {
                    setState(() {
                      _cacheLimit = v;
                      _cacheUsed = used;
                    });
                  }
                  Navigator.pop(ctx);
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  String _fmtBytes(int b) {
    if (b <= 0) return '0 B';
    if (b < 1024 * 1024) return '${(b / 1024).round()} KB';
    if (b < 1024 * 1024 * 1024) return '${(b / 1048576).toStringAsFixed(1)} MB';
    return '${(b / 1073741824).toStringAsFixed(2)} GB';
  }

  String _qualityLabel(String q) => switch (q) {
        'standard' => '标准',
        'higher' => '较高',
        'lossless' => '无损',
        _ => '极高',
      };

  double get _refreshHz {
    final peak = (_refresh['peak'] as num?)?.toDouble() ?? 0;
    final current = (_refresh['current'] as num?)?.toDouble() ?? 0;
    if (!_highRefresh) return current;
    return peak > 0 ? peak : current;
  }

  Future<void> _applyRefreshRate() async {
    final info = await NativeApi.refreshRateInfo();
    final peak = (info['peak'] as num?)?.toDouble() ?? 0;
    await NativeApi.setRefreshRate(_highRefresh && peak > 0 ? peak : 0);
    final after = await NativeApi.refreshRateInfo();
    if (!mounted) return;
    setState(() => _refresh = after);
  }

  bool _lyricsBusy = false;
  bool _lyricsCancel = false;
  int _lyricsDone = 0;
  int _lyricsTotal = 0;

  /// Downloads lyrics for the entire library. When [force] is true every lyric
  /// is re-matched against the sources (used by "重新匹配"), otherwise songs
  /// already cached are skipped (incremental "更新").
  Future<void> _refreshLyrics(
    BuildContext context,
    CloudStore cloud, {
    bool force = false,
  }) async {
    if (!cloud.loggedIn) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('尚未登录网易云，请先登录')),
      );
      return;
    }
    if (cloud.liked.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('「我喜欢的音乐」列表为空，请先添加歌曲')),
      );
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      _lyricsBusy = true;
      _lyricsCancel = false;
      _lyricsDone = 0;
      _lyricsTotal = cloud.liked.length;
    });

    final store = context.read<LyricsStore>();
    final result = await store.precacheAll(
      cloud.liked,
      force: force,
      onProgress: (done, total) {
        if (mounted) setState(() => _lyricsDone = done);
      },
      cancelled: () => _lyricsCancel,
    );
    if (!mounted) return;
    setState(() => _lyricsBusy = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(_lyricsCancel
            ? '已停止（已完成 $_lyricsDone 首）'
            : '${force ? "重新匹配" : "歌词缓存"}完成：${result.found} 首有歌词，${result.missing} 首未找到'),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// Clears every cached lyric + machine translation, then optionally
  /// re-matches "我喜欢的音乐" from scratch.
  Future<void> _clearLyrics(
    BuildContext context,
    CloudStore cloud, {
    bool thenRematch = true,
  }) async {
    if (!cloud.loggedIn) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('尚未登录网易云，请先登录')),
      );
      return;
    }
    if (cloud.liked.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('「我喜欢的音乐」列表为空，请先添加歌曲')),
      );
      return;
    }
    final store = context.read<LyricsStore>();
    final cleared = await _confirmClear(context, store);
    if (!cleared || !mounted) return;
    if (thenRematch) {
      await _refreshLyrics(context, cloud, force: true);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清空歌词缓存，下次播放会重新获取')),
      );
    }
  }

  Future<bool> _confirmClear(BuildContext context, LyricsStore store) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空歌词缓存？'),
        content: const Text('将删除本地已缓存的所有歌词和译文，随后重新联网匹配。'
            '首次重新匹配需要几分钟，建议在 Wi-Fi 下进行。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空并重新匹配'),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    await LyricsService.clearAllCache();
    await LyricsTranslationService.clearAllCache();
    store.clearInMemory();
    return true;
  }

  Widget _header(String t, bool dark) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 6),
        child: Text(t,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.4,
                )),
      );

  void _sleepPicker(BuildContext context, PlayerController player) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final m in [15, 30, 45, 60, 90, 120])
              ListTile(
                title: Text('$m 分钟后停止',
                    style: const TextStyle(color: Colors.white, fontSize: 15)),
                onTap: () {
                  player.setSleep(m);
                  Navigator.pop(ctx);
                },
              ),
            ListTile(
              title: const Text('关闭定时', style: TextStyle(color: Colors.white54, fontSize: 15)),
              onTap: () {
                player.setSleep(0);
                Navigator.pop(ctx);
              },
            ),
          ],
        ),
      ),
    );
  }
}
