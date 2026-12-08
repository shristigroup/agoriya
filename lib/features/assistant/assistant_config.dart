import 'package:cloud_firestore/cloud_firestore.dart';

/// Settings for the assistant, from the Firestore doc Config/assistant so they
/// can change without an app release. Every field has a built-in default, so a
/// missing or broken doc still gives a working assistant.
class AssistantConfig {
  static const String defaultModel = 'gemini-3.5-flash-lite';

  final bool enabled;
  final int dailyCredits;
  final int maxCallsPerPrompt;
  final int callTimeoutSeconds;
  final int promptTimeoutSeconds;
  final String model;

  /// The Gemini API key, kept in Config/assistant (see llm_client.dart). Without
  /// it the assistant is unavailable.
  final String? apiKey;

  /// Per-action kill switches: {shift_create: {enabled: false}}. The words
  /// describing each action are in the resource docs, not here.
  final Map<String, dynamic> actions;

  const AssistantConfig({
    this.enabled = true,
    this.dailyCredits = 100,
    this.maxCallsPerPrompt = 6,
    this.callTimeoutSeconds = 20,
    this.promptTimeoutSeconds = 45,
    this.model = defaultModel,
    this.apiKey,
    this.actions = const {},
  });

  factory AssistantConfig.fromMap(Map<String, dynamic>? m) {
    if (m == null) return const AssistantConfig();
    int intOr(String k, int d, {int min = 1}) {
      final v = (m[k] as num?)?.toInt();
      return (v == null || v < min) ? d : v;
    }

    return AssistantConfig(
      enabled: m['enabled'] as bool? ?? true,
      maxCallsPerPrompt: intOr('maxCallsPerPrompt', 6),
      callTimeoutSeconds: intOr('callTimeoutSeconds', 20),
      promptTimeoutSeconds: intOr('promptTimeoutSeconds', 45),
      model: (m['model'] as String?)?.trim().isNotEmpty == true
          ? (m['model'] as String).trim()
          : defaultModel,
      apiKey: (m['apiKey'] as String?)?.trim().isNotEmpty == true ? (m['apiKey'] as String).trim() : null,
      actions: m['actions'] is Map ? Map<String, dynamic>.from(m['actions']) : const {},
    );
  }

  /// 10 a day for each person below them (direct and indirect), from 10 to 100.
  /// firestore.rules only enforces the 100.
  static int creditsFor(int reports) => (10 * reports).clamp(10, 100);

  AssistantConfig withDailyCredits(int credits) => AssistantConfig(
        enabled: enabled,
        dailyCredits: credits,
        maxCallsPerPrompt: maxCallsPerPrompt,
        callTimeoutSeconds: callTimeoutSeconds,
        promptTimeoutSeconds: promptTimeoutSeconds,
        model: model,
        apiKey: apiKey,
        actions: actions,
      );

  bool actionEnabled(String name) {
    final a = actions[name];
    return !(a is Map && a['enabled'] == false);
  }

  /// Reads Config/assistant; any failure gives the defaults.
  static Future<AssistantConfig> load([FirebaseFirestore? db]) async {
    try {
      final doc = await (db ?? FirebaseFirestore.instance)
          .collection('Config')
          .doc('assistant')
          .get();
      return AssistantConfig.fromMap(doc.data());
    } catch (_) {
      return const AssistantConfig();
    }
  }
}
