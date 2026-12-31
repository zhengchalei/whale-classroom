// show_intent.dart separates a finished spoken turn that only needs an answer
// from one that asks the stage for a new or changed picture. The classroom
// sends the turn to the voice teacher either way, so this decision only
// chooses whether a background drawing request starts as well.
//
// A small provider call normally makes the decision. The local rules exist for
// the moments when that call is unavailable, and they deliberately recognize
// only explicit requests: an unrecognized sentence stays a conversation, which
// costs nothing, instead of triggering a long drawing job.

// ShowIntent is what one spoken turn asks of the stage.
enum ShowIntent {
  chat('只回答'),
  draw('画新画面'),
  edit('改当前画面');

  // ShowIntent pairs the wire name with a short label for diagnostics.
  const ShowIntent(this.label);

  final String label; // Short description of the requested stage work.

  // These patterns recognize an explicit request for a new picture or story.
  static final _newScene = RegExp(
    r'故事|童话|绘本|动画|生成|帮我画|画一[个只条幅张]|画个|演一[个段下]|讲一[个段篇]|换一个|换个|新故事|新画面',
  );

  // These patterns recognize a request to change something already on screen.
  static final _edit = RegExp(
    r'换成|改成|变成|换掉|改掉|去掉|删掉|删除|拿走|加上|加一|加个|再加|再画|再来|再放|更大|更小|更高|更低|更快|更慢|更亮|更暗|更多|更少|多一点|少一点|颜色|涂成|染成|然后|接着|接下来|继续|让它|把它',
  );

  // fromModel reads the classifier's JSON answer and returns null for anything
  // it does not recognize, which leaves the decision to the local rules.
  static ShowIntent? fromModel(Object? value) {
    final name = value is Map ? value['intent'] : null;
    if (name is! String) return null;
    for (final intent in ShowIntent.values) {
      if (intent.name == name) return intent;
    }
    return null;
  }

  // guess applies the local rules to one sentence. Without a scene on the
  // stage every sentence starts one, because the child has nothing to point
  // at or ask about yet. With a scene, an explicit change wins over a new
  // story, and everything else is treated as conversation.
  static ShowIntent guess(String text, {required bool hasScene}) {
    if (!hasScene) return ShowIntent.draw;
    if (_edit.hasMatch(text)) return ShowIntent.edit;
    if (_newScene.hasMatch(text)) return ShowIntent.draw;
    return ShowIntent.chat;
  }

  // looksLikeSceneRequest reports whether a sentence explicitly asks for a
  // picture or story. The classroom uses it to explain a missing provider key
  // only for such sentences and to answer everything else normally.
  static bool looksLikeSceneRequest(String text) => _newScene.hasMatch(text);
}
