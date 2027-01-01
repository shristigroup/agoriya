import 'dart:async';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../core/theme/app_theme.dart';
import '../../services/notification_service.dart';
import '../../data/local/local_storage_service.dart';
import '../../data/repositories/firestore_repository.dart';
import '../../services/device_timezone.dart';
import 'assistant_config.dart';
import 'assistant_controller.dart';
import 'assistant_registry.dart';
import 'assistant_texts.dart';
import 'resources/privacy_resource.dart';
import 'resources/attendance_resource.dart';
import 'resources/member_resource.dart';
import 'resources/notification_resource.dart';
import 'resources/shift_resource.dart';
import 'assistant_data.dart';
import 'assistant_models.dart';
import 'assistant_store.dart';
import 'llm_client.dart';
import 'pick_place_screen.dart';

/// The AI assistant: a chat that can manage shifts and look at the
/// team. Reads run at once; every change shows a card to confirm.
class AssistantScreen extends StatefulWidget {
  const AssistantScreen({super.key});

  @override
  State<AssistantScreen> createState() => _AssistantScreenState();
}

class _AssistantScreenState extends State<AssistantScreen> with WidgetsBindingObserver {
  AssistantController? _c;
  String? _error;
  final _input = TextEditingController();
  final _scroll = ScrollController();
  Timer? _ticker;
  DateTime? _busySince;
  DateTime? _backgroundedAt;
  Timer? _nudge;
  int _seen = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _setup();
  }

  Future<void> _setup() async {
    final user = LocalStorageService.getUser();
    if (user == null || (user.code ?? '').isEmpty) {
      setState(() => _error = 'The assistant needs an organisation.');
      return;
    }
    if (!LocalStorageService.hasAiConsent(user.id)) {
      // Nothing is loaded or sent until they agree (Apple guideline 5.1.2(i)).
      await WidgetsBinding.instance.endOfFrame; // a dialog needs the screen built
      if (!mounted) return;
      if (await _askConsent() != true) {
        if (mounted) Navigator.of(context).pop();
        return;
      }
      await LocalStorageService.saveAiConsent(user.id);
    }
    final config = await AssistantConfig.load();
    if (!config.enabled) {
      if (mounted) setState(() => _error = 'The assistant is switched off for now.');
      return;
    }
    if (config.apiKey == null) {
      if (mounted) setState(() => _error = "The assistant isn't set up yet.");
      return;
    }
    final texts = await AssistantTexts.load();
    if (texts == null) {
      if (mounted) {
        setState(() => _error =
            "The assistant couldn't load its settings. Please try again later.");
      }
      return;
    }
    final zone = await DeviceTimezone.get() ?? 'UTC';
    // What this person may do, and how many credits they get.
    var me = user;
    var ownsCode = false;
    try {
      final repo = FirestoreRepository();
      me = await repo.getUserById(user.id) ?? user;
      ownsCode = (await repo.getOrgCode(user.code!))?.ownerId == user.id;
    } catch (_) {}
    final data = FirestoreAssistantData(me);
    final store = FirestoreAssistantStore(user.id);
    final level = await store.readChatStorage();
    // What the opening message suggests next depends on whether there are shifts yet.
    var hasShifts = true;
    if (ownsCode) {
      try {
        hasShifts = (await data.shifts()).isNotEmpty;
      } catch (_) {}
    }
    late final AssistantController controller;
    final built = buildAssistant([
      shiftResource(data, ownerTimezone: zone, pickOnMap: _pickOnMap, canEdit: ownsCode),
      memberResource(data, ownerId: user.id),
      attendanceResource(data),
      notificationResource(
          read: () => FirestoreRepository().getTeamNotifications(user.id),
          write: (level) => FirestoreRepository().setTeamNotifications(user.id, level)),
      privacyResource(store,
          current: () => controller.chatStorage, onChanged: (l) => controller.setChatStorage(l)),
    ], texts);
    controller = AssistantController(
      llm: GeminiClient(config.apiKey!),
      store: store,
      chatStorage: level,
      config: config.withDailyCredits(AssistantConfig.creditsFor(me.reportIds.length)),
      ownerTimezone: zone,
      actions: built.actions,
      systemPrompt: built.systemPrompt,
      openingMessage: texts.openingMessage,
      nextStep: texts.nextStep(owner: ownsCode, hasShifts: hasShifts),
      cannotHelp: ToolSpec(kCannotHelp, texts.cannotHelpDescription,
          {'reason': ParamSpec(ParamType.string, description: texts.cannotHelpReason)}),
    );
    await controller.init();
    _seen = controller.messages.length;
    controller.addListener(_onChange);
    if (!mounted) return;
    setState(() => _c = controller);
    // Open at the latest message.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _nudge?.cancel();
      final since = _backgroundedAt;
      _backgroundedAt = null;
      if (since != null) _c?.resumedAfter(DateTime.now().difference(since));
    } else {
      _backgroundedAt ??= DateTime.now();
    }
  }

  /// A reply or a card to confirm arrived while the app is in the background:
  /// if the owner has not come back after 5 seconds, say so with a notification
  /// (only works while the OS still lets the app run).
  void _maybeNudge(AssistantController c) {
    final fresh = c.messages.length > _seen &&
        c.messages.skip(_seen).any((m) => m.role == ChatRole.assistant);
    _seen = c.messages.length;
    if (!fresh || _backgroundedAt == null) return;
    _nudge?.cancel();
    final needsConfirm = c.messages.any((m) => m.proposal?.state == ProposalState.pending);
    _nudge = Timer(const Duration(seconds: 5), () {
      if (_backgroundedAt == null) return;
      NotificationService.showLocal(
          'Track Bot',
          needsConfirm ? 'A change is waiting for your confirmation.' : 'Your assistant replied.',
          {'type': 'assistant'});
    });
  }

  Future<LatLng?> _pickOnMap() async => mounted
      ? Navigator.of(context)
          .push<LatLng>(MaterialPageRoute(builder: (_) => const PickPlaceScreen()))
      : null;

  Future<bool?> _askConsent() => showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('Before you use Track Bot'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text(
                  "Track Bot uses Google's Gemini AI. What you type, and the team "
                  'information it looks up to answer you (such as names, shifts, attendance '
                  'and places), is sent to Google. Place searches go to OpenStreetMap.\n\n'
                  'Do you agree?'),
              TextButton(
                onPressed: () => launchUrl(Uri.parse('https://tf.shristigroup.com/privacy/'),
                    mode: LaunchMode.externalApplication),
                child: const Text('Privacy Policy'),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Agree')),
          ],
        ),
      );

  void _onChange() {
    final c = _c;
    if (c == null || !mounted) return;
    _maybeNudge(c);
    if (c.busy && _ticker == null) {
      _busySince = DateTime.now();
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    } else if (!c.busy) {
      _ticker?.cancel();
      _ticker = null;
    }
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(_scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nudge?.cancel();
    _ticker?.cancel();
    _c?.removeListener(_onChange);
    _c?.stop();
    _c?.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _send() {
    final text = _input.text;
    if (text.trim().isEmpty) return;
    _input.clear();
    _c?.send(text);
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      backgroundColor: AppTheme.surface,
      appBar: AppBar(
        title: const Text('Track Bot'),
        actions: [
          if (c?.creditsLeft != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Text('${c!.creditsLeft} credits',
                    style: AppTheme.sora(12, color: Colors.white70)),
              ),
            ),
        ],
      ),
      body: _error != null
          ? Center(child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(_error!, textAlign: TextAlign.center,
                  style: AppTheme.sora(14, color: AppTheme.textSecondary))))
          : c == null
              ? const Center(child: CircularProgressIndicator(color: AppTheme.primary))
              : Column(
                  children: [
                    Expanded(
                      child: ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                        itemCount: c.messages.length,
                        itemBuilder: (_, i) => _bubble(c, c.messages[i]),
                      ),
                    ),
                    if (c.busy) _workingBar(c),
                    _inputBar(c),
                  ],
                ),
    );
  }

  Widget _workingBar(AssistantController c) {
    final secs = _busySince == null ? 0 : DateTime.now().difference(_busySince!).inSeconds;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Row(
        children: [
          const SizedBox(
              width: 14, height: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: AppTheme.primary)),
          const SizedBox(width: 8),
          Text('Working… ${secs}s',
              style: AppTheme.sora(12, color: AppTheme.textSecondary)),
        ],
      ),
    );
  }

  Widget _inputBar(AssistantController c) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: _input,
                    minLines: 1,
                    maxLines: 4,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _send(),
                    decoration: InputDecoration(
                      hintText: 'Ask or tell me what to do',
                      filled: true,
                      fillColor: Colors.white,
                      contentPadding:
                          const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                c.busy
                    ? IconButton.filled(
                        onPressed: c.stop,
                        tooltip: 'Stop',
                        style: IconButton.styleFrom(backgroundColor: AppTheme.error),
                        icon: const Icon(Icons.stop_rounded),
                      )
                    : IconButton.filled(
                        onPressed: _send,
                        tooltip: 'Send',
                        icon: const Icon(Icons.send_rounded),
                      ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('AI can make mistakes. Check each card before you confirm.',
                  style: AppTheme.sora(10, color: AppTheme.textHint)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bubble(AssistantController c, ChatMessage m) {
    if (m.proposal != null) return _proposalCard(c, m.proposal!);
    if (m.role == ChatRole.note) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: Text(m.text, style: AppTheme.sora(11, color: AppTheme.textHint)),
        ),
      );
    }
    final mine = m.role == ChatRole.user;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.82),
        decoration: BoxDecoration(
          color: mine ? AppTheme.primary : Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        child: SelectableText(
          m.text,
          style: AppTheme.sora(14, color: mine ? Colors.white : AppTheme.textPrimary),
        ),
      ),
    );
  }

  Widget _proposalCard(AssistantController c, Proposal p) {
    final done = p.state == ProposalState.done;
    final failed = p.state == ProposalState.failed;
    final danger = p.destructive && p.state == ProposalState.pending;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
            color: failed || danger
                ? AppTheme.error
                : (done ? AppTheme.punchIn : AppTheme.primary.withOpacity(0.4))),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(p.title,
                style: AppTheme.sora(14,
                    weight: FontWeight.w700,
                    color: danger ? AppTheme.error : AppTheme.textPrimary)),
            const SizedBox(height: 6),
            for (final line in p.lines)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: SelectableText(line, style: AppTheme.sora(12, color: AppTheme.textSecondary)),
              ),
            for (final link in p.links.entries)
              TextButton.icon(
                onPressed: () =>
                    launchUrl(Uri.parse(link.value), mode: LaunchMode.externalApplication),
                icon: const Icon(Icons.map_outlined, size: 18),
                label: Text(link.key),
              ),
            const SizedBox(height: 10),
            if (p.apply != null) switch (p.state) {
              ProposalState.pending => Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(onPressed: () => c.cancelProposal(p), child: const Text('Cancel')),
                    const SizedBox(width: 6),
                    ElevatedButton(
                      // A card that carries on by itself waits for the reply in progress.
                      onPressed: p.resume && c.busy ? null : () => c.confirm(p),
                      style: p.destructive
                          ? ElevatedButton.styleFrom(
                              backgroundColor: AppTheme.error, foregroundColor: Colors.white)
                          : null,
                      child: Text(p.confirmLabel ?? (p.destructive ? 'Delete permanently' : 'Confirm')),
                    ),
                  ],
                ),
              ProposalState.running => const LinearProgressIndicator(color: AppTheme.primary),
              ProposalState.done => Text(p.resume ? 'Done.' : 'Done. ${p.result ?? ''}',
                  style: AppTheme.sora(12, weight: FontWeight.w600, color: AppTheme.punchIn)),
              ProposalState.cancelled =>
                Text('Cancelled', style: AppTheme.sora(12, color: AppTheme.textHint)),
              ProposalState.failed => Text('Failed: ${p.result ?? ''}',
                  style: AppTheme.sora(12, weight: FontWeight.w600, color: AppTheme.error)),
            },
          ],
        ),
      ),
    );
  }
}
