import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agoriya/data/models/tracking_model.dart';
import 'package:agoriya/services/network_check.dart';
import 'package:agoriya/services/punch_out_errors.dart';

void main() {
  group('NetworkCheck.isOnline', () {
    test('true when the host resolves', () async {
      final ok = await NetworkCheck.isOnline(
        lookup: (_) async => [InternetAddress('142.250.1.1')],
      );
      expect(ok, isTrue);
    });

    test('false when the lookup fails both times', () async {
      var calls = 0;
      final ok = await NetworkCheck.isOnline(
        lookup: (_) async {
          calls++;
          throw const SocketException('no route to host');
        },
      );
      expect(ok, isFalse);
      expect(calls, 2);
    });

    test('a single failed lookup is retried', () async {
      var calls = 0;
      final ok = await NetworkCheck.isOnline(
        lookup: (_) async {
          calls++;
          if (calls == 1) throw const SocketException('flaky');
          return [InternetAddress('142.250.1.1')];
        },
      );
      expect(ok, isTrue);
      expect(calls, 2);
    });

    test('false when the lookup never answers', () async {
      final ok = await NetworkCheck.isOnline(
        timeout: const Duration(milliseconds: 20),
        lookup: (_) => Completer<List<InternetAddress>>().future,
      );
      expect(ok, isFalse);
    });

    test('false when the lookup returns nothing', () async {
      final ok = await NetworkCheck.isOnline(lookup: (_) async => []);
      expect(ok, isFalse);
    });
  });

  group('PunchOutMessages.forError', () {
    test('timeouts and socket errors say the server was unreachable', () {
      expect(PunchOutMessages.forError(TimeoutException('x')),
          PunchOutMessages.unreachable);
      expect(PunchOutMessages.forError(const SocketException('x')),
          PunchOutMessages.unreachable);
    });

    test('Firestore availability errors say the server was unreachable', () {
      for (final code in ['unavailable', 'deadline-exceeded']) {
        expect(
            PunchOutMessages.forError(
                FirebaseException(plugin: 'cloud_firestore', code: code)),
            PunchOutMessages.unreachable,
            reason: code);
      }
    });

    test('anything else gets the generic message', () {
      expect(PunchOutMessages.forError(StateError('boom')),
          PunchOutMessages.generic);
      expect(
          PunchOutMessages.forError(FirebaseException(
              plugin: 'cloud_firestore', code: 'permission-denied')),
          PunchOutMessages.generic);
    });

    test('every message tells the user they are still punched in', () {
      for (final m in [
        PunchOutMessages.offline,
        PunchOutMessages.unreachable,
        PunchOutMessages.generic,
      ]) {
        expect(m, contains('still punched in'));
      }
    });
  });

  group('ResumeMessages.forError', () {
    test('unreachable server vs anything else', () {
      expect(ResumeMessages.forError(TimeoutException('x')),
          ResumeMessages.unreachable);
      expect(
          ResumeMessages.forError(
              FirebaseException(plugin: 'cloud_firestore', code: 'unavailable')),
          ResumeMessages.unreachable);
      expect(ResumeMessages.forError(StateError('boom')),
          ResumeMessages.generic);
    });

    test('every message tells the user the session is still closed', () {
      for (final m in [ResumeMessages.unreachable, ResumeMessages.generic]) {
        expect(m, contains('still closed'));
      }
    });
  });

  group('TrackingModel local copy', () {
    test('keeps why the watchdog closed the session', () {
      final t = TrackingModel(
        id: '2026-11-30_10:00:00',
        date: '2026-11-30',
        startTime: DateTime(2026, 11, 30, 10),
        stopTime: DateTime(2026, 11, 30, 11),
        autoClosedReason: 'no_location_data',
      );
      final back = TrackingModel.fromJson(t.toJson());
      expect(back.autoClosedReason, 'no_location_data');
      expect(back.wasAutoClosed, isTrue);
    });

    test('a session closed by the user is not auto-closed', () {
      final t = TrackingModel(
        id: '2026-11-30_10:00:00',
        date: '2026-11-30',
        startTime: DateTime(2026, 11, 30, 10),
        stopTime: DateTime(2026, 11, 30, 11),
      );
      expect(TrackingModel.fromJson(t.toJson()).wasAutoClosed, isFalse);
    });
  });
}
