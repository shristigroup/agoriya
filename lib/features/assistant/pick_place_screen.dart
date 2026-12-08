import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import '../../core/theme/app_theme.dart';
import '../../services/shift_service.dart';
import 'place_search.dart';

/// A map with a pin fixed in the middle: the owner drags the map under it, or
/// searches for somewhere near it first.
/// Pops with the point, or null if they go back.
class PickPlaceScreen extends StatefulWidget {
  const PickPlaceScreen({super.key});

  @override
  State<PickPlaceScreen> createState() => _PickPlaceScreenState();
}

class _PickPlaceScreenState extends State<PickPlaceScreen> {
  final _map = MapController();
  LatLng? _start;
  bool _located = true;
  List<PlaceResult> _results = const [];
  Timer? _pause;
  String _query = ''; // the last one searched
  bool _searching = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _locate();
  }

  /// Starts at the owner's position; at all of India if the phone has none.
  Future<void> _locate() async {
    try {
      if (await Geolocator.checkPermission() == LocationPermission.denied) {
        await Geolocator.requestPermission();
      }
    } catch (_) {}
    final known = await ShiftService.lastKnown(null);
    var point = known == null ? null : LatLng(known.lat, known.lng);
    if (point == null) {
      try {
        final p = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(timeLimit: Duration(seconds: 5)));
        point = LatLng(p.latitude, p.longitude);
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _located = point != null;
      _start = point ?? const LatLng(22.6, 79.0);
    });
  }

  @override
  void dispose() {
    _pause?.cancel();
    super.dispose();
  }

  /// Searches once the owner has stopped typing for a second.
  void _onTyped(String text) {
    _pause?.cancel();
    _pause = Timer(const Duration(seconds: 1), () => _search(text));
  }

  Future<void> _search(String text) async {
    _pause?.cancel();
    final query = text.trim();
    if (query == _query) return;
    _query = query;
    setState(() {
      _searching = query.length >= 3;
      _results = const [];
      _problem = null;
    });
    if (query.length < 3) return;
    var found = const <PlaceResult>[];
    String? problem;
    try {
      final near = _map.camera.center;
      found = await PlaceSearch().search(query, nearLat: near.latitude, nearLng: near.longitude);
      if (found.isEmpty) problem = 'No match. Try a nearby road or area.';
    } catch (_) {
      problem = 'Search failed. Please try again.';
    }
    if (!mounted || query != _query) return; // they have typed something else since
    setState(() {
      _searching = false;
      _results = found;
      _problem = problem;
    });
  }

  void _goTo(PlaceResult place) {
    FocusScope.of(context).unfocus();
    _pause?.cancel();
    setState(() => _results = const []);
    _map.move(LatLng(place.lat, place.lng), 16);
  }

  Widget _searchBox() => Positioned(
        top: 12,
        left: 12,
        right: 12,
        child: Material(
          elevation: 3,
          borderRadius: BorderRadius.circular(12),
          color: Colors.white,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              textInputAction: TextInputAction.search,
              onChanged: _onTyped,
              onSubmitted: _search,
              decoration: InputDecoration(
                hintText: 'Search area, road or place',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _searching
                    ? const Padding(
                        padding: EdgeInsets.all(14),
                        child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2, color: AppTheme.primary)),
                      )
                    : null,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
              ),
            ),
            if (_problem != null)
              Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 12), child: Text(_problem!)),
            for (final place in _results)
              ListTile(
                dense: true,
                title: Text(place.name),
                subtitle: Text(place.address, maxLines: 2, overflow: TextOverflow.ellipsis),
                onTap: () => _goTo(place),
              ),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      resizeToAvoidBottomInset: false, // the pin must not move with the keyboard
      appBar: AppBar(title: const Text('Pick location')),
      body: _start == null
          ? const Center(child: CircularProgressIndicator(color: AppTheme.primary))
          : Stack(
              alignment: Alignment.center,
              children: [
                FlutterMap(
                  mapController: _map,
                  options: MapOptions(initialCenter: _start!, initialZoom: _located ? 17 : 4),
                  children: [
                    TileLayer(
                      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                      userAgentPackageName: 'com.agoriya.app',
                    ),
                  ],
                ),
                // Lifted so the pin's tip, not its middle, marks the centre.
                const IgnorePointer(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: 48),
                    child: Icon(Icons.location_pin, size: 48, color: AppTheme.error),
                  ),
                ),
                _searchBox(),
              ],
            ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: ElevatedButton(
            onPressed: _start == null ? null : () => Navigator.pop(context, _map.camera.center),
            child: const Text('Use this location'),
          ),
        ),
      ),
    );
  }
}
