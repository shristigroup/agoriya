import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:agoriya/features/assistant/assistant_config.dart';
import 'package:agoriya/features/assistant/assistant_controller.dart';
import 'package:agoriya/features/assistant/assistant_models.dart';
import 'package:agoriya/features/assistant/assistant_store.dart';
import 'support/fake_assistant_store.dart';
import 'package:agoriya/features/assistant/llm_client.dart';

/// A model that plays back scripted turns (or runs a function for each call).
class FakeLlm implements LlmClient {
  final List<Future<Turn> Function(List<Turn> history)> script;
  int calls = 0;
  bool cancelled = false;
  List<List<Turn>> seen = [];
  String? lastSystemPrompt;
  FakeLlm(this.script);

  @override
  Future<Turn> generate(List<Turn> history,
      {required String systemPrompt,
      required String model,
      required List<ToolSpec> tools}) {
    seen.add(List.of(history));
    lastSystemPrompt = systemPrompt;
    final i = calls++;
    return script[i < script.length ? i : script.length - 1](history);
  }

  @override
  void cancel() => cancelled = true;
}

Future<Turn> say(String t) async => Turn.model(text: t);
Future<Turn> call(String name, [Map<String, dynamic> args = const {}]) async =>
    Turn.model(calls: [ToolCall(name, args)]);

AssistantController make(
  FakeLlm llm, {
  FakeStore? store,
  AssistantConfig config = const AssistantConfig(),
  List<AssistantAction> actions = const [],
  DateTime Function()? now,
  ChatStorage chatStorage = ChatStorage.verbose,
}) =>
    AssistantController(
      llm: llm,
      store: store ?? FakeStore(),
      config: config,
      actions: actions,
      systemPrompt: 'SYSTEM',
      openingMessage: 'Hello from the assistant',
      cannotHelp: _cannotHelp,
      chatStorage: chatStorage,
      now: now,
    );

const _cannotHelp = ToolSpec(kCannotHelp, 'Nothing fits.', {
  'reason': ParamSpec(ParamType.string, description: 'Why.'),
});

AssistantAction readAction(String name, Map<String, dynamic> data) =>
    AssistantAction(
        name: name,
        description: 'reads $name',
        run: (_) async => ActionOutcome.data(data));

String lastText(AssistantController c) =>
    c.messages.lastWhere((m) => m.role == ChatRole.assistant && m.text.isNotEmpty).text;

void main() {
  test('a plain answer costs one credit', () async {
    final store = FakeStore();
    final c = make(FakeLlm([(_) => say('Hello owner')]), store: store);
    await c.init();
    await c.send('hi');
    expect(lastText(c), 'Hello owner');
    expect(store.used, 1);
    expect(c.creditsLeft, 99);
    expect(c.messages.last.text, 'Used 1 credit · 99 left today');
  });

  test('today\'s saved chat comes back, and the model is given it', () async {
    final store = FakeStore()
      ..earlier = [
        const ChatEvent('user', {'text': 'list shifts'}),
        const ChatEvent('assistant', {'text': 'You have Morning.'}),
        const ChatEvent('notice', {'text': 'Reminders for "Morning" could not be scheduled.'}),
      ];
    final llm = FakeLlm([(_) => say('Try shift_retry_reminders.')]);
    final c = make(llm, store: store);
    await c.init();
    expect(c.messages.map((m) => m.text), contains('You have Morning.'));
    expect(c.messages.any((m) => m.text.contains('could not be scheduled')), isTrue);
    await c.send('what now?');
    final sent = llm.seen.single.map((t) => t.text).join('|');
    expect(sent, allOf(contains('list shifts'), contains('You have Morning.'), contains('could not be scheduled')));
  });

  test('a call cut off while the app was in the background says so', () async {
    final hang = Completer<Turn>();
    late AssistantController c;
    final llm = FakeLlm([(_) => hang.future]);
    c = make(llm);
    await c.init();
    final sending = c.send('hi');
    await Future<void>.delayed(Duration.zero);
    c.resumedAfter(const Duration(seconds: 60));
    expect(llm.cancelled, isTrue);
    hang.completeError(Exception('connection closed'));
    await sending;
    expect(lastText(c), contains('interrupted'));
  });

  test('an action runs, its result goes back to the model, each call costs a credit', () async {
    final store = FakeStore();
    final llm = FakeLlm([
      (_) => call('list_shifts'),
      (h) {
        final tool = h.lastWhere((t) => t.role == 'tool');
        return say('You have ${tool.result!['count']} shifts');
      },
    ]);
    final c = make(llm,
        store: store, actions: [readAction('list_shifts', {'count': 2})]);
    await c.init();
    await c.send('show my shifts');
    expect(lastText(c), 'You have 2 shifts');
    expect(store.used, 2);
  });

  test('a write only proposes; nothing runs until Confirm, and Confirm runs once', () async {
    var applied = 0;
    final action = AssistantAction(
      name: 'delete_shift',
      description: 'd',
      run: (_) async => ActionOutcome.proposal(Proposal(
        title: 'Delete Morning',
        lines: const ['Removes the shift'],
        apply: () async {
          applied++;
          return 'Deleted';
        },
      )),
    );
    final llm = FakeLlm([
      (_) => call('delete_shift'),
      (h) {
        expect(h.last.result!['status'], 'proposed');
        return say('Please review the card and tap Confirm.');
      },
    ]);
    final c = make(llm, actions: [action]);
    await c.init();
    await c.send('delete the morning shift');
    expect(applied, 0);
    final proposal = c.messages.firstWhere((m) => m.proposal != null).proposal!;
    await c.confirm(proposal);
    await c.confirm(proposal); // a second tap does nothing
    expect(applied, 1);
    expect(proposal.state, ProposalState.done);
    expect(proposal.result, 'Deleted');
  });

  test('calls per prompt are capped, and a capped prompt is logged', () async {
    final store = FakeStore();
    final llm = FakeLlm([(_) => call('loop')]); // never stops asking
    final c = make(llm,
        store: store, actions: [readAction('loop', {'x': 1})]);
    await c.init();
    await c.send('endless');
    expect(llm.calls, 6);
    expect(store.used, 6);
    expect(lastText(c), contains('too many steps'));
    expect(store.failures.single['kind'], 'too_many_steps');
  });

  test('no credits left: the model is not called', () async {
    final llm = FakeLlm([(_) => say('hi')]);
    final c = make(llm, store: FakeStore(100));
    await c.init();
    await c.send('hi');
    expect(llm.calls, 0);
    expect(lastText(c), contains('come back tomorrow'));
    expect(c.creditsLeft, 0);
  });

  test('a slow call times out, is cancelled and logged; credits stay used', () async {
    final store = FakeStore();
    final llm = FakeLlm([(_) => Completer<Turn>().future]);
    final c = make(llm,
        store: store,
        config: const AssistantConfig(callTimeoutSeconds: 1));
    await c.init();
    await c.send('hi');
    expect(llm.cancelled, true);
    expect(lastText(c), contains('took too long'));
    expect(store.used, 1);
    expect(store.failures.single['reason'], 'call_timeout');
  });

  test('Stop abandons the call and runs no action afterwards', () async {
    var ran = false;
    final completer = Completer<Turn>();
    final llm = FakeLlm([(_) => completer.future]);
    final c = make(llm, actions: [
      AssistantAction(
          name: 'a',
          description: 'a',
          run: (_) async {
            ran = true;
            return const ActionOutcome.data({});
          })
    ]);
    await c.init();
    final sending = c.send('hi');
    await Future<void>.delayed(Duration.zero);
    expect(c.busy, true);
    c.stop();
    completer.complete(Turn.model(calls: [const ToolCall('a', {})]));
    await sending;
    expect(llm.cancelled, true);
    expect(ran, false);
    expect(lastText(c), 'Stopped.');
    expect(c.busy, false);
  });

  test('cannot_help logs the request as declined', () async {
    final store = FakeStore();
    final llm = FakeLlm([
      (_) => call(kCannotHelp, {'reason': 'performance ranking'}),
      (_) => say('I cannot rank performance, but I can show attendance.'),
    ]);
    final c = make(llm, store: store);
    await c.init();
    await c.send('who is my best performer?');
    expect(store.failures.single, containsPair('kind', 'declined'));
    expect(store.failures.single['text'], 'who is my best performer?');
    expect(store.failures.single['reason'], 'performance ranking');
    expect(lastText(c), contains('attendance'));
  });

  test('only the last 10 prompts are sent, and old ones drop their raw action results', () async {
    final llm = FakeLlm([(_) => call('x'), (_) => say('first answer')]);
    final c = make(llm, actions: [readAction('x', {'big': 'data'})]);
    await c.init();
    await c.send('prompt 0');
    final answerAt = llm.script.length;
    llm.script
      ..clear()
      ..add((_) => say('ok'));
    llm.calls = 0;
    for (var i = 1; i <= 11; i++) {
      await c.send('prompt $i');
    }
    final sent = llm.seen.last;
    final userTexts = sent.where((t) => t.role == 'user').map((t) => t.text).toList();
    expect(userTexts.length, AssistantController.maxPromptsSent);
    expect(userTexts.first, 'prompt 2');
    expect(userTexts.last, startsWith('prompt 11')); // the latest also carries the timezone line
    expect(answerAt, 2);
    // the first prompt's tool call is long gone from what is sent
    expect(sent.any((t) => t.role == 'tool'), false);
  });

  test('a new day starts a fresh chat and refreshes credits', () async {
    var now = DateTime.utc(2026, 11, 28, 22, 0); // the 28th, UTC
    final store = FakeStore(40);
    final llm = FakeLlm([(_) => say('a'), (_) => say('b')]);
    final c = make(llm, store: store, now: () => now);
    await c.init();
    await c.send('today');
    expect(c.messages.any((m) => m.text == 'today'), true);
    store.used = 0;
    now = DateTime.utc(2026, 11, 29, 0, 30); // just after midnight UTC
    await c.send('tomorrow');
    expect(c.messages.any((m) => m.text == 'today'), false);
    expect(c.messages.any((m) => m.text == 'New day, starting a fresh chat.'), true);
    expect(llm.seen.last.where((t) => t.role == 'user').length, 2); // the new opening and 'tomorrow'
    expect(c.creditsLeft, 99);
  });

  test('a switched-off action is not run, and the model is told it is unavailable', () async {
    var ran = false;
    final action = AssistantAction(
        name: 'member_history',
        description: 'h',
        run: (_) async {
          ran = true;
          return const ActionOutcome.data({});
        });
    final llm = FakeLlm([
      (_) => call('member_history'),
      (h) {
        expect(h.last.result!['error'], contains('switched off'));
        return say('That is unavailable right now.');
      },
    ]);
    final c = make(llm,
        actions: [action],
        config: const AssistantConfig(actions: {'member_history': {'enabled': false}}));
    await c.init();
    await c.send('x');
    expect(ran, false);
    expect(lastText(c), 'That is unavailable right now.');
  });

  test('the opening message ends with the suggested next step, and has no gap when there is none', () async {
    AssistantController opening(String next) => AssistantController(
        llm: FakeLlm([]), store: FakeStore(), config: const AssistantConfig(), actions: const [],
        systemPrompt: 'S', openingMessage: 'Hi.\n\n{next_step}', nextStep: next, cannotHelp: _cannotHelp);
    final withStep = opening('Would you like me to list your shifts?');
    await withStep.init();
    expect(withStep.messages.first.text, 'Hi.\n\nWould you like me to list your shifts?');
    final without = opening('');
    await without.init();
    expect(without.messages.first.text, 'Hi.');
  });

  test('the opening is saved once, then restored with the chat and known to the model', () async {
    final store = FakeStore();
    final first = make(FakeLlm([]), store: store);
    await first.init();
    expect(store.kinds, ['opening']);
    final llm = FakeLlm([(_) => say('ok')]);
    store.earlier = [ChatEvent('opening', {'text': store.events.first['text']})]; // what the app reads back
    final again = make(llm, store: store); // the app is opened again later
    await again.init();
    expect(store.kinds, ['opening']); // not saved twice
    expect(again.messages.where((m) => m.text == 'Hello from the assistant').length, 1);
    await again.send('yes please');
    expect(llm.seen.last.first.text, contains('Hello from the assistant'));
  });

  test('the system prompt is sent unchanged; the owner timezone and time go with the latest message only', () async {
    final llm = FakeLlm([(_) => say('one'), (_) => say('two')]);
    final c = AssistantController(
      llm: llm,
      store: FakeStore(),
      config: const AssistantConfig(),
      actions: const [],
      systemPrompt: 'BASE RULES + RESOURCES',
      openingMessage: 'hi',
      cannotHelp: _cannotHelp,
      ownerTimezone: 'Asia/Kolkata',
      now: () => DateTime.utc(2026, 11, 28, 10, 0),
    );
    await c.init();
    await c.send('first');
    await c.send('second');
    expect(llm.lastSystemPrompt, 'BASE RULES + RESOURCES'); // static: nothing about the time
    final sent = llm.seen.last;
    final users = sent.where((t) => t.role == 'user').toList();
    expect(users[1].text, 'first'); // older messages carry no context line (users[0] is the opening)
    expect(users.last.text, startsWith('second'));
    expect(users.last.text, contains("Owner's timezone: Asia/Kolkata"));
    expect(users.last.text, contains('Now: 2026-11-28'));
  });

  test('today\'s chat is always saved; how long it is kept follows chat storage', () async {
    Future<FakeStore> chat(ChatStorage level, Future<Turn> Function(List<Turn>) second) async {
      final store = FakeStore();
      final llm = FakeLlm([(_) => call('read', {'x': 1}), second]);
      final c = make(llm,
          store: store, chatStorage: level,
          actions: [readAction('read', {'secret': 'raw data'})]);
      await c.init();
      await c.send('show me');
      return store;
    }

    bool longKept(DateTime d) => d.difference(DateTime.now().toUtc()).inDays >= 89;

    // verbose: the whole conversation, all kept long
    final v = await chat(ChatStorage.verbose, (_) => say('here you go'));
    expect(v.kinds, ['opening', 'user', 'tool_call', 'tool_result', 'assistant']);
    expect(v.events[3]['result'], {'secret': 'raw data'});
    expect(v.expiries.every(longKept), isTrue);

    // error: the same events, but only the failure is kept long; the rest ends today
    final e = await chat(ChatStorage.error, (_) async => throw Exception('503'));
    expect(e.kinds, ['opening', 'user', 'tool_call', 'tool_result', 'assistant', 'error']);
    expect([for (var i = 0; i < e.kinds.length; i++) longKept(e.expiries[i])],
        [false, false, false, false, false, true]);

    // none: nothing is kept long, not even the failure
    final n = await chat(ChatStorage.none, (_) async => throw Exception('503'));
    expect(n.expiries.any(longKept), isFalse);
  });

}
