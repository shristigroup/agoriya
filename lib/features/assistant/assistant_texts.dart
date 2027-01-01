import 'package:cloud_firestore/cloud_firestore.dart';

/// Everything written for the model: the base rules, the opening message, and
/// each resource's explanation and each action's description. It lives in
/// Firestore (Config/assistant and Config/assistant/resources/{name}), loaded
/// when the assistant opens, and is edited without an app release. The source
/// of truth is the seed_data/ folder next to the resources, pushed by
/// scripts/push_assistant_config.js. Nothing here is built into the app.
class ActionText {
  final String description;
  final Map<String, String> params;
  const ActionText(this.description, this.params);
}

class ResourceText {
  final String explanation;
  final Map<String, ActionText> actions;
  const ResourceText(this.explanation, this.actions);
}

class AssistantTexts {
  final String systemPrompt;
  final String openingMessage;
  final String cannotHelpDescription;
  final String cannotHelpReason;
  final Map<String, ResourceText> resources;

  /// The closing question of the opening message ({next_step}), by who is asking.
  final String nextStepNoShifts;
  final String nextStepHasShifts;
  final String nextStepMember;

  const AssistantTexts({
    required this.systemPrompt,
    required this.openingMessage,
    required this.cannotHelpDescription,
    required this.cannotHelpReason,
    required this.resources,
    this.nextStepNoShifts = '',
    this.nextStepHasShifts = '',
    this.nextStepMember = '',
  });

  /// What the opening message suggests: creating a shift to an owner who has none,
  /// listing them to one who has, and something that only reads to anyone else.
  String nextStep({required bool owner, required bool hasShifts}) =>
      !owner ? nextStepMember : (hasShifts ? nextStepHasShifts : nextStepNoShifts);

  static String? _str(Object? v) {
    final s = v is String ? v.trim() : '';
    return s.isEmpty ? null : s;
  }

  /// Parses the root doc and the per-resource docs. Null if anything the
  /// assistant cannot work without is missing.
  static AssistantTexts? fromMaps(
      Map<String, dynamic>? root, Map<String, Map<String, dynamic>> docs) {
    if (root == null) return null;
    final system = _str(root['systemPrompt']);
    final opening = _str(root['openingMessage']);
    final cannot = root['cannotHelp'];
    final cannotDesc = cannot is Map ? _str(cannot['description']) : null;
    final cannotReason = cannot is Map ? _str(cannot['reason']) : null;
    if (system == null || opening == null || cannotDesc == null || cannotReason == null) {
      return null;
    }
    final resources = <String, ResourceText>{};
    docs.forEach((name, d) {
      final explanation = _str(d['explanation']);
      if (explanation == null) return;
      final actions = <String, ActionText>{};
      final raw = d['actions'];
      if (raw is Map) {
        raw.forEach((k, v) {
          final desc = v is Map ? _str(v['description']) : null;
          if (desc == null) return;
          final params = <String, String>{};
          final pr = v['params'];
          if (pr is Map) pr.forEach((pk, pv) => params['$pk'] = _str(pv) ?? '');
          actions['$k'] = ActionText(desc, params);
        });
      }
      resources[name] = ResourceText(explanation, actions);
    });
    final next = root['nextStep'];
    String step(String key) => (next is Map ? _str(next[key]) : null) ?? '';
    return AssistantTexts(
      nextStepNoShifts: step('noShifts'),
      nextStepHasShifts: step('hasShifts'),
      nextStepMember: step('member'),
      systemPrompt: system,
      openingMessage: opening,
      cannotHelpDescription: cannotDesc,
      cannotHelpReason: cannotReason,
      resources: resources,
    );
  }

  /// Reads the texts from Firestore; null if they cannot be loaded.
  static Future<AssistantTexts?> load([FirebaseFirestore? db]) async {
    try {
      final fs = db ?? FirebaseFirestore.instance;
      final root = await fs.collection('Config').doc('assistant').get();
      final res = await fs.collection('Config').doc('assistant').collection('resources').get();
      return fromMaps(root.data(), {for (final d in res.docs) d.id: d.data()});
    } catch (_) {
      return null;
    }
  }
}
