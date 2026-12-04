import 'package:cloud_firestore/cloud_firestore.dart';
import 'utc_date.dart';

/// One event of today's conversation (user, assistant, notice, proposal,
/// confirmed, error, ...).
class ChatEvent {
  final String kind;
  final Map<String, dynamic> data;
  const ChatEvent(this.kind, this.data);
}

/// Today's conversation, one doc per event, at
/// AssistantLogs/{user}/Dates/{day}/Messages. The chat is rebuilt from it when
/// the assistant opens. Each event expires at [expireAt] (a Firestore TTL
/// policy on that field); how long depends on the user's chat_storage, which
/// the Firestore rules enforce.
abstract class ChatLog {
  /// Saves one event. Best effort: a failure must never affect the chat.
  Future<void> event(String kind, Map<String, dynamic> data, DateTime expireAt);

  /// Today's events, oldest first.
  Future<List<ChatEvent>> today();
}

class FirestoreChatLog implements ChatLog {
  final String userId;
  final FirebaseFirestore _db;
  final DateTime Function() _now;

  FirestoreChatLog(this.userId, {FirebaseFirestore? db, DateTime Function()? now})
      : _db = db ?? FirebaseFirestore.instance,
        _now = now ?? DateTime.now;

  CollectionReference<Map<String, dynamic>> get _messages => _db
      .collection('AssistantLogs')
      .doc(userId)
      .collection('Dates')
      .doc(utcDateString(_now()))
      .collection('Messages');

  @override
  Future<void> event(String kind, Map<String, dynamic> data, DateTime expireAt) async {
    try {
      await _messages.add({
        'at': Timestamp.fromDate(_now()),
        'kind': kind,
        'data': data,
        'expireAt': Timestamp.fromDate(expireAt),
      });
    } catch (_) {}
  }

  @override
  Future<List<ChatEvent>> today() async {
    final snap = await _messages.orderBy('at').get();
    return [
      for (final d in snap.docs)
        ChatEvent(d['kind'] as String, Map<String, dynamic>.from(d['data'] as Map? ?? {}))
    ];
  }
}
