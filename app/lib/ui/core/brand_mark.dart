import 'package:flutter/material.dart';

import 'motion.dart';
import 'tokens.dart';

/// SenzuTerm's mark: a stylized Japanese Senzu bean ring crowned with a matcha
/// leaf and enclosing a `>_` terminal prompt, drawn on Android's 108-unit
/// adaptive-icon canvas. Everything stays inside the 66-unit safe circle so no
/// launcher mask (circle, squircle, teardrop) clips it.
abstract final class BrandGeometry {
  static const canvas = 108.0;

  /// The part of [canvas] a launcher shows (centred).
  static const visible = 72.0;

  static const stroke = 5.6;

  /// The organic Senzu bean ring sweeping up into the sprout stem.
  static Path get pod => Path()
    ..moveTo(64.5, 51.5)
    ..cubicTo(71.5, 59.5, 67.5, 76.5, 51.0, 77.5)
    ..cubicTo(36.0, 78.2, 30.0, 62.5, 38.5, 50.0)
    ..cubicTo(43.5, 42.5, 54.0, 41.5, 60.5, 34.0);

  /// The rising Senzu leaf wrapping over the crown.
  static Path get sprout => Path()
    ..moveTo(46.0, 41.5)
    ..quadraticBezierTo(47.5, 29.0, 68.0, 26.0)
    ..quadraticBezierTo(68.5, 43.0, 52.5, 44.5);

  /// Matcha tip accent at the apex of the leaf.
  static Path get leafTip => Path()
    ..moveTo(61.0, 27.6)
    ..quadraticBezierTo(65.0, 26.6, 68.0, 26.0)
    ..quadraticBezierTo(67.6, 31.2, 65.2, 35.4)
    ..quadraticBezierTo(63.4, 31.4, 61.0, 27.6)
    ..close();

  /// The `>_` prompt inside the Senzu pod.
  static Path get prompt => Path()
    ..moveTo(43.5, 56.5)
    ..lineTo(50.0, 61.5)
    ..lineTo(43.5, 66.5)
    ..moveTo(52.5, 67.5)
    ..lineTo(60.0, 67.5);

  /// The background of every coloured form: the ink page.
  static Color get tile => Ds.ink.bg;
  static Color get ink => Ds.ink.text;

  /// The matcha green highlight of the ink theme.
  static Color get needsYou => Ds.ink.done;

  /// Paints the mark on the [canvas]-unit grid (scale the canvas first).
  /// [podDrawn], [sproutDrawn] and [promptDrawn] run 0..1 for the draw-in; 1 is
  /// the finished mark. [mono] paints every part in one colour (themed
  /// launcher icon, notification icon).
  static void paint(
    Canvas canvas, {
    Color? mono,
    double podDrawn = 1,
    double sproutDrawn = 1,
    double promptDrawn = 1,
  }) {
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = mono ?? ink;
    _stroke(canvas, pod, podDrawn, line);
    _stroke(canvas, sprout, sproutDrawn, line);
    if (sproutDrawn > 0.75) {
      final tipAlpha = ((sproutDrawn - 0.75) / 0.25).clamp(0.0, 1.0);
      final color = mono ?? needsYou;
      canvas.drawPath(leafTip, Paint()..color = Ds.fade(color, tipAlpha));
    }
    if (promptDrawn > 0) {
      final promptPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.6
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = mono ?? ink;
      _stroke(canvas, prompt, promptDrawn, promptPaint);
    }
  }

  /// The first [fraction] of [path]'s length.
  static void _stroke(Canvas canvas, Path path, double fraction, Paint paint) {
    if (fraction <= 0) return;
    if (fraction >= 1) {
      canvas.drawPath(path, paint);
      return;
    }
    for (final metric in path.computeMetrics()) {
      canvas.drawPath(metric.extractPath(0, metric.length * fraction), paint);
    }
  }
}

/// The app icon as a widget: the mark on its ink tile. On first build it draws
/// itself once: the Senzu pod traces in, the sprout rises, and the matcha orb
/// lands. Reduced motion, or [animate] false, shows the finished mark. No loop:
/// the ticker stops at the end. Decorative: the words beside it carry the
/// meaning.
class BrandMark extends StatefulWidget {
  const BrandMark({super.key, this.size = 64, this.animate = true});

  final double size;
  final bool animate;

  @override
  State<BrandMark> createState() => _BrandMarkState();
}

class _BrandMarkState extends State<BrandMark> with SingleTickerProviderStateMixin {
  // Linear; each part applies its own curve (see the painter).
  late final AnimationController _controller = AnimationController(vsync: this, duration: Motion.brand);
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (!widget.animate || Motion.reduced(context)) {
      _controller.value = 1;
    } else {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: RepaintBoundary(
      child: CustomPaint(size: Size.square(widget.size), painter: _BrandMarkPainter(_controller)),
    ),
  );
}

class _BrandMarkPainter extends CustomPainter {
  _BrandMarkPainter(this.progress) : super(repaint: progress);

  final Animation<double> progress;

  // The parts overlap so the mark reads as one gesture, not three steps.
  static const _pod = (0.0, 0.55);
  static const _sprout = (0.3, 0.78);
  static const _prompt = (0.58, 1.0);

  static double _part(double t, (double, double) span) {
    final f = ((t - span.$1) / (span.$2 - span.$1)).clamp(0.0, 1.0);
    return f >= 1 ? 1 : Motion.easeOut.transform(f);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = progress.value;
    // The tile has the empty-state tile's shape, scaled (Radii.md on 52).
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(Radii.md * size.width / 52)),
      Paint()..color = BrandGeometry.tile,
    );
    const crop = (BrandGeometry.canvas - BrandGeometry.visible) / 2;
    canvas.scale(size.width / BrandGeometry.visible);
    canvas.translate(-crop, -crop);
    BrandGeometry.paint(
      canvas,
      podDrawn: _part(t, _pod),
      sproutDrawn: _part(t, _sprout),
      promptDrawn: _part(t, _prompt),
    );
  }

  @override
  bool shouldRepaint(_BrandMarkPainter old) => old.progress != progress;
}
