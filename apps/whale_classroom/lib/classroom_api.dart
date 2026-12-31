import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'classroom_settings.dart';
import 'doubao_dialogue.dart';
import 'lesson.dart';
import 'show_intent.dart';
import 'show_scene.dart';
import 'stage_marks.dart';

// classroom_api.dart stores each provider key in Android secure storage and
// opens direct connections to DeepSeek and Doubao Dialogue. Practice records and
// UI preferences use separate storage. A provider receives its own key over
// TLS only when the user activates that provider. Saving a key is a local
// operation and says nothing about whether it is accepted on the network.
//
// Three kinds of DeepSeek request leave the device: a short classification of
// one spoken turn, the animation director's scene, and the text panel's
// explanation. Classification and the text panel answer in one call. The
// director call is the long one: it may draw a whole scene, retry a result
// that failed inspection and attach a picture of the stage, so its caller
// owns the transport and can abort it by closing it.

// ModelProvider identifies each key slot, its storage identity and display label.
enum ModelProvider {
  deepSeek('DeepSeek', 'provider_deepseek_key'),
  // Keep the established slot so updating the APK preserves the local voice key.
  doubao('豆包端到端实时语音', 'provider_seedrealtime_key');

  // ModelProvider pairs the settings label with a stable secure storage key.
  const ModelProvider(this.label, this.storageKey);

  final String label; // Settings display label.
  final String storageKey; // Secure storage identifier.
}

// ClassroomApi stores credentials and issues requests from the Android client.
class ClassroomApi {
  // ClassroomApi uses secure storage and allows an HTTP transport for tests.
  const ClassroomApi({this.httpClient});

  // These constants hold the default app service, secure store and fixed provider destinations.
  static const instance = ClassroomApi();
  static const _storage = FlutterSecureStorage();
  static const _tutorUrl = 'https://api.deepseek.com/chat/completions';
  static const _modelsUrl = 'https://api.deepseek.com/models';
  static const _voiceUrl =
      'wss://openspeech.bytedance.com/api/v3/realtime/dialogue';

  final http.Client? httpClient; // Optional caller-owned test transport.

  // removeLegacyConnection clears the old LAN address and login token on upgrade.
  // Neither is used by direct connections, and existing local notebook entries
  // remain in their original preferences slot.
  Future<void> removeLegacyConnection() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey('classroom_server_url')) {
      // Remove the token first so an interrupted migration can retry using the old address as its marker.
      await _storage.delete(key: 'classroom_session_token');
      await prefs.remove('classroom_server_url');
    }
  }

  // _key reads a provider credential and turns platform failures into a settings message.
  // The value stays inside this class; callers can query presence or make a
  // provider request without reading the credential into a widget.
  Future<String?> _key(ModelProvider provider) async {
    try {
      return await _storage.read(key: provider.storageKey);
    } on PlatformException {
      throw const ApiException('无法读取设备安全存储，请检查系统设置。');
    }
  }

  // hasKey reports whether a provider slot holds a local credential.
  Future<bool> hasKey(ModelProvider provider) async =>
      (await _key(provider))?.isNotEmpty ?? false;

  // setKey replaces one provider key or deletes it when passed null.
  // Validate the HTTP header value before writing; malformed input leaves the
  // previous credential intact and no request is sent during a write.
  Future<void> setKey(ModelProvider provider, String? value) async {
    final key = value?.trim();
    if (key != null && !RegExp(r'^[\x21-\x7e]{1,512}$').hasMatch(key)) {
      throw const ApiException('请输入有效的 API Key（不要包含空格）。');
    }
    try {
      if (key == null) {
        await _storage.delete(key: provider.storageKey);
      } else {
        await _storage.write(key: provider.storageKey, value: key);
      }
    } on PlatformException {
      throw const ApiException('无法更新设备安全存储，请检查系统设置。');
    }
  }

  // _requiredKey retrieves the key immediately before use. It prompts the user
  // to configure the matching provider when that slot is missing; neither client
  // substitutes the other provider's key.
  Future<String> _requiredKey(ModelProvider provider) async {
    final key = await _key(provider);
    if (key == null || key.isEmpty) {
      throw ApiException('请先在应用设置中填写 ${provider.label} API Key。');
    }
    return key;
  }

  // _complete sends one chat request and returns the model's visible text.
  // A caller-supplied transport stays open so its owner can abort the request
  // by closing it; a transport created here is closed before returning.
  // Failures reach the caller as a status-carrying ApiException, a timeout or
  // a transport error, so each caller can phrase its own message.
  Future<String> _complete({
    required ModelProvider provider,
    required String key,
    required String model,
    required List<Map<String, Object?>> messages,
    required int maxTokens,
    required Duration timeout,
    Map<String, Object?> thinking = const {
      'thinking': {'type': 'disabled'},
    },
    http.Client? client,
  }) async {
    final transport = client ?? httpClient ?? http.Client();
    final temporary = client == null && httpClient == null;
    try {
      final request = http.Request('POST', Uri.parse(_tutorUrl))
        ..followRedirects = false
        ..headers.addAll({
          'Authorization': 'Bearer $key',
          'Content-Type': 'application/json',
        })
        ..body = jsonEncode({
          'model': model,
          ...thinking,
          'max_tokens': maxTokens,
          'response_format': {'type': 'json_object'},
          'messages': messages,
        });
      final response = await transport
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      if (response.statusCode != 200) {
        throw _providerError(provider, response.statusCode);
      }
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      final choices = data is Map ? data['choices'] : null;
      final message =
          choices is List && choices.isNotEmpty && choices.first is Map
          ? (choices.first as Map)['message']
          : null;
      final text = message is Map ? message['content'] : null;
      if (text is String && text.trim().isNotEmpty) return text;
      throw const ApiException('DeepSeek 没有返回内容，请重试。');
    } finally {
      if (temporary) transport.close();
    }
  }

  // ask sends a tutoring turn to DeepSeek and returns visible text and an optional
  // lesson cue. The caller supplies bounded history. The selected model and
  // thinking level apply, so a written answer can be as deliberate as the
  // family chose in settings.
  Future<TutorReply> ask({
    required LessonContext lesson,
    required String question,
    List<Map<String, String>> history = const [],
  }) async {
    const provider = ModelProvider.deepSeek;
    final key = await _requiredKey(provider);
    final settings = await ClassroomSettings.load();
    final cues = BoardCue.available(lesson.board);
    try {
      final text = await _complete(
        provider: provider,
        key: key,
        model: settings.model,
        thinking: settings.effort.requestFields,
        maxTokens: 900,
        timeout: const Duration(seconds: 45),
        messages: [
          {
            'role': 'system',
            'content':
                '${lesson.instructions}\n请输出 json 对象，例如 {"reply":"我们先看看题目给了哪些信息。","board":null}。'
                'reply 只放给学生看的简短讲解。board 可填当前白板动作名（${cues.map((cue) => "${cue.name}=${cue.label}").join('、')}），无需指图或没有白板时填 null。'
                '学生问哪条线、哪个区域或如何拼图时优先选一个动作，并在讲解中指向它。',
          },
          ...history,
          {'role': 'user', 'content': question},
        ],
      );
      final result = jsonDecode(text);
      if (result is Map && result['reply'] is String) {
        final reply = (result['reply'] as String).trim();
        if (reply.isNotEmpty) {
          return TutorReply(
            reply,
            BoardCue.fromModel(result['board'], lesson.board),
          );
        }
      }
      throw const ApiException('DeepSeek 没有返回可显示的回答。');
    } on ApiException {
      rethrow;
    } on TimeoutException {
      throw const ApiException('等待 DeepSeek 回复超时，请重试。');
    } on http.ClientException {
      throw const ApiException('无法连接 DeepSeek，请检查平板的网络。');
    } catch (_) {
      throw const ApiException('无法读取 DeepSeek 的回复，请重试。');
    }
  }

  // classifyIntent decides whether one spoken turn needs the stage at all.
  // It uses the selected model without thinking, because a classification
  // that reasons would delay the drawing request behind it. Any failure
  // returns null, which leaves the decision to the classroom's local rules
  // instead of interrupting the conversation the voice teacher is having.
  Future<ShowIntent?> classifyIntent({
    required String request,
    required bool hasScene,
    String? title,
  }) async {
    try {
      const provider = ModelProvider.deepSeek;
      final key = await _requiredKey(provider);
      final settings = await ClassroomSettings.load();
      final text = await _complete(
        provider: provider,
        key: key,
        model: settings.model,
        maxTokens: 64,
        timeout: const Duration(seconds: 8),
        messages: [
          {'role': 'system', 'content': _classifierContext},
          {
            'role': 'user',
            'content': hasScene
                ? '当前画面：《$title》。孩子说：$request'
                : '当前没有画面。孩子说：$request',
          },
        ],
      );
      return ShowIntent.fromModel(jsonDecode(text));
    } catch (_) {
      return null;
    }
  }

  // listModels asks DeepSeek which models the saved key may use. It is the
  // only request the settings dialog makes, and it runs after the key is
  // already stored, so the key never travels because of a dialog opening.
  Future<List<ModelInfo>> listModels() async {
    const provider = ModelProvider.deepSeek;
    final key = await _requiredKey(provider);
    final transport = httpClient ?? http.Client();
    final temporary = httpClient == null;
    try {
      final request = http.Request('GET', Uri.parse(_modelsUrl))
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $key';
      final response = await transport
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw _providerError(provider, response.statusCode);
      }
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      final rows = data is Map ? data['data'] : null;
      if (rows is! List) throw const ApiException('DeepSeek 没有返回模型列表。');
      return rows
          .whereType<Map>()
          .map((row) => ModelInfo.fromJson(Map<String, Object?>.from(row)))
          .where((model) => model.id.isNotEmpty)
          .toList();
    } on ApiException {
      rethrow;
    } on TimeoutException {
      throw const ApiException('获取模型列表超时，请检查平板的网络。');
    } on http.ClientException {
      throw const ApiException('无法连接 DeepSeek，请检查平板的网络。');
    } catch (_) {
      throw const ApiException('无法读取模型列表，请重试。');
    } finally {
      if (temporary) transport.close();
    }
  }

  // createShow asks DeepSeek to act as the classroom's animation director and
  // return the next animated scene plus the teacher's narration. The caller
  // supplies recent conversation turns and, when continuing a scene, the
  // previous ShowScene so characters and setting can stay coherent. A scene
  // that follows another one is normally returned as operations on it, which
  // keeps everything the child did not mention exactly as it was. A result
  // that fails inspection is retried once with the reason, and a model that
  // refuses the stage picture is retried once without it. Closing the passed
  // client aborts the request.
  Future<ShowScene> createShow({
    required String request,
    required int grade,
    List<Map<String, String>> history = const [],
    ShowScene? previous,
    StageMarks? marks,
    Uint8List? snapshot,
    http.Client? client,
  }) async {
    const provider = ModelProvider.deepSeek;
    final key = await _requiredKey(provider);
    final settings = await ClassroomSettings.load();
    final transport = client ?? httpClient ?? http.Client();
    final temporary = client == null && httpClient == null;
    // Only a model known to read images receives the stage picture.
    var picture = settings.vision ? snapshot : null;
    // An edit that could not be applied is retried as one complete drawing.
    var operations = previous != null;
    // A retry appends one corrective note after the child's turn.
    var note = <Map<String, Object?>>[];
    try {
      final context = _directorContext(grade, previous, marks);
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final text = await _complete(
            provider: provider,
            key: key,
            model: settings.model,
            thinking: settings.effort.requestFields,
            maxTokens: 16384,
            timeout: const Duration(seconds: 120),
            client: transport,
            messages: <Map<String, Object?>>[
              {'role': 'system', 'content': context},
              ...history,
              {'role': 'user', 'content': _directorRequest(request, picture)},
              ...note,
            ],
          );
          return ShowScene.fromModel(
            jsonDecode(text),
            previous: operations ? previous : null,
          );
        } on ScenePatchException catch (error) {
          operations = false;
          note = [
            {
              'role': 'user',
              'content':
                  '上一次的修改指令没能应用：${error.message}。这次请直接返回修改后的完整 svg 字段，不要带 ops。',
            },
          ];
        } on FormatException catch (error) {
          note = [
            {
              'role': 'user',
              'content':
                  '上一次的输出没有通过检查：${error.message}。这次请重新输出完整的 JSON 和 SVG；如果是 SVG 格式错误，确保每个标签都闭合、属性值都加双引号。',
            },
          ];
        } on ApiException catch (error) {
          // A blank answer or a rejected picture is the one failure a second request can fix.
          final status = error.status;
          final retryable =
              status == null ||
              (picture != null && status >= 400 && status < 500);
          if (attempt == 1 || !retryable) rethrow;
          picture = null;
        }
      }
      throw const ApiException('动画没有生成完整，请换一种说法再试一次。');
    } on ApiException {
      rethrow;
    } on TimeoutException {
      throw const ApiException('等待动画生成超时，请再试一次。');
    } on http.ClientException {
      throw const ApiException('无法连接动画模型，请检查平板的网络。');
    } catch (_) {
      throw const ApiException('无法读取动画生成结果，请再试一次。');
    } finally {
      // Close only transports created here; injected transports stay caller-owned.
      if (temporary) transport.close();
    }
  }

  // openVoice upgrades directly to the Doubao Dialogue WebSocket using the
  // same single-key headers as X_IOT. The switch owns the returned socket and
  // sends binary session commands. The upgrade cannot redirect credentials.
  Future<WebSocket> openVoice() async {
    const provider = ModelProvider.doubao;
    final key = await _requiredKey(provider);
    final client = _VoiceHttpClient();
    try {
      return await WebSocket.connect(
        _voiceUrl,
        headers: {
          'X-Api-Key': key,
          'X-Api-Resource-Id': 'volc.speech.dialog',
          'X-Api-Connect-Id': DoubaoDialogue.newId(),
        },
        compression: CompressionOptions.compressionOff,
        customClient: client,
      ).timeout(const Duration(seconds: 12));
    } on WebSocketException catch (error) {
      throw _providerError(provider, error.httpStatusCode);
    } catch (_) {
      throw const ApiException('无法连接豆包实时语音，请检查平板的网络。');
    } finally {
      // Dart detaches the upgraded socket; closing the HTTP client cancels only the unfinished handshake and pooled sockets.
      client.close(force: true);
    }
  }

  // _providerError maps provider HTTP status to safe messages without logging response data.
  ApiException _providerError(ModelProvider provider, int? status) =>
      ApiException(switch (status) {
        401 || 403 => '${provider.label} 鉴权失败，请检查 API Key 和服务权限。',
        402 => '${provider.label} 余额不足，请检查账户。',
        429 => '${provider.label} 请求过于频繁或额度不足，请稍后重试。',
        _ => '${provider.label} 暂时不可用，请检查服务状态后重试。',
      }, status: status);
}

// _classifierContext tells the classifier which turns change the stage and
// which only need an answer. The examples cover the phrasings children use
// most, including a bare "then what", which continues the current story.
const _classifierContext =
    '你是课堂语音助手的意图分类器。孩子刚说了一句话，请判断这句话是否需要改动屏幕上的动画画面。'
    '只返回一个 JSON 对象：{"intent":"chat"}、{"intent":"draw"} 或 {"intent":"edit"}。'
    'chat：只是提问、聊天、回答问题、评价、算数，不需要改变画面（例如“你好呀”“月亮为什么会变圆”“小兔子几岁了”）。'
    'draw：想要一个全新的画面或新故事（例如“讲个小猫钓鱼的故事”“画一个太阳系”）。'
    'edit：想让当前画面里的角色、颜色、位置、数量、动作发生变化，或让当前故事继续下去（例如“让小兔子跳得更高”“把月亮换成金色”“再来一只小猫”“然后呢”）。';

// _directorContext builds the director's standing instructions for one
// request. A scene that follows another one is described by its current SVG
// and the operations that may edit it; marks the child drew are described as
// pointers in the same coordinates, never as part of the picture.
String _directorContext(int grade, ShowScene? previous, StageMarks? marks) {
  final context = StringBuffer()
    ..writeln(
      '你是“小鲸课堂”的动画导演，为小学$grade年级孩子即兴创作能在平板上播放的动画短片。孩子想听故事、看数学、聊科学或自由想象都可以，直接给出结果，不要拒绝普通创作请求。',
    )
    ..writeln(
      '只返回一个 JSON 对象，格式：{"title":"短标题","say":"老师要对孩子说的中文旁白","svg":"完整的 SVG 源码"}。',
    )
    ..writeln(
      'svg 必须是完整、可独立显示的 SVG，根元素使用 <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 450"> ... </svg>。',
    )
    ..writeln(
      '用矢量图形画角色和场景；可使用 SVG 的 <animate>、<animateTransform>、<animateMotion>、<set> 或 SVG 内 <style> 的 CSS @keyframes，让动作自动循环播放。不要使用 JavaScript、事件属性、外部图片、外部字体、网络链接、<image>、<script>、<foreignObject>、iframe 或任何需要点击才出现的动作。',
    )
    ..writeln(
      '画面要生动、色彩明快，有清楚的主角和大动作；所有内容留在 0 0 800 450 内。角色和物品数量必须准确，不要只用文字描述画面。图形数量不限，以把角色和动作画清楚为准；SVG 不超过 24000 字符。',
    )
    ..writeln(
      '每个主要角色和物体放进一个带 id 的分组，例如 <g id="rabbit">、<g id="moon">，id 用英文小写单词。',
    )
    ..writeln(
      'svg 必须是格式良好的 XML：每个标签都闭合（空元素写成 <circle ... />），属性值用双引号，文本里的 & 写成 &amp;。',
    )
    ..writeln('say 是孩子将听到的旁白，用适合该年龄的一两句中文描述画面；提问时不要直接把答案说出来，可以在结尾邀请孩子接着想或回答。');
  if (previous != null) {
    context.writeln(
      '当前屏幕已有动画：《${previous.title}》。当前旁白：${previous.narration}。除非孩子要求换新内容，否则保留已有角色、配色和场景，只推进故事或修改孩子点名的部分。',
    );
    if (previous.svg.length <= 28000) {
      context.writeln('当前 SVG：\n${previous.svg}');
      context.writeln(
        '这次只返回修改指令，不要重写整幅 SVG。格式：{"title":"…","say":"…","ops":[{"op":"set","id":"moon","attr":"fill","value":"#FFD700"},{"op":"replace","id":"rabbit","svg":"<g id=\\"rabbit\\">…新的完整分组…</g>"},{"op":"add","svg":"<g id=\\"star\\">…</g>"},{"op":"remove","id":"cloud"}]}。',
      );
      context.writeln(
        'ops 只有四种：set 改 id 元素的属性；replace 用新的完整分组替换 id 元素，新分组必须保留同一个 id；add 把新分组加到画面最上层；remove 删除 id 元素。id 必须来自当前 SVG。title 保持不变或按需微调。',
      );
      context.writeln(
        '只有当孩子要求换新故事或新画面，或者修改无法用 ops 表达时，才返回完整的 svg 字段，并且不要带 ops。',
      );
    } else {
      context.writeln('当前 SVG 较长，请根据上述标题和旁白创作风格一致的新画面。');
    }
  }
  if (marks != null && marks.isNotEmpty) {
    context.writeln(
      '孩子在画面上用红笔画了 ${marks.length} 笔标注，坐标与 viewBox 一致：\n${marks.toSvgFragment()}',
    );
    context.writeln('这些标注是孩子的指示，用来指出他说的对象，不是画面内容；新画面里不要保留它们。');
  }
  return context.toString();
}

// _directorRequest builds the child's turn, adding the marked stage picture
// when the model can read images.
Object _directorRequest(String request, Uint8List? picture) {
  if (picture == null) return request;
  return [
    {'type': 'text', 'text': '孩子说：$request\n下面是当前画面连同孩子红笔标注的截图。'},
    {
      'type': 'image_url',
      'image_url': {'url': 'data:image/png;base64,${base64Encode(picture)}'},
    },
  ];
}

// TutorReply contains the visible answer and any supported visual teaching cue.
class TutorReply {
  // TutorReply pairs teacher text with a validated optional board action.
  const TutorReply(this.text, this.cue);

  final String text; // Learner-facing written explanation.
  final BoardCue? cue; // Validated visual action.
}

// _VoiceHttpClient restricts the HTTP surface used for the WebSocket upgrade.
class _VoiceHttpClient implements HttpClient {
  final HttpClient _client = HttpClient(); // Underlying HTTP transport.

  // openUrl prepares just the initial upgrade without automatic redirects.
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      (await _client.openUrl(method, url))..followRedirects = false;

  // close delegates resource cleanup to the underlying HTTP client.
  @override
  void close({bool force = false}) => _client.close(force: force);

  // noSuchMethod rejects operations outside the expected Dart handshake surface.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// ApiException carries a user-readable message without headers or raw responses.
class ApiException implements Exception {
  // ApiException takes a message safe for display in the classroom and, when
  // a provider rejected the request, the HTTP status that caused it.
  const ApiException(this.message, {this.status});

  final String message; // Safe failure description.
  final int? status; // Provider HTTP status, or null for a local failure.

  // toString exposes only the known-safe message to generic callers.
  @override
  String toString() => message;
}
