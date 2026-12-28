/// Dark obsidian/slate Material 3 theme tokens and shared status badge widget
/// for the VramDeck desktop control plane.
library;

import 'package:flutter/material.dart';

/// Design-system color palette used across all VramDeck panels, charts, and
/// status indicators.
class AppColors {
  /// Primary application canvas background (`#0D0F16`).
  static const bg = Color(0xFF0D0F16);

  /// Elevated card and navigation rail surface (`#151822`).
  static const panel = Color(0xFF151822);

  /// Secondary chip and nested container surface (`#1C212F`).
  static const panelAlt = Color(0xFF1C212F);

  /// Recessed dark background for logs, code previews, and chat panes (`#0A0C12`).
  static const consoleBg = Color(0xFF0A0C12);

  /// Subtle hairline border separating panels and cards (`#2A3144`).
  static const border = Color(0xFF2A3144);

  /// Primary high-contrast foreground text (`#ECEFF7`).
  static const text = Color(0xFFECEFF7);

  /// Secondary body text and metadata labels (`#909AB0`).
  static const muted = Color(0xFF909AB0);

  /// Low-emphasis axis ticks and inactive indicators (`#5C667C`).
  static const dim = Color(0xFF5C667C);

  /// Primary brand violet accent (`#8B5CF6`).
  static const accent = Color(0xFF8B5CF6);

  /// Tinted violet background for selected chips and accent pills (`#251B40`).
  static const accentBg = Color(0xFF251B40);

  /// Healthy/online indicator foreground (`#38D9A9`).
  static const green = Color(0xFF38D9A9);

  /// Tinted green pill background (`#15342E`).
  static const greenBg = Color(0xFF15342E);

  /// Warning/busy/uncensored indicator foreground (`#F8C85C`).
  static const amber = Color(0xFFF8C85C);

  /// Tinted amber pill background (`#362C18`).
  static const amberBg = Color(0xFF362C18);

  /// Critical/error/offline indicator foreground (`#F2707A`).
  static const red = Color(0xFFF2707A);

  /// Tinted red pill and alert background (`#3A1C22`).
  static const redBg = Color(0xFF3A1C22);

  /// Informational highlight for RAM, ComfyUI, and storage metrics (`#68AEFF`).
  static const blue = Color(0xFF68AEFF);
}

/// Builds the VramDeck dark Material 3 [ThemeData] using [AppColors].
ThemeData buildAppTheme() {
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: AppColors.bg,
    colorScheme: const ColorScheme.dark(
      surface: AppColors.panel,
      primary: AppColors.accent,
      secondary: AppColors.blue,
      error: AppColors.red,
      onSurface: AppColors.text,
    ),
    cardTheme: CardThemeData(
      color: AppColors.panel,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xFF0F121B),
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppColors.accent),
      ),
    ),
  );
}

/// Compact rounded badge displaying a colored status or telemetry label.
class StatusPill extends StatelessWidget {
  /// Short label rendered inside the pill.
  final String label;

  /// Foreground text and border color.
  final Color color;

  /// Pill fill color, defaulting to [AppColors.panelAlt].
  final Color background;

  /// Creates a status pill with the given [label] and [color].
  const StatusPill({
    super.key,
    required this.label,
    required this.color,
    this.background = AppColors.panelAlt,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color),
      ),
      child: Text(
        label,
        style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
