import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// doubao_dialogue.dart encodes and reads Volcengine's binary WebSocket frames
// for the /api/v3/realtime/dialogue service. Control requests carry gzip JSON;
// microphone packets carry gzip PCM on the same connection. Android already
// provides mono PCM, so the wire layer leaves the samples in their original
// byte order when packing and unpacking audio.
//
// Connection acknowledgements may include a connection identifier, while
// session events carry a session identifier. The decoder checks each length
// before interpreting the next field so a missing or unexpected identifier
// cannot shift the payload offset. The voice switch uses the session identifier to
// associate audio and completion events with its current call.

// DialogueEvent contains the wire event numbers used by the classroom conversation.
abstract final class DialogueEvent {
  // These client events start and close the connection and control a single speech session.
  static const startConnection = 1; // Open protocol connection.
  static const finishConnection = 2; // Close protocol connection.
  static const startSession = 100; // Send tutor configuration.
  static const finishSession = 102; // End current session.
  static const audioInput = 200; // Send microphone packet.
  static const sayHello = 300; // Read the new exercise.
  static const chatTtsText = 500; // Speak local guidance after ASREnded.

  // These server events confirm connection and session transitions and delimit streamed speech output.
  static const connectionStarted = 50; // Connection setup acknowledged.
  static const connectionFailed = 51; // Connection setup rejected.
  static const connectionFinished = 52; // Connection shutdown acknowledged.
  static const sessionStarted = 150; // Session setup acknowledged.
  static const sessionFinished = 152; // Session shutdown acknowledged.
  static const sessionFailed = 153; // Provider session failure.
  static const ttsSentenceStart = 350; // Spoken teacher sentence.
  static const ttsAudio = 352; // PCM playback packet.
  static const ttsEnded = 359; // Reply audio completed.
  static const asrInfo =
      450; // First recognized character; stops local playback.
  static const asrResponse = 451; // Recognized speech text.
  static const asrEnded = 459; // Automatic speech endpoint.
}

// DialogueFrame exposes metadata and playable audio for the classroom voice switch.
final class DialogueFrame {
  // DialogueFrame represents one validated incoming event or error frame.
  const DialogueFrame({
    this.event,
    this.sessionId,
    this.audio,
    this.errorCode,
    this.transcript,
    this.speech = false,
  });

  final int? event; // Provider event number.
  final String? sessionId; // Session wire identifier.
  final Uint8List? audio; // Decoded mono PCM.
  final int? errorCode; // Provider numeric error.
  final String? transcript; // Final question or teacher sentence.
  final bool speech; // Whether the frame reports recognized child speech.
}

// DoubaoDialogue implements the binary subset used by the tablet tutor.
abstract final class DoubaoDialogue {
  // These limits bound the wire input and inflated audio accepted from one WebSocket message.
  static const _maxFrame = 512 * 1024; // Bytes per message.
  static const _maxAudio = 256 * 1024; // Bytes after inflation.

  // newId produces a unique connection or session identifier for the protocol.
  static String newId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  // sessionSettings configures O2.0 with the PCM formats the Android bridge uses.
  // Keep-alive retains server-side speech detection when playback pauses the
  // audio upload. The lesson becomes the teacher's system role for this call.
  static Map<String, Object?> sessionSettings(String instructions) => {
    'tts': {
      'speaker': 'zh_female_vv_jupiter_bigtts',
      'audio_config': {
        'format': 'pcm_s16le',
        'sample_rate': 24000,
        'channel': 1,
      },
    },
    'asr': {
      'audio_info': {'format': 'pcm', 'sample_rate': 16000, 'channel': 1},
    },
    'dialog': {
      'bot_name': '小鲸老师',
      'system_role': instructions,
      'extra': {
        'model': '1.2.1.1',
        'input_mod': 'keep_alive',
        'strict_audit': true,
        'enable_music': false,
        'enable_volc_websearch': false,
      },
    },
  };

  // control creates a gzip JSON event for the binary WebSocket. Use a null
  // session ID only for connection events; session controls require the ID
  // sent in StartSession. An omitted payload becomes an empty JSON object.
  static Uint8List control(
    int event, {
    String? sessionId,
    Map<String, Object?> payload = const {},
  }) => _encode(0x14, 0x11, event, sessionId, utf8.encode(jsonEncode(payload)));

  // audioInput frames captured PCM as a binary event addressed to the session.
  static Uint8List audioInput(String sessionId, Uint8List pcm) =>
      _encode(0x24, 0x01, DialogueEvent.audioInput, sessionId, pcm);

  // _encode assembles the message header and its size-prefixed fields. The
  // message and format bytes encode the type, event flag, serialization, and
  // compression. Session events append a UTF-8 identifier after the event
  // number; connection events omit it. Payload size counts compressed bytes,
  // so receivers can find the message boundary before inflating audio or JSON.
  static Uint8List _encode(
    int type,
    int format,
    int event,
    String? sessionId,
    List<int> payload,
  ) {
    final packed = gzip.encode(payload);
    final session = sessionId == null ? null : utf8.encode(sessionId);
    final result = BytesBuilder(copy: false)
      ..add([0x11, type, format, 0])
      ..add(_uint32(event));
    if (session != null) {
      result
        ..add(_uint32(session.length))
        ..add(session);
    }
    result
      ..add(_uint32(packed.length))
      ..add(packed);
    return result.takeBytes();
  }

  // _uint32 writes the big-endian integers required by the wire format.
  static Uint8List _uint32(int number) =>
      (ByteData(4)..setUint32(0, number)).buffer.asUint8List();

  // decode reads server event metadata and inflates PCM when the event carries
  // playback audio. It throws FormatException for unsupported framing and
  // invalid sizes, leaving the voice control to close the call with a safe message.
  // Connection responses can send a size-prefixed connection ID before the
  // payload; a size consuming the entire remainder is the payload itself.
  // Error frames use an error code in place of event metadata.
  static DialogueFrame decode(List<int> message) {
    if (message.length < 4 || message.length > _maxFrame) {
      throw const FormatException('Invalid message size');
    }
    final bytes = message is Uint8List ? message : Uint8List.fromList(message);
    final headerSize = (bytes[0] & 0x0f) * 4;
    final type = bytes[1] >> 4;
    final flags = bytes[1] & 0x0f;
    final compression = bytes[2] & 0x0f;
    if (bytes[0] >> 4 != 1 || headerSize < 4 || headerSize > bytes.length) {
      throw const FormatException('Invalid protocol header');
    }
    final reader = _FrameReader(bytes, headerSize);
    if (type == 0xf) {
      final errorCode = reader.uint32();
      reader.payload();
      return DialogueFrame(errorCode: errorCode);
    }
    if ((type != 0x9 && type != 0xb) || (flags & 4) == 0) {
      throw const FormatException('Unexpected message type');
    }
    // Only the low bit signals a sequence field; the other low bit can mark a terminal packet without a sequence.
    if ((flags & 1) != 0) reader.uint32();
    final event = reader.uint32();
    String? sessionId;
    if (event >= DialogueEvent.connectionStarted &&
        event <= DialogueEvent.connectionFinished) {
      // Volcengine replies may include a connection ID, while an ID-free reply begins directly with an exact payload length.
      final length = reader.uint32();
      if (length == reader.remaining) return DialogueFrame(event: event);
      reader.take(length);
    } else {
      sessionId = utf8.decode(reader.take(reader.uint32()));
    }
    final payload = reader.payload();
    if (event == DialogueEvent.ttsSentenceStart && payload.isNotEmpty) {
      final json = jsonDecode(utf8.decode(_unpack(payload, compression)));
      final text = json is Map ? json['text'] : null;
      return DialogueFrame(
        event: event,
        sessionId: sessionId,
        transcript: text is String ? text : null,
      );
    }
    if (event == DialogueEvent.asrResponse) {
      // Consume only final results so partial words cannot change the diagram before the child finishes speaking.
      final json = jsonDecode(utf8.decode(_unpack(payload, compression)));
      final results = json is Map ? json['results'] : null;
      final finalText = results is List
          ? results
                .whereType<Map>()
                .where((result) => result['is_interim'] == false)
                .map((result) => result['text'])
                .whereType<String>()
                .join(' ')
          : '';
      return DialogueFrame(
        event: event,
        sessionId: sessionId,
        transcript: finalText,
        speech: true,
      );
    }
    // The first-character notice carries no text the switch needs, so its
    // payload is left unread and only the fact that speech started is reported.
    if (event == DialogueEvent.asrInfo) {
      return DialogueFrame(event: event, sessionId: sessionId, speech: true);
    }
    if (event != DialogueEvent.ttsAudio) {
      return DialogueFrame(event: event, sessionId: sessionId);
    }
    if (type != 0xb || bytes[2] >> 4 != 0 || compression > 1) {
      throw const FormatException('Unexpected audio encoding');
    }
    final audio = _unpack(payload, compression);
    if (audio.isEmpty || audio.length.isOdd) {
      throw const FormatException('Invalid PCM size');
    }
    return DialogueFrame(event: event, sessionId: sessionId, audio: audio);
  }

  // _unpack returns a bounded payload for either PCM playback or ASR parsing.
  // Compressed payloads are collected incrementally so their decoded length
  // stays within the same limit imposed on uncompressed messages.
  static Uint8List _unpack(Uint8List payload, int compression) {
    if (compression == 1) {
      // Bound decompressed audio independently of its wire length so a small compressed frame cannot monopolize playback memory.
      final output = _AudioSink(_maxAudio);
      final decoder = gzip.decoder.startChunkedConversion(output);
      decoder.add(payload);
      decoder.close();
      return output.bytes.takeBytes();
    }
    if (compression != 0 || payload.length > _maxAudio) {
      throw const FormatException('Invalid payload encoding or size');
    }
    return payload;
  }
}

// _FrameReader advances through a bounded view of one WebSocket message.
final class _FrameReader {
  // _FrameReader begins after the already validated binary header.
  _FrameReader(this.bytes, this.offset);

  final Uint8List bytes; // Complete message bytes.
  int offset; // Next unread byte.

  // remaining reports how many unread bytes the message contains.
  int get remaining => bytes.length - offset;

  // uint32 reads one big-endian integer and advances four bytes.
  int uint32() => ByteData.sublistView(take(4)).getUint32(0);

  // take returns a zero-copy view of the next field. It rejects any length
  // exceeding the unread message so later fields cannot escape the frame.
  Uint8List take(int length) {
    if (length > remaining) throw const FormatException('Truncated message');
    final start = offset;
    offset += length;
    return Uint8List.sublistView(bytes, start, offset);
  }

  // payload reads the last field and requires its size to consume the message.
  // Each WebSocket message in this protocol carries exactly one binary frame.
  Uint8List payload() {
    final length = uint32();
    if (length != remaining) {
      throw const FormatException('Invalid payload size');
    }
    return take(length);
  }
}

// _AudioSink collects decoded gzip output within one playback frame's budget.
final class _AudioSink implements Sink<List<int>> {
  // _AudioSink accepts at most limit bytes of inflated PCM.
  _AudioSink(this.limit);

  final int limit; // Maximum decoded bytes.
  final bytes = BytesBuilder(); // Bounded playback buffer.

  // add stores one decoder chunk and throws once it exceeds the allowed PCM
  // size. BytesBuilder copies the chunk so decoder buffers can be reused.
  @override
  void add(List<int> chunk) {
    if (chunk.length > limit - bytes.length) {
      throw const FormatException('PCM payload too large');
    }
    bytes.add(chunk);
  }

  // close completes the decoder callback with the collected bytes intact.
  @override
  void close() {}
}
