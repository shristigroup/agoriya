import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';

/// A place for punch-in or punch-out, picked by the owner (name + address from
/// a place search, plus the coordinates).
class ShiftLocation {
  final double lat;
  final double lng;
  final String name;
  final String? address;

  const ShiftLocation({
    required this.lat,
    required this.lng,
    required this.name,
    this.address,
  });

  factory ShiftLocation.fromMap(Map<String, dynamic> m) => ShiftLocation(
        lat: (m['lat'] as num).toDouble(),
        lng: (m['lng'] as num).toDouble(),
        name: m['name'] as String? ?? '',
        address: m['address'] as String?,
      );

  Map<String, dynamic> toMap() => {
        'lat': lat,
        'lng': lng,
        'name': name,
        if (address != null) 'address': address,
      };
}

/// A shift: Codes/{code}/Shifts/{id}. Times are minutes after midnight in [timezone]. A shift may have times, a location, or both. [outLocation] null means
/// "same place as punch-in".
class ShiftModel {
  static const int defaultRadiusM = 100;
  static const int defaultGraceMinutes = 15;
  static const int defaultRemindAfterMinutes = 10; // also in functions/shifts.js

  /// For a shift saved without a timezone.
  static const String defaultTimezone = 'Asia/Kolkata';

  final String id;
  final String name;

  /// IANA name (e.g. "Asia/Kolkata"): the times below are on a clock in this zone.
  final String timezone;
  final int? startMinute;
  final int? endMinute;
  final bool endNextDay;
  final ShiftLocation? inLocation;
  final ShiftLocation? outLocation;
  final int radiusM;

  /// Punching in this much after the start, or out this much before the end, is fine.
  final int graceMinutes;

  /// The server reminds this long after the start and end.
  final int remindAfterMinutes;

  /// Days the shift does not run, in the owner's own words (for example
  /// "Sundays, and 2nd and 4th Saturdays"). The server reads it when it queues reminders.
  final String? excludeDays;
  final List<String> userIds;

  const ShiftModel({
    required this.id,
    required this.name,
    this.timezone = defaultTimezone,
    this.startMinute,
    this.endMinute,
    this.endNextDay = false,
    this.inLocation,
    this.outLocation,
    this.radiusM = defaultRadiusM,
    this.graceMinutes = defaultGraceMinutes,
    this.remindAfterMinutes = defaultRemindAfterMinutes,
    this.excludeDays,
    this.userIds = const [],
  });

  ShiftLocation? get effectiveOutLocation => outLocation ?? inLocation;
  bool get hasTimes => startMinute != null || endMinute != null;

  factory ShiftModel.fromMap(String id, Map<String, dynamic> m) => ShiftModel(
        id: id,
        name: m['name'] as String? ?? '',
        timezone: (m['timezone'] as String?)?.isNotEmpty == true
            ? m['timezone'] as String
            : defaultTimezone,
        startMinute: (m['startMinute'] as num?)?.toInt(),
        endMinute: (m['endMinute'] as num?)?.toInt(),
        endNextDay: m['endNextDay'] as bool? ?? false,
        inLocation: m['inLocation'] is Map
            ? ShiftLocation.fromMap(Map<String, dynamic>.from(m['inLocation']))
            : null,
        outLocation: m['outLocation'] is Map
            ? ShiftLocation.fromMap(Map<String, dynamic>.from(m['outLocation']))
            : null,
        radiusM: (m['radiusM'] as num?)?.toInt() ?? defaultRadiusM,
        graceMinutes: (m['graceMinutes'] as num?)?.toInt() ?? defaultGraceMinutes,
        remindAfterMinutes: (m['remindAfterMinutes'] as num?)?.toInt() ?? defaultRemindAfterMinutes,
        excludeDays: (m['excludeDays'] as String?)?.trim().isNotEmpty == true ? m['excludeDays'] as String : null,
        userIds: List<String>.from(m['userIds'] as List? ?? const []),
      );

  factory ShiftModel.fromDoc(DocumentSnapshot doc) =>
      ShiftModel.fromMap(doc.id, doc.data() as Map<String, dynamic>);

  Map<String, dynamic> toMap() => {
        'name': name,
        'timezone': timezone,
        if (startMinute != null) 'startMinute': startMinute,
        if (endMinute != null) 'endMinute': endMinute,
        if (endNextDay) 'endNextDay': true,
        if (inLocation != null) 'inLocation': inLocation!.toMap(),
        if (outLocation != null) 'outLocation': outLocation!.toMap(),
        'radiusM': radiusM,
        'graceMinutes': graceMinutes,
        'remindAfterMinutes': remindAfterMinutes,
        if (excludeDays != null) 'excludeDays': excludeDays,
        'userIds': userIds,
      };

  /// The copy kept on the phone (see ShiftService.myShift): the id plus the fields.
  String toJson() => jsonEncode({'id': id, ...toMap()});

  factory ShiftModel.fromJson(String json) {
    final m = Map<String, dynamic>.from(jsonDecode(json) as Map);
    return ShiftModel.fromMap(m['id'] as String? ?? '', m);
  }

  ShiftModel copyWith({
    String? name,
    String? timezone,
    int? startMinute,
    int? endMinute,
    bool? endNextDay,
    ShiftLocation? inLocation,
    ShiftLocation? outLocation,
    int? radiusM,
    int? graceMinutes,
    int? remindAfterMinutes,
    String? excludeDays,
    List<String>? userIds,
    bool clearTimes = false,
    bool clearExcludeDays = false,
    bool clearOutLocation = false,
  }) =>
      ShiftModel(
        id: id,
        name: name ?? this.name,
        timezone: timezone ?? this.timezone,
        startMinute: clearTimes ? null : (startMinute ?? this.startMinute),
        endMinute: clearTimes ? null : (endMinute ?? this.endMinute),
        endNextDay: clearTimes ? false : (endNextDay ?? this.endNextDay),
        inLocation: inLocation ?? this.inLocation,
        outLocation: clearOutLocation ? null : (outLocation ?? this.outLocation),
        radiusM: radiusM ?? this.radiusM,
        graceMinutes: graceMinutes ?? this.graceMinutes,
        remindAfterMinutes: remindAfterMinutes ?? this.remindAfterMinutes,
        excludeDays: clearExcludeDays ? null : (excludeDays ?? this.excludeDays),
        userIds: userIds ?? this.userIds,
      );

  /// "09:30 - 18:00", "22:00 - 06:00 (next day)", or "" when there are no times.
  String get timeLabel {
    String fmt(int? m) => m == null
        ? '--:--'
        : '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    if (!hasTimes) return '';
    return '${fmt(startMinute)} - ${fmt(endMinute)}${endNextDay ? ' (next day)' : ''}';
  }
}
