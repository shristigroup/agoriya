import 'assistant_models.dart';
import 'assistant_texts.dart';

/// What the model is given: the actions it may call, and the system prompt
/// (the base rules plus each resource's explanation).
class BuiltAssistant {
  final List<AssistantAction> actions;
  final String systemPrompt;
  const BuiltAssistant(this.actions, this.systemPrompt);
}

/// Joins the resources in code with the texts from Firestore. A resource with
/// no explanation, or an action with no description, is not offered to the
/// model, so adding code without its text is safe. Tools are named
/// `resource_action`, for example shift_create.
BuiltAssistant buildAssistant(List<ResourceDef> resources, AssistantTexts texts) {
  final actions = <AssistantAction>[];
  final blocks = <String>[];
  for (final r in resources) {
    final rt = texts.resources[r.name];
    if (rt == null) continue;
    var offered = 0;
    for (final a in r.actions) {
      final at = rt.actions[a.name];
      if (at == null) continue;
      actions.add(AssistantAction(
        name: '${r.name}_${a.name}',
        description: at.description,
        params: {
          for (final e in a.params.entries)
            e.key: ParamSpec(e.value.type,
                description: at.params[e.key] ?? '', required: e.value.required),
        },
        run: a.run,
      ));
      offered++;
    }
    if (offered > 0) blocks.add('## ${r.name}\n${rt.explanation}');
  }
  return BuiltAssistant(actions, '${texts.systemPrompt}\n\n${blocks.join('\n\n')}');
}
