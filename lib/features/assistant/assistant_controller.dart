import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../../core/utils/app_utils.dart';
import 'assistant_config.dart';
import 'assistant_models.dart';
import 'assistant_store.dart';
import 'llm_client.dart';

/// Runs the conversation: calls the model, runs the actions it asks for,
/// counts credits, and keeps the limits (calls per prompt, timeouts, Stop).
class AssistantController extends ChangeNotifier {
  AssistantController({
    required this.llm,
    required this.config,
    required List<AssistantAction> actions,
    required this.systemPrompt,
    required this.openingMessage,
    this.nextStep = '',
    required this.cannotHelp,
    required this.store,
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

  /// Fills {next_step} in the opening message (see AssistantTexts.nextStep).
  final String nextStep;
  final ToolSpec cannotHelp;

  /// Where verbose chats are saved, and what the user lets be saved. The opening
  /// message can show the level with the token {chat_storage}.
  final AssistantStore store;
  ChatStorage chatStorage;

  final LlmClient llm;
  final AssistantConfig config;
  final Map<String, AssistantAction> _actions;
  final DateTime Function() _now;

  final List<ChatMessage> messages = [];
  final List<Turn> _history = [];
  bool busy = false;
  int? creditsLeft;
  late String _chatDate;
  bool _stopped = false;
  bool _interrupted = false;
  int _usedThisPrompt = 0;
  final List<String> _toolsThisPrompt = [];
  /// Cards proposed while answering; they are shown after the model's text.
  final List<Proposal> _cards = [];

  String _opening() => openingMessage
      .replaceAll('{chat_storage}', chatStorage.name)
      .replaceAll('{next_step}', nextStep)
      .trim();

  /// Shows the opening message and saves it with the rest of the day's chat, so the
  /// model knows what "yes please" answers and the logs show what the owner saw.
  void _showOpening() {
    final text = _opening();
    messages.add(ChatMessage(ChatRole.assistant, text));
    _history.add(Turn.user('[Opening message, already shown to the owner: $text]'));
    _event('opening', {'text': text});
  }

  /// Called when the user changes their chat storage setting.
  void setChatStorage(ChatStorage level) {
    chatStorage = level;
    messages.add(ChatMessage(ChatRole.note, 'Chat storage is now ${level.name}.'));
    notifyListeners();
  }

  static const _failureKinds = {'error', 'declined', 'too_many_steps'};
  static const Duration retention = Duration(days: 90);

  /// Saves an event of the conversation. Today's events are always saved (the chat
  /// is rebuilt from them); how long they are kept follows the user's chat storage.
  void _event(String kind, Map<String, dynamic> data) {
    final n = _now().toUtc();
    final keepLong = chatStorage == ChatStorage.verbose ||
        (chatStorage == ChatStorage.error && _failureKinds.contains(kind));
    final expireAt = keepLong ? n.add(retention) : DateTime.utc(n.year, n.month, n.day + 1);
    // ignore: unawaited_futures
    store.saveEvent(kind, data, expireAt);
  }

  Future<void> init() async {
    messages.clear();
    await _refreshCredits();
    await _restore();
    if (messages.isEmpty) _showOpening();
    notifyListeners();
  }

  /// Rebuilds today's chat from what was saved: the messages shown, and the
  /// history the model gets (so a notice, or an earlier question, still counts).
  Future<void> _restore() async {
    try {
      for (final e in await store.todayEvents()) {
        final text = e.data['text']?.toString() ?? '';
        final title = e.data['title']?.toString() ?? '';
        switch (e.kind) {
          case 'user':
            messages.add(ChatMessage(ChatRole.user, text));
            _history.add(Turn.user(text));
          case 'assistant':
            messages.add(ChatMessage(ChatRole.assistant, text));
            final last = _history.isEmpty ? null : _history.last;
            if (last != null && last.role == 'model') _history.removeLast();
            _history.add(Turn.model(text: last?.role == 'model' ? '${last!.text}\n$text' : text));
          case 'opening':
            messages.add(ChatMessage(ChatRole.assistant, text));
            _history.add(Turn.user('[Opening message, already shown to the owner: $text]'));
          case 'notice':
            if (e.at != null) messages.add(ChatMessage(ChatRole.note, AppUtils.formatTime(e.at!)));
            messages.add(ChatMessage(ChatRole.assistant, text));
            _history.add(Turn.user('[Notice from the system, already shown to the owner: $text]'));
          case 'proposal':
            messages.add(ChatMessage(ChatRole.note, 'Proposed: $title'));
          case 'confirmed':
            messages.add(ChatMessage(ChatRole.note, 'Confirmed: $title'));
            _history.add(Turn.user('[The owner confirmed: $title. Result: ${e.data['result']}]'));
          case 'confirm_failed':
            messages.add(ChatMessage(ChatRole.note, 'Failed: $title'));
            _history.add(Turn.user('[Confirming "$title" failed: ${e.data['error']}]'));
          case 'cancelled':
            messages.add(ChatMessage(ChatRole.note, 'Cancelled: $title'));
            _history.add(Turn.user('[The owner cancelled: $title]'));
        }
      }
    } catch (_) {}
  }

  /// The app came back to the foreground after [away]. A call that was running
  /// while the phone had the app suspended cannot be trusted to finish.
  void resumedAfter(Duration away) {
    if (busy && away.inSeconds >= config.callTimeoutSeconds) {
      _interrupted = true;
      llm.cancel();
    }
  }

  Future<void> _refreshCredits() async {
    try {
      final used = await store.usedToday();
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
    await _answer(text);
  }

  /// Gets the model's answer to what is now at the end of the history.
  Future<void> _answer(String userText) async {
    busy = true;
    _stopped = false;
    _interrupted = false;
    _usedThisPrompt = 0;
    _toolsThisPrompt.clear();
    notifyListeners();
    final afterUser = _history.length;
    try {
      await _run(userText, afterUser);
    } finally {
      busy = false;
      for (final p in _cards) {
        _event('proposal', {'title': p.title, 'lines': p.lines});
        messages.add(ChatMessage(ChatRole.assistant, '', proposal: p));
      }
      _cards.clear();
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

  /// Records a request that failed or could not be handled (kind: declined | error |
  /// too_many_steps). At the error level these are the only events kept long.
  void _logUnhandled(String kind, String userText, [String? reason]) => _event(kind, {
        'text': userText.length > 100 ? userText.substring(0, 100) : userText,
        if (reason != null) 'reason': reason.length > 100 ? reason.substring(0, 100) : reason,
        if (_toolsThisPrompt.isNotEmpty) 'tools': List<String>.from(_toolsThisPrompt),
      });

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
        _logUnhandled('error', userText, 'prompt_timeout');
        return;
      }
      if (calls >= config.maxCallsPerPrompt) {
        _truncate(afterUser);
        _say('That needs too many steps. Try a narrower question.');
        _logUnhandled('too_many_steps', userText);
        return;
      }

      bool allowed;
      try {
        allowed = await store.tryUse(config.dailyCredits);
      } catch (_) {
        _truncate(afterUser);
        _say('I could not check your credits. Please try again.');
        return;
      }
      if (!allowed) {
        creditsLeft = 0;
        _truncate(afterUser);
        final reset = _localTimeOfUtcHour(0);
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
        _logUnhandled('error', userText, 'call_timeout');
        return;
      } on QuotaExceeded catch (q) {
        _truncate(afterUser);
        _say(_quotaMessage(q));
        _logUnhandled('error', userText, q.toString());
        return;
      } catch (e) {
        _truncate(afterUser);
        if (_stopped) {
          _say('Stopped.');
          return;
        }
        if (_interrupted) {
          _say('That was interrupted while the app was in the background. Please ask again.');
          return;
        }
        _say("I couldn't reach the AI service. Please try again in a moment.");
        _logUnhandled('error', userText, e.toString());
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
      _logUnhandled('declined', userText, call.args['reason']?.toString());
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
      _cards.add(proposal);
      if (proposal.apply == null) {
        return {'status': 'shown', 'note': 'The owner can now see it on a card. You are not given its contents.'};
      }
      return {
        'status': 'proposed',
        'note': 'Shown to the owner with ${proposal.confirmLabel ?? 'Confirm'} and Cancel buttons. '
            'Nothing has changed yet. Tell the owner in one short sentence to review it and tap '
            '${proposal.confirmLabel ?? 'Confirm'}. The card is the next step, so do not suggest another one.',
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
      final result = await p.apply!();
      if (result == null) {
        p.state = ProposalState.pending;
        notifyListeners();
        return;
      }
      p.result = result;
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
    if (p.resume && p.state == ProposalState.done && !busy) await _answer(p.title);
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
      ..add(const ChatMessage(ChatRole.note, 'New day, starting a fresh chat.'));
    _showOpening();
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

  /// The next time it is [hour]:00 UTC, on the owner's clock, as HH:mm.
  String _localTimeOfUtcHour(int hour) {
    final n = _now().toUtc();
    var at = DateTime.utc(n.year, n.month, n.day, hour);
    if (!at.isAfter(n)) at = at.add(const Duration(days: 1));
    final t = at.toLocal();
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  /// Gemini's daily quotas reset at midnight US Pacific time, which has always
  /// passed by 08:00 UTC.
  String _quotaMessage(QuotaExceeded q) {
    if (q.daily) {
      return "Track Bot's free AI quota for today is used up. You can resume after "
          '${_localTimeOfUtcHour(8)} your time. If you would like to use your own Gemini '
          'API key instead, write to developer@shristigroup.com.';
    }
    final s = q.retryAfter.inSeconds;
    final wait = s <= 90
        ? 'a minute'
        : s < 5400
            ? 'about ${(s / 60).ceil()} minutes'
            : 'about ${(s / 3600).ceil()} hours';
    return "Track Bot's free AI quota is used up for now. You can resume in $wait.";
  }

  List<ToolSpec> _toolSpecs() => [..._actions.values, cannotHelp];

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
