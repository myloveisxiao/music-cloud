import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/cloud_store.dart';

/// 通过内嵌浏览器打开网易云官方网页登录。
///
/// 网易云对第三方客户端的纯接口登录做了风控（提示「请切换其他登录方式
/// 或升级新版本」），因此这里让用户直接在官方网页里完成登录（含易盾验证），
/// 再从系统 Cookie 中读取凭证保存。这样验证由官方页面完成，最稳定。
class WebLoginScreen extends StatefulWidget {
  const WebLoginScreen({super.key});

  @override
  State<WebLoginScreen> createState() => _WebLoginScreenState();
}

class _WebLoginScreenState extends State<WebLoginScreen> {
  static const _loginUrl = 'https://music.163.com/login';
  // 用移动 UA，让网易云返回自适应手机宽度的页面，登录入口才在屏幕内。
  // Cookie 与 UA 无关，登录凭证不受影响。
  static const _mobileUa = 'Mozilla/5.0 (Linux; Android 13; MI 8) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36';

  late final WebViewController _controller;
  Timer? _pollTimer;
  bool _checking = false;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(_mobileUa)
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) => _checkCookie(),
      ));
    _init();
  }

  /// 先清掉 WebView 里可能残留的旧凭证，再加载登录页。
  /// 必须等清理完成才加载，否则页面加载时写入的 Cookie 会被并发的清理误删。
  Future<void> _init() async {
    try {
      await WebViewCookieManager().clearCookies();
    } catch (_) {
      // 清理失败不阻断登录流程。
    }
    if (!mounted) return;
    await _controller.loadRequest(Uri.parse(_loginUrl));
    if (!mounted) return;
    _pollTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _checkCookie());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  /// 读取网页 Cookie，发现 MUSIC_U 即视为登录成功并保存。
  Future<void> _checkCookie() async {
    if (_done || _checking || !mounted) return;
    _checking = true;
    try {
      final cookies = await WebViewCookieManager()
          .getCookies(domain: Uri.parse('https://music.163.com'));
      String? musicU;
      final pairs = <String>[];
      for (final c in cookies) {
        if (c.name.isEmpty) continue;
        if (c.name == 'MUSIC_U') musicU = c.value;
        pairs.add('${c.name}=${c.value}');
      }
      if (musicU == null || musicU.isEmpty) return;

      _done = true;
      _pollTimer?.cancel();
      final store = context.read<CloudStore>();
      final err = await store.loginWithWebCookie(pairs.join('; '));
      if (!mounted) return;
      if (err != null) {
        // 保存失败时恢复轮询，让用户可以选择重试。
        _done = false;
        _pollTimer = Timer.periodic(
            const Duration(seconds: 2), (_) => _checkCookie());
        _toast('登录凭证读取失败：$err');
      }
      // 成功时 loggedIn 变化会让 RootShell 自动切走本页，无需手动 pop。
    } catch (_) {
      // 页面尚未写好 Cookie 时忽略，下一轮再试。
    } finally {
      _checking = false;
    }
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('登录网易云音乐'),
        actions: [
          IconButton(
            icon: const Icon(Icons.check),
            tooltip: '已完成登录',
            onPressed: _checkCookie,
          ),
        ],
      ),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(
              '在下方网页中登录网易云音乐，登录成功后会自动返回。',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}
