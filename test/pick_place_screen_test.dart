import 'package:agoriya/features/assistant/pick_place_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('searches once, a second after the owner stops typing', (tester) async {
    // The phone: location allowed, with a last known position.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/geolocator'),
        (call) async => switch (call.method) {
              'checkPermission' => 3,
              'getLastKnownPosition' => {'latitude': 21.25, 'longitude': 81.63},
              _ => null,
            });
    final searched = <String>[];
    final client = MockClient((request) async {
      if (request.url.host != 'nominatim.openstreetmap.org') return http.Response('', 404); // map tiles
      searched.add(request.url.queryParameters['q']!);
      return http.Response('[{"lat":"21.25","lon":"81.63","name":"Pandri","display_name":"Pandri, Raipur"}]', 200);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const MaterialApp(home: PickPlaceScreen()));
      await tester.pump();
      await tester.pump();

      await tester.enterText(find.byType(TextField), 'pan');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.enterText(find.byType(TextField), 'pandri');
      await tester.pump(const Duration(milliseconds: 700));
      expect(searched, isEmpty); // still typing

      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(searched, ['pandri']);
      expect(find.text('Pandri, Raipur'), findsOneWidget);
    }, () => client);
  });
}
