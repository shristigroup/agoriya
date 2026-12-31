import 'package:agoriya/services/device_info_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter.baseflow.com/geolocator');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<String> reportedFor(Future<Object?> Function() answer) {
    messenger.setMockMethodCallHandler(
        channel, (call) => call.method == 'checkPermission' ? answer() : Future.value(null));
    return DeviceInfoService.locationPermission();
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  // geolocator's answers: 0 denied, 1 denied forever, 2 while in use, 3 always
  test('allowed all the time is reported as always', () async {
    expect(await reportedFor(() async => 3), 'always');
  });

  test('allowed while using the app is reported as whileInUse', () async {
    expect(await reportedFor(() async => 2), 'whileInUse');
  });

  test('denied, denied for good, and an unreadable setting are reported as denied', () async {
    expect(await reportedFor(() async => 0), 'denied');
    expect(await reportedFor(() async => 1), 'denied');
    expect(await reportedFor(() async => throw PlatformException(code: 'x')), 'denied');
  });
}
