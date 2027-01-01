import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'support/fake_assistant_data.dart';
import 'support/fake_assistant_store.dart';
import 'package:agoriya/features/assistant/assistant_models.dart';
import 'package:agoriya/features/assistant/assistant_registry.dart';
import 'package:agoriya/features/assistant/assistant_texts.dart';
import 'package:agoriya/features/assistant/resources/attendance_resource.dart';
import 'package:agoriya/features/assistant/assistant_store.dart';
import 'package:agoriya/features/assistant/resources/member_resource.dart';
import 'package:agoriya/features/assistant/resources/notification_resource.dart';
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

List<ResourceDef> resourcesFor(FakeData d, {FakeStore? storage, void Function(ChatStorage)? onChanged}) => [
      shiftResource(d, ownerTimezone: 'Asia/Kolkata'),
      notificationResource(read: () async => 'all', write: (_) async {}),
      memberResource(d, ownerId: 'owner'),
      attendanceResource(d),
      privacyResource(storage ?? FakeStore(),
          current: () => (storage ?? FakeStore()).level, onChanged: onChanged ?? (_) {}),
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

  test('texts that are missing something the assistant needs are rejected', () {
    expect(AssistantTexts.fromMaps(null, {}), isNull);
    expect(AssistantTexts.fromMaps({'systemPrompt': 'x'}, {}), isNull);
  });

  // ── next steps ─────────────────────────────────────────────────────────────

  test('the opening suggests creating a shift to an owner with none, listing them to one with some, and only reading to anyone else', () {
    final texts = repoTexts();
    expect(texts.nextStep(owner: true, hasShifts: false), contains('create a shift'));
    expect(texts.nextStep(owner: true, hasShifts: true), contains('list your shifts'));
    expect(texts.nextStep(owner: false, hasShifts: false), contains('attendance'));
    expect(texts.openingMessage, contains('{next_step}'));
  });

  test('a created shift with nobody on it asks whether to add people; one created with people does not', () async {
    Future<String?> created(Map<String, dynamic> extra) async =>
        (await run(actions, 'shift_create', {'name': 'Night', 'start': '22:00', 'end': '06:00', 'endsNextDay': true, ...extra}))
            .proposal!
            .apply!();
    expect(await created({}), allOf(contains('Created "Night"'), contains('add people')));
    expect(await created({'name': 'Late', 'memberIds': ['amit']}), isNot(contains('add people')));
  });

  // ── member ─────────────────────────────────────────────────────────────────

  test('member_delete only proposes, in red; Confirm deletes; own account and unknown ids are refused', () async {
    final out = await run(actions, 'member_delete', {'memberId': 'amit'});
    expect(out.proposal!.destructive, true);
    expect(data.calls, isEmpty);
    await out.proposal!.apply!();
    expect(data.calls, ['delete-member:amit']);
    expect((await run(actions, 'member_delete', {'memberId': 'owner'})).error, contains("can't delete your own"));
    expect((await run(actions, 'member_delete', {'memberId': 'ghost'})).error, contains('Unknown member'));
  });

  test('the user can change their own chat storage: it proposes, then writes and tells the chat', () async {
    final storage = FakeStore();
    ChatStorage? told;
    final privacy = resourcesFor(data, storage: storage, onChanged: (l) => told = l)
        .firstWhere((r) => r.name == 'privacy');
    Future<ActionOutcome> run(Map<String, dynamic> a) =>
        privacy.actions.firstWhere((x) => x.name == 'set_chat_storage').run(a);

    expect((await run({'level': 'everything'})).error, contains('verbose, error or none'));
    expect((await run({'level': 'verbose'})).data!['note'], contains('already'));
    final out = await run({'level': 'none'});
    expect(storage.level, ChatStorage.verbose); // nothing yet
    await out.proposal!.apply!();
    expect(storage.level, ChatStorage.none);
    expect(told, ChatStorage.none);
  });
}
