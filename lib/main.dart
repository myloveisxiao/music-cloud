import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'core/ambient_provider.dart';
import 'core/cloud_store.dart';
import 'core/lyrics_store.dart';
import 'core/player_controller.dart';
import 'core/theme_provider.dart';
import 'screens/cloud_home_screen.dart';
import 'screens/web_login_screen.dart';
import 'screens/liked_songs_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/now_playing_screen.dart';
import 'theme/app_theme.dart';
import 'widgets/mini_player.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    statusBarBrightness: Brightness.dark,
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  runApp(const MusicApp());
}

class MusicApp extends StatefulWidget {
  const MusicApp({super.key});
  @override
  State<MusicApp> createState() => _MusicAppState();
}

class _MusicAppState extends State<MusicApp> {
  final player = PlayerController();
  final lyrics = LyricsStore();
  final cloud = CloudStore();
  // 同步创建，保证首帧 build 读取 MultiProvider 时字段已赋值。
  late final AmbientProvider ambient = AmbientProvider(player);
  ThemeProvider theme = ThemeProvider();
  bool booted = false;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    theme = await ThemeProvider.create();
    // 拿到真正的 ThemeProvider 单例后再绑定，避免 build 期改状态。
    ambient.bindTheme(theme);
    await lyrics.init();
    cloud.attach(player);
    await cloud.init();
    await player.init();
    if (!mounted) return;
    // Ready once local init is done — cloud.refresh() now runs in the
    // background, so even offline this completes in well under a second.
    setState(() => booted = true);
  }

  @override
  void dispose() {
    player.dispose();
    ambient.dispose();
    lyrics.dispose();
    theme.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: player),
        ChangeNotifierProvider.value(value: lyrics),
        ChangeNotifierProvider.value(value: cloud),
        ChangeNotifierProvider.value(value: theme),
        ChangeNotifierProvider.value(value: ambient),
      ],
      child: Consumer2<ThemeProvider, AmbientProvider>(
        builder: (context, themeProvider, ambientProvider, _) => _ThemedApp(
          themeProvider: themeProvider,
          ambient: ambientProvider,
          booted: booted,
        ),
      ),
    );
  }
}

/// Rebuilds MaterialApp on theme changes and keeps the system bars readable.
class _ThemedApp extends StatefulWidget {
  final ThemeProvider themeProvider;
  final AmbientProvider ambient;
  final bool booted;
  const _ThemedApp({
    super.key,
    required this.themeProvider,
    required this.ambient,
    required this.booted,
  });

  @override
  State<_ThemedApp> createState() => _ThemedAppState();
}

class _ThemedAppState extends State<_ThemedApp> {
  ThemeMode? _applied;

  void _syncSystemUi() {
    final mode = widget.themeProvider.mode;
    if (mode == _applied) return;
    _applied = mode;
    final dark = mode == ThemeMode.dark;
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
      statusBarBrightness: dark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    ));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSystemUi();
  }

  @override
  void didUpdateWidget(covariant _ThemedApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSystemUi();
  }

  @override
  Widget build(BuildContext context) {
    final seed = widget.themeProvider.simpleMode
        ? AppColors.accent
        : widget.ambient.seed;
    return MaterialApp(
      title: 'Music',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(seed: seed),
      darkTheme: AppTheme.dark(seed: seed),
      themeMode: widget.themeProvider.mode,
      home: widget.booted
          ? const RootShell()
          : const Scaffold(
              backgroundColor: Color(0xFF0E0E10),
              body: Center(
                child: Icon(Icons.music_note_rounded,
                    size: 64, color: Color(0xFFFA2D48)),
              ),
            ),
    );
  }
}

class RootShell extends StatefulWidget {
  const RootShell({super.key});
  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> with WidgetsBindingObserver {
  int _index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Tapping a song in any list opens the now-playing page. Register after
    // the first frame so the Provider is guaranteed to be available.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final cloud = context.read<CloudStore>();
      cloud.openPlayerTick.addListener(_openPlayer);
      cloud.playError.addListener(_showError);
    });
  }

  void _showError() {
    if (!mounted) return;
    final cloud = context.read<CloudStore>();
    final message = cloud.playError.value;
    if (message == null || message.isEmpty) return;
    // Clear first so the same error text can be shown again next time the
    // value is set to an identical string (ValueNotifier only notifies on
    // change). Clearing also stops a rebuild from re-popping this SnackBar.
    cloud.playError.value = null;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 4)),
    );
  }

  void _openPlayer() {
    if (!mounted) return;
    final nav = Navigator.of(context);
    // Avoid stacking multiple full-screen players if several play requests
    // arrive in quick succession.
    if (nav.canPop() && _playerOpen) return;
    _playerOpen = true;
    // Only the player page may rotate; every other screen stays portrait so
    // unsupported landscape layouts (home, settings …) never appear.
    _syncOrientationAndChrome();
    nav.push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => const NowPlayingScreen(),
      ),
    ).then((_) {
      _playerOpen = false;
      _syncOrientationAndChrome();
      // 播放页可能在横屏沉浸模式下被关闭，确保系统栏恢复。
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    });
  }

  bool _playerOpen = false;

  @override
  void dispose() {
    if (mounted) {
      final cloud = context.read<CloudStore>();
      cloud.openPlayerTick.removeListener(_openPlayer);
      cloud.playError.removeListener(_showError);
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 同步方向锁与系统栏状态。切后台/切回来时，系统可能因为沉浸式播放页
  /// 没走完恢复路径，把 app 卡在竖屏锁 + 系统栏隐藏状态（旋转按钮不出现、
  /// 解开方向锁也不转）。回到前台时按当前是否在播放页重新同步一次即可自愈。
  void _syncOrientationAndChrome() {
    SystemChrome.setPreferredOrientations(_playerOpen
        ? [
            DeviceOrientation.portraitUp,
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]
        : [DeviceOrientation.portraitUp]);
    // 不在播放页时确保系统栏可见，避免旋转图标被隐藏。
    if (!_playerOpen) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _syncOrientationAndChrome();
  }

  @override
  Widget build(BuildContext context) {
    // Only rebuild the shell when login state or mini-player visibility
    // changes — not on every player position/state notification.
    final hasMini = context.select<PlayerController, bool>((p) => p.current != null);
    final loggedIn = context.select<CloudStore, bool>((c) => c.loggedIn);
    final simple = context.select<ThemeProvider, bool>((t) => t.simpleMode);
    final seed = context.select<AmbientProvider, Color>((a) => a.seed);
    if (!loggedIn) return const WebLoginScreen();
    final pages = const [
      CloudHomeScreen(),
      LikedSongsScreen(),
      SettingsScreen(),
    ];

    // Apple Music-style ambient backdrop: the whole app sits on a soft wash of
    // the current cover's color. 简洁模式 collapses it to a flat brand-tinted
    // surface (no blur/gradient work on low-end devices).
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg = DecoratedBox(
      decoration: BoxDecoration(
        gradient: simple
            ? null
            : LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: isLight
                    ? [
                        Color.lerp(seed, Colors.white, 0.82)!,
                        Color.lerp(seed, Colors.white, 0.92)!,
                      ]
                    : [
                        Color.lerp(seed, Colors.black, 0.72)!,
                        Color.lerp(seed, Colors.black, 0.90)!,
                      ],
              ),
        color: simple
            ? (isLight ? const Color(0xFFF7F7F9) : const Color(0xFF0B0B0D))
            : null,
      ),
      child: const SizedBox.expand(),
    );

    return Stack(
      children: [
        Positioned.fill(child: bg),
        Scaffold(
          backgroundColor: Colors.transparent,
          extendBody: false,
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hasMini)
            Container(
              color: Theme.of(context).colorScheme.surfaceContainer.withValues(alpha: 0.6),
              child: const SafeArea(
                top: false,
                bottom: false,
                child: Padding(
                  padding: EdgeInsets.only(bottom: 2),
                  child: MiniPlayer(),
                ),
              ),
            ),
          SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                NavigationBar(
                  height: 58,
                  backgroundColor: Theme.of(context).colorScheme.surfaceContainer.withValues(alpha: 0.72),
                  selectedIndex: _index,
                  labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                  onDestinationSelected: (i) => setState(() => _index = i),
                  destinations: [
                    NavigationDestination(
                      icon: const Icon(Icons.play_circle_outline_rounded),
                      selectedIcon: Icon(Icons.play_circle_fill_rounded, color: Theme.of(context).colorScheme.primary),
                      label: '立即聆听',
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.favorite_border_rounded),
                      selectedIcon: Icon(Icons.favorite_rounded, color: Theme.of(context).colorScheme.primary),
                      label: '我喜欢的音乐',
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.settings_outlined),
                      selectedIcon: Icon(Icons.settings_rounded, color: Theme.of(context).colorScheme.primary),
                      label: '设置',
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
        ),
      ),
      ],
    );
  }
}
