import 'package:flutter_test/flutter_test.dart';
import 'package:whale_classroom/show_intent.dart';

// show_intent_test.dart checks the two ways a spoken turn is classified: the
// provider's JSON answer and the local rules used when that answer is missing.

// main verifies parsing of classifier answers and the local fallback rules.
void main() {
  // A recognized answer becomes an intent; anything else leaves the decision
  // to the local rules.
  test('the classifier answer is read and unknown answers are refused', () {
    expect(ShowIntent.fromModel({'intent': 'chat'}), ShowIntent.chat);
    expect(ShowIntent.fromModel({'intent': 'draw'}), ShowIntent.draw);
    expect(ShowIntent.fromModel({'intent': 'edit'}), ShowIntent.edit);
    for (final value in <Object?>[
      null,
      'edit',
      {},
      {'intent': 'paint'},
    ]) {
      expect(ShowIntent.fromModel(value), isNull, reason: '$value');
    }
  });

  // The local rules recognize only explicit requests, so an unrecognized
  // sentence stays a conversation instead of starting a drawing job.
  test('local rules recognize only explicit requests', () {
    expect(ShowIntent.guess('你好呀', hasScene: false), ShowIntent.draw);
    expect(ShowIntent.guess('把月亮换成金色', hasScene: true), ShowIntent.edit);
    expect(ShowIntent.guess('然后呢', hasScene: true), ShowIntent.edit);
    expect(ShowIntent.guess('再画一只小猫', hasScene: true), ShowIntent.edit);
    expect(ShowIntent.guess('讲一个小猫钓鱼的故事', hasScene: true), ShowIntent.draw);
    expect(ShowIntent.guess('月亮为什么会变圆', hasScene: true), ShowIntent.chat);
    expect(ShowIntent.guess('小兔子几岁了', hasScene: true), ShowIntent.chat);
    expect(ShowIntent.looksLikeSceneRequest('讲个故事'), isTrue);
    expect(ShowIntent.looksLikeSceneRequest('你好'), isFalse);
  });
}
