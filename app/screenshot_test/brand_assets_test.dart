// Renders every icon file from the one brand geometry
// (lib/ui/core/brand_mark.dart), so the launcher, the themed icon, the
// notification icon and the first-run mark can never drift apart:
//
//   assets/icon/icon.png             the full square (legacy Android, iOS, web)
//   assets/icon/icon_foreground.png  adaptive foreground, on the 108 canvas
//   assets/icon/icon_monochrome.png  Android 13 themed-icon layer
//   android/.../drawable/ic_stat_senzu.xml  the status-bar icon (vector)
//
// Run from app/, then let flutter_launcher_icons cut the platform sizes:
//
//   flutter test screenshot_test/brand_assets_test.dart
//   dart run flutter_launcher_icons
//
// Not part of `flutter test`: the folder is `screenshot_test`, not `test`.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/ui/core/kit.dart';

const _px = 1024;
const _white = Color(0xFFFFFFFF);

Future<void> _png(String path, void Function(Canvas c) draw) async {
  final recorder = ui.PictureRecorder();
  draw(Canvas(recorder));
  final image = await recorder.endRecording().toImage(_px, _px);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  File(path).writeAsBytesSync(data!.buffer.asUint8List());
}

String _n(double v) => v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

typedef _G = BrandGeometry;

/// The status-bar icon: one white silhouette (Android keeps only alpha) on a
/// square viewport around the mark, so it fills the 24 dp icon.
String _notificationXml() {
  const side = 52.0;
  const o = _G.canvas / 2 - side / 2;
  String x(double v) => _n(v - o);
  final pod =
      'M${x(64.5)},${x(51.5)} C${x(71.5)},${x(59.5)} ${x(67.5)},${x(76.5)} ${x(51.0)},${x(77.5)} '
      'C${x(36.0)},${x(78.2)} ${x(30.0)},${x(62.5)} ${x(38.5)},${x(50.0)} '
      'C${x(43.5)},${x(42.5)} ${x(54.0)},${x(41.5)} ${x(60.5)},${x(34.0)}';
  final sprout =
      'M${x(46.0)},${x(41.5)} Q${x(47.5)},${x(29.0)} ${x(68.0)},${x(26.0)} '
      'Q${x(68.5)},${x(43.0)} ${x(52.5)},${x(44.5)}';
  final prompt =
      'M${x(43.5)},${x(56.5)} L${x(50.0)},${x(61.5)} L${x(43.5)},${x(66.5)} '
      'M${x(52.5)},${x(67.5)} L${x(60.0)},${x(67.5)}';
  return '''
<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp"
    android:height="24dp"
    android:viewportWidth="${_n(side)}"
    android:viewportHeight="${_n(side)}">
    <path
        android:strokeColor="#FFFFFFFF"
        android:strokeWidth="${_n(_G.stroke)}"
        android:strokeLineCap="round"
        android:strokeLineJoin="round"
        android:pathData="$pod $sprout" />
    <path
        android:strokeColor="#FFFFFFFF"
        android:strokeWidth="4.6"
        android:strokeLineCap="round"
        android:strokeLineJoin="round"
        android:pathData="$prompt" />
</vector>
''';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('brand assets', () async {
    const k = _px / BrandGeometry.canvas;
    const crop = (BrandGeometry.canvas - BrandGeometry.visible) / 2;

    // Full square: the tile and the mark as a launcher shows it (the central
    // 72 units fill the square).
    await _png('assets/icon/icon.png', (c) {
      c.drawRect(const Rect.fromLTWH(0, 0, _px * 1.0, _px * 1.0), Paint()..color = BrandGeometry.tile);
      c.scale(_px / BrandGeometry.visible);
      c.translate(-crop, -crop);
      BrandGeometry.paint(c);
    });
    // Adaptive layers: the whole 108 canvas, transparent, no inset (the
    // geometry already sits inside the safe circle).
    await _png('assets/icon/icon_foreground.png', (c) {
      c.scale(k);
      BrandGeometry.paint(c);
    });
    await _png('assets/icon/icon_monochrome.png', (c) {
      c.scale(k);
      BrandGeometry.paint(c, mono: _white);
    });
    File('android/app/src/main/res/drawable/ic_stat_senzu.xml').writeAsStringSync(_notificationXml());
  });
}
