import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'classroom_api.dart';
import 'doubao_dialogue.dart';
import 'lesson.dart';

// voice_dialog.dart hosts the classroom's inline microphone switch and consent.
// The switch starts automatic speech detection for the current lesson after
// permission and allows immediate shutdown. Both consent and errors share the
// classroom layout with the diagram and text conversation.
//
// The Android bridge owns hardware and the WebSocket owns provider transport.
// Both can complete after the learner turns off voice, so callbacks are scoped
// to a call generation. Leaving the classroom or backgrounding the app invalidates
// that generation before stopping the microphone, speaker, and socket. The
// provider detects speech endpoints automatically. The app pauses microphone
// uploads while Android drains the reply, so speaker audio stays out of the
// next question, unless the family enabled interruption and the device cancels
// the speaker's echo. Final transcripts can request a local action. Replacing the
// exercise retires the old stream immediately; the next session reads only
// the question actually displayed. Teacher narration can only point at it.
//
// A completed turn is answered by the provider at once, so the switch never
// waits for a picture to be drawn. A narration that arrives from a background
// scene is spoken into the same session as soon as the child is not talking;
// a session that ignores it is replaced by one that reads it as its opening line.

// VoiceAnnouncer holds one finished narration until the live voice session can
// read it. The classroom queues a narration when a background scene arrives,
// and the switch takes it at the next moment the child is not speaking.
class VoiceAnnouncer extends ChangeNotifier {
  String? _pending; // Narration waiting for a quiet moment.

  // pending is the narration waiting to be read, or null when there is none.
  String? get pending => _pending;

  // queue stores a narration and tells the switch to look for it. A narration
  // already waiting is replaced, because only the newest scene is on screen.
  void queue(String text) {
    _pending = text;
    notifyListeners();
  }

  // take removes the waiting narration and returns it, or null when none waits.
  String? take() {
    final text = _pending;
    _pending = null;
    return text;
  }

  // cancel drops the waiting narration without reading it.
  void cancel() {
    if (_pending == null) return;
    _pending = null;
    notifyListeners();
  }
}

// VoiceReaction tells the switch how to narrate a completed classroom action.
class VoiceReaction {
  // VoiceReaction keeps normal provider speech unless a local phrase is supplied.
  const VoiceReaction([this.phrase]) : refresh = false, stop = false;

  // VoiceReaction.replace reads the new lesson after the next session starts.
  const VoiceReaction.replace() : phrase = null, refresh = true, stop = false;

  // VoiceReaction.stop releases recording immediately without awaiting a spoken reply.
  const VoiceReaction.stop() : phrase = null, refresh = false, stop = true;

  final String? phrase; // Optional local narration.
  final bool refresh; // Requires replacement session.
  final bool stop; // Requested microphone shutdown.
}

// VoiceToggle provides hands-free tutoring from an unobtrusive classroom control.
class VoiceToggle extends StatefulWidget {
  // VoiceToggle binds an authenticated socket opener to a changing lesson.
  // It owns the socket while the learner keeps voice on in the foreground.
  const VoiceToggle({
    super.key,
    required this.openVoice,
    required this.lesson,
    required this.configured,
    required this.onCue,
    this.onSpeech,
    this.onSettings,
    this.announcer,
    this.bargeIn = false,
  });

  final Future<WebSocket> Function()
  openVoice; // Authenticated provider connection.
  final LessonContext lesson; // Selected subject and grade.
  final bool configured; // Voice key presence.
  final ValueChanged<BoardCue> onCue; // Current diagram callback.
  // onSpeech receives only learner transcripts; returning null allows normal
  // tutoring and diagram matching. It answers synchronously, so nothing the
  // classroom starts from a transcript can delay the teacher's reply.
  final VoiceReaction? Function(String)? onSpeech;
  final VoidCallback? onSettings; // Missing credential shortcut.
  final VoiceAnnouncer? announcer; // Background narrations waiting to be read.
  final bool bargeIn; // Whether the child may talk over the teacher.

  // createState creates a fresh consent and audio lifecycle for this route.
  @override
  State<VoiceToggle> createState() => _VoiceToggleState();
}

// _VoicePhase distinguishes consent, open microphone, reply, and shutdown states.
enum _VoicePhase { off, consent, connecting, listening, waiting, playing }

// _VoiceToggleState coordinates Android capture and one active Doubao session.
class _VoiceToggleState extends State<VoiceToggle> with WidgetsBindingObserver {
  // These channel names pair the Flutter controls and PCM stream with the Android bridge.
  static const _audio = MethodChannel('classroom/voice/audio');
  static const _microphone = EventChannel('classroom/voice/capture');

  _VoicePhase _phase = _VoicePhase.off; // Current voice phase.
  WebSocket? _socket; // Active provider stream.
  StreamSubscription<dynamic>? _frames; // Provider event subscription.
  Completer<void>? _closeAck; // Session closure signal.
  String? _sessionId; // Current binary session identifier.
  bool _connectionReady = false; // Protocol connection acknowledged.
  bool _sessionReady = false; // Session creation acknowledged.
  bool _finishing = false; // Speaker cleanup in progress.
  bool _confirmed = false; // Consent for this classroom visit.
  String? _transcript; // Latest final ASR result.
  bool _pointed = false; // One annotation per spoken turn.
  // _speaking reports that the provider is recognizing the child's voice.
  bool _speaking = false;
  // _interrupted marks a reply the child talked over; its remaining frames are stale.
  bool _interrupted = false;
  // _bargeIn reports that the device cancels speaker echo, so the microphone
  // stays open while the teacher speaks.
  bool _bargeIn = false;
  // _announce waits for a replacement session to confirm the new lesson before reading it aloud.
  bool _announce = false;
  // _queuedHello is a narration a replacement session must read instead of the lesson opening.
  String? _queuedHello;
  Timer? _announceTimer; // Deadline for a narration the session ignored.
  // _announcing is the narration injected into the session and not yet spoken.
  String? _announcing;
  StreamSubscription<dynamic>? _capture; // Android microphone subscription.
  Future<void>? _stopped; // Audio cleanup before starting another capture.
  Timer? _deadline; // Current phase deadline.
  String? _error; // User-visible failure message.
  int _generation = 0; // Lifetime for async callbacks.

  // initState registers for lifecycle changes and the narration queue.
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.announcer?.addListener(_flushAnnouncement);
  }

  // didUpdateWidget reconnects after a change of subject, grade or exercise.
  // A spoken replacement already stopped the old session inside its ASR callback.
  // In that case the parent rebuild supplies the confirmed question, even when
  // the requested measurements reproduce the old question exactly. A credential
  // edit always takes precedence over reconnecting. Ordinary pointer and hint
  // updates preserve the active stream and conversation history, and a new
  // generated scene keeps the session because its spoken instructions do not change.
  @override
  void didUpdateWidget(covariant VoiceToggle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.announcer != widget.announcer) {
      oldWidget.announcer?.removeListener(_flushAnnouncement);
      widget.announcer?.addListener(_flushAnnouncement);
    }
    if (!oldWidget.configured && widget.configured) _error = null;
    if (!widget.configured && _phase == _VoicePhase.consent) {
      _phase = _VoicePhase.off;
    }
    if (!_enabled) return;
    if (!widget.configured) {
      _turnOff();
    } else if ((_announce &&
            _socket == null &&
            _phase == _VoicePhase.waiting) ||
        oldWidget.lesson.voiceInstructions != widget.lesson.voiceInstructions) {
      // Preserve the pending native stop when the learner already requested replacement before this widget update.
      if (_socket != null || !_announce) _stop();
      _announce = true;
      unawaited(_connect());
    }
  }

  // _enabled reports whether the microphone switch currently owns a session.
  bool get _enabled =>
      _phase != _VoicePhase.off && _phase != _VoicePhase.consent;

  // didChangeAppLifecycleState ends active voice when Android backgrounds the
  // app. The transient inactive state can occur during the Android permission
  // prompt, so it leaves the permission flow intact.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) &&
        _enabled) {
      _fail('离开课堂时，麦克风和语音会话已关闭。');
    }
  }

  // dispose cancels observers and shuts down active audio and transport resources.
  @override
  void dispose() {
    widget.announcer?.removeListener(_flushAnnouncement);
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  // _active reports whether an asynchronous completion belongs to this call.
  bool _active(int generation) => mounted && generation == _generation;

  // _waitingForReply reports whether the current phase accepts provider audio.
  bool get _waitingForReply =>
      _phase == _VoicePhase.waiting || _phase == _VoicePhase.playing;

  // _uploading reports whether microphone packets reach the provider. A
  // speaking teacher normally mutes the microphone so the speaker is not
  // recognized; interruption keeps it open because the device cancels that echo.
  bool get _uploading =>
      _phase == _VoicePhase.listening || (_bargeIn && _waitingForReply);

  // _stop invalidates the call before stopping its resources. It clears the
  // widget's handles synchronously so repeated shutdown cannot close another
  // call's socket or use an old microphone subscription. The close helper owns
  // the captured socket and subscription until the provider acknowledges the
  // session or the close timeout expires. Android receives a separate stop
  // immediately, so it can release the microphone and discard queued playback
  // while the close handshake is still outstanding.
  void _stop() {
    // Cancel callbacks before closing the resources, since both close and cancellation can complete with pending events.
    _generation++;
    _deadline?.cancel();
    _announceTimer?.cancel();
    _announceTimer = null;
    _announcing = null;
    final socket = _socket;
    final frames = _frames;
    final ack = _closeAck;
    final sessionId = _sessionReady ? _sessionId : null;
    final connected = _connectionReady;
    _socket = null;
    _frames = null;
    _closeAck = null;
    _sessionId = null;
    _connectionReady = _sessionReady = _finishing = false;
    _speaking = _interrupted = _bargeIn = false;
    final capture = _capture;
    _capture = null;
    _transcript = null;
    _announce = false;
    if (socket != null) {
      unawaited(_closeSocket(socket, frames, ack, sessionId, connected));
    }
    if (_enabled) {
      // EventChannel removes its Dart handler synchronously. The audio bridge's
      // stop acknowledgement orders the next capture after native shutdown.
      unawaited(capture?.cancel());
      // A detached engine can reject stop. The retired generation still drops any late audio events from that engine.
      _stopped = _audio
          .invokeMethod<void>('stop')
          .then<void>((_) {}, onError: (Object _) {});
    }
  }

  // _closeSocket finishes the acknowledged session before ending the provider
  // connection. The old subscription stays alive briefly so it can signal a
  // FinishSession acknowledgement or a remote disconnect. The generation has
  // already changed, so the old stream cannot affect a new call. The timeout
  // limits how long the subscription stays alive when the provider is silent,
  // and local closure still runs when either provider command fails.
  Future<void> _closeSocket(
    WebSocket socket,
    StreamSubscription<dynamic>? frames,
    Completer<void>? ack,
    String? sessionId,
    bool connected,
  ) async {
    try {
      if (sessionId != null && ack != null && !ack.isCompleted) {
        socket.add(
          DoubaoDialogue.control(
            DialogueEvent.finishSession,
            sessionId: sessionId,
          ),
        );
        // Give the provider time to acknowledge the session before releasing the protocol connection and transport.
        await ack.future.timeout(const Duration(seconds: 2), onTimeout: () {});
      }
      if (connected) {
        socket.add(DoubaoDialogue.control(DialogueEvent.finishConnection));
      }
    } catch (_) {
      // A failed or unacknowledged provider shutdown must still release the local stream and socket.
    } finally {
      try {
        await frames?.cancel();
      } finally {
        unawaited(
          socket
              .close(WebSocketStatus.normalClosure)
              .then<void>((_) {}, onError: (Object _) {}),
        );
      }
    }
  }

  // _fail turns voice off and displays the failure beside the switch.
  void _fail(String message) {
    _stop();
    _queuedHello = null;
    if (!mounted) return;
    setState(() {
      _error = message;
      _phase = _VoicePhase.off;
    });
  }

  // _turnOff clears consent prompts or active resources when the switch is off.
  void _turnOff() {
    _stop();
    _queuedHello = null;
    setState(() {
      _phase = _VoicePhase.off;
      _error = null;
    });
  }

  // _toggle flips the session state and shows an inline disclosure before the
  // first activation. Missing credentials are explained beside the control.
  void _toggle() {
    if (_enabled || _phase == _VoicePhase.consent) {
      _turnOff();
    } else if (!widget.configured) {
      if (widget.onSettings != null) {
        widget.onSettings!();
      } else {
        setState(() => _error = '请在模型密钥设置中填写豆包语音 API Key。');
      }
    } else if (!_confirmed) {
      setState(() {
        _phase = _VoicePhase.consent;
        _error = null;
      });
    } else {
      unawaited(_connect());
    }
  }

  // _connect waits for permission and opens the provider WebSocket. It sends
  // StartConnection after subscribing so the provider can acknowledge it
  // immediately. The receiver then sends StartSession with the lesson context
  // and enables microphone controls only after SessionStarted. If the route
  // closes during the WebSocket upgrade, its generation changes; the returned
  // socket is closed without sending the lesson or starting any audio.
  Future<void> _connect() async {
    final generation = ++_generation;
    setState(() {
      _phase = _VoicePhase.connecting;
      _error = null;
    });
    try {
      await _stopped;
      if (!_active(generation)) return;
      final granted = await _audio.invokeMethod<bool>('permission');
      if (!_active(generation)) return;
      if (granted != true) {
        _fail('需要麦克风权限才能开始语音。可在 Android 设置中开启。');
        return;
      }
      final socket = await widget.openVoice();
      // The connect future may finish after disposal; close its socket before sending any exercise or audio.
      if (!_active(generation)) {
        await socket.close(WebSocketStatus.normalClosure);
        return;
      }
      _socket = socket;
      final sessionId = _sessionId = DoubaoDialogue.newId();
      final ack = _closeAck = Completer<void>();
      _frames = socket.listen(
        (Object? data) => _receive(data, generation, sessionId, ack),
        onError: (Object _) {
          if (!ack.isCompleted) ack.complete();
          if (_active(generation)) _fail('语音连接中断，请重试。');
        },
        onDone: () {
          if (!ack.isCompleted) ack.complete();
          if (_active(generation)) _fail('语音会话已结束，可以重新开始。');
        },
      );
      // The deadline covers both binary acknowledgements, which arrive after the WebSocket upgrade has already completed.
      _deadline = Timer(
        const Duration(seconds: 20),
        () => _fail('豆包语音连接超时，请重试。'),
      );
      socket.add(DoubaoDialogue.control(DialogueEvent.startConnection));
    } on ApiException catch (exception) {
      if (_active(generation)) _fail(exception.message);
    } catch (_) {
      if (_active(generation)) _fail('暂时无法开启本机语音。');
    }
  }

  // _receive applies binary provider events to a single session and forwards
  // audio to Android during the reply. ConnectionStarted authorizes session
  // setup, and only SessionStarted for the requested session authorizes capture.
  // A closing session can acknowledge FinishSession after its generation is
  // invalidated; other events from that generation cannot change the screen.
  // ASR and sentence events can point to the exercise. TTSEnded drains
  // playback before the next turn becomes available.
  void _receive(
    Object? data,
    int generation,
    String sessionId,
    Completer<void> ack,
  ) {
    try {
      if (!_active(generation) && ack.isCompleted) return;
      if (data is! List<int>) throw const FormatException();
      final frame = DoubaoDialogue.decode(data);
      if (frame.sessionId != null && frame.sessionId != sessionId) return;
      // A session acknowledgement can arrive after the route closes, so signal the cleanup before checking UI ownership.
      if (frame.event == DialogueEvent.sessionFinished && !ack.isCompleted) {
        ack.complete();
      }
      if (!_active(generation)) return;
      if (frame.errorCode != null) {
        final announcing = _announcing;
        if (announcing != null) {
          // A session that refuses the injected sentence is replaced by one that reads it as its opening line.
          _replaceSessionWith(announcing);
          return;
        }
        _fail('豆包实时语音请求失败（${frame.errorCode}），请检查服务权限或额度。');
        return;
      }
      switch (frame.event) {
        case DialogueEvent.connectionStarted
            when _phase == _VoicePhase.connecting && !_connectionReady:
          _connectionReady = true;
          _socket!.add(
            DoubaoDialogue.control(
              DialogueEvent.startSession,
              sessionId: sessionId,
              payload: DoubaoDialogue.sessionSettings(
                widget.lesson.voiceInstructions,
              ),
            ),
          );
        case DialogueEvent.sessionStarted
            when _phase == _VoicePhase.connecting &&
                _connectionReady &&
                !_sessionReady:
          _sessionReady = true;
          _deadline?.cancel();
          unawaited(_startCapture(generation));
          if (_announce) {
            // SayHello introduces only the new question. Its narration must not trigger a second drawing or count as an answer.
            _announce = false;
            _waitForTeacher(generation);
            _pointed = true;
            _socket!.add(
              DoubaoDialogue.control(
                DialogueEvent.sayHello,
                sessionId: sessionId,
                payload: {'content': _queuedHello ?? widget.lesson.openingLine},
              ),
            );
            _queuedHello = null;
          }
        case DialogueEvent.asrInfo || DialogueEvent.asrResponse
            when _bargeIn && _waitingForReply:
          // Recognized speech during a reply means the child talked over the
          // teacher; everything still arriving for that reply is stale.
          _interrupt();
          if (frame.event == DialogueEvent.asrResponse) {
            _hear(frame.transcript);
          }
        case DialogueEvent.asrResponse when _phase == _VoicePhase.listening:
          _speaking = true;
          _hear(frame.transcript);
        case DialogueEvent.asrEnded when _phase == _VoicePhase.listening:
          _speaking = false;
          _interrupted = false;
          _beginReply(generation, endpoint: true);
        case DialogueEvent.asrEnded when _waitingForReply && !_finishing:
          // The reply to this turn already started, so its late transcript must not start a second action.
          _speaking = false;
          _transcript = null;
        case DialogueEvent.ttsSentenceStart
            when _waitingForReply && !_pointed && !_interrupted:
          // If the question was underspecified, use the first supported reference in the spoken explanation to guide attention.
          _pointTo(frame.transcript);
        case DialogueEvent.ttsAudio
            when (_phase == _VoicePhase.listening || _waitingForReply) &&
                !_finishing &&
                !_interrupted:
          // Audio proves the session accepted an injected narration.
          _acceptAnnouncement();
          if (_phase == _VoicePhase.listening) {
            _beginReply(generation, endpoint: false);
          }
          if (!_active(generation)) return;
          if (_phase == _VoicePhase.waiting) {
            setState(() => _phase = _VoicePhase.playing);
          }
          unawaited(
            _audio.invokeMethod<void>('play', frame.audio!).catchError((
              Object _,
            ) {
              if (_active(generation)) _fail('本机语音播放失败，请重试。');
            }),
          );
        case DialogueEvent.ttsEnded when _waitingForReply && !_interrupted:
          unawaited(_finishPlayback(generation));
        case DialogueEvent.sessionFinished || DialogueEvent.connectionFinished:
          _fail('豆包语音会话已结束，可以重新开始。');
        case DialogueEvent.connectionFailed || DialogueEvent.sessionFailed:
          _fail('豆包实时语音未能启动，请检查 API Key 是否开通端到端实时语音。');
      }
    } catch (_) {
      if (_active(generation)) _fail('豆包返回了无法读取的语音数据。');
    }
  }

  // _hear merges one final recognition result into the current transcript.
  // Cumulative finals and consecutive segments are accepted, while a repeated
  // final must not submit the same spoken answer twice.
  void _hear(String? transcript) {
    if (transcript == null || transcript.isEmpty) return;
    final previous = _transcript;
    _transcript = previous == null || transcript.startsWith(previous)
        ? transcript
        : previous.endsWith(transcript)
        ? previous
        : '$previous$transcript';
  }

  // _pointTo matches a spoken line against the active lesson's supported cues.
  // The question takes precedence over later narration, so a comparison stays
  // visible throughout the teacher's reply even when it mentions another edge.
  void _pointTo(String? text) {
    if (text == null) return;
    final cue = BoardCue.fromUtterance(text, widget.lesson.board);
    if (cue != null) {
      _pointed = true;
      widget.onCue(cue);
    }
  }

  // _startCapture keeps one Android subscription while the voice switch is on.
  // Capture packets are forwarded only while uploading; while the teacher
  // speaks without interruption, dropping packets keeps the tablet's speaker
  // out of recognition. Android reports whether it could cancel speaker echo,
  // which decides whether interruption stays available for this session.
  Future<void> _startCapture(int generation) async {
    setState(() => _phase = _VoicePhase.listening);
    try {
      _capture = _microphone.receiveBroadcastStream().listen(
        (Object? packet) {
          if (_active(generation) &&
              _uploading &&
              packet is Uint8List &&
              packet.isNotEmpty) {
            try {
              _socket!.add(DoubaoDialogue.audioInput(_sessionId!, packet));
            } catch (_) {
              _fail('麦克风音频发送失败，请重试。');
            }
          }
        },
        onError: (Object _) {
          if (_active(generation)) _fail('麦克风读取失败，请重试。');
        },
      );
      final echo = await _audio.invokeMethod<bool>('startCapture', {
        'echoCancellation': widget.bargeIn,
      });
      if (!_active(generation)) return;
      _bargeIn = widget.bargeIn && echo == true;
      _flushAnnouncement();
    } catch (_) {
      if (_active(generation)) _fail('无法开启麦克风，请检查权限后重试。');
    }
  }

  // _beginReply applies at most one local action to the completed question.
  // Replacing a lesson invalidates the old stream synchronously because its
  // first PCM packet can arrive before Flutter rebuilds the new diagram. The
  // next widget update opens the replacement. For in-place guidance the binary
  // protocol accepts a custom reply only after ASREnded. Early audio therefore
  // retains provider narration while still executing the requested board action.
  // The classroom answers synchronously, so the provider's own reply starts
  // without waiting for anything the transcript set in motion.
  void _beginReply(int generation, {required bool endpoint}) {
    _waitForTeacher(generation);
    final transcript = _transcript;
    _transcript = null;
    final handler = widget.onSpeech;
    if (transcript == null || handler == null) {
      _applyReaction(generation, transcript, null, endpoint: endpoint);
      return;
    }
    VoiceReaction? reaction;
    try {
      reaction = handler(transcript);
    } catch (_) {
      if (_active(generation)) _fail('刚才没想出来，请再试一次。');
      return;
    }
    _applyReaction(generation, transcript, reaction, endpoint: endpoint);
  }

  // _applyReaction executes the resolved action for one learner turn. The
  // transcript is retained so a normal provider reply can still choose a
  // diagram cue.
  void _applyReaction(
    int generation,
    String? transcript,
    VoiceReaction? reaction, {
    required bool endpoint,
  }) {
    if (!_active(generation)) return;
    _pointed = reaction != null;
    if (reaction == null) {
      _pointTo(transcript);
    } else if (reaction.stop) {
      _turnOff();
    } else if (reaction.refresh) {
      // Retire the socket before another queued event can speak or highlight a feature of the previous question.
      _stop();
      _announce = true;
    } else if (endpoint && reaction.phrase != null) {
      _speak(reaction.phrase!);
    }
  }

  // _speak asks the session to read one local sentence in place of a reply.
  void _speak(String text) {
    _pointed = true;
    _waitForTeacher(_generation);
    // Doubao accepts the sentence in the start packet followed by a separate empty end packet for this turn.
    for (final start in [true, false]) {
      _socket!.add(
        DoubaoDialogue.control(
          DialogueEvent.chatTtsText,
          sessionId: _sessionId,
          payload: {
            'start': start,
            'content': start ? text : '',
            'end': !start,
          },
        ),
      );
    }
  }

  // _flushAnnouncement reads a waiting narration when the session can speak
  // it. A switch that is off drops the narration, because the stage already
  // shows its text and it would be stale by the next session. A session that
  // refuses the text, or receives it but sends no audio for it, is replaced by
  // one that reads the narration as its opening line.
  void _flushAnnouncement() {
    final announcer = widget.announcer;
    if (announcer == null || announcer.pending == null) return;
    if (!_enabled) {
      announcer.cancel();
      return;
    }
    if (!_sessionReady ||
        _phase != _VoicePhase.listening ||
        _speaking ||
        _finishing) {
      return;
    }
    final text = announcer.take();
    if (text == null) return;
    _announcing = text;
    _speak(text);
    _announceTimer?.cancel();
    _announceTimer = Timer(const Duration(seconds: 3), () {
      final announcing = _announcing;
      if (announcing != null && _active(_generation)) {
        _replaceSessionWith(announcing);
      }
    });
  }

  // _acceptAnnouncement clears the fallback deadline once audio proves the
  // session accepted an injected narration.
  void _acceptAnnouncement() {
    _announceTimer?.cancel();
    _announceTimer = null;
    _announcing = null;
  }

  // _replaceSessionWith opens a fresh session that reads the given narration
  // first. It is the fallback for a session that refused or ignored an
  // injected sentence.
  void _replaceSessionWith(String text) {
    _queuedHello = text;
    _announcing = null;
    _stop();
    _announce = true;
    unawaited(_connect());
  }

  // _interrupt stops the teacher because the child started talking. The
  // speaker drops its queued audio immediately, and the reply that was in
  // progress is marked stale until the child's own turn ends.
  void _interrupt() {
    _speaking = true;
    _interrupted = true;
    _finishing = false;
    _deadline?.cancel();
    _acceptAnnouncement();
    unawaited(
      _audio
          .invokeMethod<void>('discard')
          .then<void>((_) {}, onError: (Object _) {}),
    );
    setState(() => _phase = _VoicePhase.listening);
  }

  // _waitForTeacher suspends microphone uploads throughout a spoken reply.
  // A replacement lesson or shutdown cancels the deadline, and the generation
  // guard prevents an obsolete timeout from ending the new session.
  void _waitForTeacher(int generation) {
    setState(() => _phase = _VoicePhase.waiting);
    _deadline?.cancel();
    // Limit a stalled synthesis or speaker drain to 55 seconds.
    _deadline = Timer(const Duration(seconds: 55), () {
      if (_active(generation)) _fail('等待语音回复超时，请重试。');
    });
  }

  // _finishPlayback restores automatic uploading after the speaker drains.
  // Waiting for native playback prevents speaker feedback, while the generation
  // check keeps an old drain from turning voice back on after shutdown.
  Future<void> _finishPlayback(int generation) async {
    if (_finishing || !_waitingForReply) return;
    _finishing = true;
    try {
      await _audio.invokeMethod<void>('drain');
      if (!_active(generation)) return;
      _finishing = false;
      _deadline?.cancel();
      setState(() => _phase = _VoicePhase.listening);
      _flushAnnouncement();
    } catch (_) {
      if (_active(generation)) _fail('语音播放未完成，请重试。');
    }
  }

  // build keeps status, consent and errors in the classroom's normal layout.
  @override
  Widget build(BuildContext context) {
    final label = switch (_phase) {
      _VoicePhase.off => '点我说话',
      _VoicePhase.consent => '取消',
      _VoicePhase.connecting => '连接中',
      _VoicePhase.listening => '我在听',
      _VoicePhase.waiting || _VoicePhase.playing => '小鲸在讲',
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Semantics(
          toggled: _enabled,
          liveRegion: true,
          hint: _enabled ? '点击关闭语音' : '开启语音',
          child: FilledButton.tonalIcon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(156, 56),
              textStyle: const TextStyle(
                fontFamily: 'Roboto',
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
              backgroundColor: _phase == _VoicePhase.listening
                  ? const Color(0xFF10755E)
                  : const Color(0xFF2563DC),
              foregroundColor: Colors.white,
            ),
            onPressed: _toggle,
            icon: Icon(
              _waitingForReply
                  ? Icons.graphic_eq_rounded
                  : _enabled
                  ? Icons.mic
                  : Icons.mic_none_rounded,
              size: 26,
            ),
            label: Text(label),
          ),
        ),
        if (_phase == _VoicePhase.consent)
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              const Text(
                '请家长确认：开启后麦克风音频和当前画面会发给豆包。应用不保存录音。',
                style: TextStyle(fontSize: 12),
              ),
              TextButton(
                onPressed: () {
                  _confirmed = true;
                  unawaited(_connect());
                },
                child: const Text('同意开启'),
              ),
            ],
          ),
        if (_error != null)
          Semantics(
            liveRegion: true,
            child: Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 12,
              ),
            ),
          ),
      ],
    );
  }
}
