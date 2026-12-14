import 'dart:async';

import 'package:agoriya/data/local/local_storage_service.dart';
import 'package:agoriya/features/auth/bloc/auth_event.dart';
import 'package:agoriya/features/home/bloc/home_bloc.dart';
import 'package:agoriya/features/home/bloc/home_event.dart';
import 'package:agoriya/features/home/bloc/home_state.dart';
import 'package:agoriya/services/punch_out_errors.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/punch_harness.dart';

void main() {
  setUpAll(openStorage);

  final android = TargetPlatformVariant.only(TargetPlatform.android);
  final open = session(ago: const Duration(hours: 2));

  void flow(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: android);

  group('on screen', () {
    flow('a running route sync blocks punch out', (tester) async {
      await withHomeScreen(tester, tracking: open, (h) async {
        await h.show(HomeLoaded(tracking: open, isSnapping: true));
        await h.tap('Punch Out');
        expect(find.textContaining('Route calculation in progress'), findsOneWidget);
        expect(find.text('Punch Out?'), findsNothing);
        expect(h.services.calls, isEmpty);
      });
    });

    flow('cancelling the question changes nothing', (tester) async {
      await withHomeScreen(tester, tracking: open, (h) async {
        await h.tap('Punch Out');
        expect(find.text('Punch Out?'), findsOneWidget);
        await h.tap('Cancel');
        expect(h.services.calls, isEmpty);
        expect(h.bloc.sent<PunchOutEvent>(), isEmpty);
      });
    });

    Future<void> punchOut(Harness h) async {
      await h.tap('Punch Out');
      await h.tap('Punch Out'); // the confirm button
    }

    flow('far from the shift place: warns, then punches out', (tester) async {
      await withHomeScreen(tester,
          tracking: open,
          services: FakeServices()..shift = dayShift(place: office),
          phone: FakePhone()..lat = office.lat + 0.1, (h) async {
        await punchOut(h);
        expect(h.services.calls, ['shift']);
        expect(find.text('You seem far from Head Office'), findsOneWidget);
        expect(h.bloc.sent<PunchOutEvent>(), isEmpty);
        await h.tap('Continue');
        expect(h.bloc.sent<PunchOutEvent>().single.anomaly, containsPair('locationName', 'Head Office'));
      });
    });

    for (final (name, phone, title) in [
      ('GPS off', FakePhone()..gpsOff = true, 'Location not found'),
      ('a mocked position', FakePhone()..mocked = true, 'Position is mocked'),
    ]) {
      flow('$name blocks punch out', (tester) async {
        await withHomeScreen(tester,
            tracking: open,
            services: FakeServices()..shift = dayShift(place: office),
            phone: phone, (h) async {
          await punchOut(h);
          expect(find.text(title), findsOneWidget);
          await h.tap('Cancel');
          expect(h.bloc.sent<PunchOutEvent>(), isEmpty);
        });
      });
    }

    Future<void> logOut(Harness h) async {
      await h.tester.tap(find.byIcon(Icons.menu));
      await h.settle();
      await h.tap('Logout');
      await h.tap('Punch out & log out');
    }

    for (final succeeds in [true, false]) {
      flow('logout ${succeeds ? 'signs out once punched out' : 'stays signed in if punch out fails'}',
          (tester) async {
        await withHomeScreen(tester, tracking: open, (h) async {
          await LocalStorageService.saveTracking(open);
          await LocalStorageService.saveActiveTrackingId(open.id);
          await logOut(h);
          expect(h.bloc.sent<PunchOutEvent>(), hasLength(1));
          expect(h.auth.events, isEmpty); // not before the punch-out is done

          await h.show(HomeLoaded(tracking: open, isPunchingOut: true));
          if (succeeds) {
            await h.show(PunchOutSuccess(tracking: open, totalTime: const Duration(hours: 2)));
            await tester.pump(const Duration(seconds: 4));
          } else {
            await h.show(HomeLoaded(tracking: open));
          }
          await h.settle();
          expect(h.auth.events.whereType<LogoutEvent>(), hasLength(succeeds ? 1 : 0));
        });
      });

      flow('the progress screen ${succeeds ? 'shows the day summary' : 'closes itself on failure'}',
          (tester) async {
        await withHomeScreen(tester, tracking: open, (h) async {
          await punchOut(h);
          await h.show(HomeLoaded(tracking: open, isPunchingOut: true));
          if (succeeds) {
            await h.show(PunchOutSuccess(tracking: open, totalTime: const Duration(hours: 2)));
            expect(find.text('Day Complete!'), findsOneWidget);
            await tester.pump(const Duration(seconds: 4));
            await h.settle();
          } else {
            await h.show(HomeLoaded(tracking: open));
          }
          expect(find.text('Day Complete!'), findsNothing);
          expect(find.text('TrackFolks'), findsOneWidget);
          expect(h.bloc.sent<HomeInitEvent>(), hasLength(succeeds ? 1 : 0));
        });
      });
    }
  });

  group('saving', () {
    /// Runs HomeBloc's own punch-out and returns every state it went through.
    Future<List<HomeState>> run(FakeServices services) async {
      final bloc = HomeBloc(userId: 'ravi', services: services);
      // ignore: invalid_use_of_visible_for_testing_member
      bloc.emit(HomeLoaded(tracking: open));
      final states = <HomeState>[];
      final sub = bloc.stream.listen(states.add);
      bloc.add(PunchOutEvent());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();
      await bloc.close();
      return states;
    }

    void stillPunchedIn(List<HomeState> states, String message) {
      expect(states.whereType<HomeError>().single.message, message);
      expect(states.whereType<PunchOutSuccess>(), isEmpty);
      final last = states.last as HomeLoaded;
      expect(last.isPunchedIn, isTrue);
      expect(last.isPunchingOut, isFalse);
    }

    test('offline: nothing is uploaded or closed', () async {
      final services = FakeServices()..online = false;
      stillPunchedIn(await run(services), PunchOutMessages.offline);
      expect(services.calls, ['online']);
    });

    test('points still unsent: the session is not closed', () async {
      final services = FakeServices()..unsent = [unsentPoint()];
      stillPunchedIn(await run(services), PunchOutMessages.syncIncomplete);
      expect(services.calls, ['online', 'sync']);
    });

    for (final (name, error, message) in [
      ('times out', TimeoutException('slow'), PunchOutMessages.unreachable),
      ('fails', Exception('denied'), PunchOutMessages.generic),
    ]) {
      test('closing the session $name: still punched in and tracking', () async {
        final services = FakeServices()..closeError = error;
        stillPunchedIn(await run(services), message);
        expect(services.calls, ['online', 'sync', 'close']);
      });
    }

    test('success: upload, then close, then stop tracking', () async {
      final services = FakeServices();
      final states = await run(services);
      expect(services.calls, ['online', 'sync', 'close', 'stop']);
      expect(states.last, isA<PunchOutSuccess>());
    });
  });
}
