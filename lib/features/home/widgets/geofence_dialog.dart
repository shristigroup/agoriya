import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../services/shift_service.dart';

enum GeofenceChoice { carryOn, openMaps }

/// "You seem to be far from the place." Returns what the user chose; null if
/// they dismissed it (treated as not carrying on).
Future<GeofenceChoice?> showGeofenceDialog(
  BuildContext context, {
  required int distanceM,
  required String placeName,
}) {
  final distance =
      distanceM >= 1000 ? '${(distanceM / 1000).toStringAsFixed(1)} km' : '$distanceM m';
  return showDialog<GeofenceChoice>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('You seem far from $placeName'),
      content: Text(
        'Your phone puts you about $distance away. If that looks wrong, open '
        'Google Maps to see where your phone thinks you are, then come back '
        'and try again. If it is right, you can carry on; your manager will '
        'be told.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, GeofenceChoice.openMaps),
          child: const Text('Open Google Maps'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(ctx, GeofenceChoice.carryOn),
          child: const Text('Continue'),
        ),
      ],
    ),
  );
}

enum LocationChoice { tryAgain, openMaps, openSettings }

/// "We could not get your location": the punch needs it, so there is no way to
/// carry on. Returns what the user chose; null if they cancelled or dismissed it.
Future<LocationChoice?> showLocationUnavailableDialog(
  BuildContext context, {
  required PositionFailure reason,
  required String placeName,
}) {
  final mocked = reason == PositionFailure.mocked;
  final message = mocked
      ? 'Your position is mocked. Turn off any fake-location app or '
          'mock-location setting, then try again.'
      : 'We could not get your location. $placeName needs your actual '
          'location to punch in or out. Make sure location is on, or open '
          'Google Maps to find yourself, then try again.';
  return showDialog<LocationChoice>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(mocked ? 'Position is mocked' : 'Location not found'),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Cancel'),
        ),
        if (reason == PositionFailure.servicesOff)
          TextButton(
            onPressed: () => Navigator.pop(ctx, LocationChoice.openSettings),
            child: const Text('Location settings'),
          ),
        if (!mocked)
          TextButton(
            onPressed: () => Navigator.pop(ctx, LocationChoice.openMaps),
            child: const Text('Open Google Maps'),
          ),
        ElevatedButton(
          onPressed: () => Navigator.pop(ctx, LocationChoice.tryAgain),
          child: const Text('Try again'),
        ),
      ],
    ),
  );
}

Future<void> openLocationSettings() async {
  try {
    await Geolocator.openLocationSettings();
  } catch (_) {}
}

Future<void> openGoogleMaps() async {
  try {
    await launchUrl(Uri.parse('https://www.google.com/maps'),
        mode: LaunchMode.externalApplication);
  } catch (_) {}
}
