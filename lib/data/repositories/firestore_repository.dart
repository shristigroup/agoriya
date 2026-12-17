import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'dart:io';
import '../../core/constants/app_constants.dart';
import '../models/user_model.dart';
import '../models/org_code_model.dart';
import '../models/tracking_model.dart';
import '../models/visit_model.dart';
import '../models/location_model.dart';
import '../models/monthly_summary_model.dart';

/// Thrown when a Firestore document write fails because the document
/// exceeded the 1 MiB size limit. Firestore itself only surfaces this as a
/// generic `invalid-argument` FirebaseException — this wraps that specific
/// case (detected via [_isDocumentSizeLimitError]) so callers can catch it
/// distinctly instead of string-matching error messages themselves.
class FirestoreDocumentSizeLimitException implements Exception {
  final String message;
  FirestoreDocumentSizeLimitException(this.message);
  @override
  String toString() => 'FirestoreDocumentSizeLimitException: $message';
}

/// A Cloud Function answered with a status a second try can fix: 429 or 5xx,
/// for example while a new instance is still starting. See [_retryOnce].
class _ServerBusyException implements Exception {
  final String message;
  _ServerBusyException(this.message);
  @override
  String toString() => message;
}

/// Runs [call], and once more after a short pause if it failed in a way a second
/// try can fix: no answer in time, a dropped connection, or [_ServerBusyException].
/// Only for calls that are safe to repeat (the lookups below only read). Any other
/// failure, such as a 4xx answer, is thrown at once.
Future<T> _retryOnce<T>(Future<T> Function() call) async {
  try {
    return await call();
  } on TimeoutException {
    // fall through to the second try
  } on SocketException {
  } on http.ClientException {
  } on _ServerBusyException {
  }
  await Future<void>.delayed(const Duration(milliseconds: 800));
  return call();
}

/// How long a write the user is waiting on may take. Firestore queues writes
/// made while offline and only completes their future once the server has
/// acknowledged them, so without a limit an offline write waits forever.
const Duration kUserWaitingWriteTimeout = Duration(seconds: 20);

/// autoClosedReason the watchdog writes (functions/index.js); the only close a
/// wake-up may undo.
const String kAutoClosedNoLocation = 'no_location_data';

/// The final locations write is the whole points array (tens of KB), so it
/// gets longer on a slow connection.
const Duration kLocationsWriteTimeout = Duration(seconds: 30);

bool _isDocumentSizeLimitError(FirebaseException e) {
  final msg = e.message?.toLowerCase() ?? '';
  return e.code == 'invalid-argument' &&
      (msg.contains('size') || msg.contains('byte') || msg.contains('exceeds'));
}

class FirestoreRepository {
  final FirebaseFirestore _db = FirebaseFirestore.instance;
  final FirebaseStorage _storage = FirebaseStorage.instance;

  // ─── Users ───────────────────────────────────────────────────────────────
  CollectionReference get _users =>
      _db.collection(AppConstants.usersCollection);

  Future<List<UserModel>> getAllUsers() async {
    final snap = await _users.get();
    return snap.docs.map((d) => UserModel.fromFirestore(d)).toList();
  }

  Future<List<UserModel>> getUsersByManagerId(String managerId) async {
    final snap =
        await _users.where('managerId', isEqualTo: managerId).get();
    return snap.docs.map((d) => UserModel.fromFirestore(d)).toList();
  }

  /// Returns null ONLY when the server says there is no such user. Network
  /// errors, timeouts and non-200 responses throw — callers must not mistake a
  /// failed lookup for "new user" (that would create a duplicate account).
  ///
  /// Tried twice (see [_retryOnce]): the function can be cold after a quiet
  /// period, and a first request may time out while its instance starts.
  Future<UserModel?> getUserByPhone(String phone) async {
    final idToken = await FirebaseAuth.instance.currentUser?.getIdToken();
    if (idToken == null) throw Exception('Not signed in');
    final uri = Uri.parse(
      'https://asia-south1-agoriya-app.cloudfunctions.net/getUserByPhone',
    );
    final response = await _retryOnce(() async {
      final r = await http
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $idToken',
            },
            body: jsonEncode({'phoneNumber': phone}),
          )
          .timeout(const Duration(seconds: 10));
      if (r.statusCode == 429 || r.statusCode >= 500) {
        throw _ServerBusyException('getUserByPhone failed (${r.statusCode})');
      }
      return r;
    });
    if (response.statusCode != 200) {
      throw Exception('getUserByPhone failed (${response.statusCode})');
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    if (body['user'] == null) return null;
    final data = body['user'] as Map<String, dynamic>;
    return UserModel(
      id: data['id'] as String,
      uid: data['uid'] as String? ?? '',
      firstName: data['firstName'] as String? ?? '',
      lastName: data['lastName'] as String? ?? '',
      phoneNumber: data['phoneNumber'] as String? ?? '',
      managerId: data['managerId'] as String?,
      reports: Map<String, dynamic>.from(data['reports'] ?? {}),
      code: data['code'] as String?,
    );
  }

  /// Whether the watchdog skips this user, so no heartbeat is needed. A failed
  /// read counts as "not disabled": better a spare heartbeat than a failed
  /// punch-in.
  Future<bool> isAutoPunchOutDisabled(String userId) async {
    try {
      final doc = await _users.doc(userId).get();
      return (doc.data() as Map<String, dynamic>?)?['autoPunchOutDisabled'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<UserModel?> getUserById(String userId) async {
    final doc = await _users.doc(userId).get();
    if (!doc.exists) return null;
    return UserModel.fromFirestore(doc);
  }

  Future<void> createOrUpdateUser(UserModel user) async {
    await _users.doc(user.id).set(user.toFirestore(), SetOptions(merge: true));
  }

  // ─── Tracking ─────────────────────────────────────────────────────────────
  CollectionReference _trackingCol(String userId) =>
      _users.doc(userId).collection(AppConstants.trackingCollection);

  DocumentReference _trackingDoc(String userId, String trackingId) =>
      _trackingCol(userId).doc(trackingId);

  /// Returns the most recent open (no stopTime) Tracking doc, or null.
  Future<TrackingModel?> getActiveTracking(String userId) async {
    final snap = await _trackingCol(userId)
        .where('stopTime', isNull: true)
        .orderBy('startTime', descending: true)
        .limit(1)
        .get();
    if (snap.docs.isEmpty) return null;
    return TrackingModel.fromFirestore(snap.docs.first);
  }

  /// Returns the latest Tracking doc regardless of active state.
  Future<TrackingModel?> getLatestTracking(String userId) async {
    final snap = await _trackingCol(userId)
        .orderBy('startTime', descending: true)
        .limit(1)
        .get();
    if (snap.docs.isEmpty) return null;
    return TrackingModel.fromFirestore(snap.docs.first);
  }

  Future<TrackingModel?> getTrackingById(
      String userId, String trackingId) async {
    final doc = await _trackingDoc(userId, trackingId).get();
    if (!doc.exists) return null;
    return TrackingModel.fromFirestore(doc);
  }

  /// Creates a new Tracking doc. Fetches the most recent doc (no composite
  /// index needed — single-field orderBy) and closes it if still open, ensuring
  /// there is never more than one active session.
  Future<void> createTracking(String userId, TrackingModel tracking) async {
    final latest = await getLatestTracking(userId);
    if (latest != null && latest.isActive && latest.id != tracking.id) {
      await _trackingDoc(userId, latest.id).update({
        'stopTime': Timestamp.fromDate(DateTime.now()),
        'isPunchedIn': false,
      });
    }
    await _trackingDoc(userId, tracking.id).set(tracking.toFirestore());
  }

  /// Sets stopTime on the Tracking doc (punch-out).
  ///
  /// A transaction, not an update: an update made offline is queued and lands
  /// later, even after the user was told it failed. A transaction queues
  /// nothing, so when it throws, nothing was written.
  Future<void> closeTracking(
      String userId, String trackingId, DateTime stopTime,
      {String? reason, Map<String, dynamic>? anomaly}) async {
    final ref = _trackingDoc(userId, trackingId);
    try {
      await _db.runTransaction((tx) async {
        final snap = await tx.get(ref);
        if (!snap.exists) throw StateError('Tracking $trackingId not found');
        tx.update(ref, {
          'stopTime': Timestamp.fromDate(stopTime),
          'isPunchedIn': false,
          // A user's own punch-out of a session the watchdog had closed makes
          // it a manual one: it must not be reopened by the server.
          'autoClosedReason': FieldValue.delete(),
          'autoClosedDetail': FieldValue.delete(),
          if (reason != null) 'punchOutReason': reason,
          if (anomaly != null) 'punchOutAnomaly': anomaly,
        });
      }, timeout: kUserWaitingWriteTimeout);
    } on FirebaseException catch (e) {
      if (_isDocumentSizeLimitError(e)) {
        throw FirestoreDocumentSizeLimitException(
            e.message ?? 'Document size limit exceeded');
      }
      rethrow;
    }
  }

  /// Punch-out write for when the doc has already hit (or just hit) the
  /// size limit: reads the doc, drops the last location entry to free up
  /// space, then writes stopTime in the same update — so punch-out can
  /// still succeed even though the locations array is at capacity.
  Future<void> closeTrackingFreeingSpace(
      String userId, String trackingId, DateTime stopTime,
      {String? reason, Map<String, dynamic>? anomaly}) async {
    final ref = _trackingDoc(userId, trackingId);
    await _db.runTransaction((tx) async {
      final doc = await tx.get(ref);
      final data = doc.data() as Map<String, dynamic>?;
      final locations =
          List<Map<String, dynamic>>.from(data?['locations'] as List? ?? []);
      if (locations.isNotEmpty) locations.removeLast();

      tx.update(ref, {
        'locations': locations,
        'stopTime': Timestamp.fromDate(stopTime),
        'isPunchedIn': false,
        'autoClosedReason': FieldValue.delete(),
        'autoClosedDetail': FieldValue.delete(),
        if (reason != null) 'punchOutReason': reason,
        if (anomaly != null) 'punchOutAnomaly': anomaly,
      });
    }, timeout: kUserWaitingWriteTimeout);
  }

  /// Reopens a closed session — the one resume write (a transaction, like
  /// [closeTracking]). True when the session is open afterwards; false when
  /// [onlyIfAutoClosed] is set and it was closed any other way, so a user's own
  /// punch-out is never undone for them.
  Future<bool> resumeTracking(String userId, String trackingId,
      {bool onlyIfAutoClosed = false}) async {
    final ref = _trackingDoc(userId, trackingId);
    return _db.runTransaction((tx) async {
      final snap = await tx.get(ref);
      if (!snap.exists) throw StateError('Tracking $trackingId not found');
      final data = snap.data() as Map<String, dynamic>;
      if (data['stopTime'] == null) return true;
      if (onlyIfAutoClosed && data['autoClosedReason'] != kAutoClosedNoLocation) {
        return false;
      }
      tx.update(ref, {
        'stopTime': FieldValue.delete(),
        'isPunchedIn': true,
        'autoClosedReason': FieldValue.delete(),
        'autoClosedDetail': FieldValue.delete(),
      });
      return true;
    }, timeout: kUserWaitingWriteTimeout);
  }

  /// Overwrites the full locations array and distance on the Tracking doc.
  /// Used for both movement batches and stationary-only flushes (where
  /// allLocations == finalLocations with an updated last-point durationSeconds).
  Future<void> writeLocations(
    String userId,
    String trackingId,
    List<LocationPoint> allLocations,
    double distanceKm,
  ) async {
    print('[FirestoreRepo] writeLocations → ${allLocations.length} points, '
        '${distanceKm.toStringAsFixed(3)} km | trackingId=$trackingId');
    try {
      await _trackingDoc(userId, trackingId).update({
        'locations': allLocations.map((p) => p.toFirestore()).toList(),
        'distance': distanceKm,
        'lastBatchSyncedAt': FieldValue.serverTimestamp(),
      }).timeout(kLocationsWriteTimeout);
    } on FirebaseException catch (e) {
      if (_isDocumentSizeLimitError(e)) {
        throw FirestoreDocumentSizeLimitException(
            e.message ?? 'Document size limit exceeded');
      }
      rethrow;
    }
    print('[FirestoreRepo] writeLocations OK → trackingId=$trackingId');
  }

  /// Increments visitCount on the active Tracking doc.
  Future<void> incrementTrackingVisitCount(
      String userId, String trackingId) async {
    await _trackingDoc(userId, trackingId)
        .update({'visitCount': FieldValue.increment(1)});
  }

  /// Paginated history — newest first, up to [limit] docs.
  Future<(List<TrackingModel>, String?)> getTrackingHistory(
    String userId, {
    int limit = 30,
    String? startAfterId,
  }) async {
    Query query = _trackingCol(userId)
        .orderBy('startTime', descending: true)
        .limit(limit);

    if (startAfterId != null) {
      final cursor = await _trackingDoc(userId, startAfterId).get();
      if (cursor.exists) query = query.startAfterDocument(cursor);
    }

    final snap = await query.get();
    final models =
        snap.docs.map((d) => TrackingModel.fromFirestore(d)).toList();
    final cursor =
        snap.docs.length == limit ? snap.docs.last.id : null;
    return (models, cursor);
  }

  /// All Tracking docs for a specific date (YYYY-MM-DD), newest first.
  Future<List<TrackingModel>> getTrackingForDate(
      String userId, String date) async {
    final start = DateTime.parse(date);
    final end = start.add(const Duration(days: 1));
    final snap = await _trackingCol(userId)
        .where('startTime',
            isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('startTime', isLessThan: Timestamp.fromDate(end))
        .orderBy('startTime', descending: true)
        .get();
    return snap.docs.map((d) => TrackingModel.fromFirestore(d)).toList();
  }

  /// All Tracking docs whose startTime falls within the given month.
  Future<List<TrackingModel>> getTrackingForMonth(
      String userId, String monthKey) async {
    final start = DateTime.parse('$monthKey-01');
    final end = DateTime(start.year, start.month + 1, 1);
    final snap = await _trackingCol(userId)
        .where('startTime',
            isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('startTime', isLessThan: Timestamp.fromDate(end))
        .orderBy('startTime', descending: true)
        .get();
    return snap.docs.map((d) => TrackingModel.fromFirestore(d)).toList();
  }

  /// Returns locations embedded in a Tracking doc.
  Future<List<LocationPoint>> getTrackingLocations(
      String userId, String trackingId) async {
    final doc = await _trackingDoc(userId, trackingId).get();
    if (!doc.exists) return [];
    final data = doc.data() as Map<String, dynamic>;
    final raw = List<Map<String, dynamic>>.from(data['locations'] ?? []);
    final points = raw.map((e) => LocationPoint.fromFirestore(e)).toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return points;
  }

  // ─── Visits ──────────────────────────────────────────────────────────────
  CollectionReference _visitsCol(String userId) =>
      _users.doc(userId).collection(AppConstants.visitsCollection);

  DocumentReference _visitDoc(String userId, String visitId) =>
      _visitsCol(userId).doc(visitId);

  Future<void> createVisit(String userId, VisitModel visit) async {
    await _visitDoc(userId, visit.id).set(visit.toFirestore());
  }

  Future<void> updateVisit(String userId, VisitModel visit) async {
    await _visitDoc(userId, visit.id).update(visit.toFirestore());
  }

  Future<List<VisitModel>> getVisits(String userId) async {
    final snap = await _visitsCol(userId)
        .orderBy('checkinTimestamp', descending: true)
        .get();
    return snap.docs.map((d) => VisitModel.fromFirestore(d)).toList();
  }

  Future<List<VisitModel>> getVisitsByDateRange(
      String userId, DateTime start, DateTime end) async {
    final snap = await _visitsCol(userId)
        .where('checkinTimestamp',
            isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('checkinTimestamp', isLessThan: Timestamp.fromDate(end))
        .orderBy('checkinTimestamp', descending: true)
        .get();
    return snap.docs.map((d) => VisitModel.fromFirestore(d)).toList();
  }

  // ─── Comments ────────────────────────────────────────────────────────────
  CollectionReference _commentsCol(String userId, String visitId) =>
      _visitDoc(userId, visitId).collection(AppConstants.commentsCollection);

  Future<void> addComment(
      String userId, String visitId, VisitComment comment) async {
    await _commentsCol(userId, visitId).add(comment.toFirestore());
  }

  Future<List<VisitComment>> getComments(
      String userId, String visitId) async {
    final snap =
        await _commentsCol(userId, visitId).orderBy('timestamp').get();
    return snap.docs.map((d) => VisitComment.fromFirestore(d)).toList();
  }

  // ─── Monthly Summary ──────────────────────────────────────────────────────
  CollectionReference _monthlyCol(String userId) =>
      _users.doc(userId).collection(AppConstants.monthlyCollection);

  Future<MonthlySummaryModel?> getMonthlySummary(
      String userId, String monthKey) async {
    final doc = await _monthlyCol(userId).doc(monthKey).get();
    if (!doc.exists) return null;
    return MonthlySummaryModel.fromFirestore(doc);
  }

  Future<void> saveMonthlySummary(
      String userId, MonthlySummaryModel summary) async {
    await _monthlyCol(userId)
        .doc(summary.monthKey)
        .set(summary.toFirestore());
  }

  // ─── Storage ─────────────────────────────────────────────────────────────
  Future<String> uploadPunchInImage(
      String userId, String date, File file) async {
    final ext = file.path.split('.').last;
    final path = AppConstants.punchInImagePath(userId, date, ext);
    final ref = _storage.ref().child(path);
    await ref.putFile(file);
    return await ref.getDownloadURL();
  }

  Future<String> uploadBillCopy(
      String userId, String visitId, File file) async {
    final ext = file.path.split('.').last;
    final path = AppConstants.billCopyPath(userId, visitId, ext);
    final ref = _storage.ref().child(path);
    await ref.putFile(file);
    return await ref.getDownloadURL();
  }

  Future<void> saveFcmToken(String userId, String token) async {
    await _users.doc(userId).update({'fcmToken': token});
  }

  /// App build / device / permission snapshot on the Users doc — see
  /// DeviceInfoService. Merge-update only; never touches other fields.
  Future<void> updateDeviceInfo(String userId, Map<String, dynamic> info) async {
    await _users.doc(userId).update(info);
  }
  // ─── Org Codes ───────────────────────────────────────────────────────────
  /// Which team activity notifications this manager gets: all, anomaly or none.
  Future<String> getTeamNotifications(String userId) async =>
      ((await _users.doc(userId).get()).data() as Map?)?['teamNotifications'] as String? ?? 'all';

  Future<void> setTeamNotifications(String userId, String level) =>
      _users.doc(userId).update({'teamNotifications': level});

  CollectionReference get _codes =>
      _db.collection(AppConstants.codesCollection);

  Future<OrgCodeModel?> getOrgCode(String code) async {
    final doc = await _codes.doc(code).get();
    if (!doc.exists) return null;
    return OrgCodeModel.fromFirestore(doc);
  }

  /// All users who share this org code.
  /// Calls the unauthenticated Cloud Function — needed before login when
  /// Firestore rules would otherwise block the query.
  Future<List<UserModel>> getOrgMembers(String code) async {
    final uri = Uri.parse(
      'https://asia-south1-agoriya-app.cloudfunctions.net/getOrgMembers?code=$code',
    );
    // Tried twice, like getUserByPhone: the function can be cold.
    final response = await _retryOnce(() async {
      final r = await http.get(uri).timeout(const Duration(seconds: 10));
      if (r.statusCode == 429 || r.statusCode >= 500) {
        throw _ServerBusyException('Failed to load org members (${r.statusCode})');
      }
      return r;
    });
    if (response.statusCode != 200) {
      throw Exception('Failed to load org members');
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final members = (body['members'] as List).map((m) {
      return UserModel(
        id: m['id'] as String,
        uid: m['uid'] as String? ?? '',
        firstName: m['firstName'] as String? ?? '',
        lastName: m['lastName'] as String? ?? '',
        phoneNumber: '',
      );
    }).toList();
    return members;
  }

  /// Deletes an account and all its data, server-side, via the deleteMyAccount
  /// Cloud Function (see functions/index.js): Firestore User doc and nested
  /// subcollections, Storage files, and the Auth credential. Irreversible.
  ///
  /// With no [targetUserId] this deletes the signed-in user's own account.
  /// With one, a manager removes that member — the server only allows it if
  /// the caller is above them in the manager chain.
  ///
  /// Throws [AccountHasReportsException] if the account still has people
  /// reporting to it, and a plain [Exception] on any other failure. The caller
  /// should NOT sign out or clear local state unless this completes.
  Future<void> deleteMyAccount({String? targetUserId}) async {
    final idToken = await FirebaseAuth.instance.currentUser?.getIdToken();
    if (idToken == null) {
      throw Exception('Not signed in');
    }
    final uri = Uri.parse(
      'https://asia-south1-agoriya-app.cloudfunctions.net/deleteMyAccount',
    );
    final response = await http.post(
      uri,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $idToken',
      },
      body: jsonEncode({if (targetUserId != null) 'targetUserId': targetUserId}),
    ).timeout(const Duration(seconds: 30));
    if (response.statusCode == 200) return;

    String? code;
    try {
      code = (jsonDecode(response.body) as Map)['error'] as String?;
    } catch (_) {}
    if (response.statusCode == 409 && code == 'has_reports') {
      throw AccountHasReportsException();
    }
    throw Exception('Failed to delete account (${response.statusCode} ${code ?? ''})');
  }
}

/// The account being deleted still has team members reporting to it.
class AccountHasReportsException implements Exception {
  @override
  String toString() => 'AccountHasReportsException';
}
