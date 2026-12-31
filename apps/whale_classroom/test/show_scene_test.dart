import 'package:flutter_test/flutter_test.dart';
import 'package:whale_classroom/show_scene.dart';

// show_scene_test.dart exercises the harness boundary around model-authored
// SVG. It checks normalization, stripping of active or remote content, CSP
// wrapping and compact scene fields without contacting any animation provider.

// main verifies valid scenes survive cleaning while unsafe or empty inputs fail.
void main() {
  const validSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 450">'
      '<rect width="800" height="450" fill="#eaf6ff"/>'
      '<circle cx="200" cy="180" r="36" fill="#f6a742">'
      '<animateTransform attributeName="transform" type="translate" values="0 0;0 -18;0 0" dur="1.4s" repeatCount="indefinite"/>'
      '</circle></svg>';

  // A model result supplies title, narration and vector markup; missing
  // dimensions are normalized so the WebView can fit the scene predictably.
  test('model scenes keep narration and receive a default drawing area', () {
    final scene = ShowScene.fromModel({
      'title': '小兔子找月亮',
      'say': '小兔子踮起脚，想够到树梢上的月亮。',
      'svg':
          '<svg><circle cx="50" cy="50" r="30"><animate attributeName="r" values="24;32;24" dur="2s" repeatCount="indefinite"/></circle></svg>',
    });
    expect(scene.title, '小兔子找月亮');
    expect(scene.narration, contains('月亮'));
    expect(scene.svg, startsWith('<svg viewBox="0 0 800 450"'));
    expect(scene.toJson()['svg'], scene.svg);
  });

  // Active containers, inline handlers, remote links and external CSS vanish;
  // safe gradients, SMIL animation and CSS keyframes remain available.
  test('normalization strips unsafe SVG content and preserves animation', () {
    const raw = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 450" onload="steal()">
<script>alert(1)</script>
<foreignObject><div>outside</div></foreignObject>
<image href="https://example.com/cat.png" width="50" height="50"/>
<defs><linearGradient id="warm"><stop offset="0" stop-color="#fff"/></linearGradient></defs>
<style>@import url("https://example.com/x.css"); .jump { animation: hop 2s infinite; fill: url(https://example.com/p.svg#p); } .safe { fill: url(#warm); } @keyframes hop { 50% { transform: translateY(-12px); } }</style>
<rect class="jump safe" width="100" height="80" fill="url(#warm)" onclick="boom()"/>
<a href="https://example.com"><circle cx="200" cy="150" r="30"/></a>
<g><animateTransform attributeName="transform" type="rotate" from="0 200 150" to="360 200 150" dur="4s" repeatCount="indefinite"/></g>
</svg>''';
    final clean = normalizeSvg(raw);
    expect(clean, contains('linearGradient'));
    expect(clean, contains('url(#warm)'));
    expect(clean, contains('@keyframes hop'));
    expect(clean, contains('animateTransform'));
    expect(clean, isNot(contains('<script')));
    expect(clean, isNot(contains('foreignObject')));
    expect(clean, isNot(contains('<image')));
    expect(clean, isNot(contains('onload')));
    expect(clean, isNot(contains('onclick')));
    expect(clean, isNot(contains('https://')));
    expect(clean, contains('fill: none'));
    expect(clean, contains('viewBox="0 0 800 450"'));
  });

  // Invalid model differences produce a clear parse failure rather than an
  // empty stage or a WebView document that tries to execute code.
  test('unsafe or incomplete SVG inputs are rejected', () {
    for (final raw in <Object?>[
      null,
      '',
      '<div>not a scene</div>',
      '<svg><rect width="10" height="10"/><animate attributeName="href" values="javascript:alert(1)"/></svg>',
      '<svg><rect width="10" height="10"/><text>https://evil.example</text></svg>',
      '<svg>${'<rect width="2" height="2"/>' * 4000}</svg>',
    ]) {
      expect(() => normalizeSvg(raw), throwsFormatException, reason: '$raw');
    }
    expect(
      () => ShowScene.fromModel({'title': '空场景', 'svg': validSvg}),
      throwsFormatException,
    );
  });

  // The WebView document blocks remote loads and scripting while allowing
  // inline styling, and it gives the SVG the full stage without scrollbars.
  test('HTML wrapper enforces a scriptless no-network CSP', () {
    final scene = ShowScene.fromModel({
      'title': '小猫',
      'say': '小猫跳起来了。',
      'svg': validSvg,
    });
    final html = buildSvgDocument(scene);
    expect(html, contains("default-src 'none'"));
    expect(html, contains("script-src 'none'"));
    expect(html, contains("style-src 'unsafe-inline'"));
    expect(html, contains(scene.svg));
    expect(html, contains('overflow: hidden'));
    expect(html, contains('width: 100%; height: 100%'));
  });

  // Unclosed tags and unquoted attributes would make the stage's parser nest or
  // drop elements, so a scene is parsed before it is displayed. Loose text is
  // repaired rather than rejected.
  test('malformed markup is rejected and loose text is repaired', () {
    for (final raw in <Object?>[
      '<svg viewBox="0 0 800 450"><circle cx="10" cy="10" r="5"></svg>',
      '<svg viewBox="0 0 800 450"><circle cx=10 cy="10" r="5"/></svg>',
      '<svg viewBox="0 0 800 450"><defs><linearGradient id="a"/></defs></svg>',
    ]) {
      expect(() => normalizeSvg(raw), throwsFormatException, reason: '$raw');
    }
    final clean = normalizeSvg(
      '<svg viewBox="0 0 800 450"><text>a & b &nbsp; 7&#176;</text></svg>',
    );
    expect(clean, contains('a &amp; b'));
    expect(clean, contains('\u00A0'));
    expect(clean, contains('7°'));
    expect(clean, contains('preserveAspectRatio="xMidYMid meet"'));
  });

  // Operations edit a scene by element id, so every element they do not name
  // survives exactly as the earlier scene had it.
  test('operations edit a scene by id and keep the rest', () {
    const previous =
        '<svg viewBox="0 0 800 450"><g id="rabbit"><circle cx="200" cy="180" r="20"/></g><circle id="moon" cx="600" cy="100" r="40" fill="#fff"/><text id="label">hi</text></svg>';
    final patched = applySceneOps(previous, [
      {'op': 'set', 'id': 'moon', 'attr': 'fill', 'value': '#FFD700'},
      {
        'op': 'replace',
        'id': 'rabbit',
        'svg':
            '<g id="rabbit"><ellipse cx="200" cy="170" rx="20" ry="30"/></g>',
      },
      {'op': 'add', 'svg': '<g id="star"><path d="M0 0 L1 1"/></g>'},
      {'op': 'remove', 'id': 'label'},
    ]);
    expect(patched, contains('#FFD700'));
    expect(patched, contains('<ellipse'));
    expect(patched, isNot(contains('<circle cx="200"')));
    expect(patched, isNot(contains('hi')));
    expect(
      patched.indexOf('id="star"'),
      greaterThan(patched.indexOf('id="moon"')),
    );
    expect(patched, contains('preserveAspectRatio="xMidYMid meet"'));
  });

  // An operation that does not fit the scene is refused as a patch, and a
  // replacement cannot smuggle active content into the scene.
  test('operations that do not fit the scene are refused', () {
    const previous =
        '<svg viewBox="0 0 800 450"><g id="rabbit"><circle cx="200" cy="180" r="20"/></g></svg>';
    for (final ops in <Object?>[
      [
        {'op': 'remove', 'id': 'ghost'},
      ],
      [
        {
          'op': 'replace',
          'id': 'rabbit',
          'svg': '<g id="other"><circle cx="1" cy="1" r="1"/></g>',
        },
      ],
      [
        {
          'op': 'replace',
          'id': 'rabbit',
          'svg': '<g id="rabbit"><circle cx="1" cy="1" r="1"/></g><g id="x"/>',
        },
      ],
      [
        {'op': 'add', 'svg': '<g id="a"><circle cx="1" cy="1" r="1"/></svg>'},
      ],
      [
        {'op': 'set', 'id': 'rabbit', 'attr': 'fill'},
      ],
      [
        {'op': 'spin', 'id': 'rabbit'},
      ],
      'nonsense',
    ]) {
      expect(
        () => applySceneOps(previous, ops),
        throwsA(isA<ScenePatchException>()),
        reason: '$ops',
      );
    }
    final patched = applySceneOps(previous, [
      {
        'op': 'replace',
        'id': 'rabbit',
        'svg':
            '<g id="rabbit"><script>alert(1)</script><circle cx="1" cy="1" r="1" onclick="boom()"/></g>',
      },
    ]);
    expect(patched, isNot(contains('script')));
    expect(patched, isNot(contains('onclick')));
    expect(patched, contains('<circle'));
  });

  // A model result may carry operations instead of a complete drawing, and the
  // drawing area it leaves is what the annotation layer maps strokes onto.
  test('a result with operations edits the previous scene', () {
    const previous = ShowScene(
      title: '月亮',
      narration: '月亮挂在天上。',
      svg:
          '<svg viewBox="0 0 800 450"><circle id="moon" cx="600" cy="100" r="40" fill="#fff"/></svg>',
    );
    final scene = ShowScene.fromModel({
      'title': '金色的月亮',
      'say': '月亮变成了金色。',
      'ops': [
        {'op': 'set', 'id': 'moon', 'attr': 'fill', 'value': '#FFD700'},
      ],
    }, previous: previous);
    expect(scene.title, '金色的月亮');
    expect(scene.svg, contains('#FFD700'));
    expect(
      () => ShowScene.fromModel({
        'title': '金色的月亮',
        'say': '月亮变成了金色。',
        'ops': [
          {'op': 'remove', 'id': 'moon'},
        ],
      }),
      throwsFormatException,
    );
    final box = parseViewBox(scene.svg)!;
    expect(box.x, 0);
    expect(box.width, 800);
    expect(box.height, 450);
    expect(parseViewBox('<svg viewBox="0 0 0 10"><g/></svg>'), isNull);
    expect(parseViewBox('<svg><g/></svg>'), isNull);
    expect(parseViewBox('<svg viewBox="10, 20, 300, 100"><g/></svg>')!.y, 20);
  });

  // A snapshot draws the child's marks as the scene's last group.
  test('the document can carry an overlay group', () {
    final scene = ShowScene.fromModel({
      'title': '小猫',
      'say': '小猫跳起来了。',
      'svg': validSvg,
    });
    expect(
      buildSvgDocument(scene, overlay: '<g id="child-marks"/>'),
      contains('<g id="child-marks"/></svg>'),
    );
    expect(buildSvgDocument(scene), isNot(contains('child-marks')));
  });
}
