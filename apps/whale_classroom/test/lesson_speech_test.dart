import 'package:flutter_test/flutter_test.dart';
import 'package:whale_classroom/lesson.dart';
import 'package:whale_classroom/lesson_speech.dart';

// lesson_speech_test.dart exercises ordinary child requests using the transcript
// boundary exposed by the provider. These tests check that changing a task,
// asking for help and answering a task have distinct effects across topics.

// main checks interpretation, generation and grading without a live microphone.
// Every example starts with a known exercise and a final learner transcript.
void main() {
  const start = LessonProblem(kind: 0, base: 8, height: 4);
  // hear supplies the same exercise and level for independent speech samples.
  LessonOrder? hear(String words, [LessonProblem p = start]) =>
      LessonOrder.parse(
        words,
        LessonContext(SchoolSubject.math, 5, problem: p),
        Difficulty.normal,
      );

  // Ask the classroom for every supported topic using ordinary spoken labels.
  // Each request selects the intended type, while difficulty changes preserve it.
  test('spoken topic names and difficulty select validated new questions', () {
    for (final (i, name) in lessonTopics.indexed) {
      final request = hear('老师，给我出一道简单一点的$name题。') as ExerciseOrder;
      expect(request.problem.kind, i, reason: name);
      expect(request.level, Difficulty.easy);
      expect(request.problem.valid, isTrue);
      final hard = hear('这也太简单了，来一道难一点的吧', request.problem) as ExerciseOrder;
      expect(hard.problem.kind, i);
      expect(hard.level, Difficulty.hard);
      expect(
        i == 10 ? hard.problem.answer : hard.problem.base,
        greaterThan(i == 10 ? request.problem.answer : request.problem.base),
      );
    }
    expect((hear('换个题型') as ExerciseOrder).problem.kind, isNot(0));
    expect(
      (hear('再来一道') as ExerciseOrder).problem.toJson(),
      isNot(start.toJson()),
    );
    expect((hear('把三角形换成长方形') as ExerciseOrder).problem.kind, 2);
    expect((hear('给我出一题乘法') as ExerciseOrder).problem.kind, 9);
    expect((hear('换一下题目') as ExerciseOrder).problem.kind, 0);
    expect((hear('换成三角形并标出高') as ExerciseOrder).focus, BoardCue.height);
    expect((hear('我想学英语') as SubjectOrder).subject, SchoolSubject.english);
    expect((hear('来一道乘法口算题') as ExerciseOrder).problem.kind, 9);
    expect((hear('换成中等难度') as ExerciseOrder).level, Difficulty.normal);
    expect((hear('来一道英语题') as SubjectOrder).subject, SchoolSubject.english);
  });

  // The cat-and-mouse story uses the same transcript boundary as geometry:
  // both groups and the pouncing action are read into one validated scene.
  // Invalid counts explain the two-row limit instead of replacing the board.
  test(
    'spoken animal stories build a catching scene and grade the remainder',
    () {
      final five = hear('五只小猫，还有十只老鼠，每只猫吃了一只老鼠') as ExerciseOrder;
      expect(five.problem.toJson(), {'kind': 12, 'b': 5, 'h': 10});
      expect(five.problem.answer, 5);
      expect(five.focus, BoardCue.pounce);
      expect(five.problem.question, contains('还剩几只老鼠'));
      expect(five.problem.explanation, contains('10 − 5 = 5'));
      final reverse = hear('十只老鼠和五只小猫，每只猫抓一只老鼠') as ExerciseOrder;
      expect(reverse.problem.toJson(), {'kind': 12, 'b': 5, 'h': 10});
      final digits = hear('生成5只猫和10只老鼠，每只猫抓1只老鼠') as ExerciseOrder;
      expect(digits.problem.toJson(), {'kind': 12, 'b': 5, 'h': 10});
      expect((hear('换成小猫抓老鼠', five.problem) as ExerciseOrder).problem.kind, 12);
      expect(
        (hear('为什么五只小猫抓十只老鼠？', five.problem)),
        isNot(isA<ExerciseOrder>()),
      );
      for (final words in ['生成八只小猫和十只老鼠', '生成五只小猫和十一只老鼠', '生成十只小猫和十只老鼠']) {
        expect(hear(words), isA<ClarifyOrder>(), reason: words);
      }
      const story = LessonProblem(kind: 12, base: 5, height: 10);
      for (final words in ['五', '还剩5只', '我的答案是五只', '答案是五只']) {
        expect((hear(words, story) as AnswerOrder).value, 5, reason: words);
      }
      expect((hear('小猫有5只吗', story)), isNot(isA<AnswerOrder>()));
      expect((hear('再抓一次', story) as DrawOrder).cue, BoardCue.pounce);
      expect((hear('慢一点再来一遍', story) as DrawOrder).slow, isTrue);
      expect((hear('哪只是小猫', story) as DrawOrder).cue, BoardCue.first);
      expect((hear('给我看老鼠', story) as DrawOrder).cue, BoardCue.second);
    },
  );

  // Ask for specific numbers instead of sampling an existing template. Only
  // valid measurements, exact division and integral triangle areas can replace it.
  test(
    'spoken measurements preserve untouched values and reject impossible edits',
    () {
      expect((hear('帮我把底边改成十二厘米') as ExerciseOrder).problem.toJson(), {
        'kind': 0,
        'b': 12,
        'h': 4,
      });
      final triangle = hear('来一道底是十厘米，高是六厘米的三角形，再演示一下') as ExerciseOrder;
      expect(triangle.focus, BoardCue.demo);
      expect(triangle.problem.toJson(), {'kind': 1, 'b': 10, 'h': 6});
      expect(triangle.problem.answer, 30);
      expect((hear('换成二十四除以六') as ExerciseOrder).problem.answer, 4);
      expect((hear('算一下8加13') as ExerciseOrder).problem.answer, 21);
      expect((hear('把图改成八分之三') as ExerciseOrder).problem.toJson(), {
        'kind': 3,
        'b': 8,
        'h': 3,
      });
      expect((hear('换成3/8') as ExerciseOrder).problem.toJson(), {
        'kind': 3,
        'b': 8,
        'h': 3,
      });
      const rectangle = LessonProblem(kind: 2, base: 12, height: 6);
      expect((hear('改成求周长', rectangle) as ExerciseOrder).problem.toJson(), {
        'kind': 4,
        'b': 12,
        'h': 6,
      });
      expect(
        (hear('改成求周长，把宽改成五厘米', rectangle) as ExerciseOrder).problem.toJson(),
        {'kind': 4, 'b': 12, 'h': 5},
      );
      for (final words in [
        '把底改成0',
        '把高改成80',
        '换成11除以3',
        '换成六分之七',
        '换成底五高三的三角形',
        '把高设为-5',
        '把底改成负三',
        '来一道底八高四点五的三角形题',
        '换成底8高4.5的三角形',
      ]) {
        expect(hear(words), isA<ClarifyOrder>(), reason: words);
      }
    },
  );

  // Explanations can name other shapes, numbers or a different teaching style.
  // Such language must preserve the student's work and must never submit a grade.
  test(
    'guidance, replay and explanations leave the active exercise intact',
    () {
      for (final words in [
        '不要换题',
        '这道题能讲简单一点吗',
        '为什么能拼成长方形',
        '三角形为什么除以二',
        '再来一个提示',
        '读一下题目',
        '换个方式讲一下这题',
        '为什么这道题不是32？',
        '不要告诉我答案',
        '换个说法解释这个面积',
      ]) {
        final result = hear(words);
        expect(result, isNot(isA<ExerciseOrder>()), reason: words);
        expect(result, isNot(isA<AnswerOrder>()), reason: words);
      }
      expect((hear('哪条是高？') as DrawOrder).cue, BoardCue.height);
      expect((hear('你把高画出来') as DrawOrder).cue, BoardCue.height);
      expect((hear('在这道题上给我画个动画') as DrawOrder).cue, BoardCue.demo);
      expect((hear('把这个平行四边形变成长方形看看') as DrawOrder).cue, BoardCue.demo);
      expect((hear('给我标出底') as DrawOrder).cue, BoardCue.base);
      expect((hear('别给我换题') as SimpleOrder).action, SimpleAction.keep);
      expect((hear('不要演示了') as SimpleOrder).action, SimpleAction.clear);
      expect((hear('别擦掉') as SimpleOrder).action, SimpleAction.keep);
      expect((hear('清空白板') as SimpleOrder).action, SimpleAction.erase);
      expect((hear('我想复习错题') as SimpleOrder).action, SimpleAction.review);
      expect((hear('换个说法') as HintOrder).rephrase, isTrue);
      expect((hear('慢一点再来一遍') as DrawOrder).slow, isTrue);
      expect((hear('先给我一点提示') as HintOrder).index, 0);
      expect((hear('给我讲第二步') as HintOrder).index, 1);
      expect((hear('换一个提示') as HintOrder).delta, 1);
      expect((hear('返回上一步') as HintOrder).delta, -1);
      expect((hear('把标注清除') as SimpleOrder).action, SimpleAction.clear);
      expect((hear('读一下题目') as SimpleOrder).action, SimpleAction.read);
      expect((hear('上一题') as SimpleOrder).action, SimpleAction.previous);
      expect((hear('关闭语音') as SimpleOrder).action, SimpleAction.stop);
      expect(hear('给我出一道方程题'), isNot(isA<ExerciseOrder>()));
    },
  );

  // A bare number or a declared answer is a submission. A question about
  // that number and an unrelated non-math reply must never be submitted.
  test(
    'whole spoken responses and fractions use the displayed answer format',
    () {
      for (final words in ['三十二', '我的答案是32平方厘米。', '我觉得是三十二', '32']) {
        expect((hear(words) as AnswerOrder).value, 32);
      }
      expect((hear('一百零五') as AnswerOrder).value, 105);
      expect(hear('32对吗？'), isNot(isA<AnswerOrder>()));
      expect(hear('高是4厘米吗'), isNot(isA<AnswerOrder>()));
      const fraction = LessonProblem(kind: 3, base: 8, height: 3);
      expect((hear('八分之三', fraction) as AnswerOrder).value, 3);
      expect((hear('3/8', fraction) as AnswerOrder).value, 3);
      expect(hear('七分之三', fraction), isA<ClarifyOrder>());
      expect(
        LessonOrder.parse(
          '32',
          const LessonContext(SchoolSubject.english, 4),
          Difficulty.normal,
        ),
        isNull,
      );
    },
  );

  // Generate practice at each difficulty for every supported drawing. A new
  // task differs from its predecessor and every teaching step has a renderer.
  test(
    'all difficulty levels produce drawable exercises and supported hints',
    () {
      for (final level in Difficulty.values) {
        for (var kind = 0; kind < lessonTopics.length; kind++) {
          var last = LessonProblem.next(kind, null, level);
          for (var i = 0; i < 40; i++) {
            final p = LessonProblem.next(kind, last, level);
            expect(p.toJson(), isNot(last.toJson()));
            expect(p.valid, isTrue);
            expect(p.readAloud, isNotEmpty);
            for (final guide in p.guides) {
              expect(BoardCue.available(p), contains(guide.cue));
              expect(guide.alternative, isNot(guide.text));
            }
            expect(p.guides.last.expected, isNull);
            if (kind == 10) expect(p.answer * p.height, p.base);
            if (kind == 1) expect(p.answer * 2, p.base * p.height);
            if (kind == 12) {
              expect(p.answer, p.height - p.base);
              expect(p.height, inInclusiveRange(p.base + 1, p.base * 2));
            }
            last = p;
          }
        }
      }
    },
  );
}
