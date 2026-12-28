import 'package:flutter/material.dart';

class AppColors {
  static const bg = Color(0xFF0D0F16);
  static const panel = Color(0xFF151822);
  static const panelAlt = Color(0xFF1C212F);
  static const consoleBg = Color(0xFF0A0C12);
  static const border = Color(0xFF2A3144);
  static const text = Color(0xFFECEFF7);
  static const muted = Color(0xFF909AB0);
  static const dim = Color(0xFF5C667C);
  static const accent = Color(0xFF8B5CF6);
  static const accentBg = Color(0xFF251B40);
  static const green = Color(0xFF38D9A9);
  static const greenBg = Color(0xFF15342E);
  static const amber = Color(0xFFF8C85C);
  static const amberBg = Color(0xFF362C18);
  static const red = Color(0xFFF2707A);
  static const redBg = Color(0xFF3A1C22);
  static const blue = Color(0xFF68AEFF);
}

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

class StatusPill extends StatelessWidget {
  final String label;
  final Color color;
  final Color background;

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
