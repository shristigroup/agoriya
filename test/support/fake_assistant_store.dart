import 'package:agoriya/features/assistant/assistant_store.dart';

class FakeStore implements AssistantStore {
  int used;
  ChatStorage level;
  FakeStore([this.used = 0, this.level = ChatStorage.verbose]);

  final List<String> kinds = [];
  final List<Map<String, dynamic>> events = [];
  final List<DateTime> expiries = [];

  /// What was saved earlier today (returned when the chat opens).
  List<ChatEvent> earlier = [];

  @override
  Future<ChatStorage> readChatStorage() async => level;
  @override
  Future<void> writeChatStorage(ChatStorage l) async => level = l;
  @override
  Future<int> usedToday() async => used;
  @override
  Future<bool> tryUse(int limit) async {
    if (used >= limit) return false;
    used++;
    return true;
  }

  @override
  Future<void> saveEvent(String kind, Map<String, dynamic> data, DateTime expireAt) async {
    kinds.add(kind);
    events.add({'kind': kind, ...data});
    expiries.add(expireAt);
  }

  @override
  Future<List<ChatEvent>> todayEvents() async => earlier;

  /// The failed or declined requests saved.
  List<Map<String, dynamic>> get failures =>
      events.where((e) => ['error', 'declined', 'too_many_steps'].contains(e['kind'])).toList();
}
