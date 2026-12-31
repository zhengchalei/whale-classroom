import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:whale_classroom/classroom_api.dart';
import 'package:whale_classroom/classroom_screen.dart';
import 'package:whale_classroom/classroom_settings.dart';
import 'package:whale_classroom/lesson.dart';
import 'package:whale_classroom/main.dart';
import 'package:whale_classroom/show_intent.dart';
import 'package:whale_classroom/show_scene.dart';
import 'package:whale_classroom/stage_marks.dart';
import 'package:whale_classroom/voice_dialog.dart';

// classroom_widget_test.dart checks the native classroom's tablet entry points
// and the consent screen. The tests replace platform preferences and audio
// permission with test implementations, so the real microphone and network
// remain unused during UI verification.

// _VoiceSocket supplies mock provider frames and records outgoing voice commands.
class _VoiceSocket extends Stream<dynamic> implements WebSocket {
  final incoming = StreamController<dynamic>(); // Provider frames for Flutter.
  final outgoing =
      <
        ({int event, String? session, List<int> payload})
      >[]; // Decoded client commands.

  // listen attaches the dialog to the simulated provider's incoming frame stream.
  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  // add reads the client frame according to the wire layout and records its
  // decompressed payload. A FinishSession request gets its own session reply
  // so the test can observe what the dialog sends before closing the socket.
  // add reads the client frame according to the wire layout and records its
  // decompressed payload. The layout checks raise StateError rather than use
  // expect, because a frame can be sent from a timer that fires while the
  // tester is pumping, where a guarded test API cannot be called. A
  // FinishSession request gets its own session reply so the test can observe
  // what the dialog sends before closing the socket.
  @override
  void add(Object? data) {
    final bytes = data as Uint8List;
    final view = ByteData.sublistView(bytes);
    final event = view.getUint32(4);
    var offset = 8;
    String? session;
    if (event > 2) {
      final length = view.getUint32(offset);
      offset += 4;
      session = utf8.decode(bytes.sublist(offset, offset + length));
      offset += length;
    }
    if (bytes.first != 0x11 ||
        bytes[1] != (event == 200 ? 0x24 : 0x14) ||
        bytes[2] != (event == 200 ? 0x01 : 0x11) ||
        view.getUint32(offset) != bytes.length - offset - 4) {
      throw StateError('Unexpected client frame for event $event');
    }
    final payload = gzip.decode(bytes.sublist(offset + 4));
    outgoing.add((event: event, session: session, payload: payload));
    if (event == 102) {
      reply(152, id: session);
    }
  }

  // reply sends a fixture with the fixture ID and either JSON or PCM. The
  // fixture uses the documented provider layout independently of the client.
  void reply(
    int event, {
    String? id,
    List<int>? pcm,
    Map<String, dynamic>? json,
  }) {
    final payload = pcm == null
        ? utf8.encode(jsonEncode(json ?? {}))
        : gzip.encode(pcm);
    final idBytes = id == null ? null : utf8.encode(id);
    incoming.add(
      Uint8List.fromList([
        0x11,
        pcm == null ? 0x94 : 0xb4,
        pcm == null ? 0x10 : 0x01,
        0,
        ..._word(event),
        if (idBytes != null) ...[..._word(idBytes.length), ...idBytes],
        ..._word(payload.length),
        ...payload,
      ]),
    );
  }

  // _word writes fixture numbers in the provider's big-endian order.
  List<int> _word(int value) => [
    value >> 24,
    (value >> 16) & 255,
    (value >> 8) & 255,
    value & 255,
  ];

  // hear delivers one completed utterance, optionally split over multiple final
  // segments. Tests can queue an old reply behind the endpoint before Flutter
  // has a chance to rebuild the replacement classroom.
  void hear(String id, List<String> segments) {
    for (final text in segments) {
      reply(
        451,
        id: id,
        json: {
          'results': [
            {'text': text, 'is_interim': false},
          ],
        },
      );
    }
    reply(459, id: id);
  }

  // fail delivers one provider error frame carrying the given numeric code.
  void fail(int code) {
    final payload = gzip.encode(utf8.encode(jsonEncode({'error': 'refused'})));
    incoming.add(
      Uint8List.fromList([
        0x11,
        0xf4,
        0x10,
        0,
        ..._word(code),
        ..._word(payload.length),
        ...payload,
      ]),
    );
  }

  // close ends the simulated provider stream when the dialog releases its socket.
  @override
  Future<void> close([int? code, String? reason]) => incoming.close();

  // noSuchMethod fails if the dialog uses an unsupported WebSocket operation.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// _TutorApi supplies a controlled answer without opening any provider connections.
class _TutorApi extends ClassroomApi {
  final pending = Completer<TutorReply>(); // Test-controlled teacher response.
  final calls = <_VoiceSocket>[]; // Successive exercise sessions.

  // openVoice returns an independent stream for each requested teacher context.
  @override
  Future<WebSocket> openVoice() async {
    final socket = _VoiceSocket();
    calls.add(socket);
    return socket;
  }

  // ask allows widget tests to change exercises before a reply arrives.
  @override
  Future<TutorReply> ask({
    required LessonContext lesson,
    required String question,
    List<Map<String, String>> history = const [],
  }) => pending.future;
}

// _ShowApi supplies queued AI scenes, scripted intents and records each
// director request. A gate lets a test keep one request running for as long
// as it needs to observe the busy stage.
class _ShowApi extends ClassroomApi {
  // _ShowApi reuses the last scene when a test makes more calls than fixtures.
  _ShowApi(this.scenes, {this.intents = const {}, this.error});

  final List<ShowScene> scenes; // Canned responses in call order.
  final Map<String, ShowIntent>
  intents; // Scripted classification per sentence.
  final ApiException? error; // Failure every director request raises instead.
  final sockets =
      <_VoiceSocket>[]; // Scripted voice sessions opened for this API.
  final gates =
      <Completer<ShowScene>>[]; // Optional per-call completion control.
  final asked =
      <
        ({String request, bool hasScene})
      >[]; // Classification requests captured for assertions.
  final calls =
      <
        ({
          String request,
          int grade,
          List<Map<String, String>> history,
          ShowScene? previous,
          StageMarks? marks,
          Uint8List? snapshot,
        })
      >[]; // Director requests captured for assertions.

  // classifyIntent returns the scripted intent, or the local rules for every
  // other sentence, without contacting any provider.
  @override
  Future<ShowIntent?> classifyIntent({
    required String request,
    required bool hasScene,
    String? title,
  }) async {
    asked.add((request: request, hasScene: hasScene));
    return intents[request] ?? ShowIntent.guess(request, hasScene: hasScene);
  }

  // createShow returns the next fixture, waits for its gate, or raises the
  // scripted failure.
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
      grade: grade,
      history: history,
      previous: previous,
      marks: marks,
      snapshot: snapshot,
    ));
    if (error != null) throw error!;
    if (calls.length <= gates.length) return gates[calls.length - 1].future;
    final index = calls.length <= scenes.length
        ? calls.length - 1
        : scenes.length - 1;
    return Future.value(scenes[index]);
  }

  // openVoice returns a fresh simulated stream for every replacement session.
  @override
  Future<WebSocket> openVoice() async {
    final socket = _VoiceSocket();
    sockets.add(socket);
    return socket;
  }
}

// _SettingsApi answers the settings dialog's model list without a provider.
class _SettingsApi extends ClassroomApi {
  // listModels returns one model that reads images and one that does not.
  @override
  Future<List<ModelInfo>> listModels() async => const [
    ModelInfo(id: 'deepseek-flash', name: 'DeepSeek-V4.1-Flash', vision: true),
    ModelInfo(id: 'deepseek-v4-pro', name: 'DeepSeek-V4-Pro'),
  ];
}

// _menu opens an optional drawer entry even with a short viewport.
Future<void> _menu(WidgetTester tester, String item) async {
  await tester.tap(find.byTooltip('更多'));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(item));
  await tester.pumpAndSettle();
  await tester.tap(find.text(item));
  await tester.pumpAndSettle();
}

// main verifies local entry, microphone consent, and voice turn transitions.
// The cases drive screens and audio commands while substituting preferences,
// platform channels and, when needed, the voice provider.
void main() {
  // A fresh landscape installation opens on an empty conversation stage, with
  // no sample question. The deterministic math board remains opt-in and keeps
  // its subject switching after entering it from the drawer.
  testWidgets('a landscape tablet opens blank and enters math from the menu', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const WhaleClassroomApp());
    await tester.pumpAndSettle();
    expect(find.text('求下图中平行四边形的面积。'), findsNothing);
    expect(find.byKey(const ValueKey('lesson-figure')), findsNothing);
    expect(find.byKey(const ValueKey('show-title')), findsNothing);
    expect(find.text('连接课堂服务'), findsNothing);
    expect(find.text('点我说话'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(IconButton), findsOneWidget);
    expect(find.text('文字提问'), findsNothing);
    expect(find.text('错题本'), findsNothing);
    await _menu(tester, '数学练习');
    expect(find.text('求下图中平行四边形的面积。'), findsOneWidget);
    await _menu(tester, '科目：数学');
    await tester.pumpAndSettle();
    await tester.tap(find.text('科学'));
    await tester.pumpAndSettle();
    expect(find.text('科学辅导'), findsOneWidget);
    expect(find.text('求下图中平行四边形的面积。'), findsNothing);
    expect(
      (await SharedPreferences.getInstance()).getString('whale_subject'),
      'science',
    );
    await _menu(tester, '科目：科学');
    await tester.pumpAndSettle();
    await tester.tap(find.text('数学'));
    await tester.pumpAndSettle();
    expect(find.text('求下图中平行四边形的面积。'), findsOneWidget);
  });

  // The empty home answers a spoken turn at once and draws in the background:
  // the stage reports that it is busy while the director works, then installs
  // the returned scene and passes the previous scene plus completed turns on
  // the next request. A question that needs no picture never reaches the
  // director, and no deterministic math topic is used.
  testWidgets('blank home answers at once and draws scenes in the background', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
      ModelProvider.doubao.storageKey: 'voice',
    });
    tester.view.physicalSize = const Size(1024, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const firstScene = ShowScene(
      title: '小兔子找月亮',
      narration: '小兔子踮起脚，想够到树梢上的月亮。',
      svg:
          '<svg viewBox="0 0 800 450"><circle cx="200" cy="180" r="36" fill="#F5A742"/></svg>',
    );
    const nextScene = ShowScene(
      title: '小兔子跳起来',
      narration: '小兔子用力一跳，离月亮更近了。',
      svg:
          '<svg viewBox="0 0 800 450"><circle cx="200" cy="140" r="36" fill="#F5A742"/></svg>',
    );
    final api = _ShowApi(
      [firstScene, nextScene],
      intents: const {'来一道三角形面积题': ShowIntent.draw},
    );
    api.gates.add(Completer<ShowScene>());
    await tester.pumpWidget(
      MaterialApp(
        home: ClassroomScreen(
          api: api,
          stageBuilder: (context, scene) => ColoredBox(
            key: const ValueKey('test-svg-stage'),
            color: Colors.white,
            child: Center(child: Text(scene.svg)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('求下图中平行四边形的面积。'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    expect(find.byKey(const ValueKey('test-svg-stage')), findsNothing);
    expect(find.text('点我说话'), findsOneWidget);

    // The turn is answered synchronously, so the teacher never waits for a picture.
    VoiceToggle voice() => tester.widget<VoiceToggle>(find.byType(VoiceToggle));
    expect(voice().onSpeech!('讲一个小兔子的故事'), isNull);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('stage-busy')), findsOneWidget);
    expect(api.calls, hasLength(1));
    expect(api.calls.single.request, '讲一个小兔子的故事');
    expect(api.calls.single.grade, 5);
    expect(api.calls.single.previous, isNull);
    expect(api.calls.single.history, isEmpty);
    expect(find.byKey(const ValueKey('test-svg-stage')), findsNothing);

    api.gates.single.complete(firstScene);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stage-busy')), findsNothing);
    expect(find.byKey(const ValueKey('test-svg-stage')), findsOneWidget);
    expect(find.text('小兔子找月亮'), findsOneWidget);
    expect(find.textContaining('小兔子踮起脚'), findsOneWidget);
    expect(find.byKey(const ValueKey('lesson-figure')), findsNothing);
    expect(find.text('求下图中平行四边形的面积。'), findsNothing);

    // The follow-up carries the installed scene and the completed exchange.
    expect(voice().onSpeech!('让小兔子跳得更高'), isNull);
    await tester.pumpAndSettle();
    expect(api.calls, hasLength(2));
    expect(api.calls.last.previous, same(firstScene));
    expect(api.calls.last.history, hasLength(2));
    expect(api.calls.last.request, '让小兔子跳得更高');
    expect(find.text('小兔子跳起来'), findsOneWidget);
    expect(find.textContaining('离月亮更近了'), findsOneWidget);

    // A question about the picture is conversation, not a drawing request.
    expect(voice().onSpeech!('月亮为什么会变圆呀？'), isNull);
    await tester.pumpAndSettle();
    expect(api.asked.last, (request: '月亮为什么会变圆呀？', hasScene: true));
    expect(api.calls, hasLength(2));
    expect(find.text('小兔子跳起来'), findsOneWidget);

    // A request the classifier calls a new picture reaches the director even
    // for mathematics; the local deterministic board stays opt-in.
    expect(voice().onSpeech!('来一道三角形面积题'), isNull);
    await tester.pumpAndSettle();
    expect(api.calls, hasLength(3));
    expect(find.byKey(const ValueKey('lesson-figure')), findsNothing);
    expect(voice().lesson.board, isNull);
    expect(voice().lesson.show?.title, '小兔子跳起来');

    await _menu(tester, '清空动画');
    expect(find.byKey(const ValueKey('test-svg-stage')), findsNothing);
    expect(find.byKey(const ValueKey('show-title')), findsNothing);
    expect(find.text('点我说话'), findsOneWidget);
  });

  // A story request during a live voice session must not replace that session.
  // The teacher answers at once, and once the scene is installed its narration
  // is read into the same session as soon as the teacher's reply has finished.
  testWidgets('voice story turn keeps the session and reads the new scene', (
    tester,
  ) async {
    const audio = MethodChannel('classroom/voice/audio');
    const capture = MethodChannel('classroom/voice/capture');
    final messenger = tester.binding.defaultBinaryMessenger;
    final commands = <String>[];
    messenger.setMockMethodCallHandler(capture, (call) async => null);
    messenger.setMockMethodCallHandler(audio, (call) async {
      commands.add(call.method);
      return call.method == 'permission' ? true : null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(capture, null);
      messenger.setMockMethodCallHandler(audio, null);
    });
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
      ModelProvider.doubao.storageKey: 'voice',
    });
    tester.view.physicalSize = const Size(1024, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const scene = ShowScene(
      title: '小猫和月亮',
      narration: '一只小猫坐在屋顶上，抬头对月亮喵了一声。',
      svg:
          '<svg viewBox="0 0 800 450"><circle cx="600" cy="100" r="48" fill="#FFE08A"/></svg>',
    );
    final api = _ShowApi([scene]);
    await tester.pumpWidget(
      MaterialApp(
        home: ClassroomScreen(
          api: api,
          stageBuilder: (context, scene) => ColoredBox(
            key: const ValueKey('test-svg-stage'),
            color: Colors.white,
            child: Text(scene.title),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('点我说话'));
    await tester.pump();
    await tester.tap(find.text('同意开启'));
    await tester.pumpAndSettle();
    final session = api.sockets.single;
    session.reply(50);
    await tester.pump();
    final sessionId = session.outgoing.last.session!;
    session.reply(150, id: sessionId);
    await tester.pumpAndSettle();
    expect(find.text('我在听'), findsOneWidget);
    session.hear(sessionId, ['讲一个小猫和月亮的故事']);
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(api.calls, hasLength(1));
    expect(api.sockets, hasLength(1));
    expect(find.byKey(const ValueKey('test-svg-stage')), findsOneWidget);
    expect(find.byKey(const ValueKey('show-title')), findsOneWidget);
    expect(find.text('小猫和月亮'), findsNWidgets(2));
    // The provider's own reply finishes before the narration is read.
    expect(session.outgoing.where((frame) => frame.event == 500), isEmpty);
    session.reply(359, id: sessionId);
    await tester.pumpAndSettle();
    final chat = session.outgoing.where((frame) => frame.event == 500).toList();
    expect(chat, hasLength(2));
    expect(jsonDecode(utf8.decode(chat.first.payload)), {
      'start': true,
      'content': scene.narration,
      'end': false,
    });
    expect(jsonDecode(utf8.decode(chat.last.payload)), {
      'start': false,
      'content': '',
      'end': true,
    });
    session.reply(352, id: sessionId, pcm: [5, 0]);
    session.reply(359, id: sessionId);
    await tester.pumpAndSettle();
    expect(commands, ['permission', 'startCapture', 'drain', 'play', 'drain']);
    expect(find.text('我在听'), findsOneWidget);
    await tester.tap(find.text('我在听'));
    await tester.pumpAndSettle();
    expect(find.text('点我说话'), findsOneWidget);
  });

  // A narration queued while the child is silent is injected into the live
  // session. A session that sends no audio for it is replaced by one that
  // reads the narration as its opening line.
  testWidgets('a narration the session ignores is read by a new session', (
    tester,
  ) async {
    const audio = MethodChannel('classroom/voice/audio');
    const capture = MethodChannel('classroom/voice/capture');
    final messenger = tester.binding.defaultBinaryMessenger;
    final sockets = <_VoiceSocket>[];
    final announcer = VoiceAnnouncer();
    messenger.setMockMethodCallHandler(capture, (call) async => null);
    messenger.setMockMethodCallHandler(audio, (call) async {
      return call.method == 'permission' ? true : null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(capture, null);
      messenger.setMockMethodCallHandler(audio, null);
      announcer.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VoiceToggle(
            openVoice: () async {
              final socket = _VoiceSocket();
              sockets.add(socket);
              return socket;
            },
            lesson: const LessonContext(SchoolSubject.math, 5),
            configured: true,
            onCue: (_) {},
            announcer: announcer,
          ),
        ),
      ),
    );
    await tester.tap(find.text('点我说话'));
    await tester.pump();
    await tester.tap(find.text('同意开启'));
    await tester.pumpAndSettle();
    sockets.single.reply(50);
    await tester.pump();
    final sessionId = sockets.single.outgoing.last.session!;
    sockets.single.reply(150, id: sessionId);
    await tester.pumpAndSettle();
    expect(find.text('我在听'), findsOneWidget);
    announcer.queue('小兔子跳起来了。');
    await tester.pump();
    expect(
      sockets.single.outgoing.where((frame) => frame.event == 500),
      hasLength(2),
    );
    expect(announcer.pending, isNull);
    // No audio follows the injected sentence, so the session is replaced.
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(sockets, hasLength(2));
    final next = sockets.last;
    next.reply(50);
    await tester.pump();
    final nextId = next.outgoing.last.session!;
    expect(nextId, isNot(sessionId));
    next.reply(150, id: nextId);
    await tester.pumpAndSettle();
    expect(next.outgoing.last.event, 300);
    expect(
      jsonDecode(utf8.decode(next.outgoing.last.payload))['content'],
      '小兔子跳起来了。',
    );
  });

  // A session that refuses an injected narration with an error frame is
  // replaced as well, instead of ending the voice session with a failure.
  testWidgets('a narration the session refuses is read by a new session', (
    tester,
  ) async {
    const audio = MethodChannel('classroom/voice/audio');
    const capture = MethodChannel('classroom/voice/capture');
    final messenger = tester.binding.defaultBinaryMessenger;
    final sockets = <_VoiceSocket>[];
    final announcer = VoiceAnnouncer();
    messenger.setMockMethodCallHandler(capture, (call) async => null);
    messenger.setMockMethodCallHandler(audio, (call) async {
      return call.method == 'permission' ? true : null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(capture, null);
      messenger.setMockMethodCallHandler(audio, null);
      announcer.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VoiceToggle(
            openVoice: () async {
              final socket = _VoiceSocket();
              sockets.add(socket);
              return socket;
            },
            lesson: const LessonContext(SchoolSubject.math, 5),
            configured: true,
            onCue: (_) {},
            announcer: announcer,
          ),
        ),
      ),
    );
    await tester.tap(find.text('点我说话'));
    await tester.pump();
    await tester.tap(find.text('同意开启'));
    await tester.pumpAndSettle();
    sockets.single.reply(50);
    await tester.pump();
    final sessionId = sockets.single.outgoing.last.session!;
    sockets.single.reply(150, id: sessionId);
    await tester.pumpAndSettle();
    announcer.queue('小兔子跳起来了。');
    await tester.pump();
    expect(
      sockets.single.outgoing.where((frame) => frame.event == 500),
      hasLength(2),
    );
    sockets.single.fail(1234);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('请求失败'), findsNothing);
    expect(sockets, hasLength(2));
    final next = sockets.last;
    next.reply(50);
    await tester.pump();
    final nextId = next.outgoing.last.session!;
    next.reply(150, id: nextId);
    await tester.pumpAndSettle();
    expect(next.outgoing.last.event, 300);
    expect(
      jsonDecode(utf8.decode(next.outgoing.last.payload))['content'],
      '小兔子跳起来了。',
    );
  });

  // With interruption enabled and echo cancellation available, the microphone
  // stays open while the teacher speaks. Recognized speech drops the queued
  // teacher audio and ignores the rest of that reply, and the child's own turn
  // is then answered normally.
  testWidgets('interruption lets the child talk over the teacher', (
    tester,
  ) async {
    const audio = MethodChannel('classroom/voice/audio');
    const capture = MethodChannel('classroom/voice/capture');
    final messenger = tester.binding.defaultBinaryMessenger;
    final socket = _VoiceSocket();
    final commands = <String>[];
    final played = <int>[];
    messenger.setMockMethodCallHandler(capture, (call) async => null);
    messenger.setMockMethodCallHandler(audio, (call) async {
      commands.add(call.method);
      if (call.method == 'permission') return true;
      if (call.method == 'startCapture') {
        expect(call.arguments, {'echoCancellation': true});
        return true;
      }
      if (call.method == 'play') played.addAll(call.arguments as Uint8List);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(capture, null);
      messenger.setMockMethodCallHandler(audio, null);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VoiceToggle(
            openVoice: () async => socket,
            lesson: const LessonContext(SchoolSubject.math, 5),
            configured: true,
            onCue: (_) {},
            bargeIn: true,
          ),
        ),
      ),
    );
    await tester.tap(find.text('点我说话'));
    await tester.pump();
    await tester.tap(find.text('同意开启'));
    await tester.pumpAndSettle();
    socket.reply(50);
    await tester.pump();
    final sessionId = socket.outgoing.last.session!;
    socket.reply(150, id: sessionId);
    await tester.pumpAndSettle();
    expect(find.text('我在听'), findsOneWidget);
    // The teacher starts a reply before the child's turn has ended.
    socket.reply(352, id: sessionId, pcm: [9, 0]);
    await tester.pump();
    await tester.pump();
    expect(find.text('小鲸在讲'), findsOneWidget);
    // A microphone packet during the reply is still uploaded.
    await messenger.handlePlatformMessage(
      capture.name,
      const StandardMethodCodec().encodeSuccessEnvelope(
        Uint8List.fromList([1, 0]),
      ),
      (_) {},
    );
    await tester.pump();
    expect(socket.outgoing.last.event, 200);
    // The provider recognizes the child's first character.
    socket.reply(450, id: sessionId);
    await tester.pump();
    await tester.pump();
    expect(commands, ['permission', 'startCapture', 'play', 'discard']);
    expect(find.text('我在听'), findsOneWidget);
    // Audio and the end of the interrupted reply must not reach the speaker.
    socket.reply(352, id: sessionId, pcm: [8, 0]);
    socket.reply(359, id: sessionId);
    await tester.pump();
    await tester.pump();
    expect(played, [9, 0]);
    expect(find.text('我在听'), findsOneWidget);
    // The child's own turn ends and is answered.
    socket.hear(sessionId, ['等一下']);
    socket.reply(352, id: sessionId, pcm: [7, 0]);
    socket.reply(359, id: sessionId);
    await tester.pumpAndSettle();
    expect(played, [9, 0, 7, 0]);
    expect(find.text('我在听'), findsOneWidget);
    await tester.tap(find.text('我在听'));
    await tester.pumpAndSettle();
    expect(find.text('点我说话'), findsOneWidget);
  });

  // Start with no model keys and configure DeepSeek from its entry point.
  // Verify that a key stays in secure storage and never enables the other provider.
  testWidgets('settings save and delete a local provider key', (tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const WhaleClassroomApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('点我说话'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, 'DeepSeek API Key');
    await tester.enterText(field, 'test-deepseek-key');
    final firstSave = find.text('保存密钥').first;
    await tester.ensureVisible(firstSave);
    await tester.tap(firstSave);
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek · 已保存'), findsOneWidget);
    expect(find.text('豆包端到端实时语音 · 未配置'), findsOneWidget);
    expect(
      await const FlutterSecureStorage().read(
        key: ModelProvider.deepSeek.storageKey,
      ),
      'test-deepseek-key',
    );
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('点我说话'), findsOneWidget);
    await _menu(tester, '模型密钥设置');
    await tester.pumpAndSettle();
    expect(find.text('test-deepseek-key'), findsNothing);
    await tester.tap(find.text('删除密钥'));
    await tester.pumpAndSettle();
    expect(await ClassroomApi.instance.hasKey(ModelProvider.deepSeek), isFalse);
  });

  // Answer a math problem with no provider keys and recreate the classroom.
  // The notebook still shows the recorded error after reloading local preferences.
  testWidgets('math practice saves a wrong answer without any model key', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const WhaleClassroomApp());
    await tester.pumpAndSettle();
    await _menu(tester, '数学练习');
    await _menu(tester, '手写和答题');
    final input = find.widgetWithText(TextField, '请输入答案');
    await tester.ensureVisible(input);
    await tester.enterText(input, '40');
    final submit = find.text('提交答案');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(const WhaleClassroomApp());
    await tester.pumpAndSettle();
    await _menu(tester, '错题本');
    await tester.pumpAndSettle();
    expect(find.textContaining('上次错答：40'), findsOneWidget);
  });

  // Denying permission must stop voice setup before any attempt to open the
  // provider connection. Consent on its own never activates the microphone.
  testWidgets(
    'voice consent precedes permission and denial leaves recording off',
    (tester) async {
      const channel = MethodChannel('classroom/voice/audio');
      final messenger = tester.binding.defaultBinaryMessenger;
      final commands = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        commands.add(call.method);
        return call.method == 'permission' ? false : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VoiceToggle(
              openVoice: () => throw StateError('Permission was denied'),
              lesson: const LessonContext(SchoolSubject.math, 5),
              configured: true,
              onCue: (_) {},
            ),
          ),
        ),
      );
      expect(commands, isEmpty);
      expect(find.text('开始说话'), findsNothing);
      await tester.tap(find.text('点我说话'));
      await tester.pump();
      expect(commands, isEmpty);
      await tester.tap(find.text('同意开启'));
      await tester.pumpAndSettle();
      expect(commands, ['permission', 'stop']);
      expect(find.textContaining('需要麦克风权限'), findsOneWidget);
      expect(find.text('开始说话'), findsNothing);
    },
  );

  // A geometry question should leave the diagram and draft answer available.
  // The model draws a height annotation, and clearing it preserves the answer.
  testWidgets('text answers share the screen with the annotated board', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _TutorApi();
    await tester.pumpWidget(MaterialApp(home: ClassroomScreen(api: api)));
    await tester.pumpAndSettle();
    await _menu(tester, '数学练习');
    await _menu(tester, '手写和答题');
    await tester.enterText(find.widgetWithText(TextField, '请输入答案'), '32');
    await _menu(tester, '文字提问');
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('求下图中平行四边形的面积。').hitTestable(), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '输入你的问题'), '帮我看一下');
    await tester.tap(find.text('发送'));
    await tester.pump();
    api.pending.complete(const TutorReply('沿着橙色虚线找高。', BoardCue.height));
    await tester.pumpAndSettle();
    expect(find.text('沿着橙色虚线找高。').hitTestable(), findsOneWidget);
    expect(find.text('白板：垂直的高').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('清除老师标注'));
    await tester.pumpAndSettle();
    expect(find.text('白板：垂直的高'), findsNothing);
    expect(find.text('32'), findsOneWidget);
  });

  // Direct taps need no keys. They should select the measured edge, allow an
  // offline transformation, and stop showing the cue after changing exercise.
  testWidgets(
    'touching the bottom line and replaying a diagram works offline',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const WhaleClassroomApp());
      await tester.pumpAndSettle();
      await _menu(tester, '数学练习');
      await _menu(tester, '手写和答题');
      final rect = tester.getRect(find.byKey(const ValueKey('lesson-figure')));
      await tester.tapAt(rect.bottomCenter - const Offset(0, 43));
      await tester.pumpAndSettle();
      expect(find.text('白板：底边'), findsOneWidget);
      await tester.tap(find.byTooltip('清除老师标注'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('剪拼演示'));
      await tester.pumpAndSettle();
      expect(find.text('白板：图形演示'), findsOneWidget);
      await tester.tap(find.byTooltip('重播演示'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.tap(find.byTooltip('换一题'));
      await tester.pumpAndSettle();
      expect(find.text('白板：图形演示'), findsNothing);
      expect(find.text('剪拼演示'), findsOneWidget);
    },
  );

  // A smaller tablet can show the board above the tutor when portrait and
  // beside it when landscape. Changing exercises must invalidate late answers.
  testWidgets('portrait tutoring survives resizing and ignores a late answer', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
    });
    tester.view.physicalSize = const Size(640, 1024);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    final api = _TutorApi();
    await tester.pumpWidget(MaterialApp(home: ClassroomScreen(api: api)));
    await tester.pumpAndSettle();
    await _menu(tester, '数学练习');
    await _menu(tester, '文字提问');
    await tester.pumpAndSettle();
    final figure = find.byKey(const ValueKey('lesson-figure'));
    final question = find.widgetWithText(TextField, '输入你的问题');
    expect(
      tester.getRect(figure).bottom,
      lessThan(tester.getRect(question).top),
    );
    await tester.enterText(question, '哪条是高？');
    tester.view.physicalSize = const Size(1024, 640);
    tester.view.viewInsets = const FakeViewPadding(bottom: 248);
    await tester.pumpAndSettle();
    expect(
      tester.getRect(figure).right,
      lessThan(tester.getRect(question).left),
    );
    expect(find.text('哪条是高？'), findsOneWidget);
    await tester.tap(find.text('发送'));
    await tester.pump();
    await _menu(tester, '换一题');
    await tester.pumpAndSettle();
    api.pending.complete(const TutorReply('之前那一题', BoardCue.height));
    await tester.pumpAndSettle();
    expect(find.text('之前那一题'), findsNothing);
    expect(find.text('垂直的高'), findsNothing);
  });

  // Switch the actual classroom by voice, then lead the learner through two
  // hints, a slow replay, a retry and shutdown. Neither late audio nor a
  // teacher sentence may replace the child's selected exercise or answer.
  testWidgets(
    'speech replaces the exercise and narrates the visible hints and score',
    (tester) async {
      const audio = MethodChannel('classroom/voice/audio');
      const capture = MethodChannel('classroom/voice/capture');
      final messenger = tester.binding.defaultBinaryMessenger;
      final commands = <String>[];
      messenger.setMockMethodCallHandler(audio, (call) async {
        commands.add(call.method);
        return call.method == 'permission' ? true : null;
      });
      messenger.setMockMethodCallHandler(capture, (call) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(capture, null);
        messenger.setMockMethodCallHandler(audio, null);
      });
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        ModelProvider.doubao.storageKey: 'test',
      });
      final api = _TutorApi();
      await tester.pumpWidget(MaterialApp(home: ClassroomScreen(api: api)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('点我说话'));
      await tester.pump();
      await tester.tap(find.text('同意开启'));
      await tester.pumpAndSettle();
      final old = api.calls.single;
      old.reply(50);
      await tester.pump();
      final oldId = old.outgoing.last.session!;
      old.reply(150, id: oldId);
      await tester.pumpAndSettle();
      expect(find.text('我在听'), findsOneWidget);
      old.hear(oldId, ['来一道三角形面积题，', '底是十厘米，高是六厘米。']);
      old.reply(352, id: oldId, pcm: [42, 0]);
      old.reply(350, id: oldId, json: {'text': '现在看底边'});
      await tester.pumpAndSettle();
      expect(api.calls, hasLength(2));
      expect(commands, isNot(contains('play')));
      expect(find.text('求下图中三角形的面积。'), findsOneWidget);
      expect(find.text('底边'), findsNothing);
      final socket = api.calls.last;
      socket.reply(50);
      await tester.pump();
      final start = socket.outgoing.last;
      final id = start.session!;
      expect(id, isNot(oldId));
      final role = jsonDecode(
        utf8.decode(start.payload),
      )['dialog']['system_role'];
      expect(role, contains('底 10 cm，高 6 cm'));
      socket.reply(150, id: id);
      await tester.pumpAndSettle();
      expect(socket.outgoing.last.event, 300);
      expect(
        jsonDecode(utf8.decode(socket.outgoing.last.payload))['content'],
        '底是10厘米，高是6厘米。三角形的面积是多少？',
      );
      socket.reply(359, id: id);
      await tester.pumpAndSettle();
      expect(find.text('我在听'), findsOneWidget);
      // turn supplies the teacher's completion after each learner endpoint.
      Future<void> turn(String text) async {
        socket.hear(id, [text]);
        socket.reply(350, id: id, json: {'text': '来一道乘法题'});
        socket.reply(359, id: id);
        await tester.pumpAndSettle();
        expect(find.text('我在听'), findsOneWidget);
        expect(find.text('求下图中三角形的面积。'), findsOneWidget);
      }

      await turn('先给我一点提示。');
      expect(find.text('先找到底边，它有多长？'), findsOneWidget);
      await turn('换个讲法。');
      expect(find.textContaining('最下面的蓝线'), findsOneWidget);
      await turn('十厘米。');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('whale_guest_entries'), isNull);
      final phrase = tester
          .widget<Text>(find.byKey(const ValueKey('lesson-guide')))
          .data;
      expect(phrase, contains('橙色虚线'));
      final packets = socket.outgoing
          .where((f) => f.event == 500)
          .map((f) => jsonDecode(utf8.decode(f.payload)))
          .toList();
      expect(packets, hasLength(6));
      expect(packets[4], {'start': true, 'end': false, 'content': phrase});
      expect(packets[5], {'start': false, 'end': true, 'content': ''});
      await turn('在这道题上画个动画。');
      socket.hear(id, ['慢一点，再演示一遍']);
      socket.reply(359, id: id);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2300));
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.pumpAndSettle();
      await turn('恢复原图');
      await turn('答案是六十');
      expect(find.textContaining('再试一次'), findsOneWidget);
      await turn('我的答案是三十平方厘米。');
      expect(find.textContaining('答对啦'), findsOneWidget);
      final correct = socket.outgoing[socket.outgoing.length - 2];
      expect(correct.event, 500);
      expect(
        jsonDecode(utf8.decode(correct.payload))['content'],
        tester.widget<Text>(find.byKey(const ValueKey('lesson-guide'))).data,
      );
      final entry =
          (jsonDecode(prefs.getString('whale_guest_entries')!) as List).single;
      expect(entry['problem'], {'kind': 1, 'b': 10, 'h': 6});
      expect(entry['wrong'], 60);
      expect(entry['right'], isTrue);
      expect(api.calls, hasLength(2));
      socket.hear(id, ['下课']);
      await tester.pumpAndSettle();
      expect(find.text('点我说话'), findsOneWidget);
      expect(commands.last, 'stop');
    },
  );

  // The app can leave the foreground before Android returns microphone
  // permission. A late grant must never connect, record, or resume on its own.
  testWidgets('backgrounding cancels a pending microphone request', (
    tester,
  ) async {
    const audio = MethodChannel('classroom/voice/audio');
    final messenger = tester.binding.defaultBinaryMessenger;
    final grant = Completer<bool>();
    final commands = <String>[];
    messenger.setMockMethodCallHandler(audio, (call) async {
      commands.add(call.method);
      if (call.method == 'permission') return await grant.future;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(audio, null));
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.doubao.storageKey: 'test',
    });
    final api = _TutorApi();
    await tester.pumpWidget(MaterialApp(home: ClassroomScreen(api: api)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('点我说话'));
    await tester.pump();
    await tester.tap(find.text('同意开启'));
    await tester.pump();
    expect(commands, ['permission']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    grant.complete(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(commands, ['permission', 'stop']);
    expect(api.calls, isEmpty);
    expect(find.text('点我说话'), findsOneWidget);
  });

  // A child answers the teacher's question about one edge during guided
  // practice. Only an answer to the whole exercise belongs in the notebook.
  testWidgets(
    'spoken hints accept measurements separately from final answers',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await tester.pumpWidget(const WhaleClassroomApp());
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      // voice reads the rebuilt lesson after each spoken change of exercise.
      VoiceToggle voice() =>
          tester.widget<VoiceToggle>(find.byType(VoiceToggle));
      // say delivers a completed utterance and waits for the board to display
      // its response. The return value is the phrase selected for playback.
      Future<String?> say(String text) async {
        final reaction = voice().onSpeech!(text);
        await tester.pumpAndSettle();
        return reaction?.phrase;
      }

      await say('来一道长是十二厘米宽是六厘米的长方形面积题');
      final rect = voice().lesson.board!;
      expect(rect.toJson(), {'kind': 2, 'b': 12, 'h': 6});
      expect(await say('给个提示'), rect.guides.first.text);
      expect(await say('换个讲法'), rect.guides.first.alternative);
      expect(await say('再说一遍'), rect.guides.first.alternative);
      expect(await say('五厘米'), startsWith('再看看'));
      expect(await say('长是十二厘米'), contains(rect.guides[1].text));
      expect(await say('六'), contains(rect.guides.last.text));
      expect(voice().lesson.board, same(rect));
      expect(prefs.getString('whale_guest_entries'), isNull);
      await say('上一步');
      expect(await say('我的答案是七十一'), contains('再试一次'));
      expect(await say('七十二'), contains('答对啦'));
      await say('下一题');
      expect(voice().lesson.board!.toJson(), isNot(rect.toJson()));
      await say('复习错题');
      expect(voice().lesson.board!.toJson(), rect.toJson());
      await say('收藏这道题');
      final entry =
          (jsonDecode(prefs.getString('whale_guest_entries')!) as List).single;
      expect(entry['saved'], isTrue);
      expect(entry['wrong'], 71);
      expect(entry['right'], isTrue);
    },
  );

  // A spoken animal story should replace the board and start pouncing before
  // the teacher reconnects. The first two hints check group counts without
  // grading, and only an explicit remaining-mouse answer enters the notebook.
  testWidgets('spoken cat and mouse story animates and grades the remainder', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(1024, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const WhaleClassroomApp());
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    // voice reads the rebuilt lesson after each spoken change of exercise.
    VoiceToggle voice() => tester.widget<VoiceToggle>(find.byType(VoiceToggle));
    // say delivers one completed utterance and returns the phrase selected for
    // playback. Waiting for animations to finish keeps assertions deterministic.
    Future<String?> say(String text) async {
      final reaction = voice().onSpeech!(text);
      await tester.pumpAndSettle();
      return reaction?.phrase;
    }

    voice().onSpeech!('五只小猫，还有十只老鼠，每只猫吃了一只老鼠');
    await tester.pump();
    expect(voice().lesson.board!.toJson(), {'kind': 12, 'b': 5, 'h': 10});
    expect(voice().lesson.board!.answer, 5);
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pumpAndSettle();
    expect(find.text('小猫抓老鼠'), findsOneWidget);
    expect(prefs.getString('whale_guest_entries'), isNull);

    expect(await say('先给我一点提示'), contains('左边有几只小猫'));
    expect(await say('五只'), contains('右边一共有几只老鼠'));
    final stepReaction = voice().onSpeech!('十只') as VoiceReaction;
    expect(stepReaction.phrase, contains('还剩几只老鼠'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pumpAndSettle();
    expect(prefs.getString('whale_guest_entries'), isNull);

    expect(await say('还剩四只'), contains('再试一次'));
    expect(await say('还剩五只'), contains('答对啦'));
    expect(voice().lesson.board!.toJson(), {'kind': 12, 'b': 5, 'h': 10});
    final entry =
        (jsonDecode(prefs.getString('whale_guest_entries')!) as List).single;
    expect(entry['problem'], {'kind': 12, 'b': 5, 'h': 10});
    expect(entry['wrong'], 4);
    expect(entry['right'], isTrue);

    await say('再抓一次');
    expect(find.text('小猫抓老鼠'), findsOneWidget);
    expect(await say('下一题'), isNull);
    expect(voice().lesson.board!.kind, 12);
    expect(
      voice().lesson.board!.toJson(),
      isNot({'kind': 12, 'b': 5, 'h': 10}),
    );
  });

  // Drive each exercise through the same classroom callback as the voice
  // switch. The default tablet view keeps the entire diagram above the microphone
  // during hints, animations and changes of subject, with no answer form open.
  testWidgets('all exercise families render and animate in voice-only mode', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(720, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const WhaleClassroomApp());
    await tester.pumpAndSettle();
    // voice obtains the current classroom callback after each parent rebuild.
    VoiceToggle voice() => tester.widget<VoiceToggle>(find.byType(VoiceToggle));
    for (final (index, name) in lessonTopics.indexed) {
      voice().onSpeech!('我想练习$name');
      await tester.pumpAndSettle();
      final current = voice().lesson.board!;
      expect(current.kind, index, reason: name);
      for (final (step, guide) in current.guides.indexed) {
        // A generated story already starts its catch animation, so ask for the
        // first hint explicitly before advancing through the remaining steps.
        voice().onSpeech!(step == 0 ? '先给我一点提示' : '下一步');
        await tester.pumpAndSettle();
        expect(find.text(guide.text), findsOneWidget);
      }
      voice().onSpeech!('播放动画');
      await tester.pumpAndSettle();
      expect(voice().lesson.board, same(current));
      expect(
        tester.getRect(find.byKey(const ValueKey('lesson-figure'))).bottom,
        lessThan(tester.getRect(find.text('点我说话')).top),
      );
      expect(find.byType(TextField), findsNothing);
    }
    voice().onSpeech!('回到上一题');
    await tester.pumpAndSettle();
    expect(voice().lesson.board!.kind, 11);
    voice().onSpeech!('换到科学');
    await tester.pumpAndSettle();
    expect(voice().lesson.board, isNull);
    voice().onSpeech!('来道乘法题');
    await tester.pumpAndSettle();
    expect(voice().lesson.board!.kind, 9);
  });

  // Simulate both binary handshakes, a captured PCM frame and a spoken reply.
  // Server detection should pause uploads during playback and resume them automatically.
  testWidgets(
    'hands-free voice highlights the board and resumes after speaker drain',
    (tester) async {
      const audio = MethodChannel('classroom/voice/audio');
      const capture = MethodChannel('classroom/voice/capture');
      final messenger = tester.binding.defaultBinaryMessenger;
      final socket = _VoiceSocket();
      final commands = <String>[];
      final captureCommands = <String>[];
      final cues = <BoardCue>[];
      final drain = Completer<void>();
      final played = <int>[];
      messenger.setMockMethodCallHandler(capture, (call) async {
        captureCommands.add(call.method);
        return null;
      });
      messenger.setMockMethodCallHandler(audio, (call) async {
        commands.add(call.method);
        if (call.method == 'permission') return true;
        if (call.method == 'play') played.addAll(call.arguments as Uint8List);
        if (call.method == 'drain') await drain.future;
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(capture, null);
        messenger.setMockMethodCallHandler(audio, null);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VoiceToggle(
              openVoice: () async => socket,
              lesson: const LessonContext(
                SchoolSubject.math,
                5,
                problem: LessonProblem(kind: 0, base: 8, height: 4),
              ),
              configured: true,
              onCue: cues.add,
            ),
          ),
        ),
      );
      await tester.tap(find.text('点我说话'));
      await tester.pump();
      await tester.tap(find.text('同意开启'));
      await tester.pump();
      expect(socket.outgoing.single.event, 1);
      expect(find.text('开始说话'), findsNothing);
      socket.reply(50, id: 'test-provider-connection');
      await tester.pump();
      final start = socket.outgoing.last;
      expect(start.event, 100);
      final sessionId = start.session!;
      final settings = jsonDecode(utf8.decode(start.payload));
      expect(settings['dialog']['system_role'], contains('平行四边形'));
      expect(settings['dialog']['extra']['model'], '1.2.1.1');
      expect(settings['dialog']['extra']['input_mod'], 'keep_alive');
      expect(settings['dialog']['extra']['enable_music'], isFalse);
      expect(settings['asr']['audio_info'], {
        'format': 'pcm',
        'sample_rate': 16000,
        'channel': 1,
      });
      expect(settings['tts']['audio_config'], {
        'format': 'pcm_s16le',
        'sample_rate': 24000,
        'channel': 1,
      });
      socket.reply(150, id: 'other-session');
      await tester.pump();
      expect(find.text('开始说话'), findsNothing);
      socket.reply(150, id: sessionId);
      await tester.pumpAndSettle();
      expect(commands, ['permission', 'startCapture']);
      expect(find.text('我在听'), findsOneWidget);
      expect(find.text('说完了'), findsNothing);
      await messenger.handlePlatformMessage(
        capture.name,
        const StandardMethodCodec().encodeSuccessEnvelope(
          Uint8List.fromList([1, 0]),
        ),
        (_) {},
      );
      await tester.pump();
      expect(socket.outgoing.last.event, 200);
      expect(socket.outgoing.last.session, sessionId);
      expect(socket.outgoing.last.payload, [1, 0]);
      socket.reply(
        451,
        id: sessionId,
        json: {
          'results': [
            {'text': '哪条是高？', 'is_interim': false},
          ],
        },
      );
      socket.reply(459, id: sessionId);
      socket.reply(350, id: sessionId, json: {'text': '这条线垂直于底边。'});
      socket.reply(352, id: 'other-session', pcm: [7, 0]);
      socket.reply(352, id: sessionId, pcm: [9, 0]);
      socket.reply(359, id: sessionId);
      await tester.pump();
      await tester.pump();
      expect(played, [9, 0]);
      expect(cues, [BoardCue.height]);
      expect(commands, ['permission', 'startCapture', 'play', 'drain']);
      expect(find.text('小鲸在讲'), findsOneWidget);
      await messenger.handlePlatformMessage(
        capture.name,
        const StandardMethodCodec().encodeSuccessEnvelope(
          Uint8List.fromList([3, 0]),
        ),
        (_) {},
      );
      await tester.pump();
      expect(socket.outgoing.map((frame) => frame.event), [1, 100, 200]);
      drain.complete();
      await tester.pumpAndSettle();
      expect(captureCommands, ['listen']);
      expect(find.text('我在听'), findsOneWidget);
      await messenger.handlePlatformMessage(
        capture.name,
        const StandardMethodCodec().encodeSuccessEnvelope(
          Uint8List.fromList([5, 0]),
        ),
        (_) {},
      );
      await tester.pump();
      expect(socket.outgoing.last.payload, [5, 0]);
      // A vague follow-up can use a teacher sentence when the learner's question contains no recognizable diagram features.
      socket.reply(
        451,
        id: sessionId,
        json: {
          'results': [
            {'text': '斜边', 'is_interim': true},
          ],
        },
      );
      socket.reply(459, id: sessionId);
      socket.reply(350, id: sessionId, json: {'text': '现在看图中的底边。'});
      socket.reply(359, id: sessionId);
      await tester.pumpAndSettle();
      expect(cues, [BoardCue.height, BoardCue.base]);
      await tester.tap(find.text('我在听'));
      await tester.pump();
      expect(find.text('点我说话'), findsOneWidget);
      expect(captureCommands, ['listen', 'cancel']);
      expect(commands.last, 'stop');
      expect(socket.outgoing.map((frame) => frame.event), [
        1,
        100,
        200,
        200,
        102,
        2,
      ]);
    },
  );

  // A child can circle part of the picture and then say what to change. The
  // marks leave the stage as soon as the request that carries them starts, and
  // they reach the director as scene coordinates and as a marked picture.
  testWidgets('marks travel with the next spoken turn', (tester) async {
    const snapshot = MethodChannel('classroom/stage/snapshot');
    final messenger = tester.binding.defaultBinaryMessenger;
    final rendered = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(snapshot, (call) async {
      rendered.add(Map<Object?, Object?>.from(call.arguments as Map));
      return Uint8List.fromList([1, 2, 3]);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(snapshot, null));
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
    });
    tester.view.physicalSize = const Size(1024, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const scene = ShowScene(
      title: '月亮和小兔子',
      narration: '月亮挂在树梢上。',
      svg:
          '<svg viewBox="0 0 800 450"><circle cx="600" cy="100" r="48" fill="#FFE08A"/></svg>',
    );
    final api = _ShowApi([scene, scene]);
    await tester.pumpWidget(
      MaterialApp(
        home: ClassroomScreen(
          api: api,
          stageBuilder: (context, scene) =>
              const ColoredBox(color: Colors.white),
        ),
      ),
    );
    await tester.pumpAndSettle();
    VoiceToggle voice() => tester.widget<VoiceToggle>(find.byType(VoiceToggle));
    voice().onSpeech!('讲一个月亮和小兔子的故事');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('mark-start')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('mark-start')));
    await tester.pumpAndSettle();
    expect(find.text('圈出想改的地方，再告诉小鲸'), findsOneWidget);
    final rect = tester.getRect(find.byType(StageMarksLayer));
    await tester.dragFrom(
      rect.topLeft + const Offset(120, 90),
      const Offset(80, 60),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('mark-undo')), findsOneWidget);

    // The next turn carries the marks, so the director is asked without a classification.
    // The gate for this second request keeps the stage busy until the test ends it.
    api.gates.addAll([Completer<ShowScene>(), Completer<ShowScene>()]);
    expect(voice().onSpeech!('把这里换成太阳'), isNull);
    // The marked picture is rendered first, so the request starts a few frames later.
    for (var frame = 0; frame < 6 && api.calls.length < 2; frame++) {
      await tester.pump();
    }
    // One more frame shows the busy stage the started request produced.
    await tester.pump();
    expect(api.asked, hasLength(1));
    expect(api.calls, hasLength(2));
    final marks = api.calls.last.marks!;
    expect(marks.length, 1);
    final fit = StageFit.of(const SvgViewBox(0, 0, 800, 450), rect.size);
    expect(marks.strokes.single.first, fit.toScene(const Offset(120, 90)));
    expect(api.calls.last.snapshot, Uint8List.fromList([1, 2, 3]));
    expect(rendered.single['width'], 800);
    expect(rendered.single['height'], 450);
    expect(rendered.single['html'], contains('child-marks'));
    // The marks and their tools leave the stage once the request has started.
    expect(find.byKey(const ValueKey('mark-undo')), findsNothing);
    expect(find.byKey(const ValueKey('stage-busy')), findsOneWidget);
    api.gates.last.complete(scene);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stage-busy')), findsNothing);
    expect(find.byKey(const ValueKey('mark-start')), findsOneWidget);
  });

  // A director request that fails says why on the stage and keeps the
  // microphone available, so the child can simply ask again.
  testWidgets('a failed picture request explains itself on the stage', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
    });
    tester.view.physicalSize = const Size(1024, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const scene = ShowScene(
      title: '小兔子',
      narration: '小兔子来了。',
      svg:
          '<svg viewBox="0 0 800 450"><circle cx="200" cy="180" r="36"/></svg>',
    );
    final api = _ShowApi([
      scene,
    ], error: const ApiException('动画没有生成完整，请换一种说法再试一次。'));
    await tester.pumpWidget(
      MaterialApp(
        home: ClassroomScreen(
          api: api,
          stageBuilder: (context, scene) =>
              const ColoredBox(color: Colors.white),
        ),
      ),
    );
    await tester.pumpAndSettle();
    VoiceToggle voice() => tester.widget<VoiceToggle>(find.byType(VoiceToggle));
    voice().onSpeech!('讲一个小兔子的故事');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stage-failure')), findsOneWidget);
    expect(find.text('动画没有生成完整，请换一种说法再试一次。'), findsOneWidget);
    expect(find.text('点我说话'), findsOneWidget);
    await tester.tap(find.byTooltip('知道了'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stage-failure')), findsNothing);
  });

  // With a saved DeepSeek key the settings dialog lists the models the key can
  // use and stores the chosen model, thinking level and interruption switch.
  testWidgets('settings choose a fetched model and thinking level', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      ModelProvider.deepSeek.storageKey: 'test',
    });
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(home: ClassroomScreen(api: _SettingsApi())),
    );
    await tester.pumpAndSettle();
    await _menu(tester, '模型密钥设置');
    await tester.pumpAndSettle();
    expect(find.text('已获取 2 个模型。'), findsOneWidget);
    final picker = find.byKey(const ValueKey('model-choice'));
    await tester.ensureVisible(picker);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('DeepSeek-V4-Pro（deepseek-v4-pro）').last);
    await tester.pumpAndSettle();
    final effort = find.byKey(const ValueKey('effort-choice'));
    await tester.ensureVisible(effort);
    await tester.tap(find.descendant(of: effort, matching: find.text('高')));
    await tester.pumpAndSettle();
    final bargeIn = find.byKey(const ValueKey('barge-in'));
    await tester.ensureVisible(bargeIn);
    await tester.tap(bargeIn);
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('whale_model'), 'deepseek-v4-pro');
    expect(prefs.getString('whale_effort'), 'high');
    expect(prefs.getBool('whale_barge_in'), isTrue);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    // The classroom uses the stored choices for the next voice session.
    expect(
      tester.widget<VoiceToggle>(find.byType(VoiceToggle)).bargeIn,
      isTrue,
    );
  });
}
