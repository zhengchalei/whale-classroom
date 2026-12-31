import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:whale_classroom/classroom_api.dart';
import 'package:whale_classroom/show_director.dart';
import 'package:whale_classroom/show_intent.dart';
import 'package:whale_classroom/show_scene.dart';
import 'package:whale_classroom/stage_marks.dart';

// show_director_test.dart checks the background job that turns a spoken turn
// into a picture request: which turns start one, which result wins when two
// requests overlap, and what clearing or failing leaves on the stage.

const scene = ShowScene(
  title: '小猫',
  narration: '小猫来了。',
  svg: '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"/></svg>',
);

const next = ShowScene(
  title: '小狗',
  narration: '小狗也来了。',
  svg: '<svg viewBox="0 0 800 450"><rect width="10" height="10"/></svg>',
);

// _DirectorApi answers classification from a script and can hold scene
// requests open until a test completes them.
class _DirectorApi extends ClassroomApi {
  final intents =
      <String, ShowIntent>{}; // Scripted classification per sentence.
  final pending =
      <Completer<ShowScene>>[]; // Optional per-call completion control.
  final asked = <String>[]; // Sentences sent to classification.
  final calls =
      <
        ({
          String request,
          ShowScene? previous,
          StageMarks? marks,
          List<Map<String, String>> history,
        })
      >[]; // Scene requests captured for assertions.
  ApiException? error; // Failure every scene request raises instead.

  // classifyIntent returns the scripted intent, or the local rules for every
  // other sentence.
  @override
  Future<ShowIntent?> classifyIntent({
    required String request,
    required bool hasScene,
    String? title,
  }) async {
    asked.add(request);
    return intents[request] ?? ShowIntent.guess(request, hasScene: hasScene);
  }

  // createShow waits for its gate, raises the scripted failure, or answers
  // with the shared scene.
  @override
  Future<ShowScene> createShow({
    required String request,
    required int grade,
    List<Map<String, String>> history = const [],
    ShowScene? previous,
    StageMarks? marks,
    Uint8List? snapshot,
    http.Client? client,
  }) {
    calls.add((
      request: request,
      previous: previous,
      marks: marks,
      history: history,
    ));
    if (error != null) throw error!;
    if (calls.length <= pending.length) return pending[calls.length - 1].future;
    return Future.value(scene);
  }
}

// main verifies turn routing, overlapping requests, clearing and failures.
void main() {
  // A turn the classifier calls conversation never reaches the director.
  test('a question is answered without a picture request', () async {
    final api = _DirectorApi();
    api.intents['月亮为什么会变圆'] = ShowIntent.chat;
    var changes = 0;
    final director = ShowDirector(
      api: api,
      grade: 3,
      onChanged: () => changes++,
      onScene: (_) => fail('no scene was requested'),
    );
    expect(await director.handle('月亮为什么会变圆'), ShowIntent.chat);
    expect(api.calls, isEmpty);
    expect(director.busy, isFalse);
    expect(changes, 0);
  });

  // A completed request installs its scene and passes that scene plus the
  // finished exchange to the next request.
  test(
    'a picture request installs its scene and remembers the exchange',
    () async {
      final api = _DirectorApi();
      final installed = <ShowScene>[];
      final director = ShowDirector(
        api: api,
        grade: 3,
        onChanged: () {},
        onScene: installed.add,
      );
      expect(await director.handle('画一只小猫'), ShowIntent.draw);
      expect(director.scene, same(scene));
      expect(director.busy, isFalse);
      expect(installed, [scene]);
      expect(api.calls.single.previous, isNull);
      expect(api.calls.single.history, isEmpty);
      expect(await director.handle('让它跳起来'), ShowIntent.edit);
      expect(api.calls.last.previous, same(scene));
      expect(api.calls.last.history, hasLength(2));
    },
  );

  // Starting a second request retires the first: its late result must not
  // reach the stage, and the stage stays busy until the second one finishes.
  test('a newer picture request replaces the one still running', () async {
    final api = _DirectorApi();
    api.pending.addAll([Completer<ShowScene>(), Completer<ShowScene>()]);
    final installed = <ShowScene>[];
    final director = ShowDirector(
      api: api,
      grade: 3,
      onChanged: () {},
      onScene: installed.add,
    );
    final first = director.handle('画一只小猫');
    await pumpEventQueue();
    expect(director.busy, isTrue);
    final second = director.handle('画一只小狗');
    await pumpEventQueue();
    expect(api.calls, hasLength(2));
    api.pending[0].complete(scene);
    await first;
    expect(director.scene, isNull);
    expect(director.busy, isTrue);
    expect(installed, isEmpty);
    api.pending[1].complete(next);
    await second;
    expect(director.scene, same(next));
    expect(director.busy, isFalse);
    expect(installed, [next]);
  });

  // Clearing the stage stops the running request and refuses its result, even
  // when that result arrives afterwards.
  test('clearing the stage drops a running request and its result', () async {
    final api = _DirectorApi();
    api.pending.add(Completer<ShowScene>());
    final installed = <ShowScene>[];
    final director = ShowDirector(
      api: api,
      grade: 3,
      onChanged: () {},
      onScene: installed.add,
    );
    final running = director.handle('画一只小猫');
    await pumpEventQueue();
    director.clear();
    expect(director.busy, isFalse);
    api.pending.single.complete(scene);
    await running;
    expect(director.scene, isNull);
    expect(installed, isEmpty);
  });

  // A failed request keeps the scene already on the stage and explains itself.
  test(
    'a failure is reported and leaves the installed scene in place',
    () async {
      final api = _DirectorApi();
      final director = ShowDirector(
        api: api,
        grade: 3,
        onChanged: () {},
        onScene: (_) {},
      );
      await director.handle('画一只小猫');
      expect(director.scene, same(scene));
      api.error = const ApiException('动画没有生成完整，请换一种说法再试一次。');
      expect(await director.handle('画一只小狗'), ShowIntent.draw);
      expect(director.scene, same(scene));
      expect(director.busy, isFalse);
      expect(director.failure, '动画没有生成完整，请换一种说法再试一次。');
      director.dismissFailure();
      expect(director.failure, isNull);
    },
  );

  // Marks the child drew are a request about the picture, so they reach the
  // director with a picture of the marked stage and without classification.
  test('marks reach the director without classification', () async {
    final api = _DirectorApi();
    final director = ShowDirector(
      api: api,
      grade: 3,
      onChanged: () {},
      onScene: (_) {},
    );
    final marks = StageMarks.empty.add(const [Offset(10, 10), Offset(40, 40)]);
    var captured = 0;
    expect(
      await director.handle(
        '把这里换成太阳',
        marks: marks,
        snapshot: () async {
          captured++;
          return Uint8List.fromList([1]);
        },
      ),
      ShowIntent.draw,
    );
    expect(api.asked, isEmpty);
    expect(api.calls.single.marks, same(marks));
    expect(captured, 1);
  });
}
