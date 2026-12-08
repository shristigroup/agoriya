import '../assistant_data.dart';
import '../assistant_models.dart';

/// The attendance resource: today's status and a member's history. Text for the
/// model: seed_data/attendance.json.
ResourceDef attendanceResource(AssistantData data) {
  return ResourceDef('attendance', [
    AssistantAction(
      name: 'today',
      run: (_) async => ActionOutcome.data({'team': await data.teamToday()}),
    ),
    AssistantAction(
      name: 'history',
      params: const {
        'memberId': ParamSpec(ParamType.string),
        'month': ParamSpec(ParamType.string, required: false),
      },
      run: (a) async {
        final month = (a['month'] ?? '').toString();
        final key = RegExp(r'^\d{4}-\d{2}$').hasMatch(month) ? month : null;
        final id = (a['memberId'] ?? '').toString();
        if ((await data.members()).every((m) => m.id != id)) {
          return const ActionOutcome.error('Unknown member id. Use member_list.');
        }
        try {
          final days = await data.memberHistory(
              id, key ?? DateTime.now().toIso8601String().substring(0, 7));
          return ActionOutcome.data({'days': days, 'count': days.length});
        } catch (_) {
          return const ActionOutcome.error(
              "I can't see that person's history. They may not report to you.");
        }
      },
    ),
  ]);
}
