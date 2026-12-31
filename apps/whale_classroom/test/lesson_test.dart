import 'package:flutter_test/flutter_test.dart';
import 'package:whale_classroom/lesson.dart';

// lesson_test.dart checks the dimensions, answers and prompts shared by the native board.
// Repeated generation covers each supported shape without a device or model service.

// Test built-in questions keep their rendered dimensions and answer formula aligned.
// This protects the deterministic board grader while random examples are created.
void main() {
  test('every supported topic returns a valid answer and lesson context', () {
    for (var kind = 0; kind < lessonTopics.length; kind++) {
      for (var attempt = 0; attempt < 30; attempt++) {
        final problem = LessonProblem.next(kind);
        expect(problem.kind, kind);
        expect(problem.answer, greaterThan(0));
        expect(problem.question, isNotEmpty);
        expect(problem.hint, isNotEmpty);
        expect(
          problem.explanation,
          contains(problem.answer.toInt().toString()),
        );
        expect(problem.toJson(), containsPair('kind', kind));
      }
    }
  });

  // Test the first exercise answer and the classic slanted-side misconception example.
  // The lesson painter and account record receive the same JSON dimensions.
  test('initial parallelogram grading uses its perpendicular height', () {
    const problem = LessonProblem(kind: 0, base: 8, height: 4);
    expect(problem.answer, 32);
    expect(problem.toJson(), {'kind': 0, 'b': 8, 'h': 4});
    expect(problem.details, contains('高 4 cm'));
    expect(problem.answer, isNot(40));
  });
}
