/// One line describing a punch-in / punch-out anomaly, for History:
/// "Punched in 12 min late, 350 m from HQ". Same wording as the manager's
/// notification (functions/shifts.js anomalyText).
String anomalyLine(Map<String, dynamic>? a, {required bool punchIn}) {
  if (a == null) return '';
  final parts = <String>[];
  final late = (a['lateMinutes'] as num?)?.toInt() ?? 0;
  final early = (a['earlyMinutes'] as num?)?.toInt() ?? 0;
  final dist = (a['distanceM'] as num?)?.toInt() ?? 0;
  if (late > 0) parts.add('${_minutes(late)} late');
  if (early > 0) parts.add('${_minutes(early)} early');
  if (dist > 0) {
    final d = dist >= 1000 ? '${(dist / 1000).toStringAsFixed(1)} km' : '$dist m';
    final place = (a['locationName'] as String?)?.isNotEmpty == true
        ? a['locationName']
        : 'the location';
    parts.add('$d from $place');
  }
  if (parts.isEmpty) return '';
  return '${punchIn ? 'Punched in' : 'Punched out'} ${parts.join(', ')}';
}

/// "45 min" up to an hour, then "1h 5m" (or "2h").
String _minutes(int minutes) {
  if (minutes <= 60) return '$minutes min';
  final m = minutes % 60;
  return '${minutes ~/ 60}h${m == 0 ? '' : ' ${m}m'}';
}
