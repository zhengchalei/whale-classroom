import 'dart:math' as math;

import 'lesson.dart';

// lesson_speech.dart interprets a learner's completed utterance against the
// exercise currently visible on the tablet. It distinguishes a new exercise
// from an explanation about another shape. For example, mentioning a rectangle
// while asking about a cut does not change the parallelogram being explained.
// Only an explicit exercise request or a complete measurement edit replaces it.
//
// Answers, guidance and drawing requests have different effects on the local
// notebook. Numeric answers must match the entire utterance after removing a
// short introductory phrase and units. Explanations can still mention numbers
// without submitting them. Unmatched speech remains a normal tutoring turn.

// LessonOrder represents a local action requested by the learner's final transcript.
sealed class LessonOrder {
  // LessonOrder provides a common constant constructor for classroom actions.
  const LessonOrder();

  // parse resolves one learner turn using the visible subject and exercise.
  // Topic words only request replacement in a practice phrase or on their own.
  // A child can ask how a triangle becomes a parallelogram without losing the
  // question. An explicit request to stay on the current problem also takes
  // precedence over changing difficulty. Non-math subjects can return to the
  // board through a subject or exercise request; they never submit math answers.
  static LessonOrder? parse(
    String speech,
    LessonContext lesson,
    Difficulty level, {
    BoardCue? pendingMeasurement,
  }) {
    final text = speech
        .replaceAll(RegExp(r'[\s，,。！!、：:]'), '')
        .replaceFirst(RegExp(r'^(小鲸老师|小鲸|老师)?(请你|麻烦你|请)?'), '');
    if (text.isEmpty) return null;
    if (RegExp(
      r'^(帮我)?(关闭语音|关掉语音|语音关|关掉麦克风|关闭麦克风|把麦克风关掉?|把语音关掉?|下课了?|停止听我说|别听了|停止录音|结束课堂)(吧|啦)?$',
    ).hasMatch(text)) {
      return const SimpleOrder(SimpleAction.stop);
    }
    for (final subject in SchoolSubject.values) {
      if (RegExp(
        '^(?:我想学|我想上|切换到|切到|换到|换成|学|上|回到|回)?${subject.label}(?:课|吧)?\$',
      ).hasMatch(text)) {
        return SubjectOrder(subject);
      }
    }
    final p = lesson.board;
    final stay = RegExp(
      r'(不想|不要|别|不用|不必|先不|不)(再|给我|帮我)?(切换|换|改|出题|出[一道]|来[一道]|跳过|做错题|复习错题)|还是这题|不想做这道题吗|在这[道个]?题上|就用这[道个]?题',
    ).hasMatch(text);
    // Stop automation before matching action words inside a refusal. Returning
    // a local response also prevents the teacher's transcript from redrawing it.
    if (p != null &&
        RegExp(
          r'(别|不要|不用|先不|不想)(再|给我|帮我)?(画|演示|放动画|播放动画|看动画|动画)',
        ).hasMatch(text)) {
      return const SimpleOrder(SimpleAction.clear);
    }
    if (p != null && RegExp(r'别清|不要清|不要擦|别擦|别收藏|不要收藏|不要保存').hasMatch(text)) {
      return const SimpleOrder(SimpleAction.keep);
    }
    if (!stay &&
        p != null &&
        RegExp(r'上一[道个]?题|刚才那[道个]题|回到上题').hasMatch(text)) {
      return const SimpleOrder(SimpleAction.previous);
    }
    if (!stay &&
        RegExp(r'复习.*错题|重做.*错题|练.*错题|来.*错题|做.*错题|之前.*做错的题').hasMatch(text)) {
      return const SimpleOrder(SimpleAction.review);
    }
    // In a request to replace one shape with another, only the words after the change verb name the target.
    final targetText = text.split(RegExp(r'换成|改成|换到|改为|换为|变成')).last;
    final kind = _topic(targetText, p) ?? _topic(text, p);
    final easier = RegExp(
      r'简单[点些]|简单一[点些]|简单的|容易[点些]|容易一[点些]|容易的|降低难度|太难了|基础题',
    ).hasMatch(text);
    final harder = RegExp(
      r'难一?[点些]|难的|难度高|难度大|提高难度|加大难度|太简单了|挑战题|复杂一?点',
    ).hasMatch(text);
    final normal = RegExp(r'中等难度|普通难度|难度适中|正常难度|难度(调到|改成|换成)中等').hasMatch(text);
    final changeType = RegExp(
      r'换.{0,4}(题型|类型|种题|类题|知识点|不一样的题)|别的题型|换个花样|换种题|别的类型|^换一种$|来点不一样的|不同类型的题',
    ).hasMatch(text);
    final request = RegExp(
      r'下[一1][道个]?题|^下题|换[一1]?[道个张下]?题|换[一1]?[道个]?新的|再来[一1]?[道个]|再[做练出算][一1]?[道个]|(来|出|做|练|给我)[一1]?[道个].{0,8}题|(来|出|做|练)[一1]题|重新出题|下一道|再出题|换道|换个数字|换[一1]?换数字|换个数|不想做这[道个]?题|^换一个$|换[一1]?道|换[一1]?个例子|来个新的|^出题|^再来$|^再来题|^来一道$|跳过这?[个道]?题|换成别的题|换[一1]?个问题|再给我[一1]?道',
    ).hasMatch(text);
    final practice =
        kind != null &&
        (RegExp(
              r'换成|换到|改成|换[一1]?[个道种]|出[一1]?[个道]|来[一1]?[个道]|我想(做|学|练|算)|我要(做|学|练|算)|练习|练练|我要来|做做|给我出|学一下|学学|^来点|^换|^做|^练|做点|练点|改为|^出|^来[一1]题|切换到|生成|画出|画[一1]?[个组套]|做[一1]?[个组套]|讲[一1]?[个道]',
            ).hasMatch(text) ||
            RegExp(
              r'^(平行四边形|三角形|长方形|矩形|正方形|分数|加法|减法|乘法|除法|应用题|口算|周长|小猫抓老鼠)(的?(周长|面积))?题?(吧|好了)?$',
            ).hasMatch(text));
    final explain = RegExp(
      r'讲|解释|说得|说的|说简单|提示|为什么|怎么|演示|动画|画法|没听懂|没看懂',
    ).hasMatch(text);
    final edit =
        !stay &&
        RegExp(
          r'改成|改为|变成|换成|改到|调成|设为|改一下|换为|调到|改下|改[底高长宽]|改[0-9一二三四五六七八九十]',
        ).hasMatch(text);
    final rephrase = RegExp(
      r'换.*(讲法|说法|思路|方法|方式|角度|问法)|讲得?简单|简单.*讲|说简单|还是.*不懂|还是没.*懂|换种说|换个说|换种讲',
    ).hasMatch(text);
    final sameQuestion =
        rephrase ||
        RegExp(
          r'(再来|换|再给)[一1个种点下条新的别另不同更简单]{0,6}(提示|指引|讲法|说法|问法|思路|方法|方式|动画|演示)|换.*角度讲|我想学会|怎么(变|换|改)成|为什么(要|能|可以)?(变|换|改)成|不换题|换算|换单位|换[一1]?个颜色|换.*方法|换.*讲法',
        ).hasMatch(text);
    // A bare animal-count request already names both actors and quantities,
    // so it can replace the board without an extra "generate" verb. Questions
    // such as "why do five cats chase ten mice" stay with the teacher.
    final storyRequest =
        kind == 12 &&
        !explain &&
        RegExp(r'[0-9零〇一二两三四五六七八九十百]+只?(小猫|猫咪|猫|小老鼠|老鼠)').hasMatch(text) &&
        RegExp(r'小猫|猫咪|猫').hasMatch(text) &&
        RegExp(r'老鼠|小老鼠|田鼠').hasMatch(text);
    final wantsNew =
        !stay &&
        !sameQuestion &&
        (request ||
            practice ||
            changeType ||
            storyRequest ||
            ((easier || harder || normal) && !explain));
    if (!stay &&
        !sameQuestion &&
        (wantsNew ||
            edit ||
            RegExp(
              r'^(算一下|帮我算|算算|算一算|出一道|画一个|画个|给我画|帮我画|涂成)|涂成|平均分成.*涂',
            ).hasMatch(text))) {
      for (final subject in SchoolSubject.values.skip(1)) {
        if (text.contains(subject.label)) return SubjectOrder(subject);
      }
      if (RegExp(
        r'梯形|圆柱|方程|小数|百分数|圆的面积|圆的周长|体积|立方体|平行线|角度|奥数|三角形的?周长|平行四边形的?周长',
      ).hasMatch(text)) {
        return const ClarifyOrder('这种题我还不会画。换成面积、分数或口算题好吗？');
      }
      final target = kind ?? p?.kind ?? 0;
      final newLevel = easier
          ? Difficulty.easy
          : harder
          ? Difficulty.hard
          : normal
          ? Difficulty.normal
          : level;
      final explicit = _custom(text, target, p, newLevel);
      if (explicit != null) return explicit;
      // Preserve the exact rectangle when changing the quantity being measured, so the learner can compare area with perimeter.
      if (p != null &&
          edit &&
          ((p.kind == 2 && target == 4) ||
              (p.kind == 4 && target == 2) ||
              (p.kind == 5 && target == 6) ||
              (p.kind == 6 && target == 5))) {
        final changed = LessonProblem(
          kind: target,
          base: p.base,
          height: p.height,
        );
        return ExerciseOrder(changed, newLevel, focus: _focus(text, changed));
      }
      if (wantsNew ||
          (kind != null &&
              RegExp(r'^(画一个|画个|给我画|帮我画)').hasMatch(text) &&
              kind != p?.kind)) {
        if (p == null && kind == null) return null;
        final nextKind =
            kind ?? (changeType ? (target + 1) % lessonTopics.length : target);
        final problem = LessonProblem.next(nextKind, p, newLevel);
        return ExerciseOrder(problem, newLevel, focus: _focus(text, problem));
      }
    }
    if (p == null) return null;
    if (RegExp(
      r'(清空|清除|擦掉|擦除|清理)(整个|全部|我的)?(白板|笔迹|手写|画的线)|全部擦掉|擦掉所有',
    ).hasMatch(text)) {
      return const SimpleOrder(SimpleAction.erase);
    }
    if (RegExp(
      r'不要提示|不用提示|别提示|不需要提示|清[除空]|擦掉|去掉标注|恢复原图|还原|自己(来|做|试)|回到原图|收起提示|取消演示|别画了|去掉提示|关掉提示|提示关掉|取消标注|清理白板|回到题目',
    ).hasMatch(text)) {
      return const SimpleOrder(SimpleAction.clear);
    }
    if (RegExp(r'收藏|存到学习本|记到学习本|加入学习本').hasMatch(text) && !text.contains('不')) {
      return const SimpleOrder(SimpleAction.save);
    }
    if (RegExp(
      r'读(一下|一遍|一读)?(这道|这[个道]|一下)?题|念(一下|一遍)?题|题目是什么',
    ).hasMatch(text)) {
      return const SimpleOrder(SimpleAction.read);
    }
    if (!RegExp(r'不要|不用|别|不想|不能|先不').hasMatch(text) &&
        RegExp(
          r'告诉我答案|直接说答案|公布答案|显示答案|看答案|答案是什么|答案是多少|给我答案|完整解法',
        ).hasMatch(text)) {
      return const SimpleOrder(SimpleAction.solution);
    }
    // Strip a measurement name only while its question is pending. An isolated
    // observation about the diagram must never submit an answer for the exercise.
    final label = switch (pendingMeasurement) {
      BoardCue.base => r'底边|底',
      BoardCue.length => r'长度|长',
      BoardCue.width => r'宽度|宽',
      BoardCue.whole => r'平均分成了?|分成了?|总共|一共|分母',
      BoardCue.first => r'小猫|猫咪|猫|左边',
      BoardCue.second => r'老鼠|小老鼠|田鼠|右边',
      _ => null,
    };
    final response = label == null
        ? text
        : text.replaceFirst(RegExp('^(?:$label)(?:有|为)?'), '');
    final answer = _answer(response, p);
    if (answer != null) return answer;
    final slow = RegExp(r'慢|放慢').hasMatch(text);
    final replay = RegExp(
      r'再(来|看|放|画|演|讲|播|做|说|示范|演示)[一1]?[遍次下]|重播|回放|重复|重新(画|演示|播放)',
    ).hasMatch(text);
    final ordinal = RegExp(r'第([123一二三])步').firstMatch(text);
    if (ordinal != null) {
      return HintOrder(
        index: _number(ordinal[1]!) - 1,
        slow: slow,
        rephrase: rephrase,
      );
    }
    if (rephrase) return HintOrder(rephrase: true, slow: slow);
    if (RegExp(r'上[一1]?步|退[一1]?步|往回[一1]?步').hasMatch(text)) {
      return HintOrder(delta: -1, slow: slow);
    }
    if (RegExp(
      r'下[一1]?步|接下来|然后呢|继续|再(给|来).*提示|再提示|另[一1]个提示|换.*(提示|指引)|还有.*提示|再给.*指引',
    ).hasMatch(text)) {
      return HintOrder(delta: 1, slow: slow);
    }
    final cue = BoardCue.fromUtterance(text, p);
    if (cue != null) return DrawOrder(cue, slow: slow);
    if (slow || replay) return DrawOrder(null, slow: slow);
    if (stay && !explain) return const SimpleOrder(SimpleAction.keep);
    // Specific reasoning questions need the teacher's own explanation even when a polite request also mentions a hint.
    if (RegExp(r'为什么|为啥|怎么知道|怎么想到|怎么理解|有什么区别|什么意思|能不能用').hasMatch(text)) {
      return null;
    }
    if (RegExp(
      r'提示|指引|引导|怎么(做|算|开始|解)|我不会|不太懂|没(看|听)?懂|看不懂|帮帮我|教教我|带我做|给个思路|一步一步|从头|讲[一1]?下|讲讲|讲简单|简单.*讲|先做什么|不要.*答案|别.*答案',
    ).hasMatch(text)) {
      return const HintOrder(index: 0);
    }
    return null;
  }

  // _focus extracts an optional drawing request accompanying a new exercise.
  // Measured values alone do not trigger an annotation. Only the portion after
  // an explicit drawing verb is interpreted against the replacement diagram.
  static BoardCue? _focus(String text, LessonProblem problem) {
    // A story that names the catching action starts that action immediately;
    // asking merely for the animals leaves a static scene until the child asks.
    // The rest of the phrase is still searched for an explicit replay request.
    if (problem.story) {
      return RegExp(r'抓|吃|捉|扑|演示|动画|剪拼|标出|画出|高亮|圈出|标一下|指出|画一下').hasMatch(text)
          ? BoardCue.pounce
          : null;
    }
    final action = RegExp(r'演示|动画|剪拼|标出|画出|高亮|圈出|标一下|指出|画一下').firstMatch(text);
    if (action == null) return null;
    return BoardCue.fromUtterance(text.substring(action.start), problem);
  }

  // _topic identifies a named family without deciding whether to switch.
  // A request for perimeter alone preserves an existing square. A rectangle
  // is the default perimeter model when the old exercise has no such shape.
  // Explicit area always cancels that inherited quantity. A complete arithmetic
  // expression is handled separately so the digits in a measurement cannot by
  // themselves select a new arithmetic topic.
  static int? _topic(String text, LessonProblem? current) {
    if (RegExp(r'小猫|猫咪|猫').hasMatch(text) &&
        RegExp(r'老鼠|小老鼠|田鼠').hasMatch(text)) {
      return 12;
    }
    if (text.contains('应用题')) return 11;
    if (text.contains('平行四边形')) return 0;
    if (text.contains('三角形')) return 1;
    if (text.contains('正方形')) return text.contains('周长') ? 6 : 5;
    if (RegExp(r'长方形|矩形').hasMatch(text)) return text.contains('周长') ? 4 : 2;
    if (text.contains('周长')) return current?.square == true ? 6 : 4;
    if (text.contains('面积')) {
      return current?.square == true
          ? 5
          : current?.kind == 4
          ? 2
          : 0;
    }
    if (text.contains('分数') ||
        text.contains('分之') ||
        RegExp(r'分成.*份.*涂').hasMatch(text)) {
      return 3;
    }
    if (RegExp(r'加法|加减法').hasMatch(text)) return 7;
    if (text.contains('减法')) return 8;
    if (text.contains('乘法')) return 9;
    if (text.contains('除法')) return 10;
    if (RegExp(r'口算|计算题').hasMatch(text)) return 7;
    return null;
  }

  // _digits accepts the decimal and spoken integers used in primary exercises.
  static const _digits = r'(?:[0-9]+|[零〇一二两三四五六七八九十百千]+)';

  // _number converts a recognized nonnegative numeral into an integer.
  // A unit without a leading digit represents one, as in ten. A zero between
  // positions contributes no tens in a phrase such as one hundred and five.
  // Decimal digit runs use the platform parser. Oversized runs return a sentinel
  // outside the valid exercise range so they cannot replace a board or submit
  // an answer from a partial word.
  static int _number(String raw) {
    if (raw.length > 10) return -1;
    if (int.tryParse(raw) case final int n) return n;
    var total = 0;
    var value = 0;
    for (final c in raw.replaceAll('两', '二').replaceAll('〇', '零').split('')) {
      final digit = '零一二三四五六七八九'.indexOf(c);
      if (digit >= 0) {
        value = value * 10 + digit;
      } else {
        final unit = switch (c) {
          '十' => 10,
          '百' => 100,
          _ => 1000,
        };
        total += (value == 0 ? 1 : value) * unit;
        value = 0;
      }
    }
    return total + value;
  }

  // _custom constructs a measured exercise from explicit values in a request.
  // Single edits preserve the other value only on the same diagram. A new
  // diagram with missing values receives a compatible partner where possible.
  // The complete candidate passes through the same checks as generated tasks;
  // an impossible edit produces a short spoken clarification instead of quietly
  // generating a different question or drawing an invalid triangle.
  static LessonOrder? _custom(
    String text,
    int kind,
    LessonProblem? old,
    Difficulty level,
  ) {
    // Reject fractional and negative operands before a substring match could
    // silently turn a decimal or signed dimension into a different positive size.
    if (RegExp(
      r'\d\.\d|(?<![单难易慢])[零一二三四五六七八九十\d]点[零一二三四五六七八九\d]|负[零一二三四五六七八九十\d]|(?:是|成|为|底|高|长|宽|到)[-−]\d',
    ).hasMatch(text)) {
      return const ClarifyOrder('现在只能画正整数，请换一组数吧。');
    }
    final pair = RegExp(
      '($_digits)(加上?|\\+|减去?|[-−]|乘以?|[×*]|除以|÷)($_digits)',
    ).firstMatch(text);
    final fraction = RegExp('($_digits)(分之|/)($_digits)').firstMatch(text);
    // measure reads a labelled dimension and ignores numbers naming a step.
    int? measure(String label) {
      final match = RegExp(
        '(?:$label)(?:的长度|度)?(?:是|为|有|等于|改成|改为|调成|调到|改到|变成|换成|换为|改|设为)?($_digits)',
      ).firstMatch(text);
      return match == null ? null : _number(match[1]!);
    }

    // Area and perimeter share a drawing, so a partial measurement edit can
    // keep the other dimension across a change of quantity on the same shape.
    final same =
        old?.kind == kind ||
        (old != null &&
            (old.kind == 2 || old.kind == 4) &&
            (kind == 2 || kind == 4));
    int? a;
    int? b;
    if (pair != null) {
      kind = switch (pair[2]![0]) {
        '加' || '+' => 7,
        '减' || '-' || '−' => 8,
        '乘' || '×' || '*' => 9,
        _ => 10,
      };
      a = _number(pair[1]!);
      b = _number(pair[3]!);
    } else if (fraction != null) {
      kind = 3;
      // Spoken Chinese places the denominator first; the slash notation used by
      // normalized transcripts reverses that order for the same shaded diagram.
      final chinese = fraction[2] == '分之';
      a = _number(fraction[chinese ? 1 : 3]!);
      b = _number(fraction[chinese ? 3 : 1]!);
    } else if (kind == 12) {
      return _animalStory(text, level);
    } else if (kind < 7) {
      a = measure(switch (kind) {
        0 || 1 => '底边|底',
        3 => '分母|分成',
        5 || 6 => '边长',
        _ => '长',
      });
      b = measure(switch (kind) {
        0 || 1 => '高',
        3 => '分子|涂了|涂上|涂',
        _ => '宽',
      });
      if (a == null && b == null) return null;
      // Keep a usable horizontal extent for an explicitly supplied height when the previous exercise had unrelated dimensions.
      a ??= same ? old!.base : b! + 3;
      b ??= same
          ? old!.height
          : (kind == 3
                ? 1
                : a > 4
                ? 4
                : 2);
      if (kind == 5 || kind == 6) b = a;
    } else {
      return null;
    }
    final candidate = LessonProblem(kind: kind, base: a, height: b);
    if (!candidate.valid) {
      return const ClarifyOrder('这组数暂时画不了，换一组小一点的正整数吧。');
    }
    return ExerciseOrder(candidate, level, focus: _focus(text, candidate));
  }

  // _animalStory converts both quantities in a cat-and-mouse request into a
  // validated problem. Counts before a catching verb name the starting groups;
  // a later "one mouse per cat" phrase must not overwrite that initial total.
  // If only one group is supplied, the other is inferred within the visible
  // two-row limit, and invalid pairs receive a clarification instead of a scene.
  static LessonOrder? _animalStory(String text, Difficulty level) {
    // Ignore later action phrases such as "each cat catches one mouse" when
    // reading the starting counts, but keep counts in a trailing setup phrase.
    final setup = text.split(RegExp(r'每只|每|抓|吃|捉|扑|叼走|拿走')).first;
    int? count(String animals) {
      final pattern = RegExp('($_digits)只?($animals)');
      int? read(String source) {
        for (final match in pattern.allMatches(source)) {
          final value = _number(match[1]!);
          if (value > 0) return value;
        }
        return null;
      }

      return read(setup) ?? read(text);
    }

    final base = count(r'小猫|猫咪|猫');
    final mice = count(r'小老鼠|老鼠|田鼠');
    final cats = base ?? (mice == null ? null : math.max(1, mice ~/ 2));
    final height = mice ?? (cats == null ? null : math.min(cats * 2, 12));
    if (cats == null || height == null) return null;
    final candidate = LessonProblem(kind: 12, base: cats, height: height);
    if (!candidate.valid) {
      return const ClarifyOrder('小猫要比老鼠少，最多 6 只小猫、12 只老鼠，再换一组数吧。');
    }
    return ExerciseOrder(candidate, level, focus: _focus(text, candidate));
  }

  // _answer accepts a complete numerical assertion in either script. A full
  // fraction is converted to the requested piece count only when the named
  // denominator matches the board. If the child asks about a measurement,
  // the surrounding words prevent it from being graded as a final answer.
  static LessonOrder? _answer(String text, LessonProblem p) {
    final declared = RegExp(
      r'答案|结果|面积|周长|分子|平方厘米|平方公分|cm²|还剩|剩下|一共|抓走',
    ).hasMatch(text);
    final raw = text
        .replaceFirst(
          RegExp(
            r'^(?:我的)?(?:我觉得|我算出来|我猜|答案|结果|面积|周长|分子|一共|应该|还剩|剩下|剩|还有|抓走)?(?:应该)?(?:是|有|等于)?',
          ),
          '',
        )
        .replaceFirst(
          RegExp(r'(?:平方厘米|厘米|平方公分|公分|份|个|人|支|只|cm²|cm|点零)?(?:吧|呀|啊|了)?[.。]?$'),
          '',
        );
    if (p.kind == 3) {
      final fraction = RegExp('^($_digits)(分之|/)($_digits)\$').firstMatch(raw);
      if (fraction != null) {
        final chinese = fraction[2] == '分之';
        if (_number(fraction[chinese ? 1 : 3]!) != p.base) {
          return const ClarifyOrder('请直接说蓝色的有几份。');
        }
        final numerator = _number(fraction[chinese ? 3 : 1]!);
        return numerator < 0 ? null : AnswerOrder(numerator, declared: true);
      }
    }
    if (!RegExp('^$_digits\$').hasMatch(raw)) return null;
    final answer = _number(raw);
    return answer < 0 ? null : AnswerOrder(answer, declared: declared);
  }
}

// ExerciseOrder replaces the board and determines subsequent exercise difficulty.
final class ExerciseOrder extends LessonOrder {
  // ExerciseOrder requests an optional demonstration on the newly generated exercise.
  const ExerciseOrder(this.problem, this.level, {this.focus});
  final LessonProblem problem; // Validated replacement exercise.
  final Difficulty level; // Subsequent practice difficulty.
  final BoardCue? focus; // Optional immediate annotation.
}

// SubjectOrder selects another tutoring subject without replacing the stored diagram.
final class SubjectOrder extends LessonOrder {
  // SubjectOrder identifies the requested subject for both model providers.
  const SubjectOrder(this.subject);
  final SchoolSubject subject; // Requested classroom subject.
}

// DrawOrder replays the current action or focuses another diagram feature.
final class DrawOrder extends LessonOrder {
  // DrawOrder uses a null cue for replay at the selected speed.
  const DrawOrder(this.cue, {required this.slow});
  final BoardCue? cue; // Optional new selection.
  final bool slow; // Extended animation duration.
}

// HintOrder selects a numbered step or moves relative to existing guidance.
final class HintOrder extends LessonOrder {
  // HintOrder prioritizes an explicit step over the optional relative offset.
  const HintOrder({
    this.index,
    this.delta = 0,
    this.slow = false,
    this.rephrase = false,
  });
  final int? index; // Absolute zero-based index.
  final int delta; // Signed step offset.
  final bool slow; // Slower drawing request.
  final bool rephrase; // Alternate wording at this step.
}

// AnswerOrder contains a single numeric response ready for local checking.
final class AnswerOrder extends LessonOrder {
  // AnswerOrder supplies the spoken integer to the shared practice grader.
  const AnswerOrder(this.value, {required this.declared});
  final int value; // Submitted whole number.
  // A declared result bypasses the pending guide question even if both expect the same number.
  final bool declared;
}

// ClarifyOrder keeps the current question and explains an unsupported edit.
final class ClarifyOrder extends LessonOrder {
  // ClarifyOrder sends a locally authored prompt back to the learner.
  const ClarifyOrder(this.message);
  final String message; // Short spoken clarification.
}

// SimpleAction enumerates requests that require no additional transcript parameters.
enum SimpleAction {
  keep, // Preserve the displayed work.
  clear, // Remove only teacher guidance.
  erase, // Remove guidance and handwriting.
  save, // Bookmark the exercise.
  previous, // Return one exercise.
  review, // Reopen a saved mistake.
  read, // Narrate the question.
  solution, // Reveal the complete explanation.
  stop, // End microphone capture.
}

// SimpleOrder carries a single parameterless classroom or microphone action.
final class SimpleOrder extends LessonOrder {
  // SimpleOrder selects an action on the current classroom state.
  const SimpleOrder(this.action);
  final SimpleAction action; // Selected classroom operation.
}
