import 'package:agoriya/data/models/shift_model.dart';
import 'package:agoriya/data/repositories/firestore_repository.dart'
    show AccountHasReportsException;
import 'package:agoriya/features/assistant/assistant_data.dart';
import 'package:agoriya/features/assistant/place_search.dart';

/// An in-memory stand-in for the assistant's data layer, shared by the tests.
class FakeData implements AssistantData {
  final people = const [
    OrgMember('ravi', 'Ravi Kumar'),
    OrgMember('sunita', 'Sunita Rao'),
    OrgMember('amit', 'Amit Shah'),
    OrgMember('owner', 'The Owner'),
  ];
  List<ShiftModel> shiftList = [
    const ShiftModel(id: 's1', name: 'Morning', startMinute: 540, endMinute: 1080, userIds: ['ravi']),
    const ShiftModel(id: 's2', name: 'Evening'),
  ];
  final List<String> calls = [];
  final List<ShiftModel> saved = [];
  bool deleteHasReports = false;

  @override
  Future<List<OrgMember>> members() async => people;
  @override
  Future<List<ShiftModel>> shifts() async => shiftList;
  @override
  Future<String> saveShift(ShiftModel s) async {
    calls.add('save:${s.name}');
    saved.add(s);
    return 'new1';
  }

  @override
  Future<void> deleteShift(String id) async => calls.add('delete-shift:$id');
  @override
  Future<void> assignUsers(String shiftId, List<String> ids) async =>
      calls.add('assign:$shiftId:${ids.join(',')}');
  @override
  Future<void> removeUsers(String shiftId, List<String> ids) async =>
      calls.add('remove:$shiftId:${ids.join(',')}');
  @override
  Future<void> retryReminders(String shiftId) async => calls.add('retry:$shiftId');
  @override
  Future<void> deleteMember(String id) async {
    if (deleteHasReports) throw AccountHasReportsException();
    calls.add('delete-member:$id');
  }

  @override
  Future<List<PlaceResult>> searchPlaces(String q) async => const [
        PlaceResult(name: 'Reliance Mall', address: 'Raipur', lat: 21.25, lng: 81.63)
      ];
  @override
  Future<List<Map<String, dynamic>>> teamToday() async => [];
  @override
  Future<List<Map<String, dynamic>>> memberHistory(String u, String m) async => [];
}
