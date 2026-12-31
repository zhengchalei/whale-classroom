import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:whale_classroom/classroom_api.dart';
import 'package:whale_classroom/classroom_settings.dart';
import 'package:whale_classroom/lesson.dart';
import 'package:whale_classroom/show_intent.dart';
import 'package:whale_classroom/show_scene.dart';
import 'package:whale_classroom/stage_marks.dart';

// classroom_api_test.dart verifies the local credential boundary and the three
// direct DeepSeek requests. Mock clients and storage allow assertions on the
// provider destination, request shape, retries and visible errors without keys
// or provider usage.

// _keys starts each case with both provider keys and empty local preferences.
void _keys() {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({
    ModelProvider.deepSeek.storageKey: 'test-deepseek',
    ModelProvider.doubao.storageKey: 'test-doubao',
  });
}

// _reply wraps one model answer in the provider's chat completion envelope.
http.Response _reply(String content, {int status = 200}) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'message': {'content': content},
        },
      ],
    }),
  ),
  status,
);

// _sceneJson is one complete, valid director answer for the given drawing.
String _sceneJson(String svg, {String title = '小兔子', String say = '小兔子来了。'}) =>
    jsonEncode({'title': title, 'say': say, 'svg': svg});

// main exercises provider separation, intent classification, scene editing and
// the model list.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The current English lesson coexists with a previously opened math board.
  // Only the English context and the designated DeepSeek key reach the request.
  test('DeepSeek request uses current subject and its own key', () async {
    _keys();
    final client = MockClient((request) async {
      expect(
        request.url.toString(),
        'https://api.deepseek.com/chat/completions',
      );
      expect(request.followRedirects, isFalse);
      expect(request.headers['authorization'], 'Bearer test-deepseek');
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['model'], 'deepseek-flash');
      expect(body['thinking'], {'type': 'disabled'});
      final messages = body['messages'] as List<dynamic>;
      expect(messages.first['content'], contains('小学3年级学生辅导英语'));
      expect(messages.first['content'], isNot(contains('平行四边形')));
      expect(messages.last, {'role': 'user', 'content': '怎么介绍小猫？'});
      expect(body['response_format'], {'type': 'json_object'});
      return _reply(jsonEncode({'reply': '先介绍它的名字。', 'board': 'height'}));
    });
    addTearDown(client.close);
    final answer = await ClassroomApi(httpClient: client).ask(
      lesson: const LessonContext(
        SchoolSubject.english,
        3,
        problem: LessonProblem(kind: 0, base: 8, height: 4),
      ),
      question: '怎么介绍小猫？',
    );
    expect(answer.text, '先介绍它的名字。');
    expect(answer.cue, isNull);
  });

  // A scene that follows another one arrives as operations. The request shows
  // the previous SVG and the operation rules, and the returned scene keeps
  // everything the operations did not name, even when the replacement carried
  // unsafe markup.
  test('animation director edits the previous scene with operations', () async {
    _keys();
    final client = MockClient((request) async {
      expect(
        request.url.toString(),
        'https://api.deepseek.com/chat/completions',
      );
      expect(request.followRedirects, isFalse);
      expect(request.headers['authorization'], 'Bearer test-deepseek');
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['model'], 'deepseek-flash');
      expect(body['thinking'], {'type': 'disabled'});
      expect(body['response_format'], {'type': 'json_object'});
      expect(body['max_tokens'], 16384);
      final messages = body['messages'] as List<dynamic>;
      final system = messages.first['content'] as String;
      expect(system, contains('小学2年级'));
      expect(system, contains('小兔子找月亮'));
      expect(system, contains('previous-art'));
      expect(system, contains('带 id 的分组'));
      expect(system, contains('ops'));
      expect(messages.last, {'role': 'user', 'content': '让小兔子跳得更高'});
      return _reply(
        jsonEncode({
          'title': '小兔子跳起来',
          'say': '小兔子用力一跳，鼻子快碰到月亮了！',
          'ops': [
            {'op': 'set', 'id': 'moon', 'attr': 'fill', 'value': '#FFD700'},
            {
              'op': 'replace',
              'id': 'rabbit',
              'svg':
                  '<g id="rabbit"><script>alert(1)</script><rect width="80" height="80" fill="#f6a742" onclick="boom()"><animateTransform attributeName="transform" type="translate" values="0 0;0 -20;0 0" dur="1s" repeatCount="indefinite"/></rect></g>',
            },
          ],
        }),
      );
    });
    addTearDown(client.close);
    const previous = ShowScene(
      title: '小兔子找月亮',
      narration: '小兔子望着月亮。',
      svg:
          '<svg viewBox="0 0 800 450"><g id="rabbit"><circle cx="200" cy="180" r="20"/></g><circle id="moon" cx="600" cy="100" r="40" fill="#fff"/><text>previous-art</text></svg>',
    );
    final scene = await ClassroomApi(httpClient: client).createShow(
      request: '让小兔子跳得更高',
      grade: 2,
      history: const [
        {'role': 'user', 'content': '讲一个小兔子找月亮的故事'},
      ],
      previous: previous,
    );
    expect(scene.title, '小兔子跳起来');
    expect(scene.narration, contains('月亮'));
    expect(scene.svg, contains('animateTransform'));
    expect(scene.svg, contains('#FFD700'));
    expect(scene.svg, contains('previous-art'));
    expect(scene.svg, isNot(contains('<script')));
    expect(scene.svg, isNot(contains('onclick')));
  });

  // A result that cannot be rendered is retried once with the reason, and a
  // second failure becomes a readable error instead of a broken stage.
  test('a scene that fails inspection is retried with the reason', () async {
    _keys();
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      final messages =
          (jsonDecode(request.body) as Map<String, dynamic>)['messages']
              as List<dynamic>;
      if (calls == 1) {
        expect(messages.last, {'role': 'user', 'content': '画一只小猫'});
        return _reply(
          _sceneJson(
            '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"></svg>',
          ),
        );
      }
      expect(messages.last['content'], contains('没有通过检查'));
      expect(messages.last['content'], contains('Expected </circle>'));
      return _reply(
        _sceneJson(
          '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"/></svg>',
        ),
      );
    });
    addTearDown(client.close);
    final scene = await ClassroomApi(
      httpClient: client,
    ).createShow(request: '画一只小猫', grade: 3);
    expect(calls, 2);
    expect(scene.svg, contains('<circle'));
  });

  // An operation that names an element the scene does not have is retried as a
  // request for one complete drawing.
  test('an unusable operation is retried as a complete drawing', () async {
    _keys();
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      final messages =
          (jsonDecode(request.body) as Map<String, dynamic>)['messages']
              as List<dynamic>;
      if (calls == 1) {
        return _reply(
          jsonEncode({
            'title': '小兔子',
            'say': '小兔子跳得更高了。',
            'ops': [
              {'op': 'remove', 'id': 'ghost'},
            ],
          }),
        );
      }
      expect(messages.last['content'], contains('完整 svg'));
      return _reply(
        _sceneJson(
          '<svg viewBox="0 0 800 450"><rect width="10" height="10"/></svg>',
          say: '小兔子跳得更高了。',
        ),
      );
    });
    addTearDown(client.close);
    const previous = ShowScene(
      title: '小兔子',
      narration: '小兔子来了。',
      svg:
          '<svg viewBox="0 0 800 450"><g id="rabbit"><circle cx="200" cy="180" r="20"/></g></svg>',
    );
    final scene = await ClassroomApi(
      httpClient: client,
    ).createShow(request: '让小兔子跳得更高', grade: 2, previous: previous);
    expect(calls, 2);
    expect(scene.svg, contains('<rect'));
  });

  // The marked stage picture accompanies the child's turn. A model that refuses
  // the picture gets the same turn as plain text on the second attempt.
  test(
    'the marked picture is sent and dropped when the model refuses it',
    () async {
      _keys();
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        final messages =
            (jsonDecode(request.body) as Map<String, dynamic>)['messages']
                as List<dynamic>;
        final content = messages.last['content'];
        if (calls == 1) {
          expect(jsonEncode(content), contains('data:image/png;base64,AQID'));
          return _reply('{}', status: 400);
        }
        expect(content, '把这里换成太阳');
        return _reply(
          _sceneJson(
            '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"/></svg>',
          ),
        );
      });
      addTearDown(client.close);
      final scene = await ClassroomApi(httpClient: client).createShow(
        request: '把这里换成太阳',
        grade: 2,
        snapshot: Uint8List.fromList([1, 2, 3]),
      );
      expect(calls, 2);
      expect(scene.title, '小兔子');
    },
  );

  // A model that is known not to read images never receives the picture.
  test('a model without image input receives no picture', () async {
    SharedPreferences.setMockInitialValues({
      'whale_model': 'deepseek-v4-pro',
      'whale_models': jsonEncode([
        {
          'id': 'deepseek-v4-pro',
          'input_modalities': ['text'],
        },
      ]),
    });
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test-deepseek',
    });
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['model'], 'deepseek-v4-pro');
      expect((body['messages'] as List<dynamic>).last['content'], '画一只小猫');
      return _reply(
        _sceneJson(
          '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"/></svg>',
        ),
      );
    });
    addTearDown(client.close);
    await ClassroomApi(httpClient: client).createShow(
      request: '画一只小猫',
      grade: 2,
      snapshot: Uint8List.fromList([1, 2, 3]),
    );
  });

  // Marks the child drew are described in the director's instructions in the
  // scene's own coordinates.
  test('marks are described to the director in scene coordinates', () async {
    _keys();
    final client = MockClient((request) async {
      final messages =
          (jsonDecode(request.body) as Map<String, dynamic>)['messages']
              as List<dynamic>;
      final system = messages.first['content'] as String;
      expect(system, contains('用红笔画了 1 笔标注'));
      expect(system, contains('M100 80 L140 120'));
      expect(system, contains('新画面里不要保留它们'));
      return _reply(
        _sceneJson(
          '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"/></svg>',
        ),
      );
    });
    addTearDown(client.close);
    await ClassroomApi(httpClient: client).createShow(
      request: '把这里换成太阳',
      grade: 2,
      marks: StageMarks.empty.add(const [Offset(100, 80), Offset(140, 120)]),
    );
  });

  // Classification is one short request without thinking. A provider failure
  // returns null so the classroom can apply its local rules.
  test('intent classification is short, unthinking and optional', () async {
    _keys();
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['model'], 'deepseek-flash');
      expect(body['thinking'], {'type': 'disabled'});
      expect(body['max_tokens'], 64);
      final messages = body['messages'] as List<dynamic>;
      expect(messages.first['content'], contains('意图分类器'));
      expect(messages.last['content'], contains('当前画面：《小兔子找月亮》'));
      return _reply(jsonEncode({'intent': 'chat'}));
    });
    addTearDown(client.close);
    final api = ClassroomApi(httpClient: client);
    expect(
      await api.classifyIntent(
        request: '月亮为什么会变圆',
        hasScene: true,
        title: '小兔子找月亮',
      ),
      ShowIntent.chat,
    );
    final failing = MockClient((request) async => _reply('{}', status: 500));
    addTearDown(failing.close);
    expect(
      await ClassroomApi(
        httpClient: failing,
      ).classifyIntent(request: '你好', hasScene: false),
      isNull,
    );
  });

  // The model list is the only request settings makes, and it carries the
  // saved key to the provider's own models endpoint.
  test('the model list is read from the provider', () async {
    _keys();
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      expect(request.url.toString(), 'https://api.deepseek.com/models');
      expect(request.followRedirects, isFalse);
      expect(request.headers['authorization'], 'Bearer test-deepseek');
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'object': 'list',
            'data': [
              {
                'id': 'deepseek-flash',
                'object': 'model',
                'owned_by': 'deepseek',
                'name': 'DeepSeek-V4.1-Flash',
                'input_modalities': ['text', 'image'],
                'effort': {
                  'supported_levels': ['low', 'high', 'max'],
                  'default_level': 'high',
                },
              },
              {
                'id': 'deepseek-v4-pro',
                'object': 'model',
                'owned_by': 'deepseek',
              },
            ],
          }),
        ),
        200,
      );
    });
    addTearDown(client.close);
    final models = await ClassroomApi(httpClient: client).listModels();
    expect(models.map((model) => model.id), [
      'deepseek-flash',
      'deepseek-v4-pro',
    ]);
    expect(models.first.vision, isTrue);
    expect(models.first.efforts, [
      ThinkingEffort.off,
      ThinkingEffort.low,
      ThinkingEffort.high,
      ThinkingEffort.max,
    ]);
    expect(models.last.vision, isFalse);
    expect(models.last.efforts, ThinkingEffort.values);
  });

  // The model and thinking level chosen in settings reach the scene request.
  test('the chosen model and thinking level are sent', () async {
    SharedPreferences.setMockInitialValues({
      'whale_model': 'deepseek-v4-pro',
      'whale_effort': 'high',
    });
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test-deepseek',
    });
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['model'], 'deepseek-v4-pro');
      expect(body['thinking'], {'type': 'enabled'});
      expect(body['reasoning_effort'], 'high');
      return _reply(
        _sceneJson(
          '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"/></svg>',
        ),
      );
    });
    addTearDown(client.close);
    await ClassroomApi(
      httpClient: client,
    ).createShow(request: '画一只小猫', grade: 2);
  });

  // Upgrade an installation with a server endpoint, token and local notebook.
  // The local notebook survives, while both obsolete connection values disappear.
  test(
    'migration preserves local records and removes the legacy connection',
    () async {
      SharedPreferences.setMockInitialValues({
        'classroom_server_url': 'http://192.168.1.20:3000',
        'whale_guest_entries': '[{"key":"fixture"}]',
      });
      FlutterSecureStorage.setMockInitialValues({
        'classroom_session_token': 'test-token',
      });
      await ClassroomApi.instance.removeLegacyConnection();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('classroom_server_url'), isNull);
      expect(prefs.getString('whale_guest_entries'), '[{"key":"fixture"}]');
      expect(
        await const FlutterSecureStorage().read(key: 'classroom_session_token'),
        isNull,
      );
    },
  );
}
