import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'show_scene.dart';

// svg_stage.dart renders one AI-authored animated SVG inside the tablet app.
// Android WebView supplies standards-complete SVG, CSS and SMIL animation while
// JavaScript stays disabled and the document's CSP forbids network loads.
// The widget reloads only when the SVG markup changes, so narration or title
// updates keep the current animation running.

// SceneStageBuilder builds the visible stage for a generated scene. Production
// uses SvgStage; tests can supply a lightweight placeholder without a WebView.
typedef SceneStageBuilder =
    Widget Function(BuildContext context, ShowScene scene);

// SvgStage displays the validated vector scene selected by the show harness.
class SvgStage extends StatefulWidget {
  // SvgStage requires a previously cleaned scene from normalizeSvg.
  const SvgStage({super.key, required this.scene});

  final ShowScene scene; // Active scene whose SVG document is displayed.

  @override
  State<SvgStage> createState() => _SvgStageState();
}

// _SvgStageState owns the platform WebView controller for this stage.
class _SvgStageState extends State<SvgStage> {
  late final WebViewController _controller; // Platform WebView controller.

  // initState creates a scriptless WebView and loads the first SVG document.
  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.disabled)
      ..setBackgroundColor(const Color(0xFFF8FBFF))
      ..setNavigationDelegate(
        NavigationDelegate(
          // Local inline documents are the only allowed destinations; every
          // other link is refused even though sanitization also removes them.
          onNavigationRequest: (request) async {
            final url = request.url;
            return url.startsWith('about:') || url.startsWith('data:text/html')
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          },
        ),
      );
    unawaited(_controller.loadHtmlString(buildSvgDocument(widget.scene)));
  }

  // didUpdateWidget plays a newly generated SVG without replacing the stage.
  @override
  void didUpdateWidget(covariant SvgStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scene.svg != widget.scene.svg) {
      unawaited(_controller.loadHtmlString(buildSvgDocument(widget.scene)));
    }
  }

  // build fills the stage area with the platform-rendered animated document.
  @override
  Widget build(BuildContext context) => WebViewWidget(controller: _controller);
}
