import 'package:cloud_firestore/cloud_firestore.dart';
import 'utc_date.dart';

/// The full conversation, one event at a time, saved only while the user's
/// chat_storage is verbose (AssistantLog/{user}/Dates/{day}/Messages). The app
/// can write these but never read them; only the admin does. Each expires after
/// [retention] (a Firestore TTL policy on expireAt deletes it).
abstract class ChatLog {
  /// Saves one event. Best effort: a failure must never affect the chat.
  Future<void> event(String kind, Map<String, dynamic> data);
}

class FirestoreChatLog implements ChatLog {
  static const Duration retention = Duration(days: 90);

  final String userId;
  final FirebaseFirestore _db;
  final DateTime Function() _now;

  FirestoreChatLog(this.userId, {FirebaseFirestore? db, DateTime Function()? now})
      : _db = db ?? FirebaseFirestore.instance,
        _now = now ?? DateTime.now;

  @override
  Future<void> event(String kind, Map<String, dynamic> data) async {
    try {
      final now = _now();
      await _db
          .collection('AssistantLog')
          .doc(userId)
          .collection('Dates')
          .doc(utcDateString(now))
          .collection('Messages')
          .add({
        'at': Timestamp.fromDate(now),
        'kind': kind,
        'data': data,
        'expireAt': Timestamp.fromDate(now.add(retention)),
      });
    } catch (_) {}
  }
}
