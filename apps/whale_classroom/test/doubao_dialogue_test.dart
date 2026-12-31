import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:whale_classroom/doubao_dialogue.dart';

// doubao_dialogue_test.dart checks provider byte layouts with independent wire
// fixtures. Connection metadata and sequence flags determine where PCM starts,
// so the tests exercise those differences and verify that invalid lengths and
// excessive inflated audio are rejected before playback.

// main verifies frame decoding separately from the voice widget lifecycle.
void main() {
  // A provider may acknowledge StartConnection without including a connection
  // identifier. The bytes immediately after the event must be read as payload.
  test('accepts a connection response without a connection identifier', () {
    final frame = DoubaoDialogue.decode([
      0x11,
      0x94,
      0x10,
      0,
      0,
      0,
      0,
      50,
      0,
      0,
      0,
      2,
      0x7b,
      0x7d,
    ]);
    expect(frame.event, 50);
    expect(frame.sessionId, isNull);
  });

  // Terminal audio may carry a negative sequence or omit the sequence entirely.
  // Neither layout changes the session identifier or uncompressed PCM returned.
  test('reads raw PCM with and without a terminal sequence', () {
    for (final hasSequence in [false, true]) {
      final frame = DoubaoDialogue.decode([
        0x11,
        hasSequence ? 0xb7 : 0xb6,
        0,
        0,
        if (hasSequence) ...[255, 255, 255, 255],
        0,
        0,
        1,
        96,
        0,
        0,
        0,
        1,
        0x61,
        0,
        0,
        0,
        2,
        12,
        0,
      ]);
      expect(frame.sessionId, 'a');
      expect(frame.audio, [12, 0]);
    }
  });

  // A malformed declared length can move a parser past the available bytes.
  // Reject the frame whether the truncation occurs in the session or payload.
  test('rejects truncated session identifiers and payloads', () {
    const header = [0x11, 0xb4, 0, 0, 0, 0, 1, 96];
    expect(
      () => DoubaoDialogue.decode([...header, 0, 0, 0, 4, 0x61]),
      throwsFormatException,
    );
    expect(
      () =>
          DoubaoDialogue.decode([...header, 0, 0, 0, 1, 0x61, 0, 0, 0, 2, 12]),
      throwsFormatException,
    );
  });

  // A large valid gzip message can still exceed the per-frame audio limit
  // after inflation. Reject it even though the compressed packet fits easily.
  test('rejects oversized decompressed PCM', () {
    final gzipAudio = gzip.encode(List<int>.filled(256 * 1024 + 2, 0));
    expect(
      () => DoubaoDialogue.decode([
        0x11,
        0xb4,
        1,
        0,
        0,
        0,
        1,
        96,
        0,
        0,
        0,
        1,
        0x61,
        0,
        0,
        gzipAudio.length >> 8,
        gzipAudio.length & 0xff,
        ...gzipAudio,
      ]),
      throwsFormatException,
    );
  });

  // A binary error carries a numeric code in place of the session fields.
  // Only the code is returned; the provider text remains outside the UI model.
  test('reads provider errors without returning diagnostic payloads', () {
    final frame = DoubaoDialogue.decode([
      0x11,
      0xf0,
      0x10,
      0,
      0,
      0,
      0x01,
      0x91,
      0,
      0,
      0,
      2,
      0x7b,
      0x7d,
    ]);
    expect(frame.errorCode, 401);
    expect(frame.event, isNull);
    expect(frame.audio, isNull);
  });
}
