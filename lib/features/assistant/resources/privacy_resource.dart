import '../assistant_models.dart';
import '../assistant_store.dart';

/// The privacy resource: what is saved of the user's chats with the assistant.
/// The user can read and change their own setting here. Text for the model:
/// seed_data/privacy.json.
ResourceDef privacyResource(
  AssistantStore store, {
  required ChatStorage Function() current,
  required void Function(ChatStorage) onChanged,
}) {
  return ResourceDef('privacy', [
    AssistantAction(
      name: 'get_chat_storage',
      run: (_) async => ActionOutcome.data({'chatStorage': current().name}),
    ),
    AssistantAction(
      name: 'set_chat_storage',
      params: const {'level': ParamSpec(ParamType.string)},
      run: (a) async {
        final wanted = ChatStorage.values.where((e) => e.name == a['level']).firstOrNull;
        if (wanted == null) {
          return const ActionOutcome.error('level must be verbose, error or none.');
        }
        if (wanted == current()) {
          return ActionOutcome.data({'note': 'Chat storage is already ${wanted.name}.'});
        }
        return ActionOutcome.proposal(Proposal(
          title: 'Change chat storage to ${wanted.name}',
          lines: [
            switch (wanted) {
              ChatStorage.verbose =>
                'Your messages, my replies and what I looked up will be saved so problems can be looked into.',
              ChatStorage.error => 'Only requests that failed or that I could not handle will be saved.',
              ChatStorage.none => 'Nothing from your chats will be saved.',
            },
            'Chats already saved are not deleted by this change.',
          ],
          apply: () async {
            await store.writeChatStorage(wanted);
            onChanged(wanted);
            return 'Chat storage is now ${wanted.name}.';
          },
        ));
      },
    ),
  ]);
}
