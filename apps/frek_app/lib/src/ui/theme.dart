/// Brand theme: dark slate surfaces with the Frek green accent.
library;

import 'package:flutter/material.dart';

abstract final class FrekColors {
  /// Deepest surface (window background).
  static const Color ink = Color(0xFF1B2027);

  /// Base panel surface.
  static const Color slate = Color(0xFF252B33);

  /// Raised surface (cards, inputs).
  static const Color slateHigh = Color(0xFF3A4450);

  /// Hairline borders on dark surfaces.
  static const Color line = Color(0xFF4A5563);

  static const Color accent = Color(0xFF2FD06A);
  static const Color accentDeep = Color(0xFF16A34A);
  static const Color accentSoft = Color(0x332FD06A);

  static const Color text = Color(0xFFEDF1F4);
  static const Color textMuted = Color(0xFF9AA6B2);
  static const Color danger = Color(0xFFF06A6A);
  static const Color warning = Color(0xFFF2C14E);
}

ThemeData buildFrekTheme() {
  const scheme = ColorScheme.dark(
    primary: FrekColors.accent,
    onPrimary: Color(0xFF06240F),
    secondary: FrekColors.accentDeep,
    onSecondary: Colors.white,
    surface: FrekColors.slate,
    onSurface: FrekColors.text,
    error: FrekColors.danger,
    onError: Colors.white,
  );

  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: FrekColors.ink,
    fontFamily: '.AppleSystemUIFont',
    splashFactory: InkSparkle.splashFactory,
  );

  return base.copyWith(
    textTheme: base.textTheme.apply(
      bodyColor: FrekColors.text,
      displayColor: FrekColors.text,
      fontFamily: '.AppleSystemUIFont',
    ),
    dividerColor: FrekColors.line,
    tooltipTheme: const TooltipThemeData(
      decoration: BoxDecoration(
        color: FrekColors.slateHigh,
        borderRadius: BorderRadius.all(Radius.circular(6)),
      ),
      textStyle: TextStyle(color: FrekColors.text, fontSize: 12),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: FrekColors.ink,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      hintStyle: const TextStyle(color: FrekColors.textMuted, fontSize: 13),
      border: _border(FrekColors.line),
      enabledBorder: _border(FrekColors.line),
      focusedBorder: _border(FrekColors.accent, width: 1.5),
      errorBorder: _border(FrekColors.danger),
      focusedErrorBorder: _border(FrekColors.danger, width: 1.5),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: FrekColors.accent,
        foregroundColor: const Color(0xFF06240F),
        disabledBackgroundColor: FrekColors.slateHigh,
        disabledForegroundColor: FrekColors.textMuted,
        textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: FrekColors.text,
        side: const BorderSide(color: FrekColors.line),
        textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: FrekColors.accent,
        textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? Colors.white : FrekColors.textMuted,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? FrekColors.accentDeep
            : FrekColors.slateHigh,
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      backgroundColor: FrekColors.slateHigh,
      contentTextStyle: TextStyle(color: FrekColors.text),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

OutlineInputBorder _border(Color color, {double width = 1}) => OutlineInputBorder(
  borderRadius: BorderRadius.circular(8),
  borderSide: BorderSide(color: color, width: width),
);

/// Monospace style used for device ids, passwords and telemetry.
const TextStyle monoStyle = TextStyle(
  fontFamily: 'Menlo',
  fontFeatures: [FontFeature.tabularFigures()],
);
