import 'package:latlong2/latlong.dart';
import '../../../data/models/shift_model.dart';
import '../assistant_data.dart';
import '../assistant_models.dart';
import '../place_search.dart';

/// "09:30", "9:30", "9" -> minutes after midnight; null if not a time.
int? parseHhmm(String? s) {
  if (s == null) return null;
  final m = RegExp(r'^\s*(\d{1,2})(?::(\d{2}))?\s*$').firstMatch(s);
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final min = int.tryParse(m.group(2) ?? '0') ?? 0;
  if (h > 23 || min > 59) return null;
  return h * 60 + min;
}

/// The shift resource. Reads return data; writes return a proposal that runs
/// only when the owner taps Confirm. Places come only from find_place or the
/// owner's own pin (referred to by id), so the model cannot invent coordinates. The words that describe
/// all this to the model are in seed_data/shift.json.
ResourceDef shiftResource(AssistantData data,
    {required String ownerTimezone,
    Future<LatLng?> Function()? pickOnMap,
    bool canEdit = true}) {
  final places = <String, PlaceResult>{};
  var placeCounter = 0;

  Map<String, String> nameOf(List<OrgMember> members) =>
      {for (final m in members) m.id: m.name};

  /// Validates ids against the org's members. Returns (ids, error).
  Future<(List<String>, String?)> checkMembers(Object? raw) async {
    final ids = [for (final v in (raw as List? ?? const [])) v.toString()];
    final names = nameOf(await data.members());
    final unknown = ids.where((i) => !names.containsKey(i)).toList();
    if (unknown.isNotEmpty) {
      return (const <String>[], 'Unknown member id(s): ${unknown.join(', ')}. Use member_list.');
    }
    return (ids.toSet().toList(), null);
  }

  /// An IANA zone name such as Asia/Kolkata. Only the shape is checked here; the
  /// server falls back to India time for a name it does not know.
  bool validTimezone(String z) =>
      z == 'UTC' ||
      RegExp(r'^[A-Za-z]+(?:[_\-][A-Za-z]+)*(?:/[A-Za-z0-9_+\-]+)+$').hasMatch(z);

  ShiftLocation? place(String? id) {
    final p = id == null ? null : places[id];
    return p == null
        ? null
        : ShiftLocation(lat: p.lat, lng: p.lng, name: p.name, address: p.address);
  }

  /// The checks create and edit share: the first problem with the arguments, or null.
  String? checkArgs(Map<String, dynamic> a) {
    if (a['start'] != null && parseHhmm(a['start'].toString()) == null ||
        a['end'] != null && parseHhmm(a['end'].toString()) == null) {
      return 'start and end must be HH:MM in 24-hour form.';
    }
    if (a['inPlaceId'] != null && place(a['inPlaceId'].toString()) == null ||
        a['outPlaceId'] != null && place(a['outPlaceId'].toString()) == null) {
      return 'Unknown placeId. Call shift_find_place first.';
    }
    final radius = (a['radiusM'] as num?)?.toInt();
    if (radius != null && (radius < 20 || radius > 5000)) {
      return 'radiusM must be between 20 and 5000.';
    }
    for (final key in const ['graceMinutes', 'remindAfterMinutes']) {
      final v = (a[key] as num?)?.toInt();
      if (v != null && (v < 0 || v > 120)) return '$key must be between 0 and 120.';
    }
    final zone = a['timezone']?.toString().trim() ?? '';
    if (zone.isNotEmpty && !validTimezone(zone)) {
      return 'timezone must be an IANA name such as Asia/Kolkata or Asia/Dubai.';
    }
    if ((a['excludeDays']?.toString().trim().length ?? 0) > 200) {
      return 'excludeDays is too long: keep it under 200 characters.';
    }
    return null;
  }

  String coords(ShiftLocation l) => '${l.lat.toStringAsFixed(6)}, ${l.lng.toStringAsFixed(6)}';

  String placeLine(ShiftLocation? l) => l == null
      ? 'none'
      : '${l.name}${l.address != null ? ' (${l.address})' : ''}\n${coords(l)}';

  /// Google Maps buttons for the places a card is about.
  Map<String, String> mapLinks(ShiftLocation? inPlace, ShiftLocation? outPlace) => {
        for (final (words, l) in [
          ('Open in Google Maps', inPlace),
          ('Open punch-out place in Google Maps', outPlace),
        ])
          if (l != null) words: 'https://www.google.com/maps/search/?api=1&query=${l.lat},${l.lng}',
      };

  String timingLine(ShiftModel s) => 'Reminder ${s.remindAfterMinutes} min after start and end; '
      'late or early beyond ${s.graceMinutes} min';

  Map<String, dynamic> shiftJson(ShiftModel s, Map<String, String> names) => {
        'id': s.id,
        'name': s.name,
        'timezone': s.timezone,
        if (s.hasTimes) 'time': s.timeLabel,
        if (s.inLocation != null) 'punchInPlace': s.inLocation!.name,
        'punchOutPlace': s.outLocation?.name ?? (s.inLocation != null ? 'same as punch-in' : null),
        'radiusM': s.radiusM,
        if (s.hasTimes) 'graceMinutes': s.graceMinutes,
        if (s.hasTimes) 'remindAfterMinutes': s.remindAfterMinutes,
        if (s.excludeDays != null) 'excludeDays': s.excludeDays,
        'peopleCount': s.userIds.length,
        'people': [for (final u in s.userIds.take(40)) names[u] ?? u],
      };

  String? timeProblem(ShiftModel s) {
    if (s.startMinute != null &&
        s.endMinute != null &&
        s.endMinute! <= s.startMinute! &&
        !s.endNextDay) {
      return 'The end time is not after the start time. If the shift ends the next '
          'day, set endsNextDay to true.';
    }
    return null;
  }

  const str = ParamSpec(ParamType.string, required: false);

  final actions = [
    AssistantAction(
      name: 'list',
      run: (_) async {
        final names = nameOf(await data.members());
        final shifts = await data.shifts();
        return ActionOutcome.data(
            {'count': shifts.length, 'shifts': [for (final s in shifts) shiftJson(s, names)]});
      },
    ),
    AssistantAction(
      name: 'show_place',
      params: const {'shiftId': ParamSpec(ParamType.string)},
      run: (a) async {
        final shift = (await data.shifts()).where((s) => s.id == a['shiftId']).firstOrNull;
        if (shift == null) return const ActionOutcome.error('No such shift. Use shift_list.');
        if (shift.inLocation == null) return const ActionOutcome.error('That shift has no place.');
        // The coordinates are only on the card; the model is not given them.
        return ActionOutcome.proposal(Proposal(
          title: 'Where "${shift.name}" is',
          lines: [
            'Punch-in place: ${placeLine(shift.inLocation)}',
            if (shift.outLocation != null) 'Punch-out place: ${placeLine(shift.outLocation)}',
          ],
          links: mapLinks(shift.inLocation, shift.outLocation),
        ));
      },
    ),
    AssistantAction(
      name: 'pick_on_map',
      params: const {'name': ParamSpec(ParamType.string)},
      run: (a) async {
        final name = (a['name'] ?? '').toString().trim();
        if (name.isEmpty) return const ActionOutcome.error('name is required');
        return ActionOutcome.proposal(Proposal(
          title: 'Mark "$name" on the map',
          lines: const [],
          confirmLabel: 'Pick location on map',
          resume: true,
          apply: () async {
            final point = await pickOnMap?.call();
            if (point == null) return null;
            // The coordinates stay here; the model only gets the id.
            final id = 'p${++placeCounter}';
            places[id] = PlaceResult(
                name: name, address: 'pinned on the map', lat: point.latitude, lng: point.longitude);
            return 'Location marked (placeId $id).';
          },
        ));
      },
    ),
    AssistantAction(
      name: 'find_place',
      params: const {'query': ParamSpec(ParamType.string)},
      run: (a) async {
        final q = (a['query'] ?? '').toString().trim();
        if (q.isEmpty) return const ActionOutcome.error('query is required');
        final found = await data.searchPlaces(q);
        if (found.isEmpty) {
          return const ActionOutcome.data({
            'candidates': [],
            'note': 'No match. Call shift_pick_on_map so the owner can mark it.'
          });
        }
        return ActionOutcome.data({
          'candidates': [
            for (final p in found)
              () {
                final id = 'p${++placeCounter}';
                places[id] = p;
                return {'placeId': id, 'name': p.name, 'address': p.address};
              }()
          ],
        });
      },
    ),
    AssistantAction(
      name: 'create',
      params: const {
        'name': ParamSpec(ParamType.string),
        'timezone': str,
        'start': str,
        'end': str,
        'endsNextDay': ParamSpec(ParamType.boolean, required: false),
        'inPlaceId': str,
        'outPlaceId': str,
        'radiusM': ParamSpec(ParamType.integer, required: false),
        'graceMinutes': ParamSpec(ParamType.integer, required: false),
        'remindAfterMinutes': ParamSpec(ParamType.integer, required: false),
        'excludeDays': str,
        'memberIds': ParamSpec(ParamType.stringList, required: false),
      },
      run: (a) async {
        final name = (a['name'] ?? '').toString().trim();
        if (name.isEmpty) return const ActionOutcome.error('name is required');
        final existing = await data.shifts();
        if (existing.any((s) => s.name.toLowerCase() == name.toLowerCase())) {
          return ActionOutcome.error('A shift called "$name" already exists. '
              'Use shift_edit, or ask for a different name.');
        }
        final bad = checkArgs(a);
        if (bad != null) return ActionOutcome.error(bad);
        final start = parseHhmm(a['start']?.toString());
        final end = parseHhmm(a['end']?.toString());
        final inLoc = place(a['inPlaceId']?.toString());
        final outLoc = place(a['outPlaceId']?.toString());
        final radius = (a['radiusM'] as num?)?.toInt() ?? ShiftModel.defaultRadiusM;
        final zone = (a['timezone'] ?? '').toString().trim().isEmpty
            ? ownerTimezone
            : a['timezone'].toString().trim();
        final (ids, err) = await checkMembers(a['memberIds']);
        if (err != null) return ActionOutcome.error(err);

        final shift = ShiftModel(
          id: '',
          name: name,
          timezone: zone,
          startMinute: start,
          endMinute: end,
          endNextDay: a['endsNextDay'] == true,
          inLocation: inLoc,
          outLocation: outLoc,
          radiusM: radius,
          graceMinutes: (a['graceMinutes'] as num?)?.toInt() ?? ShiftModel.defaultGraceMinutes,
          remindAfterMinutes:
              (a['remindAfterMinutes'] as num?)?.toInt() ?? ShiftModel.defaultRemindAfterMinutes,
          excludeDays: (a['excludeDays']?.toString().trim().isEmpty ?? true) ? null : a['excludeDays'].toString().trim(),
        );
        final problem = timeProblem(shift);
        if (problem != null) return ActionOutcome.error(problem);
        if (!shift.hasTimes && inLoc == null) {
          return const ActionOutcome.error(
              'A shift needs times, a place, or both. Ask the owner which.');
        }

        final members = nameOf(await data.members());
        final moves = <String>[];
        for (final s in existing) {
          for (final u in ids.where(s.userIds.contains)) {
            moves.add('${members[u]} (from ${s.name})');
          }
        }
        return ActionOutcome.proposal(Proposal(
          title: 'Create shift "$name"',
          links: mapLinks(inLoc, outLoc),
          lines: [
            if (shift.hasTimes) 'Time: ${shift.timeLabel}' else 'No times, so no reminders',
            if (shift.hasTimes)
              'Timezone: $zone${zone == ownerTimezone ? " (your phone's timezone)" : ''}',
            if (shift.hasTimes) timingLine(shift),
            if (shift.excludeDays != null) 'Not on: ${shift.excludeDays}',
            'Punch-in place: ${placeLine(inLoc)}',
            if (inLoc != null)
              'Punch-out place: ${outLoc == null ? 'same place' : placeLine(outLoc)}',
            if (inLoc != null) 'Counts as there within $radius m',
            'People: ${ids.isEmpty ? 'none yet' : ids.map((i) => members[i]).join(', ')}',
            if (moves.isNotEmpty) 'Moves from another shift: ${moves.join(', ')}',
          ],
          apply: () async {
            final id = await data.saveShift(shift);
            if (ids.isNotEmpty) await data.assignUsers(id, ids);
            return ids.isEmpty
                ? 'Created "$name". Would you like me to add people to it?'
                : 'Created "$name" with ${ids.length} people.';
          },
        ));
      },
    ),
    AssistantAction(
      name: 'edit',
      params: const {
        'shiftId': ParamSpec(ParamType.string),
        'name': str,
        'timezone': str,
        'start': str,
        'end': str,
        'endsNextDay': ParamSpec(ParamType.boolean, required: false),
        'clearTimes': ParamSpec(ParamType.boolean, required: false),
        'inPlaceId': str,
        'outPlaceId': str,
        'sameOutPlace': ParamSpec(ParamType.boolean, required: false),
        'radiusM': ParamSpec(ParamType.integer, required: false),
        'graceMinutes': ParamSpec(ParamType.integer, required: false),
        'remindAfterMinutes': ParamSpec(ParamType.integer, required: false),
        'excludeDays': str,
        'clearExcludeDays': ParamSpec(ParamType.boolean, required: false),
      },
      run: (a) async {
        final shifts = await data.shifts();
        final current = shifts.where((s) => s.id == a['shiftId']).firstOrNull;
        if (current == null) {
          return const ActionOutcome.error('No such shift. Use shift_list.');
        }
        final bad = checkArgs(a);
        if (bad != null) return ActionOutcome.error(bad);
        final start = a['start'] == null ? null : parseHhmm(a['start'].toString());
        final end = a['end'] == null ? null : parseHhmm(a['end'].toString());
        final inLoc = place(a['inPlaceId']?.toString());
        final outLoc = place(a['outPlaceId']?.toString());
        final radius = (a['radiusM'] as num?)?.toInt();
        final newName = a['name']?.toString().trim();
        if (newName != null &&
            newName.isNotEmpty &&
            shifts.any((s) => s.id != current.id && s.name.toLowerCase() == newName.toLowerCase())) {
          return ActionOutcome.error('A shift called "$newName" already exists.');
        }
        final newZone = a['timezone']?.toString().trim();
        final updated = current.copyWith(
          timezone: (newZone == null || newZone.isEmpty) ? null : newZone,
          name: (newName == null || newName.isEmpty) ? null : newName,
          startMinute: start,
          endMinute: end,
          endNextDay: a['endsNextDay'] as bool?,
          inLocation: inLoc,
          outLocation: outLoc,
          radiusM: radius,
          graceMinutes: (a['graceMinutes'] as num?)?.toInt(),
          remindAfterMinutes: (a['remindAfterMinutes'] as num?)?.toInt(),
          excludeDays: (a['excludeDays']?.toString().trim().isEmpty ?? true) ? null : a['excludeDays'].toString().trim(),
          clearExcludeDays: a['clearExcludeDays'] == true,
          clearTimes: a['clearTimes'] == true,
          clearOutLocation: a['sameOutPlace'] == true,
        );
        final problem = timeProblem(updated);
        if (problem != null) return ActionOutcome.error(problem);
        return ActionOutcome.proposal(Proposal(
          title: 'Update shift "${current.name}"',
          links: mapLinks(inLoc, outLoc),
          lines: [
            if (updated.name != current.name) 'Name: ${current.name} → ${updated.name}',
            if (updated.timezone != current.timezone)
              'Timezone: ${current.timezone} → ${updated.timezone}',
            if (updated.timeLabel != current.timeLabel)
              'Time: ${current.timeLabel.isEmpty ? 'none' : current.timeLabel} → '
                  '${updated.timeLabel.isEmpty ? 'none' : updated.timeLabel}',
            if (inLoc != null)
              'Punch-in place: ${placeLine(updated.inLocation)}',
            if (outLoc != null || (current.outLocation != null && updated.outLocation == null))
              'Punch-out place: ${updated.outLocation == null ? 'same as punch-in' : placeLine(updated.outLocation)}',
            if (updated.radiusM != current.radiusM) 'Radius: ${updated.radiusM} m',
            if (updated.excludeDays != current.excludeDays)
              'Not on: ${updated.excludeDays ?? 'no excluded days'}',
            if (updated.graceMinutes != current.graceMinutes ||
                updated.remindAfterMinutes != current.remindAfterMinutes)
              timingLine(updated),
            '${current.userIds.length} people stay on the shift',
          ],
          apply: () async {
            await data.saveShift(updated);
            return 'Updated "${updated.name}".';
          },
        ));
      },
    ),
    AssistantAction(
      name: 'retry_reminders',
      params: const {'shiftId': ParamSpec(ParamType.string)},
      run: (a) async {
        final s = (await data.shifts()).where((x) => x.id == a['shiftId']).firstOrNull;
        if (s == null) return const ActionOutcome.error('No such shift. Use shift_list.');
        if (!s.hasTimes) {
          return ActionOutcome.data({'note': '"${s.name}" has no times, so it has no reminders.'});
        }
        return ActionOutcome.proposal(Proposal(
          title: 'Schedule reminders again for "${s.name}"',
          lines: ['Nothing about the shift changes'],
          apply: () async {
            await data.retryReminders(s.id);
            return 'Asked the server to schedule reminders for "${s.name}" again.';
          },
        ));
      },
    ),
    AssistantAction(
      name: 'delete',
      params: const {'shiftId': ParamSpec(ParamType.string)},
      run: (a) async {
        final s = (await data.shifts()).where((x) => x.id == a['shiftId']).firstOrNull;
        if (s == null) return const ActionOutcome.error('No such shift. Use shift_list.');
        return ActionOutcome.proposal(Proposal(
          title: 'Delete shift "${s.name}"',
          lines: ['${s.userIds.length} people will no longer be on a shift'],
          apply: () async {
            await data.deleteShift(s.id);
            return 'Deleted "${s.name}".';
          },
        ));
      },
    ),
    AssistantAction(
      name: 'add_members',
      params: const {
        'shiftId': ParamSpec(ParamType.string),
        'memberIds': ParamSpec(ParamType.stringList),
      },
      run: (a) async {
        final shifts = await data.shifts();
        final target = shifts.where((x) => x.id == a['shiftId']).firstOrNull;
        if (target == null) return const ActionOutcome.error('No such shift. Use shift_list.');
        final (ids, err) = await checkMembers(a['memberIds']);
        if (err != null) return ActionOutcome.error(err);
        if (ids.isEmpty) return const ActionOutcome.error('memberIds is empty.');
        final names = nameOf(await data.members());
        final already = ids.where(target.userIds.contains).toList();
        final toAdd = ids.where((i) => !target.userIds.contains(i)).toList();
        if (toAdd.isEmpty) {
          return ActionOutcome.data({'note': 'They are all on "${target.name}" already.'});
        }
        final moves = <String>[];
        for (final s in shifts.where((x) => x.id != target.id)) {
          for (final u in toAdd.where(s.userIds.contains)) {
            moves.add('${names[u]} (from ${s.name})');
          }
        }
        return ActionOutcome.proposal(Proposal(
          title: 'Put ${toAdd.length} ${toAdd.length == 1 ? 'person' : 'people'} on "${target.name}"',
          lines: [
            toAdd.map((i) => names[i]).join(', '),
            if (moves.isNotEmpty) 'Moves from another shift: ${moves.join(', ')}',
            if (already.isNotEmpty) 'Already on it: ${already.map((i) => names[i]).join(', ')}',
          ],
          apply: () async {
            await data.assignUsers(target.id, toAdd);
            return 'Added ${toAdd.length} to "${target.name}".';
          },
        ));
      },
    ),
    AssistantAction(
      name: 'remove_members',
      params: const {
        'shiftId': ParamSpec(ParamType.string),
        'memberIds': ParamSpec(ParamType.stringList),
      },
      run: (a) async {
        final target = (await data.shifts()).where((x) => x.id == a['shiftId']).firstOrNull;
        if (target == null) return const ActionOutcome.error('No such shift. Use shift_list.');
        final (ids, err) = await checkMembers(a['memberIds']);
        if (err != null) return ActionOutcome.error(err);
        final names = nameOf(await data.members());
        final on = ids.where(target.userIds.contains).toList();
        if (on.isEmpty) {
          return ActionOutcome.data({'note': 'None of them are on "${target.name}".'});
        }
        return ActionOutcome.proposal(Proposal(
          title: 'Take ${on.length} off "${target.name}"',
          lines: [on.map((i) => names[i]).join(', ')],
          apply: () async {
            await data.removeUsers(target.id, on);
            return 'Removed ${on.length} from "${target.name}".';
          },
        ));
      },
    ),
  ];
  if (canEdit) return ResourceDef('shift', actions);
  const anyone = {'list', 'find_place', 'show_place'};
  return ResourceDef('shift', [
    for (final a in actions)
      anyone.contains(a.name)
          ? a
          : AssistantAction(
              name: a.name,
              params: a.params,
              run: (_) async => const ActionOutcome.error(
                  "Not allowed: only the organisation's owner can create, change or delete "
                  'shifts and choose who is on them.'),
            ),
  ]);
}
