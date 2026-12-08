import 'package:cloud_firestore/cloud_firestore.dart';

/// Today's date in UTC as yyyy-MM-dd: the day key for credits and the chat, the
/// same for everyone. The Firestore rules compute the same value (utcDate).
String utcDateString(DateTime now) {
  final t = now.toUtc();
  return '${t.year.toString().padLeft(4, '0')}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';
}

/// How long the user lets their assistant chats be kept (AssistantLogs/{id}.chat_storage).
/// Today's chat is always kept, so it can continue; after that:
///  - verbose (the default when unset): everything for 90 days;
///  - error: only failed or declined requests, for 90 days;
///  - none: nothing.
/// The admin can set it in Firestore; the user changes it by asking the assistant.
/// The Firestore rules enforce the expiry (see firestore.rules, Messages).
enum ChatStorage {
  verbose,
  error,
  none;

  static ChatStorage parse(Object? v) =>
      ChatStorage.values.firstWhere((e) => e.name == v, orElse: () => ChatStorage.verbose);
}

/// One event of today's conversation (user, assistant, notice, proposal,
/// confirmed, error, ...).
class ChatEvent {
  final String kind;
  final Map<String, dynamic> data;
  final DateTime? at;
  const ChatEvent(this.kind, this.data, [this.at]);
}

/// Everything the assistant keeps per user, under AssistantLogs/{user}: the
/// chat_storage setting, today's credits (Dates/{day}), and today's chat, one doc
/// per event (Dates/{day}/Messages). Each event expires at its expireAt (a
/// Firestore TTL policy); the rules limit how long. A seam so tests need no Firebase.
abstract class AssistantStore {
  Future<ChatStorage> readChatStorage();
  Future<void> writeChatStorage(ChatStorage level);

  /// Model calls used today (one credit each).
  Future<int> usedToday();

  /// Uses one credit if fewer than [limit] are used; false if they are all gone.
  Future<bool> tryUse(int limit);

  /// Saves one event. Best effort: a failure must never affect the chat.
  Future<void> saveEvent(String kind, Map<String, dynamic> data, DateTime expireAt);

  /// Today's events, oldest first.
  Future<List<ChatEvent>> todayEvents();
}

class FirestoreAssistantStore implements AssistantStore {
  final String userId;
  final FirebaseFirestore _db;
  final DateTime Function() _now;

  FirestoreAssistantStore(this.userId, {FirebaseFirestore? db, DateTime Function()? now})
      : _db = db ?? FirebaseFirestore.instance,
        _now = now ?? DateTime.now;

  DocumentReference<Map<String, dynamic>> get _user => _db.collection('AssistantLogs').doc(userId);
  DocumentReference<Map<String, dynamic>> get _day =>
      _user.collection('Dates').doc(utcDateString(_now()));

  @override
  Future<ChatStorage> readChatStorage() async {
    try {
      return ChatStorage.parse((await _user.get()).data()?['chat_storage']);
    } catch (_) {
      return ChatStorage.verbose;
    }
  }

  @override
  Future<void> writeChatStorage(ChatStorage level) =>
      _user.set({'chat_storage': level.name}, SetOptions(merge: true));

  @override
  Future<int> usedToday() async =>
      ((await _day.get()).data()?['credits'] as num?)?.toInt() ?? 0;

  @override
  Future<bool> tryUse(int limit) => _db.runTransaction((tx) async {
        final snap = await tx.get(_day);
        final used = (snap.data()?['credits'] as num?)?.toInt() ?? 0;
        if (used >= limit) return false;
        snap.exists ? tx.update(_day, {'credits': used + 1}) : tx.set(_day, {'credits': 1});
        return true;
      });

  @override
  Future<void> saveEvent(String kind, Map<String, dynamic> data, DateTime expireAt) async {
    try {
      await _day.collection('Messages').add({
        'at': Timestamp.fromDate(_now()),
        'kind': kind,
        'data': data,
        'expireAt': Timestamp.fromDate(expireAt),
      });
    } catch (_) {}
  }

  @override
  Future<List<ChatEvent>> todayEvents() async {
    final snap = await _day.collection('Messages').orderBy('at').get();
    return [
      for (final d in snap.docs)
        ChatEvent(d['kind'] as String, Map<String, dynamic>.from(d['data'] as Map? ?? {}),
            (d['at'] as Timestamp?)?.toDate())
    ];
  }
}
