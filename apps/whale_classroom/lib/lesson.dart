import 'dart:math';

import 'show_scene.dart';

// lesson.dart defines the exercises shared by the tablet, the voice teacher
// and local grading. Each notebook entry stores a topic number and two integer
// values. The original four topic numbers retain their meanings when more
// exercises are added. For arithmetic, those values are the operands in the
// written expression, including the dividend and divisor for division.
//
// Each exercise supplies short guidance paired with supported drawing actions.
// Revealing a hint changes the drawing without altering those stored values.
// The same question and dimensions supply the voice introduction and the
// tutor context so a topic change can replace both together.

// lessonTopics assigns stable indices to locally saved diagrams, operations and word problems.
const List<String> lessonTopics = <String>[
  '平行四边形的面积',
  '三角形的面积',
  '长方形的面积',
  '认识分数',
  '长方形的周长',
  '正方形的面积',
  '正方形的周长',
  '加法',
  '减法',
  '乘法',
  '除法',
  '应用题',
  '小猫抓老鼠',
];

// Difficulty selects small, intermediate or larger numbers for subsequent exercises.
enum Difficulty { easy, normal, hard }

// SchoolSubject defines stable local selections and their classroom display labels.
enum SchoolSubject {
  math('数学', '为什么平行四边形用底乘高？'),
  chinese('语文', '怎么读懂一篇短文？'),
  english('英语', '怎么用英语介绍自己喜欢的动物？'),
  science('科学', '为什么植物需要阳光？');

  // SchoolSubject pairs a subject label with an example tutoring question.
  const SchoolSubject(this.label, this.example);

  final String label; // Displayed subject name.
  final String example; // Suggested tutoring question.
}

// LessonContext supplies grade and subject to both model providers.
// The optional problem applies only to math so an earlier board does not enter
// another subject's prompt when the learner switches subjects.
class LessonContext {
  // LessonContext captures the subject, board and generated show as opened by the tutor.
  const LessonContext(this.subject, this.grade, {this.problem, this.show});

  final SchoolSubject subject; // Selected classroom subject.
  final int grade; // Local primary-school grade.
  final LessonProblem? problem; // Optional mathematics exercise.
  final ShowScene?
  show; // Generated SVG scene currently displayed on the open stage.

  // summary gives the tutor UI the active show, the math question or a subject label.
  String get summary {
    final scene = show;
    if (scene != null) return '《${scene.title}》\n${scene.narration}';
    return subject == SchoolSubject.math && problem != null
        ? '${problem!.question}\n${problem!.details}'
        : '${subject.label} · $grade年级';
  }

  // openingLine supplies the exact first teacher sentence for a new voice session.
  // A generated show starts with its authored narration, a math board reads the
  // question aloud, and other subjects receive a short invitation to ask.
  String get openingLine =>
      show?.narration ?? board?.readAloud ?? '好，我们来学${subject.label}。你想问什么？';

  // _role is the teacher's shared role for the selected subject and grade.
  String get _role =>
      '你是小鲸老师，给小学$grade年级学生辅导${subject.label}。只讨论当前学科，用适合该年级的简短中文，每次讲一个步骤，鼓励学生自己思考。不索取个人信息，不唱歌。'
      '${subject == SchoolSubject.english ? '英语例句可使用英文，并用中文解释。' : ''}';

  // _stageVoiceRule tells the spoken teacher that the stage is drawn by someone
  // else and arrives later, so it must not describe a picture that is not
  // on screen yet.
  static const _stageVoiceRule =
      '屏幕上的动画由另一位“动画导演”根据孩子的话实时绘制。孩子提出想看新画面或想改画面时，你只需简短回应（例如“好呀，我这就画，你等一下”），不要描述画面里还没有出现的内容，也不要说已经画好了；新画面出现后，系统会替导演播报旁白。其他问题你直接回答。';

  // _boardRule gives the tutor the exercise on the whiteboard, its reference
  // solution and the steps it may lead the learner through.
  String get _boardRule {
    final board = this.board!;
    return '当前白板题：$summary\n参考解法：${board.explanation}。只讲白板上的题，不能自行换数字或编新题。除非学生主动要答案或已答对，只给一步提示。可依次引导：${board.guides.map((step) => step.text).join(' ')}';
  }

  // instructions constrains the written tutor to the selected subject and
  // learner's grade. A generated show describes the visible animation, a
  // built-in math exercise includes its reference explanation, and other
  // subjects start from the child's question.
  String get instructions {
    final scene = show;
    if (scene != null) {
      return '$_role当前屏幕正在播放 AI 生成的动画《${scene.title}》。旁白：${scene.narration}。围绕动画中的角色、动作和故事继续回应孩子；孩子提出新情节或新画面时，相信新的场景会由动画导演生成。';
    }
    return board == null ? _role : '$_role$_boardRule';
  }

  // voiceInstructions constrains the spoken teacher for one voice session.
  // It says the same thing with or without a generated scene on the stage, so
  // a new picture neither replaces the session nor loses what child and
  // teacher just said; the classroom reads the new scene's narration into the
  // same session instead. Only a change of math exercise changes these
  // instructions, because a new exercise must be described from the start.
  String get voiceInstructions => board == null
      ? '$_role$_stageVoiceRule'
      : '$_role$_stageVoiceRule$_boardRule';

  // board returns the active exercise only for a mathematics board without a show.
  LessonProblem? get board =>
      show == null && subject == SchoolSubject.math ? problem : null;
}

// BoardCue identifies a supported visual teaching action and its visible label.
enum BoardCue {
  base('底边'),
  top('上边'),
  height('垂直的高'),
  slant('左斜边'),
  rightSlant('右斜边'),
  compare('高和斜边'),
  length('长'),
  width('宽'),
  shaded('蓝色的部分'),
  whole('平均分成的全部'),
  side('边长'),
  outline('周长'),
  first('第一个数'),
  second('第二个数'),
  demo('图形演示'),
  pounce('小猫抓老鼠');

  // BoardCue pairs the action name with the label displayed on the board.
  const BoardCue(this.label);

  final String label; // Visible board annotation.

  // available lists the cues the current diagram can actually illustrate.
  static List<BoardCue> available(LessonProblem? problem) =>
      switch (problem?.kind) {
        0 => [base, top, height, slant, rightSlant, compare, demo],
        1 => [base, height, slant, rightSlant, compare, demo],
        2 || 4 => [length, width, outline, demo],
        3 => [shaded, whole, demo],
        5 || 6 => [side, outline, demo],
        7 || 8 || 9 || 10 || 11 => [first, second, demo],
        12 => [first, second, pounce],
        _ => const [],
      };

  // fromModel accepts only actions supported by the current diagram. Unknown
  // actions leave the figure unchanged while the written explanation can still display.
  static BoardCue? fromModel(Object? value, LessonProblem? problem) =>
      available(problem).where((cue) => value == cue.name).firstOrNull;

  // fromUtterance selects a visual cue for familiar questions about the diagram.
  // Comparisons precede single-line cues so a question naming both the height
  // and the slant can point to each of them. The local selection can run at the
  // end of transcription without waiting for the spoken reply. Speech outside
  // the exercise's supported vocabulary leaves the diagram unchanged.
  static BoardCue? fromUtterance(String utterance, LessonProblem? problem) {
    if (problem == null) return null;
    final text = utterance.replaceAll(RegExp(r'\s+'), '');
    return switch (problem.kind) {
      0 when RegExp(r'(变成|变为|变个|变一下|变到)(一个)?(长方形|矩形)').hasMatch(text) => demo,
      1 when RegExp(r'(变成|变为)(一个)?平行四边形').hasMatch(text) => demo,
      0 ||
      1 when RegExp(r'剪|拼|移过去|为什么.{0,8}(底乘高|除以二|除以2)').hasMatch(text) => demo,
      0 when RegExp(r'上边|上面那条|上底').hasMatch(text) => top,
      0 || 1 when RegExp(r'右.{0,4}斜|右边那条').hasMatch(text) => rightSlant,
      0 || 1
          when (text.contains('高') && RegExp(r'斜边|斜线|斜着').hasMatch(text)) ||
              (RegExp(r'哪条边|哪一条边').hasMatch(text) &&
                  !RegExp(r'底|高|斜').hasMatch(text)) =>
        compare,
      0 || 1 when RegExp(r'斜边|斜线|斜着').hasMatch(text) => slant,
      0 || 1
          when RegExp(
            r'高在哪|哪.{0,5}高|什么是高|什么叫高|垂直|虚线|高度|高是|的高|高亮.{0,3}高|画.{0,4}高|把高|标.{0,3}高|辅助线|^高[。？]?$|高怎么画',
          ).hasMatch(text) =>
        height,
      0 || 1
          when RegExp(
            r'底边|哪.{0,4}底|什么是底|底是|底在哪|下边|把底|标.{0,3}底|画.{0,3}底|^底$',
          ).hasMatch(text) =>
        base,
      2 || 4 || 5 || 6 when RegExp(r'周长|一圈|四条边|轮廓').hasMatch(text) => outline,
      5 || 6 when RegExp(r'边长|一条边').hasMatch(text) => side,
      2 || 4
          when RegExp(r'宽度|什么是宽|哪.{0,4}宽|宽边|宽是|把宽|标.{0,3}宽').hasMatch(text) =>
        width,
      2 || 4
          when RegExp(r'长度|什么是长|哪.{0,4}长|长边|长是|把长|标.{0,3}长').hasMatch(text) =>
        length,
      3 when RegExp(r'分母|总共|一共|整个|平均分').hasMatch(text) => whole,
      3 when RegExp(r'分子|蓝色|涂色|阴影').hasMatch(text) => shaded,
      12 when RegExp(r'抓|吃|捉|扑|演示|动画|动起来|再来|重播|示范').hasMatch(text) => pounce,
      12 when RegExp(r'小猫|猫咪|猫').hasMatch(text) => first,
      12 when RegExp(r'老鼠|小老鼠|田鼠').hasMatch(text) => second,
      >= 7 when RegExp(r'第一个数|前面那个数|被除数|被减数|每组有').hasMatch(text) => first,
      >= 7 when RegExp(r'第二个数|后面那个数|除数|减数|几组').hasMatch(text) => second,
      _
          when RegExp(
            r'演示|动画|动起来|画一画|画[一1]?个图|画出来|画图|画一下|方格|网格|摆一摆|分一分|圈一圈',
          ).hasMatch(text) =>
        demo,
      _ => null,
    };
  }
}

// Guide pairs a visual step with two ways to explain it. Only a step that
// asks for a single intermediate value consumes a bare number as a step reply;
// the complete exercise still uses the normal answer and notebook rules.
typedef Guide = ({
  BoardCue cue,
  String text,
  String alternative,
  int? expected,
});

// LessonProblem holds one exercise with operands or measured drawing dimensions.
class LessonProblem {
  // LessonProblem stores a topic and its two validated integer parameters.
  const LessonProblem({
    required this.kind,
    required this.base,
    required this.height,
  });

  // kind selects a known diagram and answer formula from lessonTopics.
  final int kind;

  // base stores the first operand, total sectors or horizontal length in cm.
  final int base;

  // height stores the second operand, shaded count or vertical length in cm.
  final int height;

  // title returns the knowledge-point label displayed above the whiteboard.
  String get title => lessonTopics[kind];

  // arithmetic reports whether the board displays numbers rather than geometry.
  bool get arithmetic => kind >= 7 && kind < 12;

  // story reports whether the board animates a themed counting story instead of a diagram.
  bool get story => kind == 12;

  // perimeter reports whether the target quantity is the boundary length.
  bool get perimeter => kind == 4 || kind == 6;

  // square reports whether both dimensions represent the same side length.
  bool get square => kind == 5 || kind == 6;

  // operation identifies the arithmetic model used to illustrate this expression.
  String get operation => switch (kind) {
    7 => '+',
    8 => '−',
    10 => '÷',
    _ => '×',
  };

  // slantedSide returns the hypotenuse of the diagram's scaled 3-4-5 triangle.
  num get slantedSide {
    final side = height * 1.25;
    return side == side.round() ? side.round() : side;
  }

  // answer computes the unique numeric answer for this lesson's grading rule.
  num get answer => switch (kind) {
    1 => base * height ~/ 2,
    3 => height,
    4 || 6 => 2 * (base + height),
    7 => base + height,
    8 => base - height,
    10 => base ~/ height,
    12 => height - base,
    _ => base * height,
  };

  // question gives the learner a single task above the diagram.
  String get question => switch (kind) {
    3 => '蓝色部分有几份？',
    7 || 8 || 9 || 10 => '$base $operation $height = ？',
    11 => switch ((base + height) % 3) {
      0 => '每盒有 $base 支笔，$height 盒共有几支？',
      1 => '每盘有 $base 个苹果，$height 盘共有几个？',
      _ => '每排坐 $base 人，$height 排一共坐几人？',
    },
    12 => '有 $base 只小猫和 $height 只老鼠，每只小猫抓 1 只，还剩几只老鼠？',
    _ => '求下图中$title。',
  };

  // readAloud introduces the actual question without reading its solution.
  String get readAloud => switch (kind) {
    0 || 1 => '底是$base厘米，高是$height厘米。$title是多少？',
    2 || 4 => '长是$base厘米，宽是$height厘米。$title是多少？',
    5 || 6 => '边长是$base厘米。$title是多少？',
    3 => '这个圆平均分成了$base份。$question',
    11 || 12 => question,
    _ =>
      '$base${switch (kind) {
        7 => '加',
        8 => '减',
        9 => '乘以',
        _ => '除以',
      }}$height等于几？',
  };

  // hint provides the first visual prompt for an incorrect attempt.
  String get hint => guides.first.text;

  // guides sequences the highlights that accompany requests for another hint.
  // Both phrasings ask for the same value so a request for simpler wording
  // keeps the learner on the current step. The final hint leaves the result
  // for the learner to compute, with no pending intermediate question. A cue
  // appears at most once per sequence so pointing directly at a feature also
  // establishes where the next instruction should continue.
  List<Guide> get guides => switch (kind) {
    0 || 1 => [
      (
        cue: BoardCue.base,
        text: '先找到底边，它有多长？',
        alternative: '看最下面的蓝线，下方写着几厘米？',
        expected: base,
      ),
      (
        cue: BoardCue.height,
        text: '看橙色虚线，它和底边成直角。',
        alternative: '把底当作地面，直直站在地面上的橙线就是高。',
        expected: null,
      ),
      (
        cue: BoardCue.demo,
        text: kind == 0 ? '把左边移到右边，面积变了吗？' : '两个一样的三角形拼在一起，原来一个占多少？',
        alternative: kind == 0
            ? '像移拼图一样，把缺口补齐，再算长方形的面积。'
            : '两块一样大，先用底乘高算出两块的面积，再分成两半。',
        expected: null,
      ),
    ],
    3 => [
      (
        cue: BoardCue.whole,
        text: '先看整个圆，平均分成了几份？',
        alternative: '把它当成一张饼，蓝色和白色加起来有几块？',
        expected: base,
      ),
      (
        cue: BoardCue.shaded,
        text: '只数蓝色的部分，这个数就是分子。',
        alternative: '从上面开始，顺着钟表走的方向，数一数蓝色有几块。',
        expected: null,
      ),
    ],
    2 || 4 || 5 || 6 => [
      if (square)
        (
          cue: BoardCue.side,
          text: '四条边一样长，先看一条边。',
          alternative: '看下面这条蓝边，其他三条边也都这么长。',
          expected: null,
        )
      else ...[
        (
          cue: BoardCue.length,
          text: '先看横着的长，有几厘米？',
          alternative: '从左走到右，沿着下边要走几厘米？',
          expected: base,
        ),
        (
          cue: BoardCue.width,
          text: '再看竖着的宽，有几厘米？',
          alternative: '沿着右边从上走到下，要走几厘米？',
          expected: height,
        ),
      ],
      if (perimeter)
        (
          cue: BoardCue.outline,
          text: '沿着边走一圈，把四条边的长度加起来。',
          alternative: square ? '想一想，四条同样长的边，是几个边长？' : '走一条长和一条宽，就走了半圈。再走半圈呢？',
          expected: null,
        )
      else
        (
          cue: BoardCue.demo,
          text: '用每行的方格数乘行数，算出一共有几格。',
          alternative: '把它想成铺地砖，每块一平方厘米，铺满要几块？',
          expected: null,
        ),
    ],
    12 => [
      (
        cue: BoardCue.first,
        text: '先数一数，左边有几只小猫？',
        alternative: '看橘色的小猫，一只一只数，有几只？',
        expected: base,
      ),
      (
        cue: BoardCue.second,
        text: '右边一共有几只老鼠？',
        alternative: '看灰色的小老鼠，一排一排数，有几只？',
        expected: height,
      ),
      (
        cue: BoardCue.pounce,
        text: '每只小猫抓 1 只老鼠，还剩几只老鼠？',
        alternative: '小猫和老鼠一样多吗？多出来的老鼠有几只？',
        expected: null,
      ),
    ],
    _ => [
      (
        cue: BoardCue.first,
        text: switch (kind) {
          7 => '先看第一段，有 $base 个。',
          8 => '原来一共有 $base 个。',
          10 => '要分的是 $base 个。',
          _ => '每组有 $base 个。',
        },
        alternative: switch (kind) {
          7 => '先看蓝条，它代表最开始的 $base 个。',
          8 => '蓝色和橙色连在一起，才是原来的 $base 个。',
          10 => '想象这里有 $base 颗糖，还没分给大家。',
          _ => '把第一排当成一组，里面有 $base 个点。',
        },
        expected: null,
      ),
      (
        cue: BoardCue.second,
        text: switch (kind) {
          7 => '再添 $height 个。',
          8 => '拿走 $height 个。',
          10 => '平均分成 $height 组。',
          _ => '一共有 $height 组。',
        },
        alternative: switch (kind) {
          7 => '橙色这一段是新来的 $height 个。',
          8 => '看橙色这一段，它代表要拿走的 $height 个。',
          10 => '分给 $height 个小朋友，每人拿一排。',
          _ => '每排是一组，从上往下一共有 $height 排。',
        },
        expected: null,
      ),
      (
        cue: BoardCue.demo,
        text: switch (kind) {
          7 => '把两段合起来，看一共有多少。',
          8 => '去掉橙色的一段，还剩多少？',
          10 => '每组一样多，求一组有多少。',
          _ => '把每组的个数乘以组数。',
        },
        alternative: switch (kind) {
          7 => '从 $base 开始，往后再数 $height 个。',
          8 => '从 $base 开始，往回数 $height 个，停在哪个数？',
          10 => '想想哪个数乘 $height，刚好等于 $base？',
          _ => '把 $height 个 $base 加起来，结果是多少？',
        },
        expected: null,
      ),
    ],
  };

  // details identifies the exact values used by grading and notebook review.
  String get details => switch (kind) {
    3 => '圆平均分成 $base 份，蓝色部分有 $height 份。',
    2 || 4 => '$title，长 $base cm，宽 $height cm。',
    5 || 6 => '$title，边长 $base cm。',
    12 => '小猫 $base 只，老鼠 $height 只，每只小猫抓 1 只老鼠。',
    >= 7 => question,
    _ => '$title，底 $base cm，高 $height cm，左斜边 $slantedSide cm。',
  };

  // explanation shows the same formula and values used by deterministic grading.
  String get explanation => switch (kind) {
    0 => '平行四边形面积 = 底 × 高 = $base × $height = ${answer.toInt()} 平方厘米。',
    1 => '三角形面积 = 底 × 高 ÷ 2 = $base × $height ÷ 2 = ${answer.toInt()} 平方厘米。',
    2 => '长方形面积 = 长 × 宽 = $base × $height = ${answer.toInt()} 平方厘米。',
    3 => '一共平均分成 $base 份，蓝色部分是 $height 份，所以分子是 $height。',
    4 => '长方形周长 = （$base + $height）× 2 = $answer 厘米。',
    5 => '正方形面积 = $base × $base = $answer 平方厘米。',
    6 => '正方形周长 = $base × 4 = $answer 厘米。',
    12 =>
      '$base 只小猫，每只抓 1 只，一共抓走 $base 只；$height − $base = $answer，还剩 $answer 只老鼠。',
    _ => '$base $operation $height = $answer。',
  };

  // unit returns the answer label shown beside the child's entry.
  String get unit => kind == 12
      ? '只'
      : arithmetic
      ? ''
      : kind == 3
      ? '/ $base'
      : perimeter
      ? 'cm'
      : 'cm²';

  // toJson serializes the validated dimensions for the on-device learning record.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': kind,
    'b': base,
    'h': height,
  };

  // valid checks measurements before applying a spoken change. A perpendicular
  // must land on the base, triangles need integral areas, and division exercises
  // use whole groups. Size limits keep the drawings readable on a tablet.
  bool get valid =>
      base > 0 &&
      height > 0 &&
      switch (kind) {
        0 || 1 =>
          base <= 40 &&
              height <= 24 &&
              base > .75 * height &&
              (kind == 0 || (base * height).isEven),
        2 || 4 => base <= 40 && height < base,
        3 => base <= 20 && height < base,
        5 || 6 => base == height && base <= 40,
        7 => base <= 999 && height <= 999,
        8 => base <= 999 && base > height,
        9 || 11 => base <= 99 && height <= 20,
        10 => height <= 20 && base % height == 0 && base ~/ height <= 99,
        // One mouse per cat requires more mice than cats; two rows keep every
        // animal visible and give each cat its own top-row mouse to catch.
        12 => base <= 6 && height > base && height <= base * 2,
        _ => false,
      };

  // next creates one new example for the selected family and difficulty.
  // The stable topic numbers also appear in old notebook entries. Generating
  // division from a quotient and divisor keeps answers integral. Sampling a
  // taller figure only with a sufficiently long base keeps the perpendicular
  // inside the polygon. Rejecting the previous pair prevents an immediate
  // repeat even when a learner asks for the same kind several times.
  static LessonProblem next(
    int kind, [
    LessonProblem? previous,
    Difficulty level = Difficulty.normal,
  ]) {
    RangeError.checkValidIndex(kind, lessonTopics);
    final random = Random();
    final i = level.index;
    // Draw inclusive ranges so both stated endpoints are reachable.
    int pick(int low, int high) => low + random.nextInt(high - low + 1);
    while (true) {
      var a = pick([4, 8, 14][i], [7, 13, 26][i]);
      var b = pick([2, 3, 6][i], [3, 7, 12][i]);
      if (kind == 3) {
        a = pick([2, 6, 11][i], [5, 10, 16][i]);
        b = pick(1, a - 1);
      } else if (kind == 5 || kind == 6) {
        b = a;
      } else if (kind == 7 || kind == 8) {
        a = pick([4, 15, 125][i], [10, 89, 899][i]);
        b = pick(1, a - 1);
      } else if (kind == 12) {
        // Non-overlapping cat ranges make a harder story have more cats, while
        // the mouse count stays between one extra and double the cat count.
        a = pick([2, 4, 5][i], [3, 5, 6][i]);
        b = pick(a + 1, min(a * 2, [6, 9, 12][i]));
      } else if (kind >= 9) {
        a = pick([2, 5, 12][i], [5, 9, 36][i]);
        b = pick(2, [5, 9, 12][i]);
        if (kind == 10) a *= b;
      }
      final p = LessonProblem(kind: kind, base: a, height: b);
      if (p.valid &&
          (previous?.kind != kind ||
              previous?.base != a ||
              previous?.height != b)) {
        return p;
      }
    }
  }
}
