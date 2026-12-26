import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Light/dark design system for Soundcore Manager: ink on soft grey, white
/// rounded cards, and one blue kept for what is live, playing or a link.
///
/// The palette is resolved against the active theme brightness via
/// [useDark], which `main.dart` sets from the resolved `Theme.brightness`.
class AppColors {
  AppColors._();

  static _Palette _current = _light;

  /// Switches the palette. Called from the app's `MaterialApp.builder` as the
  /// resolved theme brightness changes, before descendants build.
  static void useDark(bool value) => _current = value ? _dark : _light;

  // Text colours keep at least 4.5:1 on both the background and the cards.
  static const _light = _Palette(
    bg: Color(0xFFF1F2F4),
    bgCard: Color(0xFFFFFFFF),
    fill: Color(0xFFE8EAED),
    thumb: Color(0xFFFFFFFF),
    border: Color(0xFFE1E4E8),
    textPrimary: Color(0xFF0D0F12),
    textSecondary: Color(0xFF555B66),
    textMuted: Color(0xFF666C78),
    accent: Color(0xFF2F5BFF),
    mint: Color(0xFF0B8A63),
    amber: Color(0xFFA84B06),
    coral: Color(0xFFD92D2D),
    violet: Color(0xFF6D42E8),
  );

  static const _dark = _Palette(
    bg: Color(0xFF0B0C0E),
    bgCard: Color(0xFF17191D),
    fill: Color(0xFF24272D),
    thumb: Color(0xFF434852),
    border: Color(0xFF2B2F36),
    textPrimary: Color(0xFFF3F4F6),
    textSecondary: Color(0xFFABB1BC),
    textMuted: Color(0xFF9097A3),
    accent: Color(0xFF8AA5FF),
    mint: Color(0xFF3ED6A4),
    amber: Color(0xFFF5A83B),
    coral: Color(0xFFFF7A7A),
    violet: Color(0xFFB39DFF),
  );

  static Color get bg => _current.bg;
  static Color get bgElevated => _current.bgCard;
  static Color get bgCard => _current.bgCard;

  /// Quiet fill for inputs, tracks and secondary buttons.
  static Color get fill => _current.fill;

  /// Raised part of a track, such as the chosen segment.
  static Color get thumb => _current.thumb;
  static Color get border => _current.border;
  static Color get textPrimary => _current.textPrimary;
  static Color get textSecondary => _current.textSecondary;
  static Color get textMuted => _current.textMuted;

  /// Main buttons and floating bars; [onInk] is the text on them.
  static Color get ink => _current.textPrimary;
  static Color get onInk => _current.bgCard;

  static Color get accent => _current.accent;
  static Color get mint => _current.mint;
  static Color get amber => _current.amber;
  static Color get coral => _current.coral;
  static Color get violet => _current.violet;

  /// Readable text or icon colour on top of a solid [background].
  static Color on(Color background) => background.computeLuminance() > 0.3
      ? const Color(0xFF0D0F12)
      : Colors.white;

  /// Soft shadow for things that float over the page.
  static List<BoxShadow> get cardShadow => [
    BoxShadow(
      color: const Color(0xFF0B0D12).withValues(alpha: 0.12),
      blurRadius: 28,
      offset: const Offset(0, 10),
    ),
  ];
}

class _Palette {
  const _Palette({
    required this.bg,
    required this.bgCard,
    required this.fill,
    required this.thumb,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.accent,
    required this.mint,
    required this.amber,
    required this.coral,
    required this.violet,
  });

  final Color bg;
  final Color bgCard;
  final Color fill;
  final Color thumb;
  final Color border;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color accent;
  final Color mint;
  final Color amber;
  final Color coral;
  final Color violet;
}

/// Rounded field outline that keeps a floating label inside the fill instead
/// of cutting through its edge.
class _FieldBorder extends OutlineInputBorder {
  const _FieldBorder({super.borderSide, super.borderRadius});

  @override
  bool get isOutline => false;

  @override
  _FieldBorder copyWith({
    BorderSide? borderSide,
    BorderRadius? borderRadius,
    double? gapPadding,
  }) => _FieldBorder(
    borderSide: borderSide ?? this.borderSide,
    borderRadius: borderRadius ?? this.borderRadius,
  );
}

class AppTheme {
  /// Corner radius of cards.
  static const double cardRadius = 24;

  // Built once: a new ThemeData counts as a changed theme, and MaterialApp
  // then animates to it by redrawing the whole app for 200 ms.
  static final ThemeData light = _build(Brightness.light, AppColors._light);
  static final ThemeData dark = _build(Brightness.dark, AppColors._dark);

  /// Status and navigation bar icons that stay readable on the page.
  static SystemUiOverlayStyle overlayStyle(Brightness brightness) {
    final icons = brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark;
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: icons,
      statusBarBrightness: brightness,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: icons,
      systemNavigationBarContrastEnforced: false,
    );
  }

  static ThemeData _build(Brightness brightness, _Palette p) {
    final ink = p.textPrimary;
    final onInk = p.bgCard;
    final scheme = ColorScheme(
      brightness: brightness,
      primary: p.accent,
      onPrimary: AppColors.on(p.accent),
      primaryContainer: p.fill,
      onPrimaryContainer: ink,
      secondary: ink,
      onSecondary: onInk,
      secondaryContainer: p.fill,
      onSecondaryContainer: ink,
      error: p.coral,
      onError: AppColors.on(p.coral),
      surface: p.bgCard,
      onSurface: ink,
      onSurfaceVariant: p.textSecondary,
      surfaceContainerHighest: p.fill,
      outline: p.border,
      outlineVariant: p.border,
      inverseSurface: ink,
      onInverseSurface: onInk,
      surfaceTint: Colors.transparent,
    );
    TextStyle text(
      double size,
      FontWeight weight, {
      double spacing = 0,
      double height = 1.4,
    }) => TextStyle(
      fontFamily: 'Geist',
      fontSize: size,
      fontWeight: weight,
      letterSpacing: spacing,
      height: height,
      color: ink,
    );
    final label = text(15, FontWeight.w600, height: 1.2);
    const pill = StadiumBorder();
    const buttonPadding = EdgeInsets.symmetric(horizontal: 18, vertical: 12);
    OutlineInputBorder field([BorderSide side = BorderSide.none]) =>
        _FieldBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: side,
        );
    WidgetStateProperty<Color?> whenSelected(Color on, Color off) =>
        WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? on : off,
        );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      fontFamily: 'Geist',
      colorScheme: scheme,
      scaffoldBackgroundColor: p.bg,
      canvasColor: p.bgCard,
      appBarTheme: AppBarTheme(
        backgroundColor: p.bg,
        foregroundColor: ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        systemOverlayStyle: overlayStyle(brightness),
        titleTextStyle: text(
          20,
          FontWeight.w600,
          spacing: -0.4,
          height: 1.2,
        ),
        iconTheme: IconThemeData(color: ink, size: 22),
        actionsIconTheme: IconThemeData(color: ink, size: 22),
      ),
      textTheme: TextTheme(
        displayLarge: text(36, FontWeight.w700, spacing: -1.4, height: 1.1),
        headlineLarge: text(32, FontWeight.w700, spacing: -1.2, height: 1.15),
        headlineMedium: text(24, FontWeight.w700, spacing: -0.7, height: 1.2),
        titleLarge: text(20, FontWeight.w600, spacing: -0.4, height: 1.25),
        titleMedium: text(17, FontWeight.w600, spacing: -0.2, height: 1.3),
        titleSmall: text(15, FontWeight.w600, height: 1.3),
        bodyLarge: text(16, FontWeight.w400),
        bodyMedium: text(15, FontWeight.w400),
        bodySmall: text(13, FontWeight.w400),
        labelLarge: label,
        labelMedium: text(13, FontWeight.w500, height: 1.2),
        labelSmall: text(12, FontWeight.w500, height: 1.2),
      ),
      chipTheme: ChipThemeData(
        shape: const StadiumBorder(),
        side: BorderSide.none,
        color: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? ink : p.fill,
        ),
        checkmarkColor: onInk,
        labelStyle: label.copyWith(
          color: WidgetStateColor.resolveWith(
            (s) => s.contains(WidgetState.selected) ? onInk : ink,
          ),
        ),
      ),
      dividerTheme: DividerThemeData(color: p.border, thickness: 1, space: 1),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: ink,
          foregroundColor: onInk,
          disabledBackgroundColor: p.fill,
          disabledForegroundColor: p.textMuted,
          textStyle: label,
          shape: pill,
          padding: buttonPadding,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          backgroundColor: p.bgCard,
          foregroundColor: ink,
          side: BorderSide.none,
          textStyle: label,
          shape: pill,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: p.accent,
          textStyle: label,
          shape: pill,
        ),
      ),
      switchTheme: SwitchThemeData(
        trackColor: whenSelected(p.accent, p.fill),
        thumbColor: whenSelected(
          AppColors.on(p.accent),
          brightness == Brightness.dark ? p.textSecondary : Colors.white,
        ),
        trackOutlineColor: whenSelected(Colors.transparent, p.border),
      ),
      checkboxTheme: CheckboxThemeData(
        shape: const CircleBorder(),
        side: BorderSide(color: p.textMuted, width: 1.6),
        fillColor: whenSelected(ink, Colors.transparent),
        checkColor: WidgetStatePropertyAll(onInk),
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 6,
        activeTrackColor: p.accent,
        inactiveTrackColor: p.fill,
        disabledActiveTrackColor: p.border,
        disabledInactiveTrackColor: p.fill,
        thumbColor: p.accent,
        disabledThumbColor: p.border,
        overlayColor: p.accent.withValues(alpha: 0.12),
        thumbShape: const RoundSliderThumbShape(
          enabledThumbRadius: 8,
          elevation: 0,
          pressedElevation: 0,
        ),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: p.accent,
        linearTrackColor: p.fill,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.fill,
        labelStyle: TextStyle(color: p.textSecondary),
        hintStyle: TextStyle(
          color: p.textMuted,
          fontWeight: FontWeight.w400,
        ),
        prefixIconColor: p.textMuted,
        suffixIconColor: p.textMuted,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 12,
        ),
        border: field(),
        enabledBorder: field(),
        disabledBorder: field(),
        focusedBorder: field(BorderSide(color: p.accent, width: 1.6)),
        errorBorder: field(BorderSide(color: p.coral)),
        focusedErrorBorder: field(BorderSide(color: p.coral, width: 1.6)),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.bgCard,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        titleTextStyle: text(
          20,
          FontWeight.w600,
          spacing: -0.4,
          height: 1.25,
        ),
        contentTextStyle: text(
          15,
          FontWeight.w400,
        ).copyWith(color: p.textSecondary),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: p.bgCard,
        elevation: 0,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(32)),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.bgCard,
        elevation: 10,
        shadowColor: Colors.black.withValues(alpha: 0.3),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        textStyle: text(15, FontWeight.w500),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => text(15, FontWeight.w500).copyWith(
            color: states.contains(WidgetState.disabled) ? p.textMuted : ink,
          ),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: ink,
        contentTextStyle: text(
          14,
          FontWeight.w500,
        ).copyWith(color: onInk),
        actionTextColor: brightness == Brightness.dark
            ? AppColors._light.accent
            : AppColors._dark.accent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        behavior: SnackBarBehavior.floating,
        elevation: 0,
      ),
      badgeTheme: BadgeThemeData(
        backgroundColor: p.accent,
        textColor: AppColors.on(p.accent),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: ink,
          borderRadius: BorderRadius.circular(10),
        ),
        textStyle: text(12, FontWeight.w500).copyWith(color: onInk),
      ),
      dropdownMenuTheme: DropdownMenuThemeData(
        menuStyle: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(p.bgCard),
        ),
      ),
    );
  }
}
