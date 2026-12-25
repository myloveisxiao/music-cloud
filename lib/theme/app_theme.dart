import 'package:flutter/material.dart';

/// Brand colors. The accent is the seed for the generated MD3 color scheme,
/// so primary / primaryContainer / tertiary roles stay in the same family.
/// 语义强调色：全局统一跟随封面氛围色的主色角色。
/// 页面里所有交互强调（按钮、选中态、进度、高亮）都用它，
/// 不要再写死 0xFFFA2D48 —— 那是 brand seed，不再是交互色。
extension AppAccent on BuildContext {
  Color get accent => Theme.of(this).colorScheme.primary;

  /// 固定深底面板（播放页附属 sheet、歌词页、队列、均衡器、输出设备）
  /// 专用强调色：始终取「深色方案」算出的亮红，不会随浅色主题变暗而糊在
  /// #141416 这类深底上。这些面板压在沉浸式封面背景上，配色自成体系。
  Color get darkAccent => AppColors.darkAccent;

  /// 与 darkAccent 配对的前景色（深色方案的 onPrimary），保证浅粉底上清晰。
  Color get darkOnAccent => AppColors.darkOnAccent;
}

class AppColors {
  static const accent = Color(0xFFFA2D48); // Apple Music red
  static const darkBg = Color(0xFF0B0B0D);
  static const darkSurface = Color(0xFF161618);
  static const lightBg = Color(0xFFF7F7F9);
  static final ColorScheme _darkScheme = ColorScheme.fromSeed(
    seedColor: accent,
    brightness: Brightness.dark,
  );
  /// 固定深底面板专用亮红（深色方案 primary），静态算一次避免每帧重算。
  static final Color darkAccent = _darkScheme.primary;
  static final Color darkOnAccent = _darkScheme.onPrimary;
}

/// Shared shape tokens so corners are consistent across every screen.
abstract final class AppRadius {
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 28; // bottom sheets / hero cards (MD3 extra-large)

  static BorderRadius get small => BorderRadius.circular(sm);
  static BorderRadius get medium => BorderRadius.circular(md);
  static BorderRadius get large => BorderRadius.circular(lg);
  static const BorderRadius card = BorderRadius.all(Radius.circular(md));
  static BorderRadius get sheet =>
      const BorderRadius.vertical(top: Radius.circular(xl));
}

class AppTheme {
  static ThemeData dark({Color? seed}) => _base(Brightness.dark, seed: seed);
  static ThemeData light({Color? seed}) => _base(Brightness.light, seed: seed);

  static ThemeData _base(Brightness b, {Color? seed}) {
    final scheme = ColorScheme.fromSeed(
      seedColor: seed ?? AppColors.accent,
      brightness: b,
    );
    final onSurface = scheme.onSurface;
    final isDark = b == Brightness.dark;

    return ThemeData(
      useMaterial3: true,
      brightness: b,
      colorScheme: scheme,
      fontFamily: 'Roboto',
      splashFactory: InkSparkle.splashFactory,
      scaffoldBackgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
      textTheme: _textTheme(scheme),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: isDark ? 0.25 : 0.5),
        thickness: 1,
        space: 1,
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: _textTheme(scheme).titleLarge,
        iconTheme: IconThemeData(color: onSurface),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surfaceContainer.withValues(alpha: 0.72),
        indicatorColor: scheme.primaryContainer,
        labelTextStyle: WidgetStatePropertyAll(
          TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            color: scheme.onSurfaceVariant,
          ),
        ),
        iconTheme: WidgetStatePropertyAll(
          IconThemeData(color: scheme.onSurfaceVariant),
        ),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        linearTrackColor: Colors.transparent,
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        activeTrackColor: scheme.primary,
        inactiveTrackColor: scheme.primary.withValues(alpha: 0.24),
        thumbColor: scheme.primary,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: TextStyle(color: scheme.onInverseSurface),
        behavior: SnackBarBehavior.floating,
        shape: const RoundedRectangleBorder(borderRadius: AppRadius.card),
      ),
    );
  }

  static TextTheme _textTheme(ColorScheme scheme) {
    // Start from the white type scale so headline/title roles are legible on
    // the dark ambient canvas; every role is then pinned to the correct
    // onSurface/onSurfaceVariant color for the active brightness.
    final base = Typography.material2021().white;
    return base.copyWith(
      displayLarge: base.displayLarge?.copyWith(
          fontWeight: FontWeight.w800, letterSpacing: -1.5, color: scheme.onSurface),
      displayMedium: base.displayMedium?.copyWith(
          fontWeight: FontWeight.w800, letterSpacing: -1.0, color: scheme.onSurface),
      headlineLarge: base.headlineLarge?.copyWith(
          fontWeight: FontWeight.w800, letterSpacing: -0.8, color: scheme.onSurface),
      headlineMedium: base.headlineMedium?.copyWith(
          fontWeight: FontWeight.w700, letterSpacing: -0.5, color: scheme.onSurface),
      headlineSmall: base.headlineSmall?.copyWith(
          fontWeight: FontWeight.w700, letterSpacing: -0.3, color: scheme.onSurface),
      titleLarge: base.titleLarge?.copyWith(
          fontWeight: FontWeight.w700, letterSpacing: -0.2, color: scheme.onSurface),
      titleMedium: base.titleMedium?.copyWith(
          fontWeight: FontWeight.w600, letterSpacing: -0.1, color: scheme.onSurface),
      titleSmall: base.titleSmall?.copyWith(color: scheme.onSurface),
      bodyLarge: base.bodyLarge?.copyWith(color: scheme.onSurface),
      bodyMedium: base.bodyMedium?.copyWith(color: scheme.onSurface),
      bodySmall: base.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      labelLarge: base.labelLarge?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
      labelMedium: base.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
      labelSmall: base.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
    );
  }
}
