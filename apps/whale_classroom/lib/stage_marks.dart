import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'show_scene.dart';

// stage_marks.dart holds the marks a child draws over a generated scene and
// maps them between the stage box and the scene's own coordinates. Strokes are
// stored in scene units, so the same numbers describe the visible overlay, the
// SVG fragment sent to the director and the picture rendered for a model that
// can read images. A scene whose drawing area cannot be read gets no marks.

// StageFit maps a scene's drawing area onto a box the way the stage's SVG
// does: the whole area is scaled to fit and centered inside the box.
class StageFit {
  // StageFit stores the uniform scale and the box position of the scene origin.
  const StageFit._(this.scale, this.origin);

  // StageFit.of computes the fit of one drawing area inside one box.
  factory StageFit.of(SvgViewBox viewBox, Size size) {
    final scale = math.min(
      size.width / viewBox.width,
      size.height / viewBox.height,
    );
    return StageFit._(
      scale,
      Offset(
        (size.width - viewBox.width * scale) / 2 - viewBox.x * scale,
        (size.height - viewBox.height * scale) / 2 - viewBox.y * scale,
      ),
    );
  }

  final double scale; // Box pixels per scene unit.
  final Offset origin; // Box position of the scene's top-left corner.

  // toScene converts a position inside the box to scene units.
  Offset toScene(Offset local) => (local - origin) / scale;

  // toLocal converts a scene position to a position inside the box.
  Offset toLocal(Offset point) => origin + point * scale;
}

// StageMarks is an immutable list of finished strokes in scene units.
@immutable
class StageMarks {
  // StageMarks keeps every stroke as an unmodifiable list of points.
  const StageMarks({this.strokes = const []});

  static const empty = StageMarks(); // Shared value for an unmarked scene.

  // A stroke keeps at most this many points, which bounds one request's size.
  static const _maxPoints = 300;

  // Beyond this many strokes the oldest one is dropped for the newest.
  static const _maxStrokes = 40;

  // Points closer than this many scene units to the kept point add no shape.
  static const _minStep = 2.0;

  final List<List<Offset>> strokes; // Oldest stroke first.

  bool get isEmpty => strokes.isEmpty;
  bool get isNotEmpty => strokes.isNotEmpty;
  int get length => strokes.length;

  // add returns the marks with one new stroke appended. Dense points are
  // thinned so a long scribble stays small, and the oldest stroke gives way
  // once the limit is reached.
  StageMarks add(List<Offset> stroke) {
    final kept = <Offset>[];
    for (final point in stroke) {
      if (kept.isEmpty ||
          (point - kept.last).distance >= _minStep ||
          identical(point, stroke.last)) {
        kept.add(point);
      }
      if (kept.length == _maxPoints) break;
    }
    if (kept.isEmpty) return this;
    final next = [...strokes, List<Offset>.unmodifiable(kept)];
    return StageMarks(
      strokes: List<List<Offset>>.unmodifiable(
        next.length > _maxStrokes
            ? next.sublist(next.length - _maxStrokes)
            : next,
      ),
    );
  }

  // undo returns the marks without the most recent stroke.
  StageMarks undo() => strokes.isEmpty
      ? this
      : StageMarks(strokes: strokes.sublist(0, strokes.length - 1));

  // toSvgFragment renders the strokes as one SVG group in scene units. The
  // director reads it as a pointer layer and the snapshot draws it over the
  // scene, so both see exactly what the child drew.
  String toSvgFragment() {
    final buffer = StringBuffer(
      '<g id="child-marks" fill="none" stroke="#ff3b30" stroke-width="5" '
      'stroke-linecap="round" stroke-linejoin="round">',
    );
    for (final stroke in strokes) {
      buffer.write('<path d="');
      for (var i = 0; i < stroke.length; i++) {
        final point = stroke[i];
        buffer.write(
          '${i == 0 ? 'M' : 'L'}${_number(point.dx)} ${_number(point.dy)} ',
        );
      }
      buffer.write('"/>');
    }
    buffer.write('</g>');
    return buffer.toString();
  }

  // _number writes one coordinate with at most one decimal place.
  static String _number(double value) {
    final rounded = (value * 10).round() / 10;
    return rounded == rounded.roundToDouble()
        ? rounded.toInt().toString()
        : rounded.toStringAsFixed(1);
  }
}

// paintStageMarks draws strokes onto a canvas through one fit. Both the
// visible overlay and any other renderer use it so the marks keep one shape.
void paintStageMarks(
  Canvas canvas,
  StageFit fit,
  Iterable<List<Offset>> strokes,
) {
  final paint = Paint()
    ..color = const Color(0xE6FF3B30)
    ..style = PaintingStyle.stroke
    ..strokeWidth = math.max(2.5, 5 * fit.scale)
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  for (final stroke in strokes) {
    if (stroke.isEmpty) continue;
    if (stroke.length == 1) {
      // A stroke with one point is a tap, which round caps alone would not show.
      canvas.drawCircle(
        fit.toLocal(stroke.first),
        paint.strokeWidth / 2,
        Paint()..color = paint.color,
      );
      continue;
    }
    canvas.drawPath(
      Path()..addPolygon(stroke.map(fit.toLocal).toList(), false),
      paint,
    );
  }
}

// StageMarksLayer draws the marks above a scene and, while enabled, turns
// drags into new strokes. The layer keeps the stroke in progress so the
// classroom state changes only when a stroke is finished.
class StageMarksLayer extends StatefulWidget {
  // StageMarksLayer needs the scene's drawing area and the current marks.
  const StageMarksLayer({
    super.key,
    required this.viewBox,
    required this.marks,
    required this.enabled,
    required this.onChanged,
  });

  final SvgViewBox viewBox; // Drawing area of the scene underneath.
  final StageMarks marks; // Finished strokes to display.
  final bool enabled; // Whether drags add strokes instead of passing through.
  final ValueChanged<StageMarks>
  onChanged; // Receives the marks after a stroke.

  @override
  State<StageMarksLayer> createState() => _StageMarksLayerState();
}

// _StageMarksLayerState owns the stroke currently being dragged.
class _StageMarksLayerState extends State<StageMarksLayer> {
  final List<Offset> _active = <Offset>[];

  // _toScene converts a gesture position to scene units, or null while the
  // layer has no laid-out box.
  Offset? _toScene(Offset local) {
    final size = context.size;
    if (size == null || size.isEmpty) return null;
    return StageFit.of(widget.viewBox, size).toScene(local);
  }

  // _start begins a stroke at the point the child touched.
  void _start(DragStartDetails details) {
    final point = _toScene(details.localPosition);
    if (point == null) return;
    setState(() {
      _active
        ..clear()
        ..add(point);
    });
  }

  // _update extends the stroke with the point under the child's finger.
  void _update(DragUpdateDetails details) {
    final point = _toScene(details.localPosition);
    if (point == null) return;
    setState(() => _active.add(point));
  }

  // _end hands the finished stroke to the classroom and clears the draft.
  void _end(DragEndDetails details) {
    final stroke = List<Offset>.of(_active);
    setState(_active.clear);
    if (stroke.isNotEmpty) widget.onChanged(widget.marks.add(stroke));
  }

  // build paints the marks and, only while enabled, captures drags.
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final painter = _StageMarksPainter(
        viewBox: widget.viewBox,
        strokes: [...widget.marks.strokes, if (_active.isNotEmpty) _active],
      );
      final painted = CustomPaint(painter: painter, size: constraints.biggest);
      if (!widget.enabled) return IgnorePointer(child: painted);
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: _start,
        onPanUpdate: _update,
        onPanEnd: _end,
        child: painted,
      );
    },
  );
}

// _StageMarksPainter draws finished strokes and the one in progress.
class _StageMarksPainter extends CustomPainter {
  // _StageMarksPainter receives every stroke to draw in scene units.
  const _StageMarksPainter({required this.viewBox, required this.strokes});

  final SvgViewBox viewBox; // Drawing area of the scene underneath.
  final List<List<Offset>> strokes; // Strokes in scene units, oldest first.

  // paint maps the scene onto the layer's box and draws every stroke.
  @override
  void paint(Canvas canvas, Size size) =>
      paintStageMarks(canvas, StageFit.of(viewBox, size), strokes);

  // shouldRepaint repaints whenever the area or any stroke changes.
  @override
  bool shouldRepaint(covariant _StageMarksPainter oldDelegate) =>
      oldDelegate.viewBox != viewBox || oldDelegate.strokes != strokes;
}
