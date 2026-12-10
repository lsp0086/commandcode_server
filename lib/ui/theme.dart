import 'package:flutter/material.dart';

/// 全局配色与间距规范(深色开发者工具风)。
class AppTheme {
  AppTheme._();

  // 背景/表面
  static const bg = Color(0xFF0E1014);
  static const surface = Color(0xFF161A21);
  static const surfaceAlt = Color(0xFF1B2029);
  static const surfaceHigh = Color(0xFF222834);
  static const border = Color(0xFF262D38);
  static const borderStrong = Color(0xFF333B4A);

  // 文本
  static const textPrimary = Color(0xFFE8ECF1);
  static const textSecondary = Color(0xFF8B95A5);
  static const textMuted = Color(0xFF5C6675);

  // 语义色(主色用蓝,区别于 NVIDIA 绿)
  static const accent = Color(0xFF4E8CFF);
  static const accentSoft = Color(0x144E8CFF); // 12% alpha
  static const info = Color(0xFF58A6FF);
  static const warn = Color(0xFFF5A524);
  static const danger = Color(0xFFF85149);
  static const ok = Color(0xFF3FB950);

  // 间距
  static const double s4 = 4;
  static const double s8 = 8;
  static const double s12 = 12;
  static const double s16 = 16;
  static const double s20 = 20;
  static const double s24 = 24;

  // 圆角
  static const double r10 = 10;
  static const double r14 = 14;
  static const double r20 = 20;

  static const mono = 'monospace';

  static ThemeData build() {
    final base = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: const ColorScheme.dark(
        primary: accent,
        surface: bg,
        onSurface: textPrimary,
        outline: border,
      ),
    );
    return base.copyWith(
      scaffoldBackgroundColor: bg,
      dividerColor: border,
      splashFactory: InkSparkle.splashFactory,
      textTheme: base.textTheme.apply(
        bodyColor: textPrimary,
        displayColor: textPrimary,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceAlt,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppTheme.r10),
          borderSide: const BorderSide(color: AppTheme.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppTheme.r10),
          borderSide: const BorderSide(color: AppTheme.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppTheme.r10),
          borderSide: const BorderSide(color: AppTheme.accent, width: 1.5),
        ),
        labelStyle: const TextStyle(
          color: AppTheme.textSecondary,
          fontSize: 13,
        ),
        hintStyle: const TextStyle(color: AppTheme.textMuted, fontSize: 13),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: Colors.black,
          disabledBackgroundColor: surfaceHigh,
          disabledForegroundColor: textMuted,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.r10),
          ),
          textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: textPrimary,
          side: const BorderSide(color: AppTheme.borderStrong),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.r10),
          ),
          textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (s) =>
              s.contains(WidgetState.selected) ? Colors.black : textSecondary,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? accent : surfaceHigh,
        ),
        trackOutlineColor: WidgetStateProperty.all(border),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: surfaceAlt,
        selectedColor: accentSoft,
        side: const BorderSide(color: AppTheme.border),
        labelStyle: const TextStyle(fontSize: 12, color: AppTheme.textPrimary),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.r20),
        ),
        checkmarkColor: AppTheme.accent,
      ),
      tooltipTheme: const TooltipThemeData(
        decoration: BoxDecoration(
          color: AppTheme.surfaceHigh,
          borderRadius: BorderRadius.all(Radius.circular(AppTheme.s8)),
        ),
        textStyle: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
      ),
      dropdownMenuTheme: const DropdownMenuThemeData(
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: AppTheme.surfaceAlt,
          isDense: true,
          contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(AppTheme.r10)),
            borderSide: BorderSide(color: AppTheme.border),
          ),
        ),
        menuStyle: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(AppTheme.surfaceAlt),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(AppTheme.r10)),
            ),
          ),
        ),
      ),
    );
  }
}