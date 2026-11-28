import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:agoriya/data/models/shift_model.dart';
import 'package:agoriya/data/repositories/firestore_repository.dart'
    show AccountHasReportsException;
import 'package:agoriya/features/assistant/assistant_data.dart';
import 'package:agoriya/features/assistant/assistant_models.dart';
import 'package:agoriya/features/assistant/assistant_registry.dart';
import 'package:agoriya/features/assistant/assistant_texts.dart';
import 'package:agoriya/features/assistant/place_search.dart';
import 'package:agoriya/features/assistant/resources/attendance_resource.dart';
import 'package:agoriya/features/assistant/resources/member_resource.dart';
import 'package:agoriya/features/assistant/resources/shift_resource.dart';

class FakeData implements AssistantData {
  final people = const [
    OrgMember('ravi', 'Ravi Kumar'),
    OrgMember('sunita', 'Sunita Rao'),
    OrgMember('amit', 'Amit Shah'),
    OrgMember('owner', 'The Owner'),
  ];
  List<ShiftModel> shiftList = [
    const ShiftModel(id: 's1', name: 'Morning', startMinute: 540, endMinute: 1080, userIds: ['ravi']),
    const ShiftModel(id: 's2', name: 'Evening'),
  ];
  final List<String> calls = [];
  final List<ShiftModel> saved = [];
  bool deleteHasReports = false;

  @override
  Future<List<OrgMember>> members() async => people;
  @override
  Future<List<ShiftModel>> shifts() async => shiftList;
  @override
  Future<String> saveShift(ShiftModel s) async {
    calls.add('save:${s.name}');
    saved.add(s);
    return 'new1';
  }

  @override
  Future<void> deleteShift(String id) async => calls.add('delete-shift:$id');
  @override
  Future<void> assignUsers(String shiftId, List<String> ids) async =>
      calls.add('assign:$shiftId:${ids.join(',')}');
  @override
  Future<void> removeUsers(String shiftId, List<String> ids) async =>
      calls.add('remove:$shiftId:${ids.join(',')}');
  @override
  Future<void> deleteMember(String id) async {
    if (deleteHasReports) throw AccountHasReportsException();
    calls.add('delete-member:$id');
  }

  @override
  Future<List<PlaceResult>> searchPlaces(String q) async => const [
        PlaceResult(name: 'Reliance Mall', address: 'Raipur', lat: 21.25, lng: 81.63)
      ];
  @override
  Future<List<Map<String, dynamic>>> teamToday() async => [];
  @override
  Future<List<Map<String, dynamic>>> memberHistory(String u, String m) async => [];
}

/// The real text files from the repo's assistant/ folder, as pushed to Firestore.
Map<String, dynamic> readJson(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

AssistantTexts repoTexts() {
  final docs = <String, Map<String, dynamic>>{};
  for (final f in Directory('assistant/resources').listSync().whereType<File>()) {
    if (f.path.endsWith('.json')) {
      docs[f.uri.pathSegments.last.replaceAll('.json', '')] = readJson(f.path);
    }
  }
  return AssistantTexts.fromMaps(readJson('assistant/assistant.json'), docs)!;
}

List<ResourceDef> resourcesFor(FakeData d) => [
      shiftResource(d, ownerTimezone: 'Asia/Kolkata'),
      memberResource(d, ownerId: 'owner'),
      attendanceResource(d),
    ];

Future<ActionOutcome> run(List<AssistantAction> a, String name, Map<String, dynamic> args) =>
    a.firstWhere((x) => x.name == name).run(args);

void main() {
  late FakeData data;
  late List<AssistantAction> actions;
  setUp(() {
    data = FakeData();
    actions = buildAssistant(resourcesFor(data), repoTexts()).actions;
  });

  // ── The text and the code stay in step ─────────────────────────────────────

  test('every resource, action and parameter in code has text in assistant/, and the text has nothing extra', () {
    final texts = repoTexts();
    final problems = <String>[];
    for (final r in resourcesFor(data)) {
      final rt = texts.resources[r.name];
      if (rt == null) {
        problems.add('no assistant/resources/${r.name}.json');
        continue;
      }
      for (final a in r.actions) {
        final at = rt.actions[a.name];
        if (at == null) {
          problems.add('${r.name}.${a.name}: no description');
          continue;
        }
        for (final p in a.params.keys) {
          if ((at.params[p] ?? '').isEmpty) problems.add('${r.name}.${a.name}.$p: no text');
        }
        for (final p in at.params.keys) {
          if (!a.params.containsKey(p)) problems.add('${r.name}.${a.name}: text for unknown parameter $p');
        }
      }
      for (final name in rt.actions.keys) {
        if (!r.actions.any((a) => a.name == name)) problems.add('${r.name}: text for unknown action $name');
      }
    }
    for (final name in texts.resources.keys) {
      if (!resourcesFor(data).any((r) => r.name == name)) problems.add('text for unknown resource $name');
    }
    expect(problems, isEmpty);
  });

  test('an action with no text is not offered, a resource with no text is hidden, and tools are named resource_action', () {
    const texts = AssistantTexts(
      systemPrompt: 'BASE',
      openingMessage: 'hi',
      cannotHelpDescription: 'x',
      cannotHelpReason: 'y',
      resources: {
        'shift': ResourceText('Shifts explained.', {'list': ActionText('Lists shifts.', {})}),
        // no member, no attendance
      },
    );
    final built = buildAssistant(resourcesFor(data), texts);
    expect(built.actions.map((a) => a.name), ['shift_list']);
    expect(built.systemPrompt, 'BASE\n\n## shift\nShifts explained.');
  });

  test('the prompt carries each offered resource\'s explanation', () {
    final built = buildAssistant(resourcesFor(data), repoTexts());
    expect(built.systemPrompt, contains('## shift'));
    expect(built.systemPrompt, contains('get a notification when the shift starts'));
    expect(built.systemPrompt, contains('## member'));
    expect(built.systemPrompt, contains('## attendance'));
    expect(built.actions.map((a) => a.name), containsAll(['shift_create', 'member_list', 'member_delete', 'attendance_today']));
  });

  test('texts that are missing something the assistant needs are rejected', () {
    expect(AssistantTexts.fromMaps(null, {}), isNull);
    expect(AssistantTexts.fromMaps({'systemPrompt': 'x'}, {}), isNull);
  });

  // ── member ─────────────────────────────────────────────────────────────────

  test('member_list filters: without a shift, on a shift, by name', () async {
    final none = await run(actions, 'member_list', {'withoutShift': true});
    expect((none.data!['members'] as List).map((m) => m['name']),
        ['Sunita Rao', 'Amit Shah', 'The Owner']);
    final on = await run(actions, 'member_list', {'shiftId': 's1'});
    expect((on.data!['members'] as List).map((m) => m['name']), ['Ravi Kumar']);
    final byName = await run(actions, 'member_list', {'nameContains': 'RAO'});
    expect((byName.data!['members'] as List).single['name'], 'Sunita Rao');
    expect((await run(actions, 'member_list', {'shiftId': 'nope'})).error, contains('No such shift'));
  });

  test('member_delete only proposes, in red; Confirm deletes; own account and unknown ids are refused', () async {
    final out = await run(actions, 'member_delete', {'memberId': 'amit'});
    expect(out.proposal!.destructive, true);
    expect(data.calls, isEmpty);
    await out.proposal!.apply();
    expect(data.calls, ['delete-member:amit']);
    expect((await run(actions, 'member_delete', {'memberId': 'owner'})).error, contains("can't delete your own"));
    expect((await run(actions, 'member_delete', {'memberId': 'ghost'})).error, contains('Unknown member'));
  });

  test('deleting someone who still has people reporting to them says why it failed', () async {
    data.deleteHasReports = true;
    final out = await run(actions, 'member_delete', {'memberId': 'amit'});
    await expectLater(out.proposal!.apply(), throwsA(predicate((e) => e.toString().contains('still has people reporting'))));
    expect(data.calls, isEmpty);
  });

  // ── shift ──────────────────────────────────────────────────────────────────

  test('shift_create only proposes; Confirm saves, then assigns', () async {
    final out = await run(actions, 'shift_create',
        {'name': 'Late', 'start': '14:00', 'end': '22:00', 'memberIds': ['sunita']});
    expect(data.calls, isEmpty);
    await out.proposal!.apply();
    expect(data.calls, ['save:Late', 'assign:new1:sunita']);
  });

  test('a night shift needs endsNextDay', () async {
    final bad = await run(actions, 'shift_create', {'name': 'Night', 'start': '22:00', 'end': '06:00'});
    expect(bad.error, contains('endsNextDay'));
    final ok = await run(actions, 'shift_create',
        {'name': 'Night', 'start': '22:00', 'end': '06:00', 'endsNextDay': true});
    expect(ok.proposal, isNotNull);
  });

  test('a place must come from shift_find_place; made-up ids and unknown members are refused', () async {
    expect((await run(actions, 'shift_create', {'name': 'X', 'inPlaceId': 'p99'})).error,
        contains('shift_find_place'));
    expect((await run(actions, 'shift_create', {'name': 'X', 'start': '9:00', 'memberIds': ['ghost']})).error,
        contains('Unknown member'));
    final found = await run(actions, 'shift_find_place', {'query': 'mall'});
    final id = (found.data!['candidates'] as List).first['placeId'] as String;
    final out = await run(actions, 'shift_create', {'name': 'Mall', 'inPlaceId': id});
    expect(out.proposal!.lines.join('\n'), contains('Reliance Mall'));
  });

  test('shift_add_members says who moves from which shift, and applies on Confirm', () async {
    final out = await run(actions, 'shift_add_members', {'shiftId': 's2', 'memberIds': ['ravi', 'sunita']});
    expect(out.proposal!.lines.join('\n'), contains('Ravi Kumar (from Morning)'));
    await out.proposal!.apply();
    expect(data.calls, ['assign:s2:ravi,sunita']);
  });

  test('a new shift uses the owner\'s timezone unless another is given, and the card says which', () async {
    final own = await run(actions, 'shift_create', {'name': 'A', 'start': '09:00', 'end': '17:00'});
    await own.proposal!.apply();
    expect(data.saved.last.timezone, 'Asia/Kolkata');
    expect(own.proposal!.lines.join('\n'), contains("Timezone: Asia/Kolkata (your phone's timezone)"));
    final dubai = await run(actions, 'shift_create',
        {'name': 'B', 'start': '09:00', 'end': '17:00', 'timezone': 'Asia/Dubai'});
    await dubai.proposal!.apply();
    expect(data.saved.last.timezone, 'Asia/Dubai');
    expect(dubai.proposal!.lines.join('\n'), isNot(contains("your phone's")));
    expect((await run(actions, 'shift_create', {'name': 'X', 'start': '9:00', 'timezone': 'Dubai time'})).error,
        contains('IANA'));
  });

  test('shift_edit changes only what was asked and keeps the people on the shift', () async {
    final out = await run(actions, 'shift_edit', {'shiftId': 's1', 'end': '19:00'});
    expect(out.proposal!.lines.join('\n'), contains('09:00 - 18:00 → 09:00 - 19:00'));
    await out.proposal!.apply();
    expect(data.saved.single.userIds, ['ravi']);
    expect(data.saved.single.startMinute, 540);
    expect(data.saved.single.endMinute, 19 * 60);
  });

  test('shift_delete only proposes; Confirm deletes', () async {
    final out = await run(actions, 'shift_delete', {'shiftId': 's1'});
    expect(data.calls, isEmpty);
    await out.proposal!.apply();
    expect(data.calls, ['delete-shift:s1']);
  });

  test('place search results are parsed from the geocoder response', () {
    final parsed = PlaceSearch.parsePlaces([
      {'lat': '21.25', 'lon': '81.63', 'name': 'Reliance Mall', 'display_name': 'Reliance Mall, Raipur'},
      {'lat': 'x', 'lon': '1'},
      {'lat': '21.3', 'lon': '81.7', 'display_name': 'Some Road, Raipur'},
    ]);
    expect(parsed.length, 2);
    expect(parsed[0].name, 'Reliance Mall');
    expect(parsed[0].lat, 21.25);
    expect(parsed[1].name, 'Some Road');
  });
}
