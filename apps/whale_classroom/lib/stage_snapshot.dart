import 'dart:async';

import 'package:flutter/services.dart';

import 'show_scene.dart';
import 'stage_marks.dart';

// stage_snapshot.dart renders a generated scene with the child's marks into
// one PNG for a model that can read images. The marks are drawn as part of
// the scene's own SVG, so the picture shows the same strokes in the same
// places as the overlay the child sees. Android renders the document in a
// separate off-screen WebView, because the stage's WebView cannot be captured
// through the plugin. A platform that cannot render it yields null, and the
// request then carries the marks as coordinates only.

// StageSnapshot asks Android for a picture of one marked scene.
abstract final class StageSnapshot {
  static const _channel = MethodChannel('classroom/stage/snapshot');

  // These bounds keep the rendered bitmap small and the request body modest.
  static const _width = 800;
  static const _maxSide = 4096;

  // capture returns a PNG of the scene with the marks drawn on it, or null
  // when there are no marks, the platform cannot render the document, or the
  // render does not finish in time. A null result never fails the request
  // that wanted the picture.
  static Future<Uint8List?> capture(ShowScene scene, StageMarks marks) async {
    if (marks.isEmpty) return null;
    final box = parseViewBox(scene.svg) ?? SvgViewBox.stage;
    final height = (_width * box.height / box.width).round().clamp(1, _maxSide);
    try {
      return await _channel
          .invokeMethod<Uint8List>('render', {
            'html': buildSvgDocument(scene, overlay: marks.toSvgFragment()),
            'width': _width,
            'height': height,
          })
          .timeout(const Duration(seconds: 5));
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      return null;
    }
  }
}
