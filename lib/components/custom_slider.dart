import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';

/// patched slider.dart with RtL support
class _SliderDefaultsM3 extends SliderThemeData {
  _SliderDefaultsM3(this.context)
      : super(trackHeight: 4.0);

  final BuildContext context;
  late final ColorScheme _colors = Theme.of(context).colorScheme;

  @override
  Color? get activeTrackColor => _colors.primary;

  @override
  Color? get inactiveTrackColor => _colors.surfaceContainerHighest;

  @override
  Color? get secondaryActiveTrackColor => _colors.primary.toOpacity(0.54);

  @override
  Color? get disabledActiveTrackColor => _colors.onSurface.toOpacity(0.38);

  @override
  Color? get disabledInactiveTrackColor => _colors.onSurface.toOpacity(0.12);

  @override
  Color? get disabledSecondaryActiveTrackColor => _colors.onSurface.toOpacity(0.12);

  @override
  Color? get activeTickMarkColor => _colors.onPrimary.toOpacity(0.38);

  @override
  Color? get inactiveTickMarkColor => _colors.onSurfaceVariant.toOpacity(0.38);

  @override
  Color? get disabledActiveTickMarkColor => _colors.onSurface.toOpacity(0.38);

  @override
  Color? get disabledInactiveTickMarkColor => _colors.onSurface.toOpacity(0.38);

  @override
  Color? get thumbColor => _colors.primary;

  @override
  Color? get disabledThumbColor => Color.alphaBlend(_colors.onSurface.toOpacity(0.38), _colors.surface);

  @override
  Color? get overlayColor => WidgetStateColor.resolveWith((Set<WidgetState> states) {
    if (states.contains(WidgetState.dragged)) {
      return _colors.primary.toOpacity(0.1);
    }
    if (states.contains(WidgetState.hovered)) {
      return _colors.primary.toOpacity(0.08);
    }
    if (states.contains(WidgetState.focused)) {
      return _colors.primary.toOpacity(0.1);
    }

    return Colors.transparent;
  });

  @override
  TextStyle? get valueIndicatorTextStyle => Theme.of(context).textTheme.labelMedium!.copyWith(
    color: _colors.onPrimary,
  );

  @override
  SliderComponentShape? get valueIndicatorShape => const DropSliderValueIndicatorShape();
}

class CustomSlider extends StatefulWidget {
  const CustomSlider({
    required this.min,
    required this.max,
    required this.value,
    required this.divisions,
    required this.onChanged,
    this.onChangeEnd,
    required this.focusNode,
    this.reversed = false,
    super.key,
  });

  final double min;

  final double max;

  final double value;

  final int divisions;

  final void Function(double) onChanged;

  final void Function(double)? onChangeEnd;

  final FocusNode? focusNode;

  final bool reversed;

  @override
  State<CustomSlider> createState() => _CustomSliderState();
}

class _CustomSliderState extends State<CustomSlider> {
  late double value;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    value = widget.value;
  }

  @override
  void didUpdateWidget(CustomSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dragging && widget.value != oldWidget.value) {
      value = widget.value;
    }
  }

  double _calcValue(double localDx, double maxWidth) {
    if (maxWidth <= 0 || widget.divisions <= 0) return widget.min;
    var dx = localDx.clamp(0.0, maxWidth);
    if (widget.reversed) {
      dx = maxWidth - dx;
    }
    final gap = maxWidth / widget.divisions;
    final gapValue = (widget.max - widget.min) / widget.divisions;
    final raw = (dx / gap).round() * gapValue + widget.min;
    return raw.clamp(widget.min, widget.max);
  }

  @override
  Widget build(BuildContext context) {
    final theme = _SliderDefaultsM3(context);
    final span = widget.max - widget.min;
    final frac = span > 0 ? ((value - widget.min) / span).clamp(0.0, 1.0) : 0.0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: span > 0
          ? LayoutBuilder(
              builder: (context, constraints) => MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (details) {
                    final next = _calcValue(
                      details.localPosition.dx,
                      constraints.maxWidth,
                    );
                    setState(() => value = next);
                    widget.onChanged(next);
                    widget.onChangeEnd?.call(next);
                  },
                  onHorizontalDragStart: (details) {
                    _dragging = true;
                    final next = _calcValue(
                      details.localPosition.dx,
                      constraints.maxWidth,
                    );
                    setState(() => value = next);
                    widget.onChanged(next);
                  },
                  onHorizontalDragUpdate: (details) {
                    final next = _calcValue(
                      details.localPosition.dx,
                      constraints.maxWidth,
                    );
                    if (next != value) {
                      setState(() => value = next);
                      widget.onChanged(next);
                    }
                  },
                  onHorizontalDragEnd: (_) {
                    _dragging = false;
                    widget.onChangeEnd?.call(value);
                  },
                  onHorizontalDragCancel: () {
                    _dragging = false;
                    widget.onChangeEnd?.call(value);
                  },
                  child: SizedBox(
                    height: 28,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: Center(
                            child: Container(
                              width: double.infinity,
                              height: 4.5,
                              decoration: BoxDecoration(
                                color: theme.inactiveTrackColor,
                                borderRadius: const BorderRadius.all(
                                  Radius.circular(10),
                                ),
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          top: 0,
                          bottom: 0,
                          left: widget.reversed ? null : 0,
                          right: widget.reversed ? 0 : null,
                          child: Center(
                            child: Container(
                              width: constraints.maxWidth * frac,
                              height: 5.5,
                              decoration: BoxDecoration(
                                color: theme.activeTrackColor,
                                borderRadius: const BorderRadius.all(
                                  Radius.circular(10),
                                ),
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          top: 0,
                          bottom: 0,
                          left: widget.reversed
                              ? null
                              : (constraints.maxWidth * frac - 8)
                                  .clamp(-2.0, constraints.maxWidth - 14),
                          right: !widget.reversed
                              ? null
                              : (constraints.maxWidth * frac - 8)
                                  .clamp(-2.0, constraints.maxWidth - 14),
                          child: Center(
                            child: AnimatedScale(
                              scale: _dragging ? 1.18 : 1.0,
                              duration: const Duration(milliseconds: 120),
                              curve: Curves.easeOutCubic,
                              child: Container(
                                width: 16,
                                height: 16,
                                decoration: BoxDecoration(
                                  color: theme.activeTrackColor,
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(
                                      color: (theme.activeTrackColor ??
                                              Colors.blue)
                                          .withValues(alpha: 0.35),
                                      blurRadius: 6,
                                      spreadRadius: 1,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          : null,
    );
  }
}