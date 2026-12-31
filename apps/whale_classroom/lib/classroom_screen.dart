import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'classroom_api.dart';
import 'classroom_settings.dart';
import 'lesson.dart';
import 'lesson_speech.dart';
import 'model_settings.dart';
import 'show_director.dart';
import 'show_scene.dart';
import 'stage_marks.dart';
import 'stage_snapshot.dart';
import 'svg_stage.dart';
import 'voice_dialog.dart';

// classroom_screen.dart coordinates the native tablet layout, a deterministic
// mathematics board, on-device records and optional text and voice tutoring. Android controls
// and gesture handling are native Flutter widgets, so the app has no browser
// toolbar or hosted web dependency. Tutoring uses the current lesson context
// and the child's chosen input. The text panel and voice switch share the
// classroom with the exercise. Both can point to parts of a diagram from the
// validated catalog. The selected subject and records stay on the device.
//
// The first view pairs a question with a diagram and a microphone. The family
// menu holds optional manual controls and the notebook. Speech, pen input and
// the tutor use the same exercise; replacing it clears guidance and drafts.
// Whiteboard strokes are stored relative to the figure and painted above the
// lesson diagram. Erasing removes the latest stroke, while the deterministic
// checker records the original wrong answer for later review.
//
// A generated scene is different: the spoken turn is answered by the voice
// teacher at once, and a turn that asks for a new or changed picture starts a
// background director request. The stage shows that request as busy and keeps
// the microphone live; a finished scene replaces the stage and queues its
// narration. Marks the child draws on the stage travel with the next turn to
// the director, as coordinates and, when the model can read images, as a
// picture of the marked scene.

// ClassroomScreen provides the main native learning experience and all family actions.
class ClassroomScreen extends StatefulWidget {
  // ClassroomScreen uses the direct provider client unless a test supplies one.
  // A stage builder can replace the WebView renderer for layout tests.
  const ClassroomScreen({
    super.key,
    this.api = ClassroomApi.instance,
    this.stageBuilder,
  });

  final ClassroomApi api; // Direct provider client.
  final SceneStageBuilder? stageBuilder; // Optional generated-scene renderer.

  @override
  State<ClassroomScreen> createState() => _ClassroomScreenState();
}

// _ClassroomScreenState owns the active exercise, local notebook and tablet navigation.
class _ClassroomScreenState extends State<ClassroomScreen> {
  // _api provides direct tutors and the classroom's local credential store.
  ClassroomApi get _api => widget.api;
  final TextEditingController _answer = TextEditingController();
  SchoolSubject _subject = SchoolSubject.math; // Selected school subject.
  bool _llmReady = false; // Local DeepSeek key presence.
  bool _voiceReady = false; // Local Doubao key presence.
  bool _settingsOpen = false; // Pauses voice for credential editing.
  List<Map<String, dynamic>> _entries = <Map<String, dynamic>>[];
  LessonProblem _problem = const LessonProblem(kind: 0, base: 8, height: 4);
  // The app opens on an empty conversation stage; local mathematics is opt-in.
  bool _mathActive = false;
  ShowScene? get _showScene =>
      _director.scene; // Latest AI-authored SVG show on the open stage.
  late final ShowDirector
  _director; // Background scene generation for the stage.
  final _announcer =
      VoiceAnnouncer(); // Narrations waiting for the voice session.
  ClassroomSettings _settings =
      ClassroomSettings.defaults; // Local provider choices.
  StageMarks _marks = StageMarks.empty; // Child's marks over the current scene.
  bool _marking = false; // Whether a drag on the stage draws a mark.
  int _page = 0;
  int _grade = 5;
  String _feedback = '';
  bool? _correct;
  bool _loading = true;
  String _tool = 'pointer';
  List<List<Offset>> _ink = <List<Offset>>[];
  List<Offset> _activeStroke = <Offset>[];
  Offset? _rulerStart;
  bool _tutorOpen = false; // Inline text panel visibility.
  bool _manual = false; // Optional keyboard and pen.
  Difficulty _level = Difficulty.normal; // Current exercise difficulty.
  LessonProblem? _previous; // Last displayed exercise.
  int _reviewIndex = 0; // Next spoken mistake review.
  int _guideIndex = -1; // No hint selected initially.
  // _stepAnswer belongs only to the most recent spoken question about a
  // measurement. Highlighting an edge alone never changes how answers are graded.
  int? _stepAnswer;
  bool _slow = false; // Extended drawing animation.
  String _caption = ''; // One visible teaching prompt.
  final _shell = GlobalKey<ScaffoldState>(); // Family menu controller.
  BoardCue? _cue; // Teacher's current board annotation.
  int _cueRevision = 0; // Replays repeated visual instructions.
  final _boardAnchor = GlobalKey(); // Scroll target for new cues.

  @override
  void initState() {
    super.initState();
    _director = ShowDirector(
      api: _api,
      grade: _grade,
      onChanged: _directorChanged,
      onScene: _sceneInstalled,
    );
    _initialize();
  }

  @override
  void dispose() {
    _director.dispose();
    _announcer.dispose();
    _answer.dispose();
    super.dispose();
  }

  // _initialize opens the classroom using local preferences, even when the
  // credential store is unavailable. Neither provider is contacted at startup.
  Future<void> _initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final grade = prefs.getInt('whale_grade');
    final subject = prefs.getString('whale_subject');
    final settings = await ClassroomSettings.load();
    await _loadGuestEntries();
    if (!mounted) return;
    setState(() {
      if (grade != null && grade >= 1 && grade <= 6) _grade = grade;
      _subject =
          SchoolSubject.values
              .where((value) => value.name == subject)
              .firstOrNull ??
          SchoolSubject.math;
      _settings = settings;
      _loading = false;
    });
    _director.grade = _grade;
    try {
      await _api.removeLegacyConnection();
    } catch (_) {
      // The old account is never used by this app, so migration failure must not block lessons or new keys.
    }
    await _refreshKeyStatus();
  }

  // _refreshKeyStatus displays key presence without contacting either provider.
  Future<void> _refreshKeyStatus() async {
    try {
      final status = await Future.wait(ModelProvider.values.map(_api.hasKey));
      if (mounted) {
        setState(() {
          _llmReady = status[0];
          _voiceReady = status[1];
        });
      }
    } on ApiException catch (error) {
      _say(error.message);
    }
  }

  // _loadGuestEntries restores practice records that belong only to this tablet.
  Future<void> _loadGuestEntries() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('whale_guest_entries') ?? '[]';
    try {
      final decoded = jsonDecode(stored);
      if (!mounted) return;
      setState(() {
        _entries = decoded is List
            ? decoded
                  .whereType<Map>()
                  .map((row) => Map<String, dynamic>.from(row))
                  .toList()
            : <Map<String, dynamic>>[];
      });
    } on FormatException {
      await prefs.remove('whale_guest_entries');
    }
  }

  // _storeGuestEntries persists one locally owned notebook snapshot after a guest action.
  Future<void> _storeGuestEntries(List<Map<String, dynamic>> entries) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('whale_guest_entries', jsonEncode(entries));
    if (mounted) setState(() => _entries = entries);
  }

  // _say presents a short status message without interrupting the current lesson.
  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
  }

  // _showSettings opens local credentials with automatic listening turned off.
  // Returning from settings reloads the model choices and refreshes provider
  // availability but leaves the microphone off until the learner explicitly
  // toggles it again.
  Future<void> _showSettings() async {
    setState(() => _settingsOpen = true);
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => ModelSettings(api: _api),
      );
      final settings = await ClassroomSettings.load();
      if (!mounted) return;
      setState(() => _settings = settings);
      await _refreshKeyStatus();
    } finally {
      if (mounted) setState(() => _settingsOpen = false);
    }
  }

  // _lessonContext captures the selected subject, opt-in math board or active
  // AI-generated show. A show takes precedence so the teacher always describes
  // the animation the child can currently see.
  LessonContext get _lessonContext => LessonContext(
    _subject,
    _grade,
    problem: _subject == SchoolSubject.math && _mathActive && _showScene == null
        ? _problem
        : null,
    show: _showScene,
  );

  // _applyCue updates the active diagram without changing the stored exercise.
  // A new revision replays a repeated cue. The corresponding guide index lets
  // the learner continue from a line they selected directly. Only an explicit
  // stepAnswer reserves the next number for an intermediate prompt.
  void _applyCue(
    BoardCue cue, {
    bool slow = false,
    String? caption,
    int? stepAnswer,
  }) {
    if (_page != 0 || !BoardCue.available(_lessonContext.board).contains(cue)) {
      return;
    }
    setState(() {
      _cue = cue;
      _guideIndex = _problem.guides.indexWhere((g) => g.cue == cue);
      _stepAnswer = stepAnswer;
      _caption = caption ?? (cue == BoardCue.demo ? '' : cue.label);
      _slow = slow;
      _cueRevision++;
    });
    final target = _boardAnchor.currentContext;
    if (target != null) {
      Scrollable.ensureVisible(
        target,
        duration: const Duration(milliseconds: 220),
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    }
  }

  // _showGuide selects an instruction and speaks exactly the displayed words.
  // Stepping beyond either end repeats the nearest guide, so continuing from
  // the last step never reveals a numeric solution. When the learner asks for
  // another explanation, alternate between the two phrasings for this step.
  // Both use the same drawing and expected response, permitting a child to
  // answer just the intermediate question without creating a notebook entry.
  VoiceReaction _showGuide(
    int requested, {
    bool slow = false,
    bool rephrase = false,
    String prefix = '',
  }) {
    final guides = _problem.guides;
    final guide = guides[requested.clamp(0, guides.length - 1)];
    final alternative = rephrase && !_caption.endsWith(guide.alternative);
    final phrase = '$prefix${alternative ? guide.alternative : guide.text}';
    _applyCue(
      guide.cue,
      slow: slow,
      caption: phrase,
      stepAnswer: guide.expected,
    );
    return VoiceReaction(phrase);
  }

  // _onSpeech chooses between the open AI stage and the opt-in deterministic
  // math board for one completed utterance. On the open stage the voice
  // teacher always answers the turn, and a turn that asks for a new or changed
  // picture is handed to the background director without delaying that answer.
  // Closing voice and reviewing saved mistakes remain local controls. Without
  // the DeepSeek key, explicit picture requests are explained and explicit
  // math requests still open the offline board.
  VoiceReaction? _onSpeech(String text) {
    if (_page != 0 || _settingsOpen) return null;
    final order = LessonOrder.parse(
      text,
      _lessonContext,
      _level,
      pendingMeasurement: _stepAnswer == null ? null : _cue,
    );
    if (order is SimpleOrder && order.action == SimpleAction.stop) {
      return const VoiceReaction.stop();
    }
    final reviewing =
        order is SimpleOrder && order.action == SimpleAction.review;
    if (_showScene != null || !_mathActive) {
      if (reviewing) return _performOrder(order);
      if (_llmReady) {
        _startShowTurn(text);
        return null;
      }
      if (order == null) {
        return _showScene == null && _isGenerativeRequest(text)
            ? const VoiceReaction(
                '想看动画或听故事，请家长先在“更多 → 模型密钥设置”里填写 DeepSeek API Key。',
              )
            : null;
      }
      return _performOrder(order);
    }
    if (order == null) {
      if (_llmReady && _isGenerativeRequest(text)) _startShowTurn(text);
      return null;
    }
    return _performOrder(order);
  }

  // _isGenerativeRequest recognizes explicit story or animation requests made
  // while a math board is active. Ordinary explanations remain with the math
  // teacher so a lesson question never replaces the board unexpectedly.
  bool _isGenerativeRequest(String text) => RegExp(
    r'故事|童话|绘本|动画|生成|帮我画|画一[个只条幅]|画个|演一[个段下]|讲一[个段篇]|讲[个段].{0,8}(小|兔|猫|狗|熊|公主|恐龙|月亮|星星)',
  ).hasMatch(text);

  // _startShowTurn hands one spoken turn to the background director. Marks the
  // child drew go with it, together with a picture of the marked stage when
  // the platform can render one. An unread narration is dropped, because a
  // newer picture is about to replace the scene it described.
  void _startShowTurn(String text) {
    final marks = _marks;
    final scene = _showScene;
    _announcer.cancel();
    unawaited(
      _director.handle(
        text,
        marks: marks,
        snapshot: scene == null
            ? null
            : () => StageSnapshot.capture(scene, marks),
      ),
    );
  }

  // _directorChanged mirrors a director state change into the classroom. Marks
  // leave the stage when a request that carries them starts, which tells the
  // child that they were sent.
  void _directorChanged() {
    if (!mounted) return;
    setState(() {
      if (_director.busy) {
        _marks = StageMarks.empty;
        _marking = false;
      }
    });
  }

  // _sceneInstalled leaves the math board for a finished scene and queues its
  // narration for the live voice session. A narration is not queued while the
  // classroom is closed or settings are open, because no session would read it
  // before it went stale.
  void _sceneInstalled(ShowScene scene) {
    if (!mounted) return;
    setState(() {
      _mathActive = false;
      _cue = null;
      _caption = '';
      _feedback = '';
      _correct = null;
      _guideIndex = -1;
      _stepAnswer = null;
      _manual = false;
      _tutorOpen = false;
    });
    if (_page == 0 && !_settingsOpen) _announcer.queue(scene.narration);
  }

  // _performOrder applies one parsed local classroom action. Local changes are
  // visible before the voice switch decides whether to replace the provider
  // session. In-place hints stay on the current question and can provide an
  // exact phrase for synthesis. A regular question leaves narration to the
  // teacher. Only explicit answers pass through the shared grader and notebook.
  VoiceReaction? _performOrder(LessonOrder? order) {
    switch (order) {
      case null:
        return null;
      case ExerciseOrder():
        _level = order.level;
        _replaceProblem(order.problem);
        if (order.focus case final cue?) _applyCue(cue);
        return const VoiceReaction.replace();
      case SubjectOrder():
        if (order.subject == _subject) {
          return VoiceReaction('我们正在学${_subject.label}。');
        }
        unawaited(_setSubject(order.subject));
        return const VoiceReaction.replace();
      case DrawOrder():
        final cue =
            order.cue ??
            _cue ??
            (_problem.story ? BoardCue.pounce : BoardCue.demo);
        final caption = order.cue == null && _cue != null && _caption.isNotEmpty
            ? _caption
            : null;
        // Replaying the last step repeats its question. A different drawing
        // clears the pending measurement before accepting another spoken number.
        _applyCue(
          cue,
          slow: order.slow,
          caption: caption,
          stepAnswer: caption == null ? null : _stepAnswer,
        );
        return VoiceReaction(caption);
      case HintOrder():
        return _showGuide(
          order.index ?? (_guideIndex + order.delta),
          slow: order.slow,
          rephrase: order.rephrase,
        );
      case AnswerOrder():
        // A bare length can answer the prompt immediately above the microphone.
        // When a triangle's height is two, the base and area have the same
        // numeric value. Prefer the pending measurement unless a result is declared.
        if (_stepAnswer != null &&
            !order.declared &&
            (order.value == _stepAnswer || order.value != _problem.answer)) {
          if (order.value == _stepAnswer) {
            return _showGuide(_guideIndex + 1, prefix: '对！');
          }
          return _showGuide(_guideIndex, rephrase: true, prefix: '再看看，');
        }
        _answer.text = order.value.toString();
        unawaited(_submitAnswer());
        return VoiceReaction(_feedback);
      case ClarifyOrder():
        setState(() {
          _stepAnswer = null;
          _caption = order.message;
        });
        return VoiceReaction(order.message);
      case SimpleOrder():
        switch (order.action) {
          case SimpleAction.stop:
            return const VoiceReaction.stop();
          case SimpleAction.previous:
            final last = _previous;
            if (last == null) return const VoiceReaction('这是第一题。');
            _replaceProblem(last);
            return const VoiceReaction.replace();
          case SimpleAction.review:
            final mistakes = _entries
                .where((row) => row['wrong'] != null)
                .toList();
            if (mistakes.isEmpty) {
              return const VoiceReaction('还没有错题。我们继续练习吧。');
            }
            // Cycle through saved mistakes without opening the notebook, which would tear down the ongoing voice session.
            _openSavedProblem(mistakes[_reviewIndex++ % mistakes.length]);
            return const VoiceReaction.replace();
          case SimpleAction.read:
            _stepAnswer = null;
            return VoiceReaction(_problem.readAloud);
          case SimpleAction.keep:
            return const VoiceReaction('好，保持原样。');
          case SimpleAction.erase:
            _clearGuidance(clearInk: true);
            return const VoiceReaction('白板清好了。');
          case SimpleAction.clear:
            _clearGuidance();
            return const VoiceReaction('好，你来试试。');
          case SimpleAction.save:
            unawaited(_record(action: 'save'));
            return const VoiceReaction('我帮你记到学习本里。');
          case SimpleAction.solution:
            _applyCue(_problem.guides.last.cue, caption: _problem.explanation);
            return VoiceReaction(_problem.explanation);
        }
    }
  }

  // _clearGuidance restores the original diagram and clears its short prompt.
  // Only an explicit request to erase the board removes ink. Dismissing hints
  // preserves the learner's pen work and submitted answers.
  void _clearGuidance({bool clearInk = false}) {
    setState(() {
      _cue = null;
      _caption = '';
      _guideIndex = -1;
      _stepAnswer = null;
      _slow = false;
      if (clearInk) {
        _ink = [];
        _activeStroke = [];
        _rulerStart = null;
      }
    });
  }

  // _chooseSubject switches tutoring context and restores math board state when returning.
  // Saving the selection locally also makes it the startup subject on this device.
  Future<void> _chooseSubject() async {
    final selected = await showModalBottomSheet<SchoolSubject>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '选择科目',
              style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
            ),
            for (final subject in SchoolSubject.values)
              ListTile(
                selected: _subject == subject,
                leading: Icon(
                  _subject == subject
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                ),
                title: Text(subject.label),
                onTap: () => Navigator.pop(context, subject),
              ),
          ],
        ),
      ),
    );
    if (selected == null || !mounted) return;
    await _setSubject(selected);
  }

  // _resetStage abandons any running picture request and removes the scene,
  // its marks and an unread narration, leaving the classroom free to show
  // something else.
  void _resetStage() {
    _director.clear();
    _announcer.cancel();
    _marks = StageMarks.empty;
    _marking = false;
  }

  // _setSubject switches the classroom immediately and remembers the new subject.
  // Both voice and menu callers update the teacher context in the same frame
  // while the saved preference is written asynchronously.
  Future<void> _setSubject(SchoolSubject selected) async {
    _resetStage();
    setState(() {
      _subject = selected;
      _page = 0;
      _cue = null;
      _caption = '';
      _guideIndex = -1;
      _stepAnswer = null;
      _manual = false;
      _tool = 'pointer';
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('whale_subject', selected.name);
  }

  // _subjectLesson offers one example question for open spoken tutoring.
  Widget _subjectLesson() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const _WhaleMark(size: 104),
          const SizedBox(height: 18),
          Text(
            '${_subject.label}辅导',
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          const SizedBox(height: 10),
          Text(
            _subject.example,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 19),
          ),
        ],
      ),
    ),
  );

  // _changeTopic starts a clean question when the child chooses a knowledge point.
  void _changeTopic(int kind) {
    _replaceProblem(LessonProblem.next(kind, _problem, _level));
  }

  // _nextProblem keeps the current topic and creates different dimensions.
  void _nextProblem() {
    _changeTopic(_problem.kind);
  }

  // _replaceProblem installs the same problem used by the grader and teacher.
  // Returning from another subject restores mathematics first. The previous
  // exercise remains available for a spoken request to go back one question.
  void _replaceProblem(LessonProblem next) {
    if (_subject != SchoolSubject.math) {
      unawaited(_setSubject(SchoolSubject.math));
    }
    _resetStage();
    setState(() {
      _previous = _problem;
      _problem = next;
      _mathActive = true;
      _page = 0;
      _resetAnswer();
    });
  }

  // _startMath opens the opt-in deterministic mathematics board from the blank
  // conversation stage. It keeps the last local problem and any saved records,
  // while clearing an AI-generated scene and the previous show transcript.
  void _startMath() {
    _resetStage();
    setState(() {
      _mathActive = true;
      _subject = SchoolSubject.math;
      _page = 0;
      _manual = false;
      _tutorOpen = false;
      _tool = 'pointer';
      _cue = null;
      _caption = '';
      _guideIndex = -1;
      _stepAnswer = null;
      _resetAnswer();
    });
  }

  // _clearShow closes the generated animation and returns to the empty stage.
  // The next spoken request starts a fresh show rather than continuing the old one.
  void _clearShow() {
    _resetStage();
    setState(() {
      _mathActive = false;
      _manual = false;
      _tutorOpen = false;
      _cue = null;
      _caption = '';
      _feedback = '';
      _correct = null;
    });
  }

  // _resetAnswer clears grading and drawing state before a different exercise appears.
  void _resetAnswer() {
    _answer.clear();
    _feedback = '';
    _correct = null;
    _cue = null;
    _guideIndex = -1;
    _stepAnswer = null;
    _caption = '';
    _slow = false;
    _rulerStart = null;
    _ink = <List<Offset>>[];
    _activeStroke = <Offset>[];
  }

  // _submitAnswer grades the current voice or text answer before saving it.
  // The feedback is available synchronously for narration. A mistaken slant
  // calculation highlights both lengths while a correct answer ends guidance.
  Future<void> _submitAnswer() async {
    final value = num.tryParse(_answer.text.trim());
    if (value == null || !value.isFinite) {
      setState(() {
        _feedback = '请先输入一个数字答案。';
        _correct = false;
      });
      return;
    }
    final correct = (value - _problem.answer).abs() < 0.000001;
    setState(() {
      _correct = correct;
      _feedback = correct ? '答对啦！${_problem.explanation}' : _wrongHint(value);
      _caption = _feedback;
      // A correct story replays the catch as the result celebration, leaving
      // the caught mice visibly held while the explanation explains the subtraction.
      _cue = correct
          ? (_problem.story ? BoardCue.pounce : null)
          : _problem.kind == 0 && value == _problem.base * _problem.slantedSide
          ? BoardCue.compare
          : _problem.guides.first.cue;
      _guideIndex = correct ? -1 : 0;
      _stepAnswer = null;
      _cueRevision++;
    });
    await _record(action: 'answer', value: value, correct: correct);
  }

  // _wrongHint distinguishes a likely slanted-side mistake from other numeric answers.
  String _wrongHint(num value) {
    if (_problem.kind == 0 && value == _problem.base * _problem.slantedSide) {
      return '你可能用了斜边的长度。橙色虚线与底边垂直，面积要用底乘对应的高。';
    }
    // An incorrect final answer invites another attempt at that same question.
    // Avoid asking for a measurement that the next turn would grade as a result.
    final hint = _problem.guides.first.expected == null
        ? _problem.hint
        : '看看图中标出的部分，再算一算。';
    return '再试一次吧：$hint';
  }

  // _record commits one answer or bookmark to the device notebook. A correct
  // retry keeps the previous wrong answer available for later review.
  Future<void> _record({
    required String action,
    num? value,
    bool correct = false,
  }) async {
    final key = jsonEncode(_problem.toJson());
    final index = _entries.indexWhere((entry) => entry['key'] == key);
    final previous = index < 0 ? <String, dynamic>{} : _entries[index];
    final right = action == 'answer' && correct;
    final entry = <String, dynamic>{
      'key': key,
      'problem': _problem.toJson(),
      'wrong': action == 'answer' && !right ? value : previous['wrong'],
      'right': right || previous['right'] == true,
      'saved': action == 'save' || previous['saved'] == true,
    };
    final next = <Map<String, dynamic>>[
      entry,
      ..._entries.where((row) => row['key'] != key),
    ];
    await _storeGuestEntries(next);
  }

  // _openSavedProblem returns a stored exercise to the whiteboard without changing its dimensions.
  void _openSavedProblem(Map<String, dynamic> entry) {
    final data = Map<String, dynamic>.from(entry['problem'] as Map);
    _replaceProblem(
      LessonProblem(
        kind: (data['kind'] as num).toInt(),
        base: (data['b'] as num).toInt(),
        height: (data['h'] as num).toInt(),
      ),
    );
  }

  // _answerLesson gives the diagram the center of the available workspace.
  // The separate manual mode keeps pen tools and keyboard entry reachable
  // without requiring them for a spoken lesson.
  Widget _answerLesson(double width, double viewportHeight) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _BoardCard(
          key: _boardAnchor,
          problem: _problem,
          manual: _manual,
          caption: _caption,
          slow: _slow,
          cue: _cue,
          cueRevision: _cueRevision,
          onCue: _applyCue,
          canvasHeight: _manual
              ? (viewportHeight - 330).clamp(150.0, 330.0)
              : (viewportHeight - 155).clamp(
                  120.0,
                  math.min(470.0, math.max(180.0, width * .58)),
                ),
          onClearCue: _clearGuidance,
          answer: _answer,
          feedback: _feedback,
          correct: _correct,
          tool: _tool,
          ink: _ink,
          activeStroke: _activeStroke,
          rulerStart: _rulerStart,
          onNext: _nextProblem,
          onTopic: _chooseTopic,
          onSubmit: _submitAnswer,
          onSave: () async {
            await _record(action: 'save');
            _say('已记入学习本。');
          },
          onTool: _selectTool,
          onUndo: _undoStroke,
          onClear: () => setState(() => _ink = <List<Offset>>[]),
          onPanStart: _startStroke,
          onPanUpdate: _updateStroke,
          onPanEnd: _finishStroke,
        ),
        if (_manual) ...[
          const SizedBox(height: 14),
          _HintCard(
            problem: _problem,
            onDemo: () =>
                _applyCue(_problem.story ? BoardCue.pounce : BoardCue.demo),
          ),
        ],
      ],
    );
  }

  // _showStage frames one AI-generated scene between a compact title and its
  // spoken narration, with the child's marks, the mark tools and the busy
  // state drawn above the picture. The SVG fills the bounded stage box so
  // animations keep their proportions; tests may inject a lightweight stage
  // builder instead of creating a platform WebView.
  Widget _showStage(ShowScene scene, double height) {
    final stageHeight = (height - 108).clamp(180.0, 470.0);
    final builder = widget.stageBuilder;
    final viewBox = parseViewBox(scene.svg);
    final busy = _director.busy;
    final failure = _director.failure;
    return SizedBox(
      width: double.infinity,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (scene.title.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 8),
              child: Text(
                scene.title,
                key: const ValueKey('show-title'),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF3A5270),
                ),
              ),
            ),
          SizedBox(
            height: stageHeight,
            width: double.infinity,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(22),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: const Color(0xFFF8FBFF),
                    child: builder != null
                        ? builder(context, scene)
                        : SvgStage(scene: scene),
                  ),
                  if (viewBox != null)
                    StageMarksLayer(
                      viewBox: viewBox,
                      marks: _marks,
                      enabled: _marking && !busy,
                      onChanged: (marks) => setState(() => _marks = marks),
                    ),
                  if (busy) const _StageBusy(),
                  if (_marking && !busy)
                    const Positioned(
                      top: 10,
                      left: 10,
                      child: _StageHint('圈出想改的地方，再告诉小鲸'),
                    ),
                  if (viewBox != null && !busy)
                    Positioned(top: 6, right: 6, child: _stageTools()),
                  if (failure != null)
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 12,
                      child: _StageFailure(
                        message: failure,
                        onDismiss: _director.dismissFailure,
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (scene.narration.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              child: Text(
                scene.narration,
                key: const ValueKey('show-narration'),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  height: 1.4,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFF3F5E83),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // _stageTools offers the mark tools above the picture: one button to start
  // marking, and undo, clear and done while marking. The controls disappear
  // while a picture request is running, because its marks are already sent.
  Widget _stageTools() => Material(
    color: Colors.white.withValues(alpha: 0.92),
    borderRadius: BorderRadius.circular(24),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: _marking
            ? [
                IconButton(
                  key: const ValueKey('mark-undo'),
                  tooltip: '撤销一笔',
                  onPressed: _marks.isEmpty
                      ? null
                      : () => setState(() => _marks = _marks.undo()),
                  icon: const Icon(Icons.undo_rounded),
                ),
                IconButton(
                  key: const ValueKey('mark-clear'),
                  tooltip: '清空标注',
                  onPressed: _marks.isEmpty
                      ? null
                      : () => setState(() => _marks = StageMarks.empty),
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
                TextButton(
                  key: const ValueKey('mark-done'),
                  onPressed: () => setState(() => _marking = false),
                  child: const Text('完成'),
                ),
              ]
            : [
                IconButton(
                  key: const ValueKey('mark-start'),
                  tooltip: '标注',
                  onPressed: () => setState(() => _marking = true),
                  icon: const Icon(Icons.draw_outlined),
                ),
              ],
      ),
    ),
  );

  // _lessonWorkspace sizes the animated stage, math board and optional tutor
  // within one view. Before the first request it returns a completely empty
  // stage so the only prompt is the microphone. A generated show takes
  // precedence over the opt-in math board, and narrow screens keep the tutor
  // below rather than covering the current content.
  Widget _lessonWorkspace() => LayoutBuilder(
    builder: (context, box) {
      // Prefer adjacent panels on short tablets, including when the keyboard is visible.
      final side =
          box.maxWidth >= 700 || (box.maxWidth >= 595 && box.maxHeight < 485);
      final lesson = _lessonContext;
      return Flex(
        direction: side ? Axis.horizontal : Axis.vertical,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, available) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: available.maxHeight),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1320),
                      child: switch ((_showScene, _mathActive, _subject)) {
                        (final scene?, _, _) => _showStage(
                          scene,
                          available.maxHeight,
                        ),
                        (null, true, SchoolSubject.math) => _answerLesson(
                          available.maxWidth,
                          available.maxHeight,
                        ),
                        (null, true, _) => _subjectLesson(),
                        // The blank stage shows the same busy state a scene
                        // would while the first picture is drawn, and explains
                        // a request for it that produced nothing.
                        _
                            when !_mathActive &&
                                (_director.busy || _director.failure != null) =>
                          _StageBlank(
                            busy: _director.busy,
                            failure: _director.failure,
                            onDismiss: _director.dismissFailure,
                          ),
                        // A shrink-wrapped blank keeps the scroll viewport
                        // bounded while the surrounding Center fills the page.
                        _ => const SizedBox.shrink(),
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (_tutorOpen) ...[
            SizedBox(width: side ? 12 : null, height: side ? null : 8),
            SizedBox(
              width: side ? (box.maxWidth * .34).clamp(235.0, 390.0) : null,
              height: side ? null : (box.maxHeight * .46).clamp(110.0, 245.0),
              child: _TutorPanel(
                key: ValueKey((lesson.subject, lesson.grade, lesson.board)),
                api: _api,
                lesson: lesson,
                configured: _llmReady,
                selection: _cue,
                onCue: _applyCue,
                onSettings: _showSettings,
              ),
            ),
          ],
        ],
      );
    },
  );

  // _tutorControls keeps the microphone in one place across subject changes.
  Widget _tutorControls() => Padding(
    padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
    child: VoiceToggle(
      openVoice: _api.openVoice,
      lesson: _lessonContext,
      configured: _voiceReady && !_settingsOpen,
      onCue: _applyCue,
      onSpeech: _onSpeech,
      onSettings: _showSettings,
      announcer: _announcer,
      bargeIn: _settings.bargeIn,
    ),
  );

  // _chooseTopic presents a compact topic picker above the current board.
  Future<void> _chooseTopic() async {
    final chosen = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '选择今天的数学主题',
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              for (var i = 0; i < lessonTopics.length; i++)
                ListTile(
                  leading: Icon(
                    i == _problem.kind
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    color: const Color(0xFF3978F6),
                  ),
                  title: Text(lessonTopics[i]),
                  onTap: () => Navigator.pop(context, i),
                ),
            ],
          ),
        ),
      ),
    );
    if (chosen != null && mounted) _changeTopic(chosen);
  }

  // _chooseGrade sets the reading level for both tutors and saves it on the device.
  Future<void> _chooseGrade() async {
    final grade = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '选择年级',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (var i = 1; i <= 6; i++)
                    ChoiceChip(
                      label: Text('$i年级'),
                      selected: i == _grade,
                      onSelected: (_) => Navigator.pop(context, i),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (grade == null || !mounted) return;
    setState(() => _grade = grade);
    _director.grade = grade;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('whale_grade', grade);
  }

  // _startStroke begins a native board annotation or a one-touch helper line.
  void _startStroke(Offset point) {
    if (_tool == 'pointer') return;
    setState(() {
      if (_tool == 'eraser') {
        if (_ink.isNotEmpty) _ink = _ink.sublist(0, _ink.length - 1);
      } else if (_tool == 'ruler') {
        _rulerStart = point;
        _activeStroke = <Offset>[point];
      } else {
        _activeStroke = <Offset>[point];
      }
    });
  }

  // _updateStroke extends a pen path or adjusts the guide line endpoint.
  void _updateStroke(Offset point) {
    if (_tool == 'pointer' || _tool == 'eraser' || _activeStroke.isEmpty) {
      return;
    }
    setState(() {
      if (_tool == 'ruler') {
        _activeStroke = <Offset>[_rulerStart!, point];
      } else {
        _activeStroke = <Offset>[..._activeStroke, point];
      }
    });
  }

  // _finishStroke moves a completed drawing gesture into the persistent board layer.
  void _finishStroke() {
    if (_activeStroke.isEmpty) return;
    setState(() {
      _ink = <List<Offset>>[..._ink, List<Offset>.of(_activeStroke)];
      _activeStroke = <Offset>[];
      _rulerStart = null;
    });
  }

  // _selectTool changes the drawing mode or clears every completed annotation.
  void _selectTool(String tool) {
    setState(() {
      if (tool == 'clear') {
        _ink = <List<Offset>>[];
      } else {
        _tool = tool;
      }
    });
  }

  // _undoStroke removes one complete gesture while leaving earlier marks intact.
  void _undoStroke() {
    if (_ink.isEmpty) return;
    setState(() => _ink = _ink.sublist(0, _ink.length - 1));
  }

  // _navigationItem closes the menu before opening a selected notebook page.
  Widget _navigationItem(int index, IconData icon, String title) {
    final selected = _page == index;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () {
        _shell.currentState?.closeEndDrawer();
        setState(() => _page = index);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFFEEF5FF) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: selected
                  ? const Color(0xFF3978F6)
                  : const Color(0xFF8491A4),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  color: selected
                      ? const Color(0xFF3978F6)
                      : const Color(0xFF74839A),
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (index == 1 && _entries.any((entry) => entry['wrong'] != null))
              _Badge(
                count: _entries.where((entry) => entry['wrong'] != null).length,
              ),
          ],
        ),
      ),
    );
  }

  // _menuAction dismisses the drawer before opening an optional classroom feature.
  Widget _menuAction(String title, IconData icon, VoidCallback action) =>
      ListTile(
        leading: Icon(icon),
        title: Text(title),
        onTap: () {
          _shell.currentState?.closeEndDrawer();
          action();
        },
      );

  // _sideNavigation collects optional practice tools and settings behind one menu.
  Widget _sideNavigation() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 14),
    child: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Brand(),
          const SizedBox(height: 12),
          if (_page == 0) ...[
            if (_showScene != null || _director.busy)
              _menuAction('清空动画', Icons.close_rounded, _clearShow),
            if (!_mathActive && _showScene == null)
              _menuAction('数学练习', Icons.calculate_outlined, _startMath),
            if (_mathActive && _subject == SchoolSubject.math) ...[
              _menuAction('换一题', Icons.refresh_rounded, _nextProblem),
              _menuAction('选题型', Icons.category_outlined, _chooseTopic),
              _menuAction(
                '看演示',
                Icons.play_circle_outline,
                () =>
                    _applyCue(_problem.story ? BoardCue.pounce : BoardCue.demo),
              ),
              _menuAction(
                _manual ? '收起答题工具' : '手写和答题',
                Icons.edit_outlined,
                () => setState(() {
                  _manual = !_manual;
                  _tool = 'pointer';
                }),
              ),
            ],
            if (_mathActive)
              _menuAction(
                _tutorOpen ? '收起问答' : '文字提问',
                Icons.chat_bubble_outline_rounded,
                () => setState(() => _tutorOpen = !_tutorOpen),
              ),
            _menuAction(
              '科目：${_subject.label}',
              Icons.school_outlined,
              _chooseSubject,
            ),
          ] else
            _navigationItem(0, Icons.auto_stories_outlined, '返回课堂'),
          const Divider(),
          _navigationItem(1, Icons.edit_note_rounded, '错题本'),
          _navigationItem(2, Icons.bookmark_border_rounded, '学习本'),
          _menuAction('模型密钥设置', Icons.settings_outlined, _showSettings),
          _ProfileCard(
            grade: _grade,
            onTap: () {
              _shell.currentState?.closeEndDrawer();
              _chooseGrade();
            },
          ),
          const SizedBox(height: 12),
          const _PrivacyNote(),
        ],
      ),
    ),
  );

  // _topBar shows only the mascot and menu during a voice lesson.
  Widget _topBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
    child: Row(
      children: [
        if (_page != 0)
          BackButton(onPressed: () => setState(() => _page = 0))
        else
          const _WhaleMark(size: 40),
        const Spacer(),
        if (_page == 0 && (_manual || _tutorOpen))
          TextButton(
            onPressed: () => setState(() {
              _manual = _tutorOpen = false;
              _tool = 'pointer';
            }),
            child: const Text('收起工具'),
          ),
        IconButton(
          onPressed: () => _shell.currentState?.openEndDrawer(),
          tooltip: '更多',
          icon: const Icon(
            Icons.more_horiz_rounded,
            size: 30,
            color: Color(0xFF526A87),
          ),
        ),
      ],
    ),
  );

  // _notebook renders local math records with mistake filtering and practice navigation.
  Widget _notebook() {
    final mistakes = _page == 1;
    final rows = _entries
        .where((entry) => !mistakes || entry['wrong'] != null)
        .toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        mistakes ? '错题本' : '学习本',
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF334864),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        '数学练习保存在这台设备',
                        style: const TextStyle(
                          color: Color(0xFF93A0AF),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                Text(
                  '${rows.length} 题',
                  style: const TextStyle(color: Color(0xFF70819A)),
                ),
              ],
            ),
            const Divider(height: 26),
            if (rows.isEmpty)
              Expanded(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.menu_book_outlined,
                        size: 54,
                        color: Color(0xFF8AB3F5),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        mistakes ? '还没有错题' : '还没有学习记录',
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF536984),
                        ),
                      ),
                      const SizedBox(height: 5),
                      const Text(
                        '完成一道题后，学习过程会收在这里。',
                        style: TextStyle(color: Color(0xFF91A0B2)),
                      ),
                    ],
                  ),
                ),
              )
            else
              Expanded(
                child: ListView.separated(
                  itemCount: rows.length,
                  separatorBuilder: (context, index) =>
                      const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final entry = rows[index];
                    final data = Map<String, dynamic>.from(
                      entry['problem'] as Map,
                    );
                    final p = LessonProblem(
                      kind: (data['kind'] as num).toInt(),
                      base: (data['b'] as num).toInt(),
                      height: (data['h'] as num).toInt(),
                    );
                    final wrong = entry['wrong'];
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        vertical: 7,
                        horizontal: 5,
                      ),
                      leading: CircleAvatar(
                        backgroundColor: const Color(0xFFEEF5FF),
                        child: Icon(
                          wrong == null
                              ? Icons.check_rounded
                              : Icons.refresh_rounded,
                          color: const Color(0xFF3978F6),
                        ),
                      ),
                      title: Text(
                        p.title,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        wrong == null
                            ? p.details
                            : '上次错答：$wrong ${p.unit} · ${p.details}',
                      ),
                      trailing: Wrap(
                        spacing: 4,
                        children: [
                          IconButton(
                            tooltip: '重新练习',
                            onPressed: () => _openSavedProblem(entry),
                            icon: const Icon(Icons.play_circle_outline_rounded),
                          ),
                          IconButton(
                            tooltip: '删除记录',
                            onPressed: () => _removeEntry(entry),
                            icon: const Icon(Icons.delete_outline_rounded),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  // _removeEntry confirms before deleting a math record from this device.
  Future<void> _removeEntry(Map<String, dynamic> entry) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除这条记录？'),
        content: const Text('删除后，这道题会从当前学习本和错题本中移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    final key = entry['key'];
    await _storeGuestEntries(
      _entries.where((row) => row['key'] != key).toList(),
    );
  }

  // build keeps the drawing visible between the menu and microphone. Leaving
  // the lesson removes the voice widget so a notebook visit releases audio.
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final wide = constraints.maxWidth >= 850;
      return Scaffold(
        key: _shell,
        backgroundColor: _page == 0 ? Colors.white : null,
        endDrawer: Drawer(child: SafeArea(child: _sideNavigation())),
        body: SafeArea(
          child: Column(
            children: [
              _topBar(),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: wide ? 24 : 12,
                          vertical: 4,
                        ),
                        child: _page == 0 ? _lessonWorkspace() : _notebook(),
                      ),
              ),
              if (_page == 0 && !_loading) _tutorControls(),
            ],
          ),
        ),
      );
    },
  );
}

// _StageBusy covers a scene while a new one is being drawn. It dims the old
// picture instead of hiding it, so the child can keep looking at it.
class _StageBusy extends StatelessWidget {
  const _StageBusy();

  @override
  Widget build(BuildContext context) => const ColoredBox(
    color: Color(0x99F8FBFF),
    child: Center(child: _StageProgress()),
  );
}

// _StageBlank fills the empty stage while the first picture is drawn or after
// a request for it produced nothing.
class _StageBlank extends StatelessWidget {
  const _StageBlank({
    required this.busy,
    required this.failure,
    required this.onDismiss,
  });

  final bool busy; // Whether a picture request is running.
  final String? failure; // Reason the last request produced no scene.
  final VoidCallback onDismiss; // Removes the failure from the stage.

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy) const _StageProgress(),
            if (failure != null)
              _StageFailure(message: failure!, onDismiss: onDismiss),
          ],
        ),
      ),
    ),
  );
}

// _StageProgress is the spinner and label shared by both busy states.
class _StageProgress extends StatelessWidget {
  const _StageProgress();

  @override
  Widget build(BuildContext context) => const Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(
        width: 34,
        height: 34,
        child: CircularProgressIndicator(strokeWidth: 3),
      ),
      SizedBox(height: 10),
      Text(
        '小鲸正在画…',
        key: ValueKey('stage-busy'),
        style: TextStyle(fontSize: 14, color: Color(0xFF526A87)),
      ),
    ],
  );
}

// _StageHint explains what a drag on the stage does while marking is on.
class _StageHint extends StatelessWidget {
  const _StageHint(this.text);

  final String text; // Instruction shown beside the mark tools.

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.92),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Text(
      text,
      style: const TextStyle(fontSize: 12, color: Color(0xFF526A87)),
    ),
  );
}

// _StageFailure explains why the last picture request produced no scene and
// lets the child put the message away.
class _StageFailure extends StatelessWidget {
  const _StageFailure({required this.message, required this.onDismiss});

  final String message; // Reason the request produced no scene.
  final VoidCallback onDismiss; // Removes the message from the stage.

  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xFFFFF4F4),
    borderRadius: BorderRadius.circular(14),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      child: Row(
        children: [
          const Icon(
            Icons.info_outline_rounded,
            color: Color(0xFFD95F68),
            size: 20,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              key: const ValueKey('stage-failure'),
              style: const TextStyle(fontSize: 13, color: Color(0xFF8A3B42)),
            ),
          ),
          IconButton(
            tooltip: '知道了',
            onPressed: onDismiss,
            icon: const Icon(Icons.close_rounded, size: 18),
          ),
        ],
      ),
    ),
  );
}

// _TutorPanel keeps the current lesson conversation next to the exercise.
class _TutorPanel extends StatefulWidget {
  // _TutorPanel is keyed by exercise so old responses cannot move a new board.
  const _TutorPanel({
    super.key,
    required this.api,
    required this.lesson,
    required this.configured,
    required this.onCue,
    required this.onSettings,
    required this.selection,
  });

  final ClassroomApi api; // Direct model transport.
  final LessonContext lesson; // Active tutoring context.
  final bool configured; // DeepSeek key presence.
  final ValueChanged<BoardCue> onCue; // Classroom drawing callback.
  final VoidCallback onSettings; // Explicit provider settings entry.
  final BoardCue? selection; // Diagram focus for follow-up questions.

  // createState creates an unsaved conversation for the current lesson.
  @override
  State<_TutorPanel> createState() => _TutorPanelState();
}

// _TutorPanelState retains the draft and history while provider requests complete.
class _TutorPanelState extends State<_TutorPanel> {
  final TextEditingController _question = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final List<(bool, String)> _messages = <(bool, String)>[];
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _question.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // _send submits one written question and appends DeepSeek's explanation.
  // It forwards only the most recent prior turns within the app's length
  // limits. A failed turn restores the draft so it can be sent again.
  Future<void> _send() async {
    final text = _question.text.trim();
    if (text.isEmpty || _busy || !widget.configured) return;
    if (text.length > 500) {
      setState(() => _error = '每条问题最多 500 字，请缩短后再发。');
      return;
    }
    setState(() {
      _messages.add((true, text));
      _question.clear();
      _busy = true;
      _error = null;
    });
    try {
      // Take the newest eight earlier messages and truncate their text to the API's per-turn limit.
      final history = _messages
          .skip(math.max(0, _messages.length - 9))
          .take(math.min(8, _messages.length - 1))
          .map(
            (turn) => <String, String>{
              'role': turn.$1 ? 'user' : 'assistant',
              'content': turn.$2.length > 1200
                  ? turn.$2.substring(0, 1200)
                  : turn.$2,
            },
          )
          .toList();
      final answer = await widget.api.ask(
        lesson: widget.lesson,
        question: widget.selection == null
            ? text
            : '当前图中标注：${widget.selection!.label}。问题：$text',
        history: history,
      );
      if (mounted) {
        setState(() => _messages.add((false, answer.text)));
        final cue =
            answer.cue ?? BoardCue.fromUtterance(text, widget.lesson.board);
        if (cue != null) widget.onCue(cue);
      }
    } on ApiException catch (error) {
      if (mounted) {
        setState(() {
          _messages.removeLast();
          _question.text = text;
          _error = error.message;
        });
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) {
            _scroll.animateTo(
              _scroll.position.maxScrollExtent,
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOut,
            );
          }
        });
      }
    }
  }

  // build shows scrollable replies and the text composer without covering the exercise.
  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '小鲸老师 · ${widget.lesson.subject.label}',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          Expanded(
            child: _messages.isEmpty
                ? ListView(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    children: [
                      Text(
                        widget.configured
                            ? '可以问：${switch (widget.lesson.board?.kind) {
                                0 || 1 => '高和斜边有什么区别？',
                                2 => '能画出每一排小方格吗？',
                                3 => '图里哪一部分是分子？',
                                _ => widget.lesson.subject.example,
                              }}'
                            : '配置 DeepSeek API Key 后可发文字提问。',
                      ),
                      if (widget.configured)
                        const Text(
                          '问题和当前题目会发给 DeepSeek，请勿填写个人信息。',
                          style: TextStyle(fontSize: 11),
                        ),
                    ],
                  )
                : ListView.builder(
                    controller: _scroll,
                    itemCount: _messages.length,
                    itemBuilder: (context, index) {
                      final message = _messages[index];
                      return Align(
                        alignment: message.$1
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 480),
                          margin: const EdgeInsets.symmetric(vertical: 5),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: message.$1
                                ? const Color(0xFFEAF2FF)
                                : const Color(0xFFF7F9FC),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            message.$2,
                            style: const TextStyle(
                              fontSize: 13,
                              height: 1.6,
                              color: Color(0xFF435670),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          if (_error != null)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Text(
                  _error!,
                  style: const TextStyle(
                    color: Color(0xFFD95F68),
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          if (!widget.configured)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: widget.onSettings,
                child: const Text('配置 DeepSeek'),
              ),
            )
          else
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _question,
                    enabled: !_busy,
                    onSubmitted: (_) => _send(),
                    textInputAction: TextInputAction.send,
                    decoration: const InputDecoration(
                      hintText: '输入你的问题',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: !_busy ? _send : null,
                  child: Text(_busy ? '讲解中…' : '发送'),
                ),
              ],
            ),
        ],
      ),
    ),
  );
}

// _Brand paints the small whale identity used by the tablet rail and welcome area.
class _Brand extends StatelessWidget {
  const _Brand();

  @override
  Widget build(BuildContext context) => const Row(
    children: [
      _WhaleMark(size: 43),
      SizedBox(width: 10),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '小鲸课堂',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: Color(0xFF1D385F),
              ),
            ),
            SizedBox(height: 3),
            Text(
              '一起发现数学的乐趣',
              style: TextStyle(fontSize: 10, color: Color(0xFF8493AA)),
            ),
          ],
        ),
      ),
    ],
  );
}

// _WhaleMark draws a compact friendly whale without requiring a network image.
class _WhaleMark extends StatelessWidget {
  const _WhaleMark({this.size = 44});

  // size scales the mascot to its navigation or teacher-card container.
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size,
    height: size,
    child: CustomPaint(painter: _WhalePainter()),
  );
}

// _WhalePainter renders the logo silhouette and facial mark used throughout the native app.
class _WhalePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 64;
    canvas.save();
    canvas.scale(scale);
    final body = Paint()
      ..shader = const LinearGradient(
        colors: [Color(0xFF57C7FF), Color(0xFF2467FB)],
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
      ).createShader(const Rect.fromLTWH(0, 0, 64, 64));
    final path = Path()
      ..moveTo(47, 25)
      ..cubicTo(38, 11, 14, 12, 5, 29)
      ..cubicTo(-2, 43, 8, 58, 26, 59)
      ..cubicTo(43, 60, 54, 49, 54, 34)
      ..cubicTo(62, 32, 64, 22, 60, 21)
      ..cubicTo(56, 20, 53, 24, 50, 29)
      ..cubicTo(49, 25, 48, 23, 47, 25)
      ..close();
    canvas.drawPath(path, body);
    final belly = Path()
      ..moveTo(7, 42)
      ..quadraticBezierTo(28, 54, 50, 38)
      ..quadraticBezierTo(46, 56, 24, 57)
      ..quadraticBezierTo(10, 54, 7, 42)
      ..close();
    canvas.drawPath(belly, Paint()..color = const Color(0xFFE9FAFF));
    canvas.drawCircle(
      const Offset(18, 33),
      3.3,
      Paint()..color = const Color(0xFF123D83),
    );
    canvas.drawCircle(const Offset(17, 32), 1.1, Paint()..color = Colors.white);
    canvas.drawLine(
      const Offset(25, 14),
      const Offset(23, 5),
      Paint()
        ..color = const Color(0xFF3995FF)
        ..strokeWidth = 4
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawLine(
      const Offset(29, 13),
      const Offset(36, 5),
      Paint()
        ..color = const Color(0xFF3995FF)
        ..strokeWidth = 4
        ..strokeCap = StrokeCap.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _WhalePainter oldDelegate) => false;
}

// _Badge displays the number of saved mistakes without taking focus from navigation.
class _Badge extends StatelessWidget {
  const _Badge({required this.count});

  // count is the number of currently recorded incorrect exercises.
  final int count;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    decoration: BoxDecoration(
      color: const Color(0xFFE0EBFF),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Text(
      '$count',
      style: const TextStyle(
        color: Color(0xFF3978F6),
        fontSize: 10,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

// _ProfileCard shows the locally selected grade and opens its picker.
class _ProfileCard extends StatelessWidget {
  // _ProfileCard binds the grade selector to the rail's learner card.
  const _ProfileCard({required this.grade, required this.onTap});

  final int grade; // Local primary-school grade.
  final VoidCallback onTap; // Opens the grade picker.

  // build renders the local learner card with an editable grade.
  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(13),
    child: Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFFAFCFF),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: const Color(0xFFEDF1F7)),
      ),
      child: Row(
        children: [
          CircleAvatar(
            radius: 19,
            backgroundColor: const Color(0xFFEAF4FF),
            child: Text(
              '鲸',
              style: const TextStyle(
                color: Color(0xFF3270E9),
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '本机学习空间',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF394C68),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '$grade年级',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF8B98AA),
                  ),
                ),
              ],
            ),
          ),
          const Icon(
            Icons.chevron_right_rounded,
            size: 18,
            color: Color(0xFF8795A8),
          ),
        ],
      ),
    ),
  );
}

// _PrivacyNote reminds parents that service settings remain under their control.
class _PrivacyNote extends StatelessWidget {
  const _PrivacyNote();

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: const Color(0xFFF7FCF9),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: const Color(0xFFE5F4ED)),
    ),
    child: const Row(
      children: [
        Icon(Icons.verified_user_outlined, color: Color(0xFF408A6A), size: 21),
        SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '安心学习',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF408A6A),
                ),
              ),
              SizedBox(height: 3),
              Text(
                '学习记录保存在本机',
                style: TextStyle(fontSize: 9, color: Color(0xFF8A9B97)),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

// _BoardCard presents one exercise with optional pen and answer controls.
class _BoardCard extends StatelessWidget {
  // _BoardCard binds the shared diagram to the current presentation mode.
  const _BoardCard({
    super.key,
    required this.manual,
    required this.caption,
    required this.slow,
    required this.problem,
    required this.cue,
    required this.cueRevision,
    required this.onCue,
    required this.canvasHeight,
    required this.onClearCue,
    required this.answer,
    required this.feedback,
    required this.correct,
    required this.tool,
    required this.ink,
    required this.activeStroke,
    required this.rulerStart,
    required this.onNext,
    required this.onTopic,
    required this.onSubmit,
    required this.onSave,
    required this.onTool,
    required this.onUndo,
    required this.onClear,
    required this.onPanStart,
    required this.onPanUpdate,
    required this.onPanEnd,
  });

  // problem drives one diagram and one deterministic numeric answer.
  final LessonProblem problem;

  final bool manual; // Show optional controls.
  final String caption; // Current teaching prompt.
  final bool slow; // Extended animation duration.

  final BoardCue? cue; // Active teacher annotation.
  final int cueRevision; // Animation restart identity.
  final ValueChanged<BoardCue> onCue; // Direct diagram selection.
  final double canvasHeight; // Visible diagram height.
  final VoidCallback onClearCue; // Clears teacher annotation only.

  // answer retains the child's text so validation does not lose input.
  final TextEditingController answer;

  // feedback explains the current deterministic grading outcome.
  final String feedback;

  // correct selects the answer panel's success or retry colors.
  final bool? correct;

  // tool is the active pointer, pen, eraser or guide-line mode.
  final String tool;

  // ink holds completed strokes in the diagram's scale-independent coordinates.
  final List<List<Offset>> ink;

  // activeStroke contains the not-yet-committed pointer gesture.
  final List<Offset> activeStroke;

  // rulerStart retains the first endpoint when the guide-line tool is active.
  final Offset? rulerStart;

  // onNext replaces the question while retaining its subject.
  final VoidCallback onNext;

  // onTopic selects another subject from the fixed lesson catalog.
  final VoidCallback onTopic;

  // onSubmit validates and stores the submitted numeric response.
  final VoidCallback onSubmit;

  // onSave bookmarks this exact exercise in the current notebook.
  final VoidCallback onSave;

  // onTool chooses which gesture the child can make over the board.
  final ValueChanged<String> onTool;

  // onUndo removes the most recent completed pen or ruler gesture.
  final VoidCallback onUndo;

  // onClear removes every completed annotation from the whiteboard.
  final VoidCallback onClear;

  // onPanStart begins a pen mark, erasing action or auxiliary line.
  final ValueChanged<Offset> onPanStart;

  // onPanUpdate extends an active drawing gesture.
  final ValueChanged<Offset> onPanUpdate;

  // onPanEnd commits the current drawing gesture to the board.
  final VoidCallback onPanEnd;

  // build preserves the same canvas for voice and optional manual practice.
  // The teaching prompt occupies its own row below the drawing. Replaying a
  // cue changes the animation key without clearing pen strokes or the draft.
  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (manual) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
            child: Row(
              children: [
                InkWell(
                  onTap: onTopic,
                  borderRadius: BorderRadius.circular(9),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 7,
                      horizontal: 8,
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.category_rounded,
                          size: 18,
                          color: Color(0xFF5784E8),
                        ),
                        const SizedBox(width: 7),
                        Text(
                          problem.title,
                          style: const TextStyle(
                            color: Color(0xFF475A75),
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Icon(
                          Icons.expand_more_rounded,
                          color: Color(0xFF9BA8BA),
                        ),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '换一题',
                  onPressed: onNext,
                  icon: const Icon(Icons.refresh_rounded),
                ),
                IconButton(
                  tooltip: '收藏到学习本',
                  onPressed: onSave,
                  icon: const Icon(Icons.bookmark_border_rounded),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
          child: Text(
            problem.question,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: canvasHeight < 200
                  ? 19
                  : problem.arithmetic && problem.kind != 11
                  ? 36
                  : 26,
              fontWeight: FontWeight.w700,
              color: const Color(0xFF193759),
            ),
          ),
        ),
        SizedBox(
          height: canvasHeight,
          child: LayoutBuilder(
            builder: (context, bounds) {
              final size = Size(bounds.maxWidth, bounds.maxHeight);
              final layout = _DiagramLayout(problem, size);
              return GestureDetector(
                key: const ValueKey('lesson-figure'),
                behavior: HitTestBehavior.opaque,
                onTapUp: tool != 'pointer'
                    ? null
                    : (details) {
                        if (cue == BoardCue.demo) {
                          onClearCue();
                          return;
                        }
                        final selected = layout.hitCue(details.localPosition);
                        if (selected != null) {
                          onCue(selected);
                        } else if (cue != null) {
                          onClearCue();
                        }
                      },
                onPanStart: tool == 'pointer'
                    ? null
                    : (details) =>
                          onPanStart(layout.toDiagram(details.localPosition)),
                onPanUpdate: tool == 'pointer'
                    ? null
                    : (details) =>
                          onPanUpdate(layout.toDiagram(details.localPosition)),
                onPanEnd: tool == 'pointer' ? null : (_) => onPanEnd(),
                child: ClipRect(
                  child: TweenAnimationBuilder<double>(
                    // A fresh cue replays from the start; reduced-motion users see the final annotated diagram immediately.
                    key: ValueKey((problem, cueRevision, cue)),
                    tween: Tween(begin: cue == null ? 1 : 0, end: 1),
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : Duration(
                            milliseconds:
                                cue == BoardCue.demo ||
                                    cue == BoardCue.outline ||
                                    cue == BoardCue.pounce
                                ? (slow ? 4600 : 2300)
                                : (slow ? 2100 : 650),
                          ),
                    curve: Curves.easeInOutCubic,
                    builder: (context, progress, _) => CustomPaint(
                      size: size,
                      painter: _LessonPainter(
                        problem: problem,
                        ink: ink,
                        active: activeStroke,
                        ruler: rulerStart,
                        tool: tool,
                        cue: cue,
                        progress: progress,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        if (!manual)
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Center(
              child: Semantics(
                liveRegion: true,
                child: Text(
                  caption,
                  key: const ValueKey('lesson-guide'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 18,
                    height: 1.45,
                    fontWeight: FontWeight.w600,
                    color: correct == true && caption == feedback
                        ? const Color(0xFF117458)
                        : const Color(0xFF2259AB),
                  ),
                ),
              ),
            ),
          ),
        if (manual) ...[
          if (cue == null)
            Center(
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (tool == 'pointer' &&
                      (!problem.arithmetic || problem.story))
                    Text(
                      problem.story
                          ? '听老师提问，直接回答就好'
                          : problem.kind == 3
                          ? '点一下圆里的色块'
                          : '点图中的线，看看它叫什么',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF5D6F88),
                      ),
                    ),
                  TextButton.icon(
                    onPressed: () =>
                        onCue(problem.story ? BoardCue.pounce : BoardCue.demo),
                    icon: const Icon(Icons.play_circle_outline, size: 18),
                    label: Text(switch (problem.kind) {
                      0 => '剪拼演示',
                      1 => '拼图演示',
                      12 => '看小猫抓老鼠',
                      _ => '看演示',
                    }),
                  ),
                ],
              ),
            ),
          if (cue != null)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Flexible(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      '白板：${cue!.label}',
                      style: const TextStyle(
                        color: Color(0xFF285CB2),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                if (cue == BoardCue.demo || cue == BoardCue.pounce)
                  IconButton(
                    tooltip: '重播演示',
                    onPressed: () => onCue(cue!),
                    icon: const Icon(Icons.replay_rounded, size: 18),
                  ),
                IconButton(
                  tooltip: '清除老师标注',
                  onPressed: onClearCue,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            child: Center(
              child: Wrap(
                spacing: 5,
                children: [
                  _ToolButton(
                    icon: Icons.pan_tool_alt_outlined,
                    title: '点选',
                    active: tool == 'pointer',
                    onTap: () => onTool('pointer'),
                  ),
                  _ToolButton(
                    icon: Icons.edit_outlined,
                    title: '画笔',
                    active: tool == 'pen',
                    onTap: () => onTool('pen'),
                  ),
                  _ToolButton(
                    icon: Icons.auto_fix_high_outlined,
                    title: '橡皮擦',
                    active: tool == 'eraser',
                    onTap: () => onTool('eraser'),
                  ),
                  _ToolButton(
                    icon: Icons.straighten_rounded,
                    title: '辅助线',
                    active: tool == 'ruler',
                    onTap: () => onTool('ruler'),
                  ),
                  const SizedBox(width: 6),
                  _ToolButton(
                    icon: Icons.undo_rounded,
                    title: '撤销',
                    active: false,
                    onTap: onUndo,
                  ),
                  _ToolButton(
                    icon: Icons.delete_outline_rounded,
                    title: '清空画笔',
                    active: false,
                    onTap: onClear,
                  ),
                ],
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
            decoration: BoxDecoration(
              color: correct == true
                  ? const Color(0xFFF7FFFA)
                  : correct == false
                  ? const Color(0xFFFFFAFA)
                  : Colors.white,
              border: const Border(top: BorderSide(color: Color(0xFFEDF1F6))),
            ),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final compact = bounds.maxWidth < 550;
                return Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 9,
                  runSpacing: 8,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          '我的答案',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF5D6F88),
                          ),
                        ),
                        const SizedBox(width: 10),
                        SizedBox(
                          width: compact ? 118 : 170,
                          child: TextField(
                            controller: answer,
                            readOnly: correct == true,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            onSubmitted: (_) => onSubmit(),
                            decoration: const InputDecoration(
                              hintText: '请输入答案',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          problem.unit,
                          style: const TextStyle(
                            color: Color(0xFF7E8CA0),
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                    if (feedback.isNotEmpty)
                      SizedBox(
                        width: bounds.maxWidth < 760
                            ? bounds.maxWidth - 35
                            : bounds.maxWidth * .42,
                        child: Text(
                          feedback,
                          style: TextStyle(
                            color: correct == true
                                ? const Color(0xFF348A66)
                                : const Color(0xFFC45B62),
                            fontSize: 11,
                            height: 1.45,
                          ),
                        ),
                      ),
                    FilledButton.icon(
                      onPressed: correct == true ? onNext : onSubmit,
                      icon: Icon(
                        correct == true
                            ? Icons.arrow_forward_rounded
                            : Icons.check_rounded,
                      ),
                      label: Text(correct == true ? '下一题' : '提交答案'),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ],
    ),
  );
}

// _ToolButton renders one labelled tablet-friendly whiteboard gesture control.
class _ToolButton extends StatelessWidget {
  const _ToolButton({
    required this.icon,
    required this.title,
    required this.active,
    required this.onTap,
  });

  // icon identifies the diagram operation.
  final IconData icon;

  // title labels the operation for screen readers and the tooltip.
  final String title;

  // active indicates which gesture currently claims touch input.
  final bool active;

  // onTap selects the operation in the board controller.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: title,
    child: IconButton.filledTonal(
      onPressed: onTap,
      style: IconButton.styleFrom(
        backgroundColor: active ? const Color(0xFFEDF4FF) : Colors.transparent,
        foregroundColor: active
            ? const Color(0xFF3978F6)
            : const Color(0xFF74839A),
        minimumSize: const Size(39, 38),
      ),
      icon: Icon(icon, size: 18),
    ),
  );
}

// _DiagramLayout shares the measured figure between touch input and rendering.
class _DiagramLayout {
  // _DiagramLayout fits the figure inside the canvas with room for dimensions.
  // Both pointer hit testing and painting use this transform so opening the
  // tutor beside the board cannot detach a stroke from the edge it identifies.
  _DiagramLayout(this.problem, this.size);

  final LessonProblem problem; // Current exercise dimensions.
  final Size size; // Available drawing space.

  // scale maps diagram units to pixels, using the radius for fractional pieces.
  // The story painter places its own actors, so pen strokes retain canvas units there.
  double get scale => problem.story
      ? 1
      : problem.arithmetic
      ? math.max(1, size.shortestSide)
      : problem.kind == 3
      ? math.min(size.width, size.height) * .32
      : math.min(
          math.max(1, size.width - 138) /
              (problem.base + (problem.kind < 2 ? problem.height * .75 : 0)),
          math.max(1, size.height - 78) / problem.height,
        );

  // origin anchors the fraction center or the shape's upper bounding corner.
  Offset get origin => problem.story
      ? Offset.zero
      : problem.arithmetic
      ? size.center(Offset.zero)
      : problem.kind == 3
      ? size.center(const Offset(0, 4))
      : Offset(
          (size.width -
                  (problem.base +
                          (problem.kind < 2 ? problem.height * .75 : 0)) *
                      scale) /
              2,
          (size.height - problem.height * scale) / 2 - 4,
        );

  // toDiagram keeps pen strokes independent of changes in available screen width.
  Offset toDiagram(Offset local) => (local - origin) / scale;

  // toCanvas restores a saved diagram point at the current drawing scale.
  Offset toCanvas(Offset point) => origin + point * scale;

  // hitCue finds the closest measured line to the touch location. The projection
  // is clamped to the segment to avoid selecting imaginary extensions beyond
  // a corner. A small tolerance accounts for fingertips missing a narrow stroke.
  // For fractions, measuring clockwise from twelve o'clock gives the same
  // shaded arc that the painter draws from the numerator and denominator.
  BoardCue? hitCue(Offset position) {
    if (problem.arithmetic || problem.story) return null;
    final point = toDiagram(position);
    if (problem.kind == 3) {
      if (point.distance > 1) return null;
      // The painter starts at twelve o'clock, while Offset.direction uses the positive horizontal axis as its origin.
      final angle = (point.direction + math.pi / 2) % (2 * math.pi);
      return angle < 2 * math.pi * problem.height / problem.base
          ? BoardCue.shaded
          : BoardCue.whole;
    }
    final b = problem.base.toDouble();
    final h = problem.height.toDouble();
    final left = Offset(0, h);
    final right = Offset(b, h);
    final apex = Offset(.75 * h, 0);
    final lines = problem.kind >= 2
        ? [
            (BoardCue.length, left, right),
            (BoardCue.length, Offset.zero, Offset(b, 0)),
            (BoardCue.width, right, Offset(b, 0)),
            (BoardCue.width, left, Offset.zero),
          ]
        : [
            (BoardCue.base, left, right),
            (BoardCue.height, apex, Offset(apex.dx, h)),
            (BoardCue.slant, left, apex),
            if (problem.kind == 0) (BoardCue.top, apex, apex + Offset(b, 0)),
            (
              BoardCue.rightSlant,
              right,
              problem.kind == 0 ? apex + Offset(b, 0) : apex,
            ),
          ];
    // Treat points within eighteen logical pixels as intentional line selections.
    var nearest = 18 / scale;
    BoardCue? selected;
    for (final (cue, a, b) in lines) {
      final edge = b - a;
      final delta = point - a;
      final ratio =
          ((delta.dx * edge.dx + delta.dy * edge.dy) / edge.distanceSquared)
              .clamp(0.0, 1.0);
      final distance = (delta - edge * ratio).distance;
      if (distance < nearest) {
        nearest = distance;
        selected = cue;
      }
    }
    return problem.square && selected != null ? BoardCue.side : selected;
  }
}

// _LessonPainter draws the measured figure and child annotations in one whiteboard coordinate space.
// A complete exercise starts from validated integer dimensions. The painter
// uses a shared scale so labels and perpendicular height stay aligned when the
// board is resized. The active cue selects an animation or a highlighted line.
// Arithmetic exercises use a proportional bar or equal groups of objects.
// User ink is painted last so it can point at any visible line without changing
// the question data or the numeric formula used by the grader.
class _LessonPainter extends CustomPainter {
  _LessonPainter({
    required this.problem,
    required this.ink,
    required this.active,
    required this.ruler,
    required this.tool,
    required this.cue,
    required this.progress,
  });

  // problem defines the dimensions and shape that must match answer checking.
  final LessonProblem problem;

  // ink contains the completed gesture samples to paint over the geometry.
  final List<List<Offset>> ink;

  // active previews the latest gesture before it is committed.
  final List<Offset> active;

  // ruler marks the first endpoint of an in-progress auxiliary line.
  final Offset? ruler;

  // tool determines whether the active auxiliary line uses a dashed stroke.
  final String tool;
  final BoardCue? cue; // Selected diagram action.
  final double progress; // Animated fraction of action.

  // paint uses the same transform for measured edges, highlights and child ink.
  @override
  void paint(Canvas canvas, Size size) {
    final layout = _DiagramLayout(problem, size);
    final scale = layout.scale;
    final width = problem.base * scale;
    final height = problem.height * scale;
    // The three-quarter shear forms the same 3-4-5 ratio used by the lesson's slanted-side label.
    final shear = height * .75;
    final left = layout.origin.dx;
    final top = layout.origin.dy;
    if (problem.story) {
      _storyScene(canvas, size);
    } else if (problem.arithmetic) {
      _numbers(canvas, size);
    } else if (problem.kind == 3) {
      _fraction(canvas, size);
    } else if (cue == BoardCue.demo && problem.kind < 2) {
      _animateShape(canvas, left, top, width, height, shear);
    } else if (problem.kind >= 2) {
      _rectangle(
        canvas,
        left,
        top,
        width,
        height,
        scale,
        problem.base,
        problem.height,
        grid: cue == BoardCue.demo && !problem.perimeter,
      );
    } else {
      _polygon(canvas, left, top, width, height, shear, problem.kind == 1);
    }
    for (final stroke in ink) {
      _paintInk(
        canvas,
        stroke.map(layout.toCanvas).toList(),
        const Color(0xFF286CFF),
      );
    }
    _paintInk(
      canvas,
      active.map(layout.toCanvas).toList(),
      tool == 'ruler' ? const Color(0xFFE84952) : const Color(0xFF286CFF),
      dashed: tool == 'ruler',
    );
  }

  // _polygon draws a parallelogram or triangle and labels its side and perpendicular height.
  // The slanted length ends to the left of the edge even for decimal labels.
  // Both figures mark the same perpendicular, using the measured shear to place it.
  // Active labels share their measurement's baseline to keep the corners clear.
  void _polygon(
    Canvas canvas,
    double left,
    double top,
    double width,
    double height,
    double shear,
    bool triangle,
  ) {
    final a = Offset(left, top + height);
    final b = Offset(left + width, top + height);
    final d = Offset(left + shear, top);
    final c = Offset(left + shear + (triangle ? 0 : width), top);
    final area = Path()
      ..moveTo(a.dx, a.dy)
      ..lineTo(d.dx, d.dy)
      ..lineTo(c.dx, c.dy)
      ..lineTo(b.dx, b.dy)
      ..close();
    canvas.drawPath(area, Paint()..color = const Color(0xFFB7DCFF));
    canvas.drawPath(
      area,
      Paint()
        ..color = const Color(0xFF2C79F8)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.2
        ..strokeJoin = StrokeJoin.round,
    );
    final foot = Offset(d.dx, a.dy);
    if (cue == BoardCue.base) _trace(canvas, a, b, const Color(0xFF1565C0));
    if (cue == BoardCue.top) _trace(canvas, d, c, const Color(0xFF1565C0));
    if (cue == BoardCue.rightSlant) {
      _trace(canvas, b, c, const Color(0xFF913BBC));
    }
    if (cue == BoardCue.slant || cue == BoardCue.compare) {
      _trace(canvas, a, d, const Color(0xFF913BBC));
    }
    if (cue == BoardCue.height || cue == BoardCue.compare) {
      _trace(canvas, d, foot, const Color(0xFFD95713), dashed: true);
    }
    // Both figures use the same perpendicular height, including when the triangle is drawn at an angle.
    {
      final high = Paint()
        ..color = const Color(0xFFFF8C32)
        ..strokeWidth = 2.7;
      _dashed(canvas, Offset(d.dx, top), Offset(d.dx, a.dy), high);
      canvas.drawPath(
        Path()
          ..moveTo(d.dx, a.dy - 15)
          ..lineTo(d.dx + 15, a.dy - 15)
          ..lineTo(d.dx + 15, a.dy),
        high..style = PaintingStyle.stroke,
      );
      // A narrow triangle leaves too little space between the perpendicular
      // and its right edge. Place the measurement beyond that edge instead.
      final rightEdge = (b.dx + c.dx) / 2;
      final selected = cue == BoardCue.height || cue == BoardCue.compare;
      final x = rightEdge - d.dx < 86 ? rightEdge : d.dx;
      _text(
        canvas,
        '${selected ? '高 ' : ''}${problem.height} cm',
        Offset(x + 12, top + height / 2 - 12),
        color: selected ? const Color(0xFFAB430A) : const Color(0xFFED7419),
      );
    }
    final slantSelected = cue == BoardCue.slant || cue == BoardCue.compare;
    _text(
      canvas,
      '${problem.slantedSide} cm',
      Offset(left + shear / 2 - 12, top + height / 2 - 12),
      align: TextAlign.right,
      color: slantSelected ? const Color(0xFF772791) : const Color(0xFF416184),
    );
    _text(
      canvas,
      '${cue == BoardCue.base ? '底 ' : ''}${problem.base} cm',
      Offset(left + width / 2, top + height + 14),
      align: TextAlign.center,
      color: cue == BoardCue.base
          ? const Color(0xFF1565C0)
          : const Color(0xFF416184),
    );
    _text(canvas, 'A', Offset(left - 21, top + height - 3), small: true);
    _text(canvas, 'B', Offset(left + width + 6, top + height - 3), small: true);
    _text(
      canvas,
      triangle ? 'C' : 'D',
      Offset(d.dx - 8, top - 19),
      small: true,
    );
    if (!triangle) _text(canvas, 'C', Offset(c.dx - 3, top - 19), small: true);
  }

  // _rectangle draws measured sides, a unit grid or a perimeter trace.
  // Area demonstrations reveal grid lines while perimeter demonstrations
  // follow the outline in order, keeping these two quantities visually distinct.
  void _rectangle(
    Canvas canvas,
    double left,
    double top,
    double width,
    double height,
    double scale,
    int base,
    int high, {
    bool grid = false,
  }) {
    final rect = Rect.fromLTWH(left, top, width, height);
    canvas.drawRect(rect, Paint()..color = const Color(0xFFD7EDFF));
    canvas.drawRect(
      rect,
      Paint()
        ..color = const Color(0xFF2C79F8)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.2,
    );
    if (grid) {
      final gridPaint = Paint()
        ..color = const Color(
          0xFF438AF1,
        ).withValues(alpha: cue == BoardCue.demo ? progress * .58 : .40)
        ..strokeWidth = 1;
      for (var i = 1; i < base; i++) {
        canvas.drawLine(
          Offset(left + i * scale, top),
          Offset(left + i * scale, top + height),
          gridPaint,
        );
      }
      for (var i = 1; i < high; i++) {
        canvas.drawLine(
          Offset(left, top + i * scale),
          Offset(left + width, top + i * scale),
          gridPaint,
        );
      }
    }
    if (cue == BoardCue.length) {
      _trace(canvas, rect.topLeft, rect.topRight, const Color(0xFF1565C0));
      _trace(
        canvas,
        rect.bottomLeft,
        rect.bottomRight,
        const Color(0xFF1565C0),
      );
    }
    if (cue == BoardCue.width) {
      _trace(canvas, rect.bottomRight, rect.topRight, const Color(0xFFD95713));
      _trace(canvas, rect.bottomLeft, rect.topLeft, const Color(0xFFD95713));
    }
    if (cue == BoardCue.side) {
      _trace(
        canvas,
        rect.bottomLeft,
        rect.bottomRight,
        const Color(0xFF1565C0),
      );
    }
    if (cue == BoardCue.outline ||
        (cue == BoardCue.demo && problem.perimeter)) {
      final path = (Path()..addRect(rect)).computeMetrics().first;
      canvas.drawPath(
        path.extractPath(0, path.length * progress),
        Paint()
          ..color = const Color(0xFFEF7D19)
          ..style = PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 7,
      );
    }
    _text(
      canvas,
      '$base cm',
      Offset(left + width / 2, top + height + 14),
      align: TextAlign.center,
    );
    if (!problem.square) {
      _text(
        canvas,
        '$high cm',
        Offset(left + width + 10, top + height / 2 - 10),
      );
    }
  }

  // _numbers models addition and subtraction as parts of a common length.
  // For subtraction the original length includes the removed segment, while
  // addition joins two separate lengths. Multiplication and division share
  // equal rows. Division starts with a continuous set and separates the rows
  // on request. The number of objects always comes from the validated exercise,
  // including word problems that have a multiplication model without an equation.
  void _numbers(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final a = problem.base;
    final b = problem.height;
    final demo = cue == BoardCue.demo;
    const blue = Color(0xFF3779EB);
    const orange = Color(0xFFF29137);
    final width = math.min(680.0, size.width * .78);
    final left = center.dx - width / 2;
    if (problem.kind == 7 || problem.kind == 8) {
      final add = problem.kind == 7;
      final part = width * b / (add ? a + b : a);
      final h = math.min(64.0, size.height * .16);
      final y = center.dy - h / 2;
      final offset = demo ? (add ? 1 - progress : progress) : (add ? 1.0 : 0.0);
      final split = left + width - part;
      canvas.drawRect(
        Rect.fromLTWH(left, y, width - part, h),
        Paint()..color = blue,
      );
      canvas.drawRect(
        Rect.fromLTWH(split + 18 * offset, y + h * offset, part, h),
        Paint()..color = orange,
      );
      final labelX = add ? (left + split) / 2 : center.dx;
      _text(canvas, '$a', Offset(labelX - 10, y - 32));
      _text(
        canvas,
        '$b',
        Offset(split + part / 2 - 8 + 18 * offset, y + h * (1 + offset) + 5),
      );
      if (cue == BoardCue.first) {
        _trace(
          canvas,
          Offset(left, y - 4),
          Offset(add ? split : left + width, y - 4),
          const Color(0xFF123C83),
        );
      }
      if (cue == BoardCue.second) {
        _trace(
          canvas,
          Offset(split + 18 * offset, y + h * (1 + offset)),
          Offset(left + width + 18 * offset, y + h * (1 + offset)),
          const Color(0xFFA6450A),
        );
      }
      return;
    }
    final divide = problem.kind == 10;
    final columns = divide ? a ~/ b : a;
    // Reserve space between groups for the animated separation and guide strokes.
    final cell = math.min(
      46.0,
      math.min(width / columns, size.height * .82 / (b * 1.4)),
    );
    final gap = divide && cue != BoardCue.second
        ? (demo ? progress : 0.0)
        : 1.0;
    final rowHeight = cell * (1 + .4 * gap);
    final origin = center - Offset(columns * cell, b * rowHeight) / 2;
    for (var row = 0; row < b; row++) {
      final y = origin.dy + (row + .5) * rowHeight;
      final color = row.isEven ? blue : Color.lerp(blue, orange, gap)!;
      final reveal = demo && !divide
          ? (progress * b - row).clamp(0.0, 1.0)
          : 1.0;
      for (var col = 0; col < columns; col++) {
        canvas.drawCircle(
          Offset(origin.dx + (col + .5) * cell, y),
          cell * .34 * reveal,
          Paint()..color = color,
        );
      }
      if (cue == BoardCue.second ||
          (cue == BoardCue.first && (divide || row == 0))) {
        final rect = Rect.fromLTWH(
          origin.dx - 3,
          y - cell / 2,
          cell * columns + 6,
          cell,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, Radius.circular(cell / 3)),
          Paint()
            ..color = const Color(0xFF23539B).withValues(alpha: progress)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2,
        );
      }
    }
  }

  // _storyScene paints the cat-and-mouse story from the validated counts.
  // Each cat owns the top-row mouse directly below it, so a static scene shows
  // every animal, while a pounce moves each cat down to catch one and back up
  // holding it. The bottom-row mice remain after the action, so the movement
  // itself models the subtraction before the answer is graded without changing
  // the stored quantities or labelling the numeric result.
  void _storyScene(Canvas canvas, Size size) {
    final columns = problem.base;
    final remaining = problem.height - problem.base;
    final column = size.width / columns;
    final catSize = math.min(column * .56, math.min(82.0, size.height * .25));
    final mouseSize = math.min(column * .52, math.min(68.0, size.height * .2));
    final catScale = catSize / 100;
    final mouseScale = mouseSize / 100;
    final topInset = math.min(28.0, size.height * .08);
    final catY = topInset + 58 * catScale + 2;
    final topMouseY = size.height * .59;
    final bottomMouseY = size.height * .82;
    final splitY = size.height * .48;
    final showCatch = cue == BoardCue.pounce;
    final p = showCatch ? progress.clamp(0.0, 1.0) : 0.0;
    final leap = Curves.easeInOut.transform(((p - .16) / .42).clamp(0.0, 1.0));
    final back = Curves.easeInOut.transform(((p - .66) / .34).clamp(0.0, 1.0));
    final panic = math.sin(math.pi * p).clamp(0.0, 1.0);
    final caughtNow = showCatch && leap >= .74;

    // Two soft ground panels separate the groups while keeping the whiteboard bright.
    void area(Rect rect, Color fill, Color border) {
      final rounded = RRect.fromRectAndRadius(rect, const Radius.circular(20));
      canvas.drawRRect(rounded, Paint()..color = fill);
      canvas.drawRRect(
        rounded,
        Paint()
          ..color = border
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }

    final margin = math.min(14.0, size.width * .025);
    area(
      Rect.fromLTWH(margin, 10, size.width - margin * 2, splitY - 16),
      const Color(0xFFFFF8EB),
      const Color(0xFFF5E6CC),
    );
    area(
      Rect.fromLTWH(
        margin,
        splitY,
        size.width - margin * 2,
        size.height - splitY - 10,
      ),
      const Color(0xFFF1F9F4),
      const Color(0xFFDCEFE3),
    );
    _text(
      canvas,
      '小猫',
      Offset(margin + 12, 16),
      color: const Color(0xFFA76B24),
      small: true,
    );
    _text(
      canvas,
      '老鼠',
      Offset(margin + 12, splitY + 10),
      color: const Color(0xFF39776C),
      small: true,
    );

    // catCenter combines the crouch, the leap arc and the return carrying the
    // caught mouse. Mouse centers add a small panic shake only while p is away
    // from both ends, so the final frame stays still and countable.
    Offset catCenter(int i) {
      final bob = showCatch
          ? math.sin((p * 6 + i * .8) * math.pi) * 1.5 * catScale * panic
          : math.sin(i * 1.9) * 1.2 * catScale;
      final groundY = topMouseY - 5 * mouseScale;
      final y =
          catY +
          (groundY - catY) * leap -
          math.sin(math.pi * leap) * 24 * catScale +
          (catY - groundY) * back +
          bob;
      return Offset(column * (i + .5), y);
    }

    Offset topMouseCenter(int i) => Offset(
      column * (i + .5) +
          math.sin((p * 55 + i * 1.7) * math.pi) * 2.4 * mouseScale * panic,
      topMouseY,
    );

    Offset bottomMouseCenter(int i) => Offset(
      column * (i + .5) +
          math.sin((p * 50 + i * 1.9) * math.pi) * 2.2 * mouseScale * panic,
      bottomMouseY,
    );

    // A guide cue can frame one group before the child counts it.
    if (cue == BoardCue.first) {
      for (var i = 0; i < columns; i++) {
        final frame = RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(column * (i + .5), catY),
            width: catSize * 1.25,
            height: catSize * 1.14,
          ),
          Radius.circular(catSize * .35),
        );
        canvas.drawRRect(
          frame,
          Paint()..color = const Color(0xFFFFD98A).withValues(alpha: .32),
        );
        canvas.drawRRect(
          frame,
          Paint()
            ..color = const Color(0xFFE39A32)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2,
        );
      }
    }
    if (cue == BoardCue.second) {
      for (var i = 0; i < columns; i++) {
        for (final center in [
          Offset(column * (i + .5), topMouseY),
          if (i < remaining) Offset(column * (i + .5), bottomMouseY),
        ]) {
          final frame = RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: center,
              width: mouseSize * 1.35,
              height: mouseSize * 1.08,
            ),
            Radius.circular(mouseSize * .4),
          );
          canvas.drawRRect(
            frame,
            Paint()..color = const Color(0xFFB7D9FF).withValues(alpha: .32),
          );
          canvas.drawRRect(
            frame,
            Paint()
              ..color = const Color(0xFF4D8BE8)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2.2,
          );
        }
      }
    }

    for (var i = 0; i < remaining; i++) {
      final mouse = bottomMouseCenter(i);
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(mouse.dx, mouse.dy + 18 * mouseScale),
          width: 46 * mouseScale,
          height: 11 * mouseScale,
        ),
        Paint()..color = const Color(0x1F1B4D3E),
      );
      _mouse(
        canvas,
        mouse,
        mouseScale,
        index: i + columns,
        tilt: 0,
        time: p,
        worried: panic > .2,
      );
    }

    for (var i = 0; i < columns; i++) {
      final cat = catCenter(i);
      if (!caughtNow) {
        final mouse = topMouseCenter(i);
        canvas.drawOval(
          Rect.fromCenter(
            center: Offset(mouse.dx, mouse.dy + 17 * mouseScale),
            width: 44 * mouseScale,
            height: 10 * mouseScale,
          ),
          Paint()..color = const Color(0x1F1B4D3E),
        );
        _mouse(
          canvas,
          mouse,
          mouseScale,
          index: i,
          tilt: math.sin(p * 40 + i) * .06 * panic,
          time: p,
          worried: panic > .2,
        );
      }
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(cat.dx, cat.dy + 35 * catScale),
          width: 52 * catScale,
          height: 11 * catScale,
        ),
        Paint()..color = const Color(0x221B3B5C),
      );
      _cat(
        canvas,
        cat,
        catScale,
        index: i,
        tilt: math.sin(math.pi * leap) * .16 - math.sin(math.pi * back) * .06,
        holding: caughtNow,
        time: p,
      );
    }
  }

  // _cat draws one orange classroom cat with a wagging tail and changing face.
  // The local body coordinates are scaled by the caller, which also supplies
  // the leap tilt. A holding cat carries a mouse between its paws, making the
  // caught count visible through the characters instead of a numeric badge.
  void _cat(
    Canvas canvas,
    Offset center,
    double scale, {
    required int index,
    required double tilt,
    required bool holding,
    required double time,
  }) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(tilt);
    canvas.scale(scale);
    const orange = Color(0xFFF5A742);
    const deep = Color(0xFFD87E28);
    const cream = Color(0xFFFFE7BA);
    const pink = Color(0xFFF7A6A1);
    final wag = math.sin(time * 6 * math.pi + index * 1.3) * 9;
    final tail = Path()
      ..moveTo(22, 12)
      ..cubicTo(40, 18, 54 + wag * .3, 2 + wag * .5, 44 + wag * .4, -24);
    canvas.drawPath(
      tail,
      Paint()
        ..color = deep
        ..style = PaintingStyle.stroke
        ..strokeWidth = 9
        ..strokeCap = StrokeCap.round,
    );
    final leftEar = Path()
      ..moveTo(-25, -31)
      ..lineTo(-30, -55)
      ..lineTo(-7, -40)
      ..close();
    final rightEar = Path()
      ..moveTo(25, -31)
      ..lineTo(30, -55)
      ..lineTo(7, -40)
      ..close();
    canvas.drawPath(leftEar, Paint()..color = orange);
    canvas.drawPath(rightEar, Paint()..color = orange);
    canvas.drawPath(
      Path()
        ..moveTo(-22, -36)
        ..lineTo(-25, -48)
        ..lineTo(-13, -40)
        ..close(),
      Paint()..color = pink,
    );
    canvas.drawPath(
      Path()
        ..moveTo(22, -36)
        ..lineTo(25, -48)
        ..lineTo(13, -40)
        ..close(),
      Paint()..color = pink,
    );
    canvas.drawOval(Rect.fromLTWH(-27, -4, 52, 41), Paint()..color = orange);
    canvas.drawOval(Rect.fromLTWH(-6, 3, 28, 29), Paint()..color = cream);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-22, 27, 15, 11),
        const Radius.circular(6),
      ),
      Paint()..color = cream,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(6, 27, 15, 11),
        const Radius.circular(6),
      ),
      Paint()..color = cream,
    );
    final stripe = Paint()
      ..color = deep
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(-23, 1), const Offset(-14, 4), stripe);
    canvas.drawLine(const Offset(-25, 11), const Offset(-15, 13), stripe);
    canvas.drawCircle(const Offset(0, -22), 25, Paint()..color = orange);
    canvas.drawOval(Rect.fromLTWH(-15, -18, 30, 18), Paint()..color = cream);
    canvas.drawCircle(
      const Offset(-17, -10),
      4.5,
      Paint()..color = pink.withValues(alpha: .65),
    );
    canvas.drawCircle(
      const Offset(17, -10),
      4.5,
      Paint()..color = pink.withValues(alpha: .65),
    );
    final ink = Paint()
      ..color = const Color(0xFF443122)
      ..strokeWidth = 2.3
      ..strokeCap = StrokeCap.round;
    if (holding) {
      canvas.drawPath(
        Path()
          ..moveTo(-13, -23)
          ..quadraticBezierTo(-9, -28, -5, -23),
        ink..style = PaintingStyle.stroke,
      );
      canvas.drawPath(
        Path()
          ..moveTo(5, -23)
          ..quadraticBezierTo(9, -28, 13, -23),
        ink..style = PaintingStyle.stroke,
      );
    } else {
      final eye = Paint()..color = const Color(0xFF3D2B1F);
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(-9, -24), width: 6, height: 8),
        eye,
      );
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(9, -24), width: 6, height: 8),
        eye,
      );
      final glint = Paint()..color = Colors.white;
      canvas.drawCircle(const Offset(-8, -26), 1.7, glint);
      canvas.drawCircle(const Offset(10, -26), 1.7, glint);
    }
    canvas.drawPath(
      Path()
        ..moveTo(-4, -16)
        ..lineTo(4, -16)
        ..lineTo(0, -12)
        ..close(),
      Paint()..color = const Color(0xFFE98378),
    );
    final line = Paint()
      ..color = const Color(0xFF6B4A35)
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
      Path()
        ..moveTo(0, -12)
        ..lineTo(0, -8),
      line,
    );
    canvas.drawPath(
      Path()
        ..moveTo(-7, -8)
        ..quadraticBezierTo(-3, -4, 0, -8)
        ..quadraticBezierTo(3, -4, 7, -8),
      line,
    );
    final whisker = Paint()
      ..color = const Color(0xFF6B4A35)
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(-15, -11), const Offset(-30, -14), whisker);
    canvas.drawLine(const Offset(-15, -7), const Offset(-30, -5), whisker);
    canvas.drawLine(const Offset(15, -11), const Offset(30, -14), whisker);
    canvas.drawLine(const Offset(15, -7), const Offset(30, -5), whisker);
    if (holding) {
      // The caught mouse follows the cat's transform and rests between its paws.
      _mouse(
        canvas,
        const Offset(2, 35),
        .74,
        index: index + 20,
        tilt: .18,
        time: time,
        worried: false,
      );
    }
    canvas.restore();
  }

  // _mouse draws one grey-blue mouse facing right. Large ears, a pink nose and
  // a thin wagging tail keep each animal readable at tablet size. A worried
  // brow appears while cats pounce, while the index staggers tail motion so a
  // row feels alive without changing the visible count.
  void _mouse(
    Canvas canvas,
    Offset center,
    double scale, {
    required int index,
    required double tilt,
    required double time,
    required bool worried,
  }) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(tilt);
    canvas.scale(scale);
    const fur = Color(0xFF8EA6C2);
    const light = Color(0xFFD9E5F2);
    const pink = Color(0xFFF2A1B1);
    final wag = math.sin(time * 5 * math.pi + index * 1.7) * 6;
    final tail = Path()
      ..moveTo(22, 7)
      ..cubicTo(38, 14, 44 + wag * .4, 2 + wag * .5, 36, -15 + wag * .3);
    canvas.drawPath(
      tail,
      Paint()
        ..color = const Color(0xFF7189A6)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.3
        ..strokeCap = StrokeCap.round,
    );
    final ear = Paint()..color = fur;
    canvas.drawCircle(const Offset(-13, -16), 11, ear);
    canvas.drawCircle(const Offset(11, -17), 11, ear);
    canvas.drawCircle(const Offset(-13, -16), 6.3, Paint()..color = pink);
    canvas.drawCircle(const Offset(11, -17), 6.3, Paint()..color = pink);
    canvas.drawOval(Rect.fromLTWH(-26, -18, 52, 38), Paint()..color = fur);
    canvas.drawOval(Rect.fromLTWH(-13, -3, 29, 18), Paint()..color = light);
    final foot = Paint()..color = pink;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-13, 15, 13, 8),
        const Radius.circular(4),
      ),
      foot,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(12, 14, 13, 8),
        const Radius.circular(4),
      ),
      foot,
    );
    final eye = Paint()..color = const Color(0xFF26384F);
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(-9, -6), width: 5, height: 6.5),
      eye,
    );
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(9, -7), width: 5, height: 6.5),
      eye,
    );
    final glint = Paint()..color = Colors.white;
    canvas.drawCircle(const Offset(-8, -8), 1.3, glint);
    canvas.drawCircle(const Offset(10, -9), 1.3, glint);
    if (worried) {
      final brow = Paint()
        ..color = const Color(0xFF26384F)
        ..strokeWidth = 1.5
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      canvas.drawLine(const Offset(-13, -15), const Offset(-6, -13), brow);
      canvas.drawLine(const Offset(5, -13), const Offset(12, -15), brow);
    }
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(22, -1), width: 6, height: 5),
      Paint()..color = pink,
    );
    final whisker = Paint()
      ..color = const Color(0xFF4F657E)
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(23, 1), const Offset(35, -3), whisker);
    canvas.drawLine(const Offset(23, 3), const Offset(35, 5), whisker);
    canvas.restore();
  }

  // _fraction draws equal sectors and emphasizes only the requested region.
  void _fraction(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2 + 4);
    final radius = math.min(size.width, size.height) * .32;
    for (var index = 0; index < problem.base; index++) {
      final start = -math.pi / 2 + index * 2 * math.pi / problem.base;
      final end = -math.pi / 2 + (index + 1) * 2 * math.pi / problem.base;
      final path = Path()
        ..moveTo(center.dx, center.dy)
        ..lineTo(
          center.dx + radius * math.cos(start),
          center.dy + radius * math.sin(start),
        )
        ..arcToPoint(
          Offset(
            center.dx + radius * math.cos(end),
            center.dy + radius * math.sin(end),
          ),
          radius: Radius.circular(radius),
          clockwise: true,
        )
        ..close();
      // A demonstration fills one sector at a time, retaining the original numerator at the final frame.
      final shaded =
          index < problem.height &&
          (cue != BoardCue.demo || index < progress * problem.height);
      final emphasized =
          cue == BoardCue.whole || (cue == BoardCue.shaded && shaded);
      canvas.drawPath(
        path,
        Paint()
          ..color = Color.lerp(
            shaded ? const Color(0xFF92CBFF) : Colors.white,
            emphasized
                ? (shaded ? const Color(0xFF479AEE) : const Color(0xFFE0EEFF))
                : Colors.white,
            cue == null || cue == BoardCue.demo ? 0 : progress * .85,
          )!,
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = const Color(0xFF2778FA)
          ..style = PaintingStyle.stroke
          ..strokeWidth = emphasized ? 2.2 + progress * 1.8 : 2.2,
      );
    }
  }

  // _trace adds a contrasting animated stroke along an exact exercise edge.
  void _trace(
    Canvas canvas,
    Offset start,
    Offset end,
    Color color, {
    bool dashed = false,
  }) {
    final paint = Paint()
      ..color = color.withValues(alpha: .25 + progress * .75)
      ..strokeWidth = 5 + progress * 2
      ..strokeCap = StrokeCap.round;
    final tip = Offset.lerp(start, end, progress)!;
    if (dashed) {
      _dashed(canvas, start, tip, paint);
    } else {
      canvas.drawLine(start, tip, paint);
    }
  }

  // _animateShape demonstrates why the area formulas preserve the exercise's
  // measurements. A parallelogram slides its left triangle one base length
  // to complete a rectangle. A triangle adds a copy rotated halfway around
  // the midpoint of its shared edge, so the pair forms a parallelogram with
  // the same base and height. Original grading dimensions never change.
  void _animateShape(
    Canvas canvas,
    double left,
    double top,
    double width,
    double height,
    double shear,
  ) {
    final a = Offset(left, top + height);
    final b = Offset(left + width, top + height);
    final d = Offset(left + shear, top);
    if (problem.kind == 0) {
      final c = d + Offset(width, 0);
      final foot = d + Offset(0, height);
      _piece(canvas, [foot, d, c, b], const Color(0xFFB7DCFF));
      final shift = Offset(width * progress, 0);
      _piece(canvas, [
        a + shift,
        d + shift,
        foot + shift,
      ], const Color(0xFFFFC775));
      _text(
        canvas,
        progress < .98 ? '把左侧三角形移到右边' : '面积不变：底 × 高',
        Offset(left + 10, top + height + 13),
        small: true,
      );
    } else {
      final pivot = Offset.lerp(d, b, .5)!;
      // Fit both triangles while the outer corner rotates beyond the original top and bottom of the figure.
      final angle = math.pi * progress;
      final extent =
          height * math.cos(angle).abs() +
          (width + shear) * math.sin(angle).abs();
      final zoom = math.min(1.0, height / extent);
      canvas.save();
      canvas.translate(pivot.dx, pivot.dy);
      canvas.scale(zoom);
      _piece(canvas, [
        a - pivot,
        d - pivot,
        b - pivot,
      ], const Color(0xFFB7DCFF));
      canvas.rotate(angle);
      _piece(canvas, [
        a - pivot,
        d - pivot,
        b - pivot,
      ], const Color(0xFFFFC775).withValues(alpha: .40 + .56 * progress));
      canvas.restore();
      _text(
        canvas,
        progress < .98 ? '把相同的三角形旋转半圈' : '原三角形占一半：底 × 高 ÷ 2',
        Offset(left + 10, top + height + 13),
        small: true,
      );
    }
  }

  // _piece paints a polygon used by the classroom transformation animation.
  void _piece(Canvas canvas, List<Offset> points, Color color) {
    final path = Path()..addPolygon(points, true);
    canvas.drawPath(path, Paint()..color = color);
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFF2C79F8)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.6
        ..strokeJoin = StrokeJoin.round,
    );
  }

  // _paintInk draws a completed or in-progress freehand stroke above the lesson diagram.
  void _paintInk(
    Canvas canvas,
    List<Offset> points,
    Color color, {
    bool dashed = false,
  }) {
    if (points.length < 2) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = dashed ? 2.3 : 3.3
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    if (!dashed) {
      final path = Path()..moveTo(points.first.dx, points.first.dy);
      for (final point in points.skip(1)) {
        path.lineTo(point.dx, point.dy);
      }
      canvas.drawPath(path, paint);
    } else {
      _dashed(canvas, points.first, points.last, paint);
    }
  }

  // _dashed draws evenly spaced segments for a perpendicular or learner-added guide line.
  void _dashed(Canvas canvas, Offset start, Offset end, Paint paint) {
    final distance = (end - start).distance;
    final direction = (end - start) / math.max(1, distance);
    for (double cursor = 0; cursor < distance; cursor += 13) {
      canvas.drawLine(
        start + direction * cursor,
        start + direction * math.min(cursor + 7, distance),
        paint,
      );
    }
  }

  // _text paints a label relative to its measured anchor. Center and right
  // alignment use the laid-out width so multi-digit measurements stay centered
  // below the base or clear of the left edge of the polygon.
  void _text(
    Canvas canvas,
    String value,
    Offset offset, {
    Color color = const Color(0xFF416184),
    bool small = false,
    TextAlign align = TextAlign.left,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: value,
        style: TextStyle(
          color: color,
          fontFamily: 'Roboto',
          fontSize: small ? 11 : 15,
          fontWeight: small ? FontWeight.w500 : FontWeight.w700,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final inset = switch (align) {
      TextAlign.center => painter.width / 2,
      TextAlign.right => painter.width,
      _ => 0.0,
    };
    painter.paint(canvas, offset.translate(-inset, 0));
    painter.dispose();
  }

  @override
  bool shouldRepaint(covariant _LessonPainter oldDelegate) =>
      problem.kind != oldDelegate.problem.kind ||
      problem.base != oldDelegate.problem.base ||
      problem.height != oldDelegate.problem.height ||
      cue != oldDelegate.cue ||
      progress != oldDelegate.progress ||
      !identical(ink, oldDelegate.ink) ||
      !identical(active, oldDelegate.active) ||
      ruler != oldDelegate.ruler ||
      tool != oldDelegate.tool;
}

// _HintCard provides one-step guidance and a low-friction visual demonstration button.
class _HintCard extends StatelessWidget {
  const _HintCard({required this.problem, required this.onDemo});

  // problem supplies a concept-specific hint associated with the visible exercise.
  final LessonProblem problem;

  // onDemo switches between the exercise and its first visual explanation step.
  final VoidCallback onDemo;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(
                Icons.auto_awesome_rounded,
                size: 18,
                color: Color(0xFF7197EE),
              ),
              SizedBox(width: 8),
              Text(
                '学习小提示',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF4A5E78),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Text(
            problem.hint,
            style: const TextStyle(
              fontSize: 11,
              height: 1.65,
              color: Color(0xFF8794A5),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: onDemo,
              icon: const Icon(Icons.play_arrow_rounded),
              label: const Text('看看图形演示'),
            ),
          ),
        ],
      ),
    ),
  );
}
