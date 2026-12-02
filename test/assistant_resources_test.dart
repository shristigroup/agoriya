import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'support/fake_assistant_data.dart';
import 'package:agoriya/features/assistant/assistant_models.dart';
import 'package:agoriya/features/assistant/assistant_registry.dart';
import 'package:agoriya/features/assistant/assistant_texts.dart';
import 'package:agoriya/features/assistant/place_search.dart';
import 'package:agoriya/features/assistant/resources/attendance_resource.dart';
import 'package:agoriya/features/assistant/chat_storage.dart';
import 'package:agoriya/features/assistant/resources/member_resource.dart';
import 'package:agoriya/features/assistant/resources/privacy_resource.dart';
import 'package:agoriya/features/assistant/resources/shift_resource.dart';

/// The real seed files (lib/features/assistant/resources/seed_data), as pushed to Firestore.
Map<String, dynamic> readJson(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

AssistantTexts repoTexts() {
  final docs = <String, Map<String, dynamic>>{};
  const dir = 'lib/features/assistant/resources/seed_data';
  for (final f in Directory(dir).listSync().whereType<File>()) {
    final name = f.uri.pathSegments.last;
    if (name.endsWith('.json') && name != 'assistant.json') {
      docs[name.replaceAll('.json', '')] = readJson(f.path);
    }
  }
  return AssistantTexts.fromMaps(readJson('$dir/assistant.json'), docs)!;
}

class FakeStorage implements ChatStorageSettings {
  ChatStorage level = ChatStorage.verbose;
  @override
  Future<ChatStorage> read() async => level;
  @override
  Future<void> write(ChatStorage l) async => level = l;
}

List<ResourceDef> resourcesFor(FakeData d, {FakeStorage? storage, void Function(ChatStorage)? onChanged}) => [
      shiftResource(d, ownerTimezone: 'Asia/Kolkata'),
      memberResource(d, ownerId: 'owner'),
      attendanceResource(d),
      privacyResource(storage ?? FakeStorage(),
          current: () => (storage ?? FakeStorage()).level, onChanged: onChanged ?? (_) {}),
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
        problems.add('no seed_data/${r.name}.json');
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

  test('member_delete only proposes, in red; Confirm deletes; own account and unknown ids are refused', () async {
    final out = await run(actions, 'member_delete', {'memberId': 'amit'});
    expect(out.proposal!.destructive, true);
    expect(data.calls, isEmpty);
    await out.proposal!.apply();
    expect(data.calls, ['delete-member:amit']);
    expect((await run(actions, 'member_delete', {'memberId': 'owner'})).error, contains("can't delete your own"));
    expect((await run(actions, 'member_delete', {'memberId': 'ghost'})).error, contains('Unknown member'));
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

  test('the user can change their own chat storage: it proposes, then writes and tells the chat', () async {
    final storage = FakeStorage();
    ChatStorage? told;
    final privacy = resourcesFor(data, storage: storage, onChanged: (l) => told = l)
        .firstWhere((r) => r.name == 'privacy');
    Future<ActionOutcome> run(Map<String, dynamic> a) =>
        privacy.actions.firstWhere((x) => x.name == 'set_chat_storage').run(a);

    expect((await run({'level': 'everything'})).error, contains('verbose, error or none'));
    expect((await run({'level': 'verbose'})).data!['note'], contains('already'));
    final out = await run({'level': 'none'});
    expect(storage.level, ChatStorage.verbose); // nothing yet
    await out.proposal!.apply();
    expect(storage.level, ChatStorage.none);
    expect(told, ChatStorage.none);
  });
}
