/// Today's date in UTC as yyyy-MM-dd: the day key for credits and the daily chat
/// reset, the same for everyone. The Firestore rules compute the same value
/// (firestore.rules, utcDate).
String utcDateString(DateTime now) {
  final t = now.toUtc();
  return '${t.year.toString().padLeft(4, '0')}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';
}
