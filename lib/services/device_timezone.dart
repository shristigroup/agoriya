import 'package:flutter_timezone/flutter_timezone.dart';

/// The phone's timezone as an IANA name, e.g. "Asia/Kolkata".
class DeviceTimezone {
  /// Null if the phone will not say (rare); callers then assume it matches.
  static Future<String?> get() async {
    try {
      return (await FlutterTimezone.getLocalTimezone()).identifier;
    } catch (_) {
      return null;
    }
  }
}
