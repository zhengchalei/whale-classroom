import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:whale_classroom/classroom_settings.dart';

// classroom_settings_test.dart checks the local choices that shape provider
// requests: the thinking levels sent on the wire, the capabilities kept for a
// model, and the stored snapshot the classroom reloads.

// main verifies request fields, model metadata and preference storage.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Each level maps to the fields DeepSeek documents for thinking mode.
  test('thinking levels map to the provider request fields', () {
    expect(ThinkingEffort.off.requestFields, {
      'thinking': {'type': 'disabled'},
    });
    expect(ThinkingEffort.low.requestFields, {
      'thinking': {'type': 'enabled'},
      'reasoning_effort': 'low',
    });
    expect(ThinkingEffort.max.requestFields, {
      'thinking': {'type': 'enabled'},
      'reasoning_effort': 'max',
    });
    expect(ThinkingEffort.fromName('high'), ThinkingEffort.high);
    expect(ThinkingEffort.fromName('ultra'), ThinkingEffort.off);
    expect(ThinkingEffort.fromName(null), ThinkingEffort.off);
  });

  // A model entry keeps its image support and thinking levels through storage,
  // and a missing capability leaves the conservative value.
  test('a model entry keeps its capabilities through storage', () {
    final model = ModelInfo.fromJson({
      'id': 'deepseek-flash',
      'name': 'DeepSeek-V4.1-Flash',
      'input_modalities': ['text', 'image'],
      'effort': {
        'supported_levels': ['low', 'high', 'max'],
      },
    });
    expect(model.vision, isTrue);
    expect(model.label, 'DeepSeek-V4.1-Flash（deepseek-flash）');
    expect(model.efforts, [
      ThinkingEffort.off,
      ThinkingEffort.low,
      ThinkingEffort.high,
      ThinkingEffort.max,
    ]);
    final restored = ModelInfo.fromJson(model.toJson());
    expect(restored.efforts, model.efforts);
    expect(restored.vision, isTrue);
    final bare = ModelInfo.fromJson({'id': 'x'});
    expect(bare.vision, isFalse);
    expect(bare.efforts, ThinkingEffort.values);
    expect(bare.label, 'x');
  });

  // Stored choices survive a reload, and a level the model no longer offers
  // falls back to no thinking instead of failing every request.
  test(
    'choices survive a reload and an unsupported level falls back',
    () async {
      SharedPreferences.setMockInitialValues({});
      final defaults = await ClassroomSettings.load();
      expect(defaults.model, 'deepseek-flash');
      expect(defaults.effort, ThinkingEffort.off);
      expect(defaults.bargeIn, isFalse);
      expect(defaults.vision, isTrue);

      const flash = ModelInfo(id: 'deepseek-flash', vision: true);
      const pro = ModelInfo(id: 'deepseek-v4-pro');
      await const ClassroomSettings(
        model: 'deepseek-v4-pro',
        effort: ThinkingEffort.high,
        catalog: [flash, pro],
        bargeIn: true,
      ).save();
      final loaded = await ClassroomSettings.load();
      expect(loaded.model, 'deepseek-v4-pro');
      expect(loaded.effort, ThinkingEffort.high);
      expect(loaded.bargeIn, isTrue);
      expect(loaded.vision, isFalse);
      expect(loaded.efforts, ThinkingEffort.values);

      SharedPreferences.setMockInitialValues({
        'whale_model': 'deepseek-flash',
        'whale_effort': 'max',
        'whale_models': jsonEncode([
          {
            'id': 'deepseek-flash',
            'effort': {
              'supported_levels': ['low'],
            },
          },
        ]),
      });
      final limited = await ClassroomSettings.load();
      expect(limited.effort, ThinkingEffort.off);
      expect(limited.efforts, [ThinkingEffort.off, ThinkingEffort.low]);
    },
  );
}
