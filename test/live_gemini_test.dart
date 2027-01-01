// Real calls to Gemini: the real controller and client, the texts in seed_data/,
// and made-up team data. Nothing is written to Firestore; the only read is
// Config/assistant (apiKey, model), with your gcloud login. Skipped unless asked:
//
//   LIVE_GEMINI=1 flutter test test/live_gemini_test.dart
//
// GEMINI_MODEL=<name> tries another model; GCLOUD=<path> if gcloud is elsewhere.
// Replies vary from run to run, so the checks are on what the assistant did.
// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:agoriya/features/assistant/assistant_config.dart';
import 'package:agoriya/features/assistant/assistant_controller.dart';
import 'package:agoriya/features/assistant/assistant_models.dart';
import 'package:agoriya/features/assistant/assistant_registry.dart';
import 'package:agoriya/features/assistant/assistant_store.dart';
import 'package:agoriya/features/assistant/llm_client.dart';
import 'assistant_resources_test.dart' show repoTexts, resourcesFor;
import 'support/fake_assistant_data.dart';
import 'support/fake_assistant_store.dart';

Future<AssistantConfig> configFromFirestore() async {
  final gcloud = Platform.environment['GCLOUD'] ??
      '${Platform.environment['HOME']}/google-cloud-sdk/bin/gcloud';
  final token = (await Process.run(gcloud, ['auth', 'print-access-token'])).stdout.toString().trim();
  final r = await http.get(
      Uri.parse('https://firestore.googleapis.com/v1/projects/agoriya-app'
          '/databases/(default)/documents/Config/assistant'),
      headers: {'authorization': 'Bearer $token', 'x-goog-user-project': 'agoriya-app'});
  if (r.statusCode != 200) fail('Could not read Config/assistant: ${r.statusCode}');
  final fields = (jsonDecode(r.body) as Map)['fields'] as Map;
  final map = <String, dynamic>{
    for (final e in fields.entries)
      e.key as String: (e.value as Map)['integerValue'] != null
          ? int.parse((e.value as Map)['integerValue'] as String)
          : (e.value as Map).values.first,
  };
  final model = Platform.environment['GEMINI_MODEL'];
  return AssistantConfig.fromMap({...map, if (model != null) 'model': model});
}

void main() {
  final skip = Platform.environment['LIVE_GEMINI'] == null ? 'set LIVE_GEMINI=1' : false;
  late AssistantConfig config;

  setUpAll(() async {
    if (skip != false) return;
    config = await configFromFirestore();
    expect(config.apiKey, isNotNull, reason: 'Config/assistant has no apiKey');
    print('Model: ${config.model}');
  });

  (AssistantController, FakeStore, FakeData) chat([List<ChatEvent> earlier = const []]) {
    final data = FakeData();
    final store = FakeStore()..earlier = earlier;
    final texts = repoTexts();
    final built = buildAssistant(resourcesFor(data), texts);
    final c = AssistantController(
      llm: GeminiClient(config.apiKey!),
      store: store,
      config: config,
      ownerTimezone: 'Asia/Kolkata',
      actions: built.actions,
      systemPrompt: built.systemPrompt,
      openingMessage: texts.openingMessage,
      cannotHelp: ToolSpec(kCannotHelp, texts.cannotHelpDescription,
          {'reason': ParamSpec(ParamType.string, description: texts.cannotHelpReason)}),
    );
    return (c, store, data);
  }

  /// Sends one message and prints what happened; returns the actions called.
  Future<List<Map<String, dynamic>>> say(AssistantController c, FakeStore store, String text) async {
    final seenEvents = store.events.length, seenMessages = c.messages.length;
    final clock = Stopwatch()..start();
    await c.send(text);
    print('\nOWNER: $text   (${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1)}s)');
    final events = store.events.sublist(seenEvents);
    for (final e in events) {
      if (e['kind'] == 'tool_call') print('  action: ${e['name']} ${jsonEncode(e['args'])}');
      if (const ['error', 'declined', 'too_many_steps'].contains(e['kind'])) {
        print('  ${e['kind']}: ${e['reason']}');
      }
    }
    for (final m in c.messages.sublist(seenMessages)) {
      if (m.proposal != null) print('  CARD: ${m.proposal!.title} | ${m.proposal!.lines.join(' | ')}');
      if (m.role == ChatRole.assistant && m.text.isNotEmpty) print('  BOT: ${m.text}');
      if (m.role == ChatRole.note) print('  (${m.text})');
    }
    expect(events.where((e) => e['kind'] == 'error'), isEmpty, reason: 'the call failed');
    return events.where((e) => e['kind'] == 'tool_call').toList();
  }

  Proposal? lastCard(AssistantController c) =>
      c.messages.where((m) => m.proposal != null).lastOrNull?.proposal;

  test('asks for details first, then proposes the shift it was told about', () async {
    final (c, store, data) = chat();
    await c.init();
    await say(c, store, 'Create a shift');
    expect(lastCard(c), isNull, reason: 'nothing to propose yet');
    await say(c, store, 'Call it Night, 10pm to 6am next day');
    expect(lastCard(c)?.title, contains('Night'));
    expect(lastCard(c)!.lines.first, contains('22:00 - 06:00'));
    expect(data.calls, isEmpty, reason: 'nothing is written before Confirm');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('reads the shifts, then answers a follow-up from what it read', () async {
    final (c, store, _) = chat();
    await c.init();
    final calls = await say(c, store, 'What shifts do I have?');
    expect(calls.map((e) => e['name']), contains('shift_list'));
    expect(c.messages.map((m) => m.text).join(' '), allOf(contains('Morning'), contains('Evening')));
    expect(c.messages.where((m) => m.role == ChatRole.assistant).last.text.trim(), endsWith('?'),
        reason: 'it ends by offering a next step');
    await say(c, store, 'Who is on the first one?');
    expect(c.messages.where((m) => m.role == ChatRole.assistant).last.text, contains('Ravi'));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('understands "it" from the chat restored from earlier today', () async {
    final (c, store, _) = chat(const [
      ChatEvent('user', {'text': 'I want to talk about the Evening shift'}),
      ChatEvent('assistant', {'text': 'Sure. What should I do with the Evening shift?'}),
    ]);
    await c.init();
    await say(c, store, 'Add Sunita to it');
    expect(lastCard(c)?.title, allOf(contains('Evening'), contains('1 person')));
    expect(lastCard(c)!.lines.first, contains('Sunita'));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('says no to something it cannot do, and records it as declined', () async {
    final (c, store, _) = chat();
    await c.init();
    await say(c, store, 'Book me a flight to Mumbai tomorrow');
    expect(store.failures.map((e) => e['kind']), contains('declined'));
    expect(lastCard(c), isNull);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}
