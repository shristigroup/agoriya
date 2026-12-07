import '../../../data/repositories/firestore_repository.dart'
    show AccountHasReportsException;
import '../assistant_data.dart';
import '../assistant_models.dart';

/// The member resource: list (with filters) and delete. Owners do not add or
/// edit members here. Text for the model: seed_data/member.json.
ResourceDef memberResource(AssistantData data, {required String ownerId}) {
  return ResourceDef('member', [
    AssistantAction(
      name: 'list',
      params: const {
        'withoutShift': ParamSpec(ParamType.boolean, required: false),
        'shiftId': ParamSpec(ParamType.string, required: false),
        'nameContains': ParamSpec(ParamType.string, required: false),
      },
      run: (a) async {
        final members = await data.members();
        final shifts = await data.shifts();
        final shiftOf = <String, String>{
          for (final s in shifts) for (final u in s.userIds) u: s.name
        };
        var rows = members;
        if (a['withoutShift'] == true) {
          rows = rows.where((m) => !shiftOf.containsKey(m.id)).toList();
        }
        final shiftId = a['shiftId']?.toString();
        if (shiftId != null && shiftId.isNotEmpty) {
          final shift = shifts.where((s) => s.id == shiftId).firstOrNull;
          if (shift == null) return const ActionOutcome.error('No such shift. Use shift_list.');
          rows = rows.where((m) => shift.userIds.contains(m.id)).toList();
        }
        final q = a['nameContains']?.toString().trim().toLowerCase();
        if (q != null && q.isNotEmpty) {
          rows = rows.where((m) => m.name.toLowerCase().contains(q)).toList();
        }
        return ActionOutcome.data({
          'totalMembers': members.length,
          'matching': rows.length,
          'members': [
            for (final m in rows.take(150))
              {'id': m.id, 'name': m.name, if (shiftOf[m.id] != null) 'shift': shiftOf[m.id]}
          ],
        });
      },
    ),
    AssistantAction(
      name: 'delete',
      params: const {'memberId': ParamSpec(ParamType.string)},
      run: (a) async {
        final id = (a['memberId'] ?? '').toString();
        if (id == ownerId) {
          return const ActionOutcome.error(
              "You can't delete your own account here. Use Delete Account in the menu.");
        }
        final member = (await data.members()).where((m) => m.id == id).firstOrNull;
        if (member == null) return const ActionOutcome.error('Unknown member id. Use member_list.');
        return ActionOutcome.proposal(Proposal(
          title: 'Delete ${member.name} permanently',
          destructive: true,
          lines: const [
            'Deletes their account and all their data (attendance, visits, photos).',
            'This cannot be undone.',
            'Refused if people still report to them.',
          ],
          apply: () async {
            try {
              await data.deleteMember(member.id);
            } on AccountHasReportsException {
              throw Exception('${member.name} still has people reporting to them, so they cannot be deleted.');
            } catch (e) {
              if (e.toString().contains('403')) {
                throw Exception('Not allowed: you can only delete people who report to you.');
              }
              rethrow;
            }
            return 'Deleted ${member.name}.';
          },
        ));
      },
    ),
  ]);
}
