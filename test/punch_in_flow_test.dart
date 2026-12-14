import 'dart:async';

import 'package:agoriya/features/home/bloc/home_event.dart';
import 'package:agoriya/features/home/bloc/home_state.dart';
import 'package:agoriya/features/home/screens/punch_in_camera_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

import 'support/punch_harness.dart';

/// What happens on screen after tapping Punch In.
void main() {
  setUpAll(openStorage);

  final android = TargetPlatformVariant.only(TargetPlatform.android);
  final selfie = find.byType(PunchInCameraScreen);

  void flow(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: android);

  group('version and permissions', () {
    flow('an outdated build is told to update, and nothing else runs', (tester) async {
      final version = Completer<void>();
      await withHomeScreen(tester, build: 29, holdVersion: version, (h) async {
        await h.tap('Punch In');
        expect(find.text('Checking app version...'), findsOneWidget);

        version.complete();
        await h.settle();
        expect(find.text('Update required'), findsOneWidget);
        expect(h.services.calls, isEmpty);
        expect(selfie, findsNothing);
      });
    });

    flow('location denied stops the punch', (tester) async {
      await withHomeScreen(tester, phone: FakePhone()..location = 0, (h) async {
        await h.tap('Punch In');
        await h.tap('Agree');
        expect(find.text('Location Permission Required'), findsOneWidget);
        await h.tap('Cancel');
        expect(h.services.calls, isEmpty);
        expect(selfie, findsNothing);
      });
    });

    for (final (permission, title) in [
      (Permission.camera, 'Camera Permission Required'),
      (Permission.notification, 'Notification Permission Required'),
    ]) {
      flow('$permission denied stops the punch', (tester) async {
        await withHomeScreen(tester, phone: FakePhone()..denied.add(permission), (h) async {
          await h.tap('Punch In');
          expect(find.text('Permissions needed to punch in'), findsOneWidget);
          await h.tap('Continue');
          expect(find.text(title), findsOneWidget);
          await h.tap('Cancel');
          expect(h.services.calls, isEmpty);
          expect(selfie, findsNothing);
        });
      });
    }

    flow('a missing permission also stops a resume', (tester) async {
      await withHomeScreen(tester,
          tracking: session(ago: const Duration(hours: 1), punchedOut: true),
          services: FakeServices()..shift = dayShift(),
          phone: FakePhone()..denied.add(Permission.camera), (h) async {
        await h.tap('Punch In');
        await h.tap('Continue');
        await h.tap('Cancel');
        expect(h.bloc.sent<ResumeSessionEvent>(), isEmpty);
      });
    });
  });

  group('last session and shift', () {
    flow('after an auto punch-out the battery guide is shown', (tester) async {
      final latest = Completer<void>();
      final services = FakeServices()
        ..holdLatest = latest
        ..latest = session(
            ago: const Duration(hours: 20), punchedOut: true, autoClosedReason: 'no_location_data');
      await withHomeScreen(tester, services: services, phone: FakePhone()..brand = 'samsung', (h) async {
        await h.tap('Punch In');
        expect(find.text('Checking your last session...'), findsOneWidget);

        latest.complete();
        await h.settle();
        expect(find.text('Your last session got auto punched out'), findsOneWidget);
        await h.tap('Later');
        expect(selfie, findsOneWidget);
      });
    });

    flow('after a normal punch-out there is no guide', (tester) async {
      final services = FakeServices()..latest = session(ago: const Duration(hours: 20), punchedOut: true);
      await withHomeScreen(tester, services: services, phone: FakePhone()..brand = 'samsung', (h) async {
        await h.tap('Punch In');
        expect(find.text('Your last session got auto punched out'), findsNothing);
        expect(selfie, findsOneWidget);
      });
    });

    flow('the shift is read before going on', (tester) async {
      final shift = Completer<void>();
      await withHomeScreen(tester, services: FakeServices()..holdShift = shift, (h) async {
        await h.tap('Punch In');
        expect(find.text('Checking your shift...'), findsOneWidget);
        expect(selfie, findsNothing);

        shift.complete();
        await h.settle();
        expect(selfie, findsOneWidget);
      });
    });
  });

  group('location', () {
    for (final (name, shift) in [('no shift', null), ('a shift without a place', dayShift())]) {
      flow('$name: no location check', (tester) async {
        await withHomeScreen(tester, services: FakeServices()..shift = shift, (h) async {
          await h.tap('Punch In');
          expect(h.phone.fixes, 0);
          expect(selfie, findsOneWidget);
        });
      });
    }

    flow('at the shift place: goes on to the selfie', (tester) async {
      final position = Completer<void>();
      await withHomeScreen(tester,
          services: FakeServices()..shift = dayShift(place: office),
          phone: FakePhone()..holdPosition = position, (h) async {
        await h.tap('Punch In');
        expect(find.text('Checking your location...'), findsOneWidget);

        position.complete();
        await h.settle();
        expect(selfie, findsOneWidget);
      });
    });

    flow('far from the shift place: warns first', (tester) async {
      await withHomeScreen(tester,
          services: FakeServices()..shift = dayShift(place: office),
          phone: FakePhone()..lat = office.lat + 0.1, (h) async {
        await h.tap('Punch In');
        expect(find.text('You seem far from Head Office'), findsOneWidget);
        expect(selfie, findsNothing);
        await h.tap('Continue');
        expect(selfie, findsOneWidget);
      });
    });

    for (final (name, phone, title) in [
      ('GPS off', FakePhone()..gpsOff = true, 'Location not found'),
      ('a mocked position', FakePhone()..mocked = true, 'Position is mocked'),
    ]) {
      flow('$name blocks the punch', (tester) async {
        await withHomeScreen(tester,
            services: FakeServices()..shift = dayShift(place: office), phone: phone, (h) async {
          await h.tap('Punch In');
          expect(find.text(title), findsOneWidget);
          expect(find.text('Continue'), findsNothing);
          await h.tap('Cancel');
          expect(selfie, findsNothing);
        });
      });
    }
  });

  group('resume or fresh punch in', () {
    final shift = dayShift(place: office);

    flow('within the shift length: resumes, with no location check', (tester) async {
      await withHomeScreen(tester,
          tracking: session(ago: const Duration(hours: 1), punchedOut: true),
          services: FakeServices()..shift = shift,
          phone: FakePhone()..lat = office.lat + 0.1, (h) async {
        await h.tap('Punch In');
        expect(h.bloc.sent<ResumeSessionEvent>(), hasLength(1));
        expect(h.phone.fixes, 0);
        expect(selfie, findsNothing);
      });
    });

    flow('past the shift length: a fresh punch in, with location check', (tester) async {
      await withHomeScreen(tester,
          tracking: session(ago: const Duration(hours: 10), punchedOut: true),
          services: FakeServices()..shift = shift, (h) async {
        await h.tap('Punch In');
        expect(h.phone.fixes, 1);
        expect(h.bloc.sent<ResumeSessionEvent>(), isEmpty);
        expect(selfie, findsOneWidget);
      });
    });

    flow('a shift without hours: the user chooses', (tester) async {
      await withHomeScreen(tester,
          tracking: session(ago: const Duration(hours: 1), punchedOut: true),
          services: FakeServices()..shift = dayShift(hours: false), (h) async {
        await h.tap('Punch In');
        expect(find.text('Resume Session'), findsOneWidget);
        expect(find.text('Fresh Punch In'), findsOneWidget);
        await h.tap('Resume Session');
        expect(h.bloc.sent<ResumeSessionEvent>(), hasLength(1));
      });
    });

    flow('the auto punch-out dialog resumes within the shift length', (tester) async {
      await withHomeScreen(tester, services: FakeServices()..shift = shift, (h) async {
        final closed = session(ago: const Duration(hours: 1), punchedOut: true);
        await h.show(HomeLoaded(tracking: closed, autoPunchedOutAt: closed.stopTime));
        await h.tap('Resume session');
        expect(h.bloc.sent<ResumeSessionEvent>(), hasLength(1));
      });
    });

    flow('the auto punch-out dialog has no resume past the shift length', (tester) async {
      await withHomeScreen(tester, services: FakeServices()..shift = shift, (h) async {
        final closed = session(ago: const Duration(hours: 10), punchedOut: true);
        await h.show(HomeLoaded(tracking: closed, autoPunchedOutAt: closed.stopTime));
        expect(find.text('Punched out automatically'), findsOneWidget);
        expect(find.text('Resume session'), findsNothing);
      });
    });
  });
}
