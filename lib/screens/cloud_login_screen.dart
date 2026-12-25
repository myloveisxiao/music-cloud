import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/cloud_store.dart';
import '../core/netease_api.dart';

class CloudLoginScreen extends StatefulWidget {
  const CloudLoginScreen({super.key});

  @override
  State<CloudLoginScreen> createState() => _CloudLoginScreenState();
}

class _CloudLoginScreenState extends State<CloudLoginScreen> {
  // 0 = SMS code, 1 = QR, 2 = password
  int _mode = 0;

  final _phone = TextEditingController();
  final _code = TextEditingController();
  final _password = TextEditingController();
  bool _obscure = true;

  bool _sending = false;
  int _countdown = 0;
  Timer? _timer;

  String? _qrKey;
  Timer? _qrTimer;
  bool _qrLoading = false;

  @override
  void dispose() {
    _timer?.cancel();
    _qrTimer?.cancel();
    _phone.dispose();
    _code.dispose();
    _password.dispose();
    super.dispose();
  }

  void _startCountdown() {
    _countdown = 60;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return;
      setState(() {
        _countdown--;
        if (_countdown <= 0) t.cancel();
      });
    });
  }

  Future<void> _sendCode() async {
    final phone = _phone.text.trim();
    if (phone.length != 11 || !phone.startsWith('1')) {
      _toast('请输入正确的 11 位手机号');
      return;
    }
    setState(() => _sending = true);
    final cloud = context.read<CloudStore>();
    final err = await cloud.sendSmsCode(phone);
    if (!mounted) return;
    setState(() => _sending = false);
    if (err != null) {
      _toast('验证码发送失败：$err');
    } else {
      _startCountdown();
      _toast('验证码已发送，请查收短信');
    }
  }

  Future<void> _loginByCode() async {
    final phone = _phone.text.trim();
    final code = _code.text.trim();
    if (phone.isEmpty || code.isEmpty) {
      _toast('请输入手机号和验证码');
      return;
    }
    final err = await context.read<CloudStore>().loginWithCode(phone, code);
    if (!mounted) return;
    if (err != null) _toast('登录失败：$err');
  }

  Future<void> _loginByPassword() async {
    final phone = _phone.text.trim();
    final password = _password.text;
    if (phone.isEmpty || password.isEmpty) {
      _toast('请输入手机号和密码');
      return;
    }
    final err = await context.read<CloudStore>().login(phone, password);
    if (!mounted) return;
    if (err != null) {
      _toast(
        err.contains('切换其他方式') || err.contains('其他方式登录')
            ? '密码登录已被网易云限制，请改用验证码或扫码登录'
            : '登录失败：$err',
      );
    }
  }

  Future<void> _startQr() async {
    if (_qrLoading) return;
    setState(() {
      _qrLoading = true;
      _qrKey = null;
    });
    _qrTimer?.cancel();
    try {
      final key = await NeteaseApi.qrKey();
      if (!mounted) return;
      if (key == null) {
        setState(() => _qrLoading = false);
        _toast('二维码获取失败，请重试');
        return;
      }
      setState(() {
        _qrKey = key;
        _qrLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _qrLoading = false);
      _toast('二维码获取失败：$e');
      return;
    }
    _qrTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!mounted || _qrKey == null) return;
      try {
        final code = await NeteaseApi.qrCheck(_qrKey!);
        if (!mounted) return;
        if (code == 803) {
          final err = await context.read<CloudStore>().loginWithQrKey(_qrKey!);
          if (!mounted) return;
          _qrTimer?.cancel();
          if (err != null) _toast('登录失败：$err');
        } else if (code == 800) {
          _qrTimer?.cancel();
          _toast('二维码已过期，请点「刷新二维码」');
          if (mounted) setState(() => _qrKey = null);
        }
        // 801 = waiting scan, 802 = awaiting confirm: keep polling silently.
      } catch (_) {
        // Transient network error during polling: retry next tick.
      }
    });
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final cloud = context.watch<CloudStore>();
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Icon(Icons.music_note_rounded, size: 60, color: Color(0xFFFA2D48)),
                const SizedBox(height: 16),
                const Text(
                  '登录网易云音乐',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                const Text(
                  '只读取「我喜欢的音乐」与歌词，音频在线播放不占本地空间',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 24),
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 0, label: Text('验证码')),
                    ButtonSegment(value: 1, label: Text('扫码')),
                    ButtonSegment(value: 2, label: Text('密码')),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (s) {
                    setState(() => _mode = s.first);
                    if (_mode == 1 && _qrKey == null) _startQr();
                  },
                ),
                const SizedBox(height: 24),
                if (_mode == 0) _smsForm(cloud),
                if (_mode == 1) _qrView(cloud),
                if (_mode == 2) _passwordForm(cloud),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _smsForm(CloudStore cloud) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _phone,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(
            labelText: '手机号',
            border: OutlineInputBorder(),
            prefixIcon: Icon(Icons.phone_iphone_rounded),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _code,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '验证码',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.sms_outlined),
                ),
              ),
            ),
            const SizedBox(width: 12),
            SizedBox(
              height: 56,
              child: OutlinedButton(
                onPressed: (_sending || _countdown > 0) ? null : _sendCode,
                child: _sending
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(_countdown > 0 ? '${_countdown}s' : '获取验证码'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        _loginButton(cloud.loading, _loginByCode, '登录'),
      ],
    );
  }

  Widget _qrView(CloudStore cloud) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
          ),
          child: _qrLoading
              ? const SizedBox(
                  width: 200,
                  height: 200,
                  child: Center(
                    child: CircularProgressIndicator(color: Color(0xFFFA2D48)),
                  ),
                )
              : _qrKey == null
                  ? const SizedBox(
                      width: 200,
                      height: 200,
                      child: Center(
                        child: Icon(Icons.qr_code_2, size: 80, color: Colors.grey),
                      ),
                    )
                  : QrImageView(
                      data: 'https://music.163.com/login?codekey=$_qrKey',
                      version: QrVersions.auto,
                      size: 200,
                      eyeStyle: const QrEyeStyle(
                        eyeShape: QrEyeShape.square,
                        color: Colors.black,
                      ),
                      dataModuleStyle: const QrDataModuleStyle(
                        dataModuleShape: QrDataModuleShape.square,
                        color: Colors.black,
                      ),
                    ),
        ),
        const SizedBox(height: 16),
        const Text(
          '用手机网易云 App 扫一扫，然后在手机上点「确认登录」',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: _startQr,
          icon: const Icon(Icons.refresh),
          label: const Text('刷新二维码'),
        ),
        if (cloud.loading) ...[
          const SizedBox(height: 16),
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ],
      ],
    );
  }

  Widget _passwordForm(CloudStore cloud) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _phone,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(
            labelText: '手机号',
            border: OutlineInputBorder(),
            prefixIcon: Icon(Icons.phone_iphone_rounded),
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _password,
          obscureText: _obscure,
          decoration: InputDecoration(
            labelText: '密码',
            border: const OutlineInputBorder(),
            prefixIcon: const Icon(Icons.lock_outline_rounded),
            suffixIcon: IconButton(
              icon: Icon(_obscure
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          '网易云已对第三方密码登录做风控，若提示「切换其他方式」请改用验证码或扫码。',
          style: TextStyle(fontSize: 11, color: Colors.grey),
        ),
        const SizedBox(height: 24),
        _loginButton(cloud.loading, _loginByPassword, '登录'),
      ],
    );
  }

  Widget _loginButton(bool loading, Future<void> Function() onPressed, String label) {
    return FilledButton(
      onPressed: loading ? null : onPressed,
      style: FilledButton.styleFrom(
        backgroundColor: const Color(0xFFFA2D48),
        padding: const EdgeInsets.symmetric(vertical: 14),
      ),
      child: loading
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
            )
          : Text(label),
    );
  }
}
