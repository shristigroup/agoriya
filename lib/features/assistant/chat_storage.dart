import 'package:cloud_firestore/cloud_firestore.dart';

/// What is saved of a user's chats with the assistant (Users/{id}.chat_storage):
/// verbose saves everything (the default when the field is missing), error only
/// requests that failed or could not be handled, none saves nothing. The admin
/// can set it in Firestore; the user changes it by asking the assistant. The
/// Firestore rules enforce it (see firestore.rules, chatStorage).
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
      final snap = await _db.collection('Users').doc(userId).get();
      return ChatStorage.parse(snap.data()?['chat_storage']);
    } catch (_) {
      return ChatStorage.verbose;
    }
  }

  @override
  Future<void> write(ChatStorage level) =>
      _db.collection('Users').doc(userId).update({'chat_storage': level.name});
}
