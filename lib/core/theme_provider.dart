import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ThemeProvider extends ChangeNotifier {
  static ThemeProvider? _instance;
  ThemeMode _mode = ThemeMode.dark;
  bool _simpleMode = false;

  ThemeMode get mode => _mode;
  bool get isDark => _mode == ThemeMode.dark;

  /// 简洁模式：关闭磨砂玻璃与封面取色联动，用纯色/品牌红，给低端机省性能。
  bool get simpleMode => _simpleMode;

  static ThemeProvider? of(BuildContext context) =>
      _instance;

  static Future<ThemeProvider> create() async {
    _instance = ThemeProvider();
    final prefs = await SharedPreferences.getInstance();
    final dark = prefs.getBool('darkMode') ?? true;
    _instance!._mode = dark ? ThemeMode.dark : ThemeMode.light;
    _instance!._simpleMode = prefs.getBool('simpleMode') ?? false;
    return _instance!;
  }

  void toggle() {
    _mode = _mode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark;
    SharedPreferences.getInstance().then((p) => p.setBool('darkMode', isDark));
    notifyListeners();
  }

  void toggleSimpleMode() {
    _simpleMode = !_simpleMode;
    SharedPreferences.getInstance().then((p) => p.setBool('simpleMode', _simpleMode));
    notifyListeners();
  }
}
