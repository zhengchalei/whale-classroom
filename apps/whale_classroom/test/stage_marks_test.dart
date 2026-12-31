import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whale_classroom/show_scene.dart';
import 'package:whale_classroom/stage_marks.dart';

// stage_marks_test.dart checks the mapping between the stage box and a scene's
// drawing area, the strokes kept for one request, and the overlay that turns a
// drag into a single stroke in scene units.

// main verifies the fit, the stroke list and the overlay gesture.
void main() {
  // The fit scales the whole drawing area to fit and centers it, which is what
  // the stage's own SVG rendering does.
  test('the fit centers the drawing area inside the stage box', () {
    const box = SvgViewBox(0, 0, 800, 450);
    final wide = StageFit.of(box, const Size(1000, 450));
    expect(wide.scale, 1);
    expect(wide.toLocal(const Offset(0, 0)), const Offset(100, 0));
    expect(wide.toScene(const Offset(400, 225)), const Offset(300, 225));
    final tall = StageFit.of(box, const Size(800, 800));
    expect(tall.toLocal(const Offset(0, 0)), const Offset(0, 175));
    expect(tall.toScene(const Offset(400, 400)), const Offset(400, 225));
  });

  // Dense points are thinned, the oldest stroke gives way to the newest, and
  // the fragment describes the strokes in scene units.
  test('strokes are thinned, bounded and rendered in scene units', () {
    var marks = StageMarks.empty;
    expect(marks.isEmpty, isTrue);
    marks = marks.add(const [
      Offset(10, 10),
      Offset(10.5, 10.5),
      Offset(40, 40),
    ]);
    expect(marks.strokes.single, [const Offset(10, 10), const Offset(40, 40)]);
    expect(
      marks.toSvgFragment(),
      '<g id="child-marks" fill="none" stroke="#ff3b30" stroke-width="5" '
      'stroke-linecap="round" stroke-linejoin="round">'
      '<path d="M10 10 L40 40 "/></g>',
    );
    for (var i = 0; i < 45; i++) {
      marks = marks.add([Offset(i.toDouble(), 0)]);
    }
    expect(marks.length, 40);
    expect(marks.undo().length, 39);
    expect(StageMarks.empty.add(const []), same(StageMarks.empty));
  });

  // One drag on the overlay becomes one stroke whose points are the scene
  // positions under the finger.
  testWidgets('a drag becomes one stroke in scene units', (tester) async {
    StageMarks? changed;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 800,
              height: 450,
              child: StageMarksLayer(
                viewBox: const SvgViewBox(0, 0, 800, 450),
                marks: StageMarks.empty,
                enabled: true,
                onChanged: (marks) => changed = marks,
              ),
            ),
          ),
        ),
      ),
    );
    final origin = tester.getRect(find.byType(StageMarksLayer)).topLeft;
    await tester.dragFrom(
      origin + const Offset(100, 50),
      const Offset(200, 100),
    );
    await tester.pump();
    expect(changed!.length, 1);
    expect(changed!.strokes.single.first, const Offset(100, 50));
    expect(changed!.strokes.single.last, const Offset(300, 150));
  });
}
