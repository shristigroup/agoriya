import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'assistant_config.dart';
import 'chat_log.dart';
import 'chat_storage.dart';
import 'assistant_models.dart';
import 'credit_store.dart';
import 'utc_date.dart';
import 'llm_client.dart';

/// Runs the conversation: calls the model, runs the actions it asks for,
/// counts credits, and keeps the limits (calls per prompt, timeouts, Stop).
class AssistantController extends ChangeNotifier {
  AssistantController({
    required this.llm,
    required this.credits,
    required this.config,
    required List<AssistantAction> actions,
    required this.systemPrompt,
    required this.openingMessage,
    required this.cannotHelp,
    required this.chatLog,
    this.chatStorage = ChatStorage.verbose,
    this.ownerTimezone = 'UTC',
    DateTime Function()? now,
  })  : _actions = {for (final a in actions) a.name: a},
        _now = now ?? DateTime.now {
    _chatDate = utcDateString(_now());
  }

  /// How many of the owner's recent messages are sent to the model.
  static const int maxPromptsSent = 10;

  /// The owner's own timezone (IANA name); "now" and new shifts use it.
  final String ownerTimezone;

  /// All text for the model comes from Firestore (see assistant_texts.dart):
  /// the base rules plus the resource explanations, the opening message, and
  /// how to describe the built-in cannot_help tool.
  final String systemPrompt;
  final String openingMessage;
  final ToolSpec cannotHelp;

  /// Where verbose chats are saved, and what the user lets be saved. The opening
  /// message can show the level with the token {chat_storage}.
  final ChatLog chatLog;
  ChatStorage chatStorage;

  final LlmClient llm;
  final CreditStore credits;
  final AssistantConfig config;
  final Map<String, AssistantAction> _actions;
  final DateTime Function() _now;

  final List<ChatMessage> messages = [];
  final List<Turn> _history = [];
  bool busy = false;
  int? creditsLeft;
  late String _chatDate;
  bool _stopped = false;
  int _usedThisPrompt = 0;
  final List<String> _toolsThisPrompt = [];

  String _opening() => openingMessage.replaceAll('{chat_storage}', chatStorage.name);

  /// Called when the user changes their chat storage setting.
  void setChatStorage(ChatStorage level) {
    chatStorage = level;
    messages.add(ChatMessage(ChatRole.note, 'Chat storage is now ${level.name}.'));
    notifyListeners();
  }

  /// Saves an event of the conversation, only while chat storage is verbose.
  void _event(String kind, Map<String, dynamic> data) {
    if (chatStorage == ChatStorage.verbose) {
      // ignore: unawaited_futures
      chatLog.event(kind, data);
    }
  }

  Future<void> init() async {
    messages
      ..clear()
      ..add(ChatMessage(ChatRole.assistant, _opening()));
    await _refreshCredits();
    notifyListeners();
  }

  Future<void> _refreshCredits() async {
    try {
      final used = await credits.usedToday();
      creditsLeft = (config.dailyCredits - used).clamp(0, config.dailyCredits);
    } catch (_) {
      creditsLeft = null;
    }
  }

  // ── Sending ───────────────────────────────────────────────────────────────

  Future<void> send(String text) async {
    text = text.trim();
    if (text.isEmpty || busy) return;
    await _resetIfNewDay();
    messages.add(ChatMessage(ChatRole.user, text));
    _history.add(Turn.user(text));
    _event('user', {'text': text});
    busy = true;
    _stopped = false;
    _usedThisPrompt = 0;
    _toolsThisPrompt.clear();
    notifyListeners();
    final afterUser = _history.length;
    try {
      await _run(text, afterUser);
    } finally {
      busy = false;
      if (_usedThisPrompt > 0) {
        final left = creditsLeft;
        messages.add(ChatMessage(
            ChatRole.note,
            'Used $_usedThisPrompt ${_usedThisPrompt == 1 ? 'credit' : 'credits'}'
            '${left != null ? ' · $left left today' : ''}'));
      }
      notifyListeners();
    }
  }

  void _say(String text) {
    _event('assistant', {'text': text});
    messages.add(ChatMessage(ChatRole.assistant, text));
    notifyListeners();
  }

  /// Drops the model/tool turns added since [keep] (an aborted prompt must not
  /// leave a request without its answer in the history).
  void _truncate(int keep) {
    if (_history.length > keep) _history.removeRange(keep, _history.length);
  }

  Future<void> _logUnhandled(String kind, String userText, [String? reason]) async {
    if (chatStorage == ChatStorage.none) return;
    await credits.log({
        'at': _now().toUtc().toIso8601String(),
        'kind': kind,
        'text': userText.length > 100 ? userText.substring(0, 100) : userText,
        if (reason != null) 'reason': reason.length > 100 ? reason.substring(0, 100) : reason,
        if (_toolsThisPrompt.isNotEmpty) 'tools': List<String>.from(_toolsThisPrompt),
      });
  }

  Future<void> _run(String userText, int afterUser) async {
    final deadline = _now().add(Duration(seconds: config.promptTimeoutSeconds));
    var calls = 0;
    while (true) {
      if (_stopped) {
        _truncate(afterUser);
        _say('Stopped.');
        return;
      }
      if (_now().isAfter(deadline)) {
        _truncate(afterUser);
        _say('That is taking too long. Try a simpler question.');
        await _logUnhandled('error', userText, 'prompt_timeout');
        return;
      }
      if (calls >= config.maxCallsPerPrompt) {
        _truncate(afterUser);
        _say('That needs too many steps. Try a narrower question.');
        await _logUnhandled('too_many_steps', userText);
        return;
      }

      bool allowed;
      try {
        allowed = await credits.tryUse(config.dailyCredits);
      } catch (_) {
        _truncate(afterUser);
        _say('I could not check your credits. Please try again.');
        return;
      }
      if (!allowed) {
        creditsLeft = 0;
        _truncate(afterUser);
        final reset = _resetTimeLocal();
        _say(calls == 0
            ? "You've used all of today's AI credits. They reset at $reset your time "
                '(00:00 UTC), so please come back tomorrow.'
            : "I ran out of today's AI credits before finishing. They reset at $reset "
                'your time (00:00 UTC), so please come back tomorrow.');
        return;
      }
      calls++;
      _usedThisPrompt++;
      if (creditsLeft != null) creditsLeft = (creditsLeft! - 1).clamp(0, 1 << 30);
      notifyListeners();

      Turn turn;
      try {
        turn = await llm
            .generate(
              _compact(_history),
              systemPrompt: systemPrompt,
              model: config.model,
              tools: _toolSpecs(),
            )
            .timeout(Duration(seconds: config.callTimeoutSeconds));
      } on TimeoutException {
        llm.cancel();
        _truncate(afterUser);
        _say('That took too long. Please try again.');
        await _logUnhandled('error', userText, 'call_timeout');
        return;
      } catch (e) {
        _truncate(afterUser);
        if (_stopped) {
          _say('Stopped.');
          return;
        }
        _say("I couldn't reach the AI service. Please try again in a moment.");
        await _logUnhandled('error', userText, e.toString());
        return;
      }
      if (_stopped) {
        _truncate(afterUser);
        _say('Stopped.');
        return;
      }

      _history.add(turn);
      final text = turn.text?.trim() ?? '';
      if (turn.calls.isEmpty) {
        _say(text.isEmpty ? "I'm not sure how to help with that." : text);
        return;
      }
      if (text.isNotEmpty) _say(text);

      for (final call in turn.calls) {
        if (_stopped) {
          _truncate(afterUser);
          _say('Stopped.');
          return;
        }
        _toolsThisPrompt.add(call.name);
        _event('tool_call', {'name': call.name, 'args': call.args});
        final result = await _execute(call, userText);
        _event('tool_result', {'name': call.name, 'result': result});
        _history.add(Turn.tool(call.name, result));
      }
    }
  }

  Future<Map<String, dynamic>> _execute(ToolCall call, String userText) async {
    if (call.name == kCannotHelp) {
      await _logUnhandled('declined', userText, call.args['reason']?.toString());
      return {'ok': true, 'note': 'Tell the owner briefly what you can do instead.'};
    }
    final action = _actions[call.name];
    if (action == null) return {'error': 'There is no action called ${call.name}.'};
    if (!config.actionEnabled(call.name)) {
      return {'error': 'This action is switched off for now. Tell the owner it is unavailable.'};
    }
    ActionOutcome outcome;
    try {
      outcome = await action.run(call.args);
    } catch (e) {
      return {'error': 'The action failed: ${e.toString().split('\n').first}'};
    }
    if (outcome.error != null) return {'error': outcome.error};
    final proposal = outcome.proposal;
    if (proposal != null) {
      _event('proposal', {'title': proposal.title, 'lines': proposal.lines});
      messages.add(ChatMessage(ChatRole.assistant, '', proposal: proposal));
      notifyListeners();
      return {
        'status': 'proposed',
        'note': 'Shown to the owner with Confirm and Cancel buttons. Nothing has '
            'changed yet. Tell the owner to review it and tap Confirm.',
      };
    }
    final data = outcome.data ?? const <String, dynamic>{};
    if (jsonEncode(data).length > 8000) {
      return {'error': 'The result was too large. Ask the owner for something narrower.'};
    }
    return data;
  }

  // ── Proposals ─────────────────────────────────────────────────────────────

  Future<void> confirm(Proposal p) async {
    if (p.state != ProposalState.pending) return;
    p.state = ProposalState.running;
    notifyListeners();
    try {
      p.result = await p.apply();
      p.state = ProposalState.done;
      _event('confirmed', {'title': p.title, 'result': p.result});
      _history.add(Turn.user('[The owner confirmed: ${p.title}. Result: ${p.result}]'));
    } catch (e) {
      p.result = e.toString().split('\n').first;
      p.state = ProposalState.failed;
      _event('confirm_failed', {'title': p.title, 'error': p.result});
      _history.add(Turn.user('[Confirming "${p.title}" failed: ${p.result}]'));
    }
    notifyListeners();
  }

  void cancelProposal(Proposal p) {
    if (p.state != ProposalState.pending) return;
    p.state = ProposalState.cancelled;
    _event('cancelled', {'title': p.title});
    _history.add(Turn.user('[The owner cancelled: ${p.title}]'));
    notifyListeners();
  }

  // ── Stop / new day ────────────────────────────────────────────────────────

  void stop() {
    if (!busy) return;
    _stopped = true;
    llm.cancel();
    notifyListeners();
  }

  /// Each day starts a fresh chat (and the credits are a new day's too).
  Future<void> _resetIfNewDay() async {
    final today = utcDateString(_now());
    if (today == _chatDate) return;
    _chatDate = today;
    _history.clear();
    messages
      ..clear()
      ..add(const ChatMessage(ChatRole.note, 'New day, starting a fresh chat.'))
      ..add(ChatMessage(ChatRole.assistant, _opening()));
    await _refreshCredits();
  }

  // ── What is sent to the model ─────────────────────────────────────────────

  /// The owner's timezone and the current time there. It goes with the latest
  /// owner message, not in the system prompt, so everything before it stays
  /// identical from call to call (which lets the provider reuse its cache).
  String _context() {
    final t = _now().toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return "[Owner's timezone: $ownerTimezone. "
        'Now: ${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)} there.]';
  }

  /// When the credits reset (00:00 UTC), on the owner's clock, as HH:mm.
  String _resetTimeLocal() {
    final n = _now().toUtc();
    final reset = DateTime.utc(n.year, n.month, n.day + 1).toLocal();
    return '${reset.hour.toString().padLeft(2, '0')}:${reset.minute.toString().padLeft(2, '0')}';
  }

  List<ToolSpec> _toolSpecs() => [
        for (final a in _actions.values) ToolSpec(a.name, a.description, a.params),
        cannotHelp,
      ];

  /// The last [maxPromptsSent] messages. Older prompts keep only the owner's
  /// message and the final answer, not the actions' raw results.
  @visibleForTesting
  List<Turn> compactHistory() => _compact(_history);

  List<Turn> _compact(List<Turn> h) {
    final starts = [
      for (var i = 0; i < h.length; i++)
        if (h[i].role == 'user') i
    ];
    if (starts.isEmpty) return List.of(h);
    final latest = starts.last;
    final from = starts.length > maxPromptsSent
        ? starts[starts.length - maxPromptsSent]
        : 0;
    final current = starts.last;
    final out = <Turn>[];
    for (var i = from; i < h.length; i++) {
      final t = h[i];
      if (i == latest) {
        out.add(Turn.user('${t.text}\n${_context()}'));
      } else if (i >= current) {
        out.add(t);
      } else if (t.role == 'user' ||
          (t.role == 'model' && t.calls.isEmpty && (t.text ?? '').isNotEmpty)) {
        out.add(t);
      }
    }
    return out;
  }
}
