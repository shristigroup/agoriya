import 'dart:async';
import 'dart:convert';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;
import 'auth_event.dart';
import 'auth_state.dart';
import '../../../data/repositories/firestore_repository.dart';
import '../../../data/local/local_storage_service.dart';
import '../../../data/models/user_model.dart';
import '../../../data/data_manager.dart';
import '../../../core/utils/app_utils.dart';
import '../../../services/meta_events_service.dart';

class AuthBloc extends Bloc<AuthEvent, AuthState> {
  final FirebaseAuth _auth = FirebaseAuth.instance;
  final FirestoreRepository _repo = FirestoreRepository();

  String? _verificationId;
  String? _pendingPhoneNumber;
  String? _pendingUid;

  AuthBloc() : super(AuthInitial()) {
    on<CheckAuthEvent>(_onCheckAuth);
    on<SendOtpEvent>(_onSendOtp);
    on<VerifyOtpEvent>(_onVerifyOtp);
    on<CompleteProfileEvent>(_onCompleteProfile);
    on<LogoutEvent>(_onLogout);
    on<AccountDeletedEvent>(_onAccountDeleted);
  }

  Future<void> _onCheckAuth(CheckAuthEvent event, Emitter<AuthState> emit) async {
    final user = LocalStorageService.getUser();
    if (user != null && _auth.currentUser != null) {
      DataManager.init(user.id);
      emit(AuthAuthenticated(user));
    } else {
      emit(AuthUnauthenticated());
    }
  }

  Future<void> _onSendOtp(SendOtpEvent event, Emitter<AuthState> emit) async {
    emit(AuthLoading());
    _pendingPhoneNumber = event.phoneNumber;

    // Use a Completer to keep the event handler alive until the
    // codeSent callback fires asynchronously — avoids the
    // "emit called after handler completed" BLoC assertion.
    final completer = Completer<String>();

    await _auth.verifyPhoneNumber(
      phoneNumber: event.phoneNumber,
      verificationCompleted: (_) {
        // User enters OTP manually — ignore auto-verification.
      },
      verificationFailed: (FirebaseAuthException e) {
        if (!completer.isCompleted) {
          completer.completeError(e.message ?? 'Verification failed');
        }
      },
      codeSent: (String verificationId, int? resendToken) {
        if (!completer.isCompleted) {
          completer.complete(verificationId);
        }
      },
      codeAutoRetrievalTimeout: (String verificationId) {
        _verificationId = verificationId;
        if (!completer.isCompleted) {
          completer.complete(verificationId);
        }
      },
    );

    try {
      _verificationId = await completer.future;
      emit(OtpSent(
        verificationId: _verificationId!,
        phoneNumber: event.phoneNumber,
      ));
    } catch (e) {
      emit(AuthError(e.toString()));
    }
  }

  Future<void> _onVerifyOtp(VerifyOtpEvent event, Emitter<AuthState> emit) async {
    if (_verificationId == null) {
      emit(AuthError('Please request OTP first'));
      return;
    }
    emit(AuthLoading());
    try {
      final credential = PhoneAuthProvider.credential(
        verificationId: _verificationId!,
        smsCode: event.otp,
      );
      final result = await _auth.signInWithCredential(credential);
      _pendingUid = result.user?.uid;
      emit(OtpVerified(_pendingUid!));
    } catch (e) {
      emit(AuthError('Invalid OTP. Please try again.'));
    }
  }

  Future<void> _onCompleteProfile(
      CompleteProfileEvent event, Emitter<AuthState> emit) async {
    if (_pendingUid == null || _pendingPhoneNumber == null) {
      emit(AuthError('Session expired. Please try again.'));
      return;
    }
    emit(AuthLoading());
    try {
      // CF-based lookup — Admin SDK bypasses Firestore rules, returns authoritative doc ID.
      final existing = await _repo.getUserByPhone(_pendingPhoneNumber!);

      final docId = existing?.id ??
          AppUtils.userDocId(
            event.firstName,
            event.lastName,
            _pendingPhoneNumber!,
          );

      // A manager who reports (at any depth) to this user would make a reporting loop.
      final pickedManager = event.managerId;
      if (pickedManager != null &&
          (pickedManager == docId || (existing?.reportIds.contains(pickedManager) ?? false))) {
        emit(AuthError('You can not choose this person as manager, as they are reporting to you directly/indirectly. Remove them from your reporting chain & then you can add them as manager.'));
        return;
      }

      // Set userId custom claim before any Firestore reads/writes that rely on it.
      await _setUserClaim(docId);
      await _auth.currentUser!.getIdToken(true); // force token refresh

      // Use submitted code if provided; otherwise create a new org.
      final String resolvedCode;
      if (event.orgCode != null && event.orgCode!.isNotEmpty) {
        resolvedCode = event.orgCode!;
      } else {
        resolvedCode = await _createOrgCode();
      }

      final user = UserModel(
        id: docId,
        uid: _pendingUid!,
        firstName: event.firstName.isNotEmpty
            ? event.firstName
            : (existing?.firstName ?? ''),
        lastName: event.lastName.isNotEmpty
            ? event.lastName
            : (existing?.lastName ?? ''),
        phoneNumber: _pendingPhoneNumber!,
        managerId: event.managerId ?? existing?.managerId,
        reports: existing?.reports ?? {},
        code: resolvedCode,
      );

      await _repo.createOrUpdateUser(user);
      await LocalStorageService.saveUser(user);
      DataManager.init(user.id);

      // A brand-new user who made their own org is who the Meta ads are for
      // (someone joining their org is the goal). Not awaited: ads measurement
      // must never slow or break sign-up.
      if (existing == null && (event.orgCode == null || event.orgCode!.isEmpty)) {
        unawaited(MetaEventsService.onOwnerSignedUp(user.id, resolvedCode));
      }

      // Keep the manager's `reports` map in Firestore up to date.
      final effectiveManagerId = event.managerId ?? existing?.managerId;
      if (effectiveManagerId != null) {
        try {
          final manager = await _repo.getUserById(effectiveManagerId);
          if (manager != null && !manager.reports.containsKey(docId)) {
            await _repo.createOrUpdateUser(manager.copyWith(
              reports: {...manager.reports, docId: {'name': user.fullName, 'reports': {}}},
            ));
          }
        } catch (_) {}
      }

      emit(AuthAuthenticated(user));
    } catch (e) {
      emit(AuthError(e is TimeoutException
          ? 'The network is slow. Please check your connection and try again.'
          : e.toString()));
    }
  }

  Future<void> _setUserClaim(String docId) async {
    final idToken = await _auth.currentUser!.getIdToken();
    final uri = Uri.parse(
      'https://asia-south1-agoriya-app.cloudfunctions.net/setUserClaim',
    );
    final response = await http.post(
      uri,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $idToken',
      },
      body: jsonEncode({'userId': docId}),
    ).timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw Exception('Failed to set user claim: ${response.body}');
    }
  }

  /// Returns the caller's existing org code, or has the server create one.
  /// Codes are server-written only (see firestore.rules); the owner is the
  /// `userId` claim on the token, so _setUserClaim must have run first.
  Future<String> _createOrgCode() async {
    final idToken = await _auth.currentUser!.getIdToken();
    final response = await http.post(
      Uri.parse('https://asia-south1-agoriya-app.cloudfunctions.net/createOrgCode'),
      headers: {'Authorization': 'Bearer $idToken'},
    ).timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw Exception('Failed to create org code: ${response.body}');
    }
    return (jsonDecode(response.body) as Map<String, dynamic>)['code'] as String;
  }

  Future<void> _onLogout(LogoutEvent event, Emitter<AuthState> emit) async {
    await _auth.signOut();
    await LocalStorageService.clearAll();
    emit(AuthUnauthenticated());
  }

  Future<void> _onAccountDeleted(
      AccountDeletedEvent event, Emitter<AuthState> emit) async {
    // The Auth user no longer exists server-side, so signOut may throw.
    try {
      await _auth.signOut();
    } catch (_) {}
    await LocalStorageService.clearAll();
    emit(AuthAccountDeleted());
  }
}
