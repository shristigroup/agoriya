import 'package:cloud_firestore/cloud_firestore.dart';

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

  static ChatStorage parse(Object? v) => ChatStorage.values.firstWhere(
        (e) => e.name == v,
        orElse: () => ChatStorage.verbose,
      );
}

abstract class ChatStorageSettings {
  Future<ChatStorage> read();
  Future<void> write(ChatStorage level);
}

class FirestoreChatStorageSettings implements ChatStorageSettings {
  final String userId;
  final FirebaseFirestore _db;
  FirestoreChatStorageSettings(this.userId, [FirebaseFirestore? db])
      : _db = db ?? FirebaseFirestore.instance;

  @override
  Future<ChatStorage> read() async {
    try {
      final snap = await _db.collection('AssistantLogs').doc(userId).get();
      return ChatStorage.parse(snap.data()?['chat_storage']);
    } catch (_) {
      return ChatStorage.verbose;
    }
  }

  @override
  Future<void> write(ChatStorage level) =>
      _db
          .collection('AssistantLogs')
          .doc(userId)
          .set({'chat_storage': level.name}, SetOptions(merge: true));
}
