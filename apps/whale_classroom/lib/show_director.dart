import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'classroom_api.dart';
import 'show_intent.dart';
import 'show_scene.dart';
import 'stage_marks.dart';

// show_director.dart runs scene generation as a background job that never
// waits on the conversation. A spoken turn is classified first, and only a
// turn that asks for a new or changed picture starts a director request; the
// voice teacher answers either way. While the request runs the classroom shows
// the stage as busy, and a newer picture request replaces the running one, so
// the child always gets the picture they asked for last.
//
// The director owns the installed scene, its short continuity history and the
// transport of the running request. It reports every state change through
// onChanged and each installed scene through onScene, which lets the
// classroom keep its own widgets and queue the narration.

// ShowDirector owns the current scene and the one background job that may be
// replacing it.
class ShowDirector {
  // ShowDirector needs the provider client and two classroom callbacks.
  ShowDirector({
    required this.api,
    required this.grade,
    required this.onChanged,
    required this.onScene,
  });

  final ClassroomApi api; // Provider client used for classification and scenes.
  int grade; // Reading level sent with every director request.
  final VoidCallback
  onChanged; // Called whenever scene, busy or failure change.
  final ValueChanged<ShowScene> onScene; // Called once per installed scene.

  ShowScene? _scene; // Scene currently on the stage.
  bool _busy = false; // Whether a director request is running.
  String? _failure; // Reason the last finished request produced no scene.
  List<Map<String, String>> _history = <Map<String, String>>[];
  http.Client? _client; // Transport of the running request.
  int _job = 0; // Identifies the request whose result may still be installed.
  int _epoch = 0; // Identifies the stage state a classification belongs to.

  ShowScene? get scene => _scene;
  bool get busy => _busy;
  String? get failure => _failure;

  // handle understands one spoken turn and starts a picture request when the
  // turn asks for one. Marks the child drew always reach the director, because
  // pointing at the picture is itself a request about it. The returned intent
  // says what was decided, which the classroom uses for its own feedback.
  Future<ShowIntent> handle(
    String text, {
    StageMarks marks = StageMarks.empty,
    Future<Uint8List?> Function()? snapshot,
  }) async {
    final epoch = _epoch;
    final previous = _scene;
    ShowIntent intent;
    Uint8List? picture;
    if (marks.isNotEmpty) {
      intent = previous == null ? ShowIntent.draw : ShowIntent.edit;
      picture = await snapshot?.call();
    } else {
      intent =
          await api.classifyIntent(
            request: text,
            hasScene: previous != null,
            title: previous?.title,
          ) ??
          ShowIntent.guess(text, hasScene: previous != null);
    }
    // A stage cleared while this turn was being understood no longer wants a picture for it.
    if (epoch != _epoch) return intent;
    if (intent != ShowIntent.chat) {
      await _draw(text, previous, marks, picture);
    }
    return intent;
  }

  // _draw runs one director request to completion. Starting it invalidates the
  // request still running and closes its transport, so a late answer from an
  // older request can neither replace the newer scene nor keep the stage busy.
  // The stage stays busy until this request's own result, its failure or a
  // newer request decides otherwise.
  Future<void> _draw(
    String text,
    ShowScene? previous,
    StageMarks marks,
    Uint8List? picture,
  ) async {
    final job = ++_job;
    _client?.close();
    final client = _client = http.Client();
    final history = List<Map<String, String>>.of(_history);
    _busy = true;
    _failure = null;
    onChanged();
    try {
      final scene = await api.createShow(
        request: text,
        grade: grade,
        history: history,
        previous: previous,
        marks: marks.isEmpty ? null : marks,
        snapshot: picture,
        client: client,
      );
      if (job != _job) return;
      _history = [
        ..._history,
        {'role': 'user', 'content': text},
        {'role': 'assistant', 'content': '《${scene.title}》：${scene.narration}'},
      ];
      // The director receives at most four prior exchanges to stay compact and cheap.
      if (_history.length > 8) {
        _history = _history.sublist(_history.length - 8);
      }
      _scene = scene;
      _busy = false;
      _client = null;
      onChanged();
      onScene(scene);
    } on ApiException catch (error) {
      if (job != _job) return;
      _busy = false;
      _client = null;
      _failure = error.message;
      onChanged();
    } catch (_) {
      if (job != _job) return;
      _busy = false;
      _client = null;
      _failure = '刚才没画出来，请换个说法再试一次。';
      onChanged();
    } finally {
      client.close();
    }
  }

  // cancel stops the running request and leaves the installed scene in place.
  void cancel() {
    _job++;
    _client?.close();
    _client = null;
    if (!_busy) return;
    _busy = false;
    onChanged();
  }

  // clear stops the running request and returns the stage to its empty state.
  void clear() {
    _epoch++;
    _job++;
    _client?.close();
    _client = null;
    _busy = false;
    _failure = null;
    _scene = null;
    _history = <Map<String, String>>[];
    onChanged();
  }

  // dismissFailure hides the last failure message without changing the scene.
  void dismissFailure() {
    if (_failure == null) return;
    _failure = null;
    onChanged();
  }

  // dispose abandons a running request without notifying a classroom that may
  // already be gone.
  void dispose() {
    _epoch++;
    _job++;
    _client?.close();
    _client = null;
  }
}
