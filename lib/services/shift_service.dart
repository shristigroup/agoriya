import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import '../core/utils/shift_check.dart';
import '../data/local/local_storage_service.dart';
import '../data/models/shift_model.dart';
import '../data/repositories/shift_repository.dart';

/// Why the phone's current position could not be used.
enum PositionFailure { servicesOff, denied, timedOut, mocked }

/// A fresh position, or the reason there is none.
class PositionResult {
  final KnownPosition? position;
  final PositionFailure? failure;
  const PositionResult.ok(KnownPosition this.position) : failure = null;
  const PositionResult.failed(PositionFailure this.failure) : position = null;
}

/// Looks up the signed-in user's shift and the phone's position, for the
/// punch-in / punch-out checks.
class ShiftService {
  /// The shift the signed-in user is on, or null. Read from the server (and
  /// saved on the phone); if that fails, the saved copy is used, so an offline
  /// phone still knows its shift. Never throws. The three functions are only
  /// there so tests can replace them.
  static Future<ShiftModel?> myShift({
    Future<ShiftModel?> Function()? fetch,
    ShiftModel? Function()? load,
    Future<void> Function(ShiftModel?)? save,
  }) async {
    try {
      final shift = await (fetch ?? _readFromServer)().timeout(const Duration(seconds: 5));
      await (save ?? LocalStorageService.saveMyShift)(shift);
      return shift;
    } catch (_) {
      try {
        return (load ?? LocalStorageService.getMyShift)();
      } catch (_) {
        return null;
      }
    }
  }

  static Future<ShiftModel?> _readFromServer() async {
    final user = LocalStorageService.getUser();
    final code = user?.code;
    if (user == null || code == null || code.isEmpty) return null;
    return ShiftRepository().getShiftForUser(code, user.id);
  }

  /// The phone's cached position, if it has one: good enough to bias a place
  /// search or centre a map, never for a punch check (see [currentPosition]).
  static Future<KnownPosition?> lastKnown() async {
    try {
      final pos = await Geolocator.getLastKnownPosition();
      if (pos == null) return null;
      return KnownPosition(
        lat: pos.latitude,
        lng: pos.longitude,
        accuracyM: pos.accuracy,
        age: DateTime.now().difference(pos.timestamp),
      );
    } catch (_) {
      return null;
    }
  }

  /// The phone's position right now, never an old one: a punch checked against
  /// a place needs where the user actually is. A mocked position counts as a failure.
  static Future<PositionResult> currentPosition(
      {Duration limit = const Duration(seconds: 15)}) async {
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings:
            LocationSettings(accuracy: LocationAccuracy.medium, timeLimit: limit),
      );
      if (pos.isMocked) return const PositionResult.failed(PositionFailure.mocked);
      return PositionResult.ok(KnownPosition(
        lat: pos.latitude,
        lng: pos.longitude,
        accuracyM: pos.accuracy,
        age: Duration.zero,
      ));
    } on LocationServiceDisabledException {
      return const PositionResult.failed(PositionFailure.servicesOff);
    } on PermissionDeniedException {
      return const PositionResult.failed(PositionFailure.denied);
    } catch (_) {
      return const PositionResult.failed(PositionFailure.timedOut);
    }
  }
}

/// A tapped shift reminder ("in" or "out") waiting for the home screen to start
/// the punch-in / punch-out flow. A notification tap can arrive before the home
/// screen has loaded, so the request is held here until it consumes it.
class ShiftActionBus {
  static final ValueNotifier<String?> pending = ValueNotifier<String?>(null);
}
