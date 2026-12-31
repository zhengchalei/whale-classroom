import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

// classroom_settings.dart stores the local, non-secret choices that shape
// provider requests: which DeepSeek model the saved key uses, how much that
// model thinks, the model list last fetched for the key, and whether the
// child may talk over the teacher. They are read on every provider call, so a
// change in settings applies to the next request without restarting a call.

// ThinkingEffort is how much reasoning a DeepSeek request may spend before
// its visible answer.
enum ThinkingEffort {
  off('不思考'),
  low('低'),
  high('高'),
  max('最高');

  // ThinkingEffort pairs the provider's level name with its settings label.
  const ThinkingEffort(this.label);

  final String label; // Label shown beside the level in settings.

  // requestFields returns the chat request fields that select this level.
  Map<String, Object?> get requestFields => switch (this) {
    ThinkingEffort.off => const {
      'thinking': {'type': 'disabled'},
    },
    _ => {
      'thinking': {'type': 'enabled'},
      'reasoning_effort': name,
    },
  };

  // fromName resolves a stored or provider-supplied level name. An unknown
  // name becomes off, which is the fastest and cheapest level.
  static ThinkingEffort fromName(String? name) {
    for (final effort in ThinkingEffort.values) {
      if (effort.name == name) return effort;
    }
    return ThinkingEffort.off;
  }
}

// ModelInfo describes one model the saved key may use.
class ModelInfo {
  // ModelInfo keeps the identifier plus the capabilities settings displays.
  const ModelInfo({
    required this.id,
    this.name,
    this.vision = false,
    this.efforts = ThinkingEffort.values,
  });

  // fromJson reads one entry of the provider's model list. A missing
  // capability field leaves the conservative value: no image input and every
  // thinking level offered.
  factory ModelInfo.fromJson(Map<String, Object?> json) {
    final modalities = json['input_modalities'];
    final effort = json['effort'];
    final levels = effort is Map ? effort['supported_levels'] : null;
    final supported = levels is List
        ? [
            ThinkingEffort.off,
            ...levels
                .whereType<String>()
                .map(ThinkingEffort.fromName)
                .where((level) => level != ThinkingEffort.off),
          ]
        : ThinkingEffort.values;
    return ModelInfo(
      id: json['id'] is String ? json['id'] as String : '',
      name: json['name'] is String ? json['name'] as String : null,
      vision: modalities is List && modalities.contains('image'),
      efforts: supported,
    );
  }

  final String id; // Identifier sent with each request.
  final String? name; // Display name from the provider, when it has one.
  final bool vision; // Whether the model accepts image input.
  final List<ThinkingEffort> efforts; // Thinking levels the model accepts.

  // label is what a picker shows, falling back to the identifier alone.
  String get label => name == null || name!.isEmpty ? id : '$name（$id）';

  // toJson writes the entry back in the provider's own field names so a
  // cached list survives an application restart.
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'input_modalities': ['text', if (vision) 'image'],
    'effort': {
      'supported_levels': efforts
          .where((level) => level != ThinkingEffort.off)
          .map((level) => level.name)
          .toList(),
    },
  };
}

// ClassroomSettings is one consistent snapshot of the local request choices.
class ClassroomSettings {
  // ClassroomSettings groups the selected model with its options and cache.
  const ClassroomSettings({
    required this.model,
    required this.effort,
    this.catalog = const [],
    this.bargeIn = false,
  });

  static const defaultModel = 'deepseek-flash'; // Model used before any choice.
  static const defaults = ClassroomSettings(
    model: defaultModel,
    effort: ThinkingEffort.off,
  );

  static const _modelKey = 'whale_model'; // Selected model identifier.
  static const _effortKey = 'whale_effort'; // Selected thinking level name.
  static const _catalogKey = 'whale_models'; // Cached model list as JSON.
  static const _bargeInKey = 'whale_barge_in'; // Speech interruption switch.

  final String model; // Identifier sent with each DeepSeek request.
  final ThinkingEffort effort; // Thinking level sent with each request.
  final List<ModelInfo> catalog; // Model list last fetched for the saved key.
  final bool bargeIn; // Whether the child may talk over the teacher.

  // info returns the cached description of the selected model, or null when
  // the list has never been fetched or no longer contains that model.
  ModelInfo? get info {
    for (final entry in catalog) {
      if (entry.id == model) return entry;
    }
    return null;
  }

  // vision reports whether the selected model accepts images. An unknown
  // model is assumed to, and a rejected image falls back to text.
  bool get vision => info?.vision ?? true;

  // efforts lists the thinking levels the selected model accepts.
  List<ThinkingEffort> get efforts => info?.efforts ?? ThinkingEffort.values;

  // copyWith returns a snapshot with the given fields replaced.
  ClassroomSettings copyWith({
    String? model,
    ThinkingEffort? effort,
    List<ModelInfo>? catalog,
    bool? bargeIn,
  }) => ClassroomSettings(
    model: model ?? this.model,
    effort: effort ?? this.effort,
    catalog: catalog ?? this.catalog,
    bargeIn: bargeIn ?? this.bargeIn,
  );

  // load reads the stored choices. A model that no longer offers the stored
  // thinking level falls back to off, so a provider change cannot leave an
  // unusable level selected.
  static Future<ClassroomSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final catalog = <ModelInfo>[];
    final stored = prefs.getString(_catalogKey);
    if (stored != null) {
      try {
        final decoded = jsonDecode(stored);
        if (decoded is List) {
          for (final row in decoded.whereType<Map>()) {
            catalog.add(ModelInfo.fromJson(Map<String, Object?>.from(row)));
          }
        }
      } on FormatException {
        // A damaged cache only costs one more model-list request.
      }
    }
    final model = prefs.getString(_modelKey) ?? defaultModel;
    final effort = ThinkingEffort.fromName(prefs.getString(_effortKey));
    final settings = ClassroomSettings(
      model: model,
      effort: effort,
      catalog: catalog,
      bargeIn: prefs.getBool(_bargeInKey) ?? false,
    );
    return settings.efforts.contains(effort)
        ? settings
        : settings.copyWith(effort: ThinkingEffort.off);
  }

  // save writes every choice so the next request and the next launch agree.
  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_modelKey, model);
    await prefs.setString(_effortKey, effort.name);
    await prefs.setString(
      _catalogKey,
      jsonEncode(catalog.map((entry) => entry.toJson()).toList()),
    );
    await prefs.setBool(_bargeInKey, bargeIn);
  }
}
