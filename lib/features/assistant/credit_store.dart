import 'package:cloud_firestore/cloud_firestore.dart';
import 'utc_date.dart';

/// Today's AI credits (one per model call), stored at
/// AssistantLogs/{userId}/Dates/{day};
/// Firestore rules enforce the limit, so this is only the friendly layer.
abstract class CreditStore {
  Future<int> usedToday();

  /// Uses one credit if fewer than [limit] are used; false if the day's
  /// credits are all gone.
  Future<bool> tryUse(int limit);

}

class FirestoreCreditStore implements CreditStore {
  final String userId;
  final FirebaseFirestore _db;
  final DateTime Function() _now;

  FirestoreCreditStore(this.userId,
      {FirebaseFirestore? db, DateTime Function()? now})
      : _db = db ?? FirebaseFirestore.instance,
        _now = now ?? DateTime.now;

  DocumentReference<Map<String, dynamic>> get _doc => _db
      .collection('AssistantLogs')
      .doc(userId)
      .collection('Dates')
      .doc(utcDateString(_now()));

  @override
  Future<int> usedToday() async {
    final snap = await _doc.get();
    return (snap.data()?['credits'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<bool> tryUse(int limit) => _db.runTransaction((tx) async {
        final snap = await tx.get(_doc);
        final used = (snap.data()?['credits'] as num?)?.toInt() ?? 0;
        if (used >= limit) return false;
        if (snap.exists) {
          tx.update(_doc, {'credits': used + 1});
        } else {
          tx.set(_doc, {'credits': 1});
        }
        return true;
      });
}
