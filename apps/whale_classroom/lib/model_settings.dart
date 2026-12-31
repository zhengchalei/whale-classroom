import 'package:flutter/material.dart';

import 'classroom_api.dart';
import 'classroom_settings.dart';

// model_settings.dart lets the device owner save and remove two independent
// provider credentials and choose how DeepSeek answers. Each key entry starts
// blank and the displayed status indicates local key presence only. Saving a
// key does not contact either provider; the one request this dialog makes is
// the model list, which runs after a DeepSeek key is already stored. Model,
// thinking level and interruption are local preferences that apply to the next
// request.

// ModelSettings presents the local key slots and request choices in one dialog.
class ModelSettings extends StatefulWidget {
  // ModelSettings uses the app's credential service for both input rows.
  const ModelSettings({super.key, required this.api});

  final ClassroomApi api; // Secure credential service.

  @override
  State<ModelSettings> createState() => _ModelSettingsState();
}

// _ModelSettingsState owns the stored choices and the model list request.
class _ModelSettingsState extends State<ModelSettings> {
  ClassroomSettings _settings = ClassroomSettings.defaults; // Stored choices.
  bool _loading = true; // Reading local choices and key presence.
  bool _fetching = false; // Model list request in flight.
  bool _hasDeepSeekKey = false; // DeepSeek key presence.
  String? _notice; // Model list status for the family.

  // initState reads the stored choices before enabling the controls.
  @override
  void initState() {
    super.initState();
    _load();
  }

  // _load reads the stored choices and key presence. A key that was never
  // paired with a model list fetches one, so the picker has something to show.
  Future<void> _load() async {
    final settings = await ClassroomSettings.load();
    final hasKey = await _deepSeekKeyPresent();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _hasDeepSeekKey = hasKey;
      _loading = false;
    });
    if (hasKey && settings.catalog.isEmpty) await _refreshModels();
  }

  // _deepSeekKeyPresent reports key presence without contacting the provider.
  Future<bool> _deepSeekKeyPresent() async {
    try {
      return await widget.api.hasKey(ModelProvider.deepSeek);
    } on ApiException {
      return false;
    }
  }

  // _refreshModels fetches the models the saved key may use and caches them.
  // A failed request keeps the cached list and explains itself, so the family
  // can still choose from what was fetched before.
  Future<void> _refreshModels() async {
    setState(() {
      _fetching = true;
      _notice = null;
    });
    try {
      final models = await widget.api.listModels();
      if (!mounted) return;
      setState(() {
        _settings = _settings.copyWith(catalog: models);
        _notice = models.isEmpty
            ? '这个 Key 没有可用的模型。'
            : '已获取 ${models.length} 个模型。';
      });
      await _settings.save();
    } on ApiException catch (error) {
      if (mounted) setState(() => _notice = error.message);
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  // _keyChanged re-reads key presence after one slot changed and fetches the
  // model list for a key that has just been stored.
  Future<void> _keyChanged() async {
    final hasKey = await _deepSeekKeyPresent();
    if (!mounted) return;
    setState(() => _hasDeepSeekKey = hasKey);
    if (hasKey) await _refreshModels();
  }

  // _update stores one changed choice and shows it immediately.
  Future<void> _update(ClassroomSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  // _chooseModel switches the model and drops a thinking level it cannot use.
  void _chooseModel(String? id) {
    if (id == null) return;
    final next = _settings.copyWith(model: id);
    _update(
      next.copyWith(
        effort: next.efforts.contains(next.effort)
            ? next.effort
            : ThinkingEffort.off,
      ),
    );
  }

  // _labelFor names one model for the picker, falling back to its identifier
  // when the cached list no longer describes it.
  String _labelFor(String id) {
    for (final entry in _settings.catalog) {
      if (entry.id == id) return entry.label;
    }
    return id;
  }

  // build explains local storage and direct provider use before offering inputs.
  @override
  Widget build(BuildContext context) {
    final ids = <String>[
      for (final entry in _settings.catalog) entry.id,
      if (!_settings.catalog.any((entry) => entry.id == _settings.model))
        _settings.model,
    ];
    final enabled = !_loading && !_fetching;
    return AlertDialog(
      title: const Text('模型密钥设置'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'API Key 加密保存在此设备。使用 AI 时，应用联网直连供应商；请由家长配置并留意用量。保存 DeepSeek Key 后会联网获取一次模型列表。',
            ),
            for (final provider in ModelProvider.values) ...[
              const Divider(height: 28),
              _KeyEditor(
                api: widget.api,
                provider: provider,
                onChanged: _keyChanged,
              ),
            ],
            const Divider(height: 28),
            const Text(
              'DeepSeek 模型',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            if (!_hasDeepSeekKey)
              const Text('保存 DeepSeek API Key 后可以选择模型。')
            else
              Row(
                children: [
                  Expanded(
                    child: InputDecorator(
                      decoration: const InputDecoration(
                        labelText: '模型',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          key: const ValueKey('model-choice'),
                          value: _settings.model,
                          isExpanded: true,
                          isDense: true,
                          items: [
                            for (final id in ids)
                              DropdownMenuItem(
                                value: id,
                                child: Text(
                                  _labelFor(id),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: enabled ? _chooseModel : null,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    key: const ValueKey('model-refresh'),
                    tooltip: '刷新模型列表',
                    onPressed: enabled ? _refreshModels : null,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                ],
              ),
            if (_notice != null) ...[
              const SizedBox(height: 6),
              Semantics(
                liveRegion: true,
                child: Text(_notice!, style: const TextStyle(fontSize: 12)),
              ),
            ],
            const SizedBox(height: 14),
            const Text('思考程度', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            SegmentedButton<ThinkingEffort>(
              key: const ValueKey('effort-choice'),
              segments: [
                for (final effort in _settings.efforts)
                  ButtonSegment(value: effort, label: Text(effort.label)),
              ],
              selected: {_settings.effort},
              onSelectionChanged: enabled
                  ? (selection) =>
                        _update(_settings.copyWith(effort: selection.first))
                  : null,
            ),
            const SizedBox(height: 6),
            const Text(
              '思考越多，回答越细，但等待越久。意图识别始终不思考。',
              style: TextStyle(fontSize: 12),
            ),
            const Divider(height: 28),
            SwitchListTile(
              key: const ValueKey('barge-in'),
              contentPadding: EdgeInsets.zero,
              title: const Text('允许孩子打断老师说话'),
              subtitle: const Text('实验功能：老师说话时孩子可以直接开口。平板需要支持回声消除，否则不会生效。'),
              value: _settings.bargeIn,
              onChanged: _loading
                  ? null
                  : (value) => _update(_settings.copyWith(bargeIn: value)),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('完成'),
        ),
      ],
    );
  }
}

// _KeyEditor edits one provider without reading its saved value into a widget.
class _KeyEditor extends StatefulWidget {
  // _KeyEditor binds a secure storage service to one provider slot.
  const _KeyEditor({required this.api, required this.provider, this.onChanged});

  final ClassroomApi api; // Secure storage operations.
  final ModelProvider provider; // Corresponding key slot.
  final VoidCallback? onChanged; // Reports a successful save or deletion.

  // createState creates an empty credential field and its controls.
  @override
  State<_KeyEditor> createState() => _KeyEditorState();
}

// _KeyEditorState manages an obscured draft and local storage operation status.
class _KeyEditorState extends State<_KeyEditor> {
  final _entry = TextEditingController(); // In-memory key draft.
  bool _saved = false; // Stored key presence.
  bool _busy = true; // Storage operation pending.
  String? _notice; // User-facing storage status.

  // initState checks existing presence before enabling edits or deletion.
  @override
  void initState() {
    super.initState();
    _load();
  }

  // _load reads key presence so opening settings never populates an old secret.
  Future<void> _load() async {
    try {
      final saved = await widget.api.hasKey(widget.provider);
      if (mounted) setState(() => _saved = saved);
    } on ApiException catch (error) {
      if (mounted) setState(() => _notice = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // dispose releases the text controller that holds the current draft.
  @override
  void dispose() {
    _entry.dispose();
    super.dispose();
  }

  // _change commits a replacement or removal to the provider's slot. The
  // saved indicator changes only after storage succeeds; on failure the draft
  // stays available for correction or retry.
  Future<void> _change(String? value) async {
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await widget.api.setKey(widget.provider, value);
      if (!mounted) return;
      setState(() {
        _saved = value != null;
        _entry.clear();
        _notice = _saved ? '已保存到本机，尚未验证服务权限。' : '本机密钥已删除。';
      });
      widget.onChanged?.call();
    } on ApiException catch (error) {
      if (mounted) setState(() => _notice = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // build masks the draft and separates replacing a key from deleting it.
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('${widget.provider.label} · ${_saved ? '已保存' : '未配置'}'),
      const SizedBox(height: 8),
      TextField(
        controller: _entry,
        enabled: !_busy,
        obscureText: true,
        enableSuggestions: false,
        autocorrect: false,
        decoration: InputDecoration(
          labelText: '${widget.provider.label} API Key',
        ),
      ),
      Wrap(
        spacing: 8,
        children: [
          TextButton(
            onPressed: _busy ? null : () => _change(_entry.text),
            child: const Text('保存密钥'),
          ),
          if (_saved)
            TextButton(
              onPressed: _busy ? null : () => _change(null),
              child: const Text('删除密钥'),
            ),
        ],
      ),
      if (_notice != null) Semantics(liveRegion: true, child: Text(_notice!)),
    ],
  );
}
