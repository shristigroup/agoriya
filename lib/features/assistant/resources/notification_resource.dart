import '../assistant_models.dart';

/// Which notifications about their team a person gets. The server reads
/// Users/{id}.teamNotifications (teamBody in functions/index.js). Text for the
/// model: seed_data/notification.json.
ResourceDef notificationResource({
  required Future<String> Function() read,
  required Future<void> Function(String level) write,
}) {
  const levels = {
    'all': 'You will be told about every punch in and out and visit of the people who report to you.',
    'anomaly': 'You will only be told about the unusual: late, early, far from the place, '
        'and automatic punch out and resume.',
    'none': 'You will not be told about your team\'s activity.',
  };
  return ResourceDef('notification', [
    AssistantAction(
      name: 'get_team_level',
      run: (_) async => ActionOutcome.data({'level': await read()}),
    ),
    AssistantAction(
      name: 'set_team_level',
      params: const {'level': ParamSpec(ParamType.string)},
      run: (a) async {
        final wanted = a['level']?.toString() ?? '';
        if (!levels.containsKey(wanted)) {
          return const ActionOutcome.error('level must be all, anomaly or none.');
        }
        if (wanted == await read()) {
          return ActionOutcome.data({'note': 'Team notifications are already $wanted.'});
        }
        return ActionOutcome.proposal(Proposal(
          title: 'Change team notifications to $wanted',
          lines: [levels[wanted]!, 'Shift summaries still arrive.'],
          apply: () async {
            await write(wanted);
            return 'Team notifications are now $wanted.';
          },
        ));
      },
    ),
  ]);
}
