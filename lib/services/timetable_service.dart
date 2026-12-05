import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/audit.dart';
import '../data/facility_context.dart';
import '../data/fs_values.dart';
import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/school_timetable.dart';
import '../models/weekly_schedule.dart';
import '../utils/week_util.dart';
import 'customer_service.dart';
import 'school_service.dart';
import 'weekly_schedule_service.dart';

/// 時間割の入力で、1 つのマス（学校 × 学年 × 日）に選んだもの
enum DayChoiceKind {
  /// 下校の型（「5時間」など）
  type,

  /// お迎えなし
  none,

  /// 手で時刻を入れる（お迎えの時刻そのもの）
  time,

  /// 未設定（予定には何も入れない）
  unset,
}

class DayChoice {
  final DayChoiceKind kind;
  final String? typeId;

  /// 選んだときの型の名前（型の名前を後で変えても、保存の中身で何を選んだか分かるように）
  final String? typeName;

  /// [DayChoiceKind.time] のときのお迎えの時刻
  final String? time;

  const DayChoice._(this.kind, {this.typeId, this.typeName, this.time});
  const DayChoice.unset() : this._(DayChoiceKind.unset);
  const DayChoice.none() : this._(DayChoiceKind.none);
  const DayChoice.type(String id, String name)
      : this._(DayChoiceKind.type, typeId: id, typeName: name);
  const DayChoice.time(String t) : this._(DayChoiceKind.time, time: t);

  bool get isUnset => kind == DayChoiceKind.unset;

  Map<String, dynamic> toFields() => {
        'kind': kind.name,
        'typeId': typeId,
        'typeName': typeName,
        'time': time,
      };

  static DayChoice read(Map<String, dynamic> d) {
    switch (readString(d['kind'])) {
      case 'type':
        final id = readString(d['typeId']);
        return id == null ? const DayChoice.unset() : DayChoice.type(id, readString(d['typeName']) ?? '');
      case 'none':
        return const DayChoice.none();
      case 'time':
        final t = readString(d['time']);
        return t == null ? const DayChoice.unset() : DayChoice.time(t);
      default:
        return const DayChoice.unset();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is DayChoice && other.kind == kind && other.typeId == typeId && other.time == time;

  @override
  int get hashCode => Object.hash(kind, typeId, time);
}

/// 行（学校 × 学年）
class TimetableRowKey {
  final String school;
  final String grade;
  const TimetableRowKey(this.school, this.grade);

  /// 保存の名前に使う印（学校名と学年から作る。FNV-1a 32 ビット）
  String get id {
    var h = 0x811c9dc5;
    // 掛け算は 2^53 を超えないように分ける（ブラウザでも同じ値になる）:
    // h × 0x01000193 ≡ h × 0x193 + (h の下 8 ビット) × 2^24 （mod 2^32）
    for (final u in '$school|$grade'.codeUnits) {
      h = (h ^ u) % 0x100000000;
      h = (h * 0x193 + (h % 0x100) * 0x1000000) % 0x100000000;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  @override
  bool operator ==(Object other) =>
      other is TimetableRowKey && other.school == school && other.grade == grade;

  @override
  int get hashCode => Object.hash(school, grade);
}

/// 時間割の入力の 1 行（その週に利用の予定がある、同じ学校・同じ学年の児童）
class TimetableRow {
  final TimetableRowKey key;

  /// 曜日（1=月〜6=土）→ その日に利用の予定がある児童（ふりがなの順）
  final Map<int, List<Customer>> kids;
  const TimetableRow(this.key, this.kids);

  /// その週に利用の予定がある児童（重ならない）
  int get total => {for (final l in kids.values) ...l.map((c) => c.id)}.length;
}

/// 1 週間分の時間割の入力
class TimetableWeek {
  final DateTime monday;
  final List<TimetableRow> rows;

  /// その週に利用の予定があり、学校か学年が入っていない児童
  final List<Customer> unsetChildren;

  /// この週に保存した選択（行の印・曜日 → 選択）
  final Map<(String, int), DayChoice> stored;

  /// 前の週の同じ曜日の選択（この週に保存が無いマスの最初の値）
  final Map<(String, int), DayChoice> previous;

  const TimetableWeek(this.monday, this.rows, this.unsetChildren, this.stored, this.previous);

  /// マスの最初の値（この週に保存した値 → 前の週の同じ曜日 → 未設定）
  (DayChoice, bool fromPrevious) initialOf(TimetableRowKey k, int weekday) {
    final s = stored[(k.id, weekday)];
    if (s != null) return (s, false);
    final p = previous[(k.id, weekday)];
    if (p != null && !p.isUnset) return (p, true);
    return (const DayChoice.unset(), false);
  }
}

/// 保存した結果
class TimetableSaveResult {
  /// 時刻（またはお迎えなし）を入れた児童（重ならない）
  final Set<String> applied;

  /// 手で入れた時刻があるので上書きしなかった児童（重ならない。1 日でも上書きしなかった日があれば入る）
  final Set<String> byHand;

  /// 型を選んだが下校時刻が入っていない（学校が未登録・時刻が空）マス
  final List<String> noTime;

  const TimetableSaveResult(this.applied, this.byHand, this.noTime);
}

/// 時間割の入力（段2 の 2。2026-12-05）
///
/// 保存先: facilities/{facilityId}/schoolDayChoices/{YYYY-MM-DD}_{行の印}
/// （date・school・grade・kind・typeId・typeName・time と記録欄）。1 マス 1 文書なので、
/// 2 台で別のマスを直しても両方残る。
/// 保存すると、その日の対象の児童の予定にお迎えの時刻（下校時刻 + 迎えに行くまでの分）を入れる
/// （[WeeklyScheduleService.applySchoolTimes]。手で入れた時刻は上書きしない）。
class TimetableService {
  TimetableService._();
  static final TimetableService instance = TimetableService._();

  CollectionReference<Map<String, dynamic>> get _col =>
      FacilityContext.instance.col(FsPaths.schoolDayChoices);

  static String docId(DateTime date, TimetableRowKey k) => '${dateOnlyToString(date)}_${k.id}';

  /// 月〜土（日曜は出さない）
  static const List<int> weekdays = [1, 2, 3, 4, 5, 6];

  static int gradeOrder(String g) {
    final i = Customer.kGrades.indexOf(g);
    return i < 0 ? 99 : i;
  }

  /// 週の行を作る（その週に利用の予定がある児童から。テストでも使う）
  static (List<TimetableRow>, List<Customer>) buildRows(
    DateTime monday, {
    required List<ScheduleEntry> Function(DateTime date) entriesOn,
    required Customer? Function(String id) customerOf,
  }) {
    final rows = <TimetableRowKey, Map<int, List<Customer>>>{};
    final unset = <String, Customer>{};
    for (final wd in weekdays) {
      final date = DateTime(monday.year, monday.month, monday.day + wd - 1);
      for (final e in entriesOn(date)) {
        if (e.status == ScheduleStatus.cancelled) continue;
        final c = customerOf(e.customerId);
        if (c == null || !c.isActive) continue;
        final school = SchoolTimetable.normalizeName(c.school);
        final grade = c.grade;
        if (school.isEmpty || grade == null) {
          unset[c.id] = c;
          continue;
        }
        ((rows[TimetableRowKey(school, grade)] ??= {})[wd] ??= []).add(c);
      }
    }
    int byKana(Customer a, Customer b) => a.nameKana.compareTo(b.nameKana);
    final list = [
      for (final e in rows.entries)
        TimetableRow(e.key, {for (final d in e.value.entries) d.key: d.value..sort(byKana)}),
    ]..sort((a, b) {
        final s = a.key.school.compareTo(b.key.school);
        return s != 0 ? s : gradeOrder(a.key.grade).compareTo(gradeOrder(b.key.grade));
      });
    return (list, unset.values.toList()..sort(byKana));
  }

  /// その週を読む（予定が無ければ定期利用曜日から作る。前の週の選択も読む）
  Future<TimetableWeek> load(DateTime anyDay) async {
    final monday = WeekUtil.weekStartFromDate(anyDay);
    final w = WeeklyScheduleService.instance;
    final customers = CustomerService.instance;
    await w.getOrCreateSchedule(monday, customers.getAllCustomers());
    final (rows, unset) = buildRows(monday,
        entriesOn: w.getAllEntriesForDate, customerOf: customers.getCustomerById);
    final prevMonday = DateTime(monday.year, monday.month, monday.day - 7);
    final stored = <(String, int), DayChoice>{}, previous = <(String, int), DayChoice>{};
    if (FacilityContext.instance.isAttached) {
      final snap = await _col
          .where('date', isGreaterThanOrEqualTo: dateOnlyToString(prevMonday))
          .where('date', isLessThanOrEqualTo: dateOnlyToString(monday.add(const Duration(days: 6))))
          .get();
      for (final d in snap.docs) {
        final f = d.data();
        final date = dateOnlyFromString(f['date']);
        final school = readString(f['school']), grade = readString(f['grade']);
        if (date == null || school == null || grade == null) continue;
        final key = (TimetableRowKey(school, grade).id, date.weekday);
        (date.isBefore(monday) ? previous : stored)[key] = DayChoice.read(f);
      }
    }
    return TimetableWeek(monday, rows, unset, stored, previous);
  }

  /// その行・その日の選択から、予定に入れるもの（下校時刻が無ければ null）
  static SchoolTimeAction? actionOf(TimetableRowKey k, DayChoice c) {
    switch (c.kind) {
      case DayChoiceKind.none:
        return const SchoolTimeAction.none();
      case DayChoiceKind.time:
        return SchoolTimeAction.time(c.time!);
      case DayChoiceKind.unset:
        return null;
      case DayChoiceKind.type:
        final s = SchoolService.instance.byName(k.school);
        final t = s?.pickupTimeOf(k.grade, c.typeId!, SchoolService.instance.globalOffset);
        return t == null ? null : SchoolTimeAction.time(t);
    }
  }

  /// 選んだものを保存し、その日の対象の児童の予定にお迎えの時刻を入れる（担当者が必要）。
  /// [cells] は画面に出しているすべてのマス（前の週から引き継いだ値も含む）
  Future<TimetableSaveResult> save(
    TimetableWeek week,
    Map<(TimetableRowKey, int), DayChoice> cells,
  ) async {
    final stamp = await StaffSession.instance.requireStamp();
    // 1) 選択を保存する（変わったマスだけ。前の週から引き継いだ値は、この週の値として残す）
    final batch = FacilityContext.instance.isAttached ? FacilityContext.instance.db.batch() : null;
    var writes = 0;
    for (final MapEntry(key: (k, wd), value: c) in cells.entries) {
      final had = week.stored[(k.id, wd)];
      if (had == c || (had == null && c.isUnset)) continue;
      final date = DateTime(week.monday.year, week.monday.month, week.monday.day + wd - 1);
      batch?.set(
        _col.doc(docId(date, k)),
        {
          'date': dateOnlyToString(date),
          'school': k.school,
          'grade': k.grade,
          ...c.toFields(),
          ...(had == null ? stamp.toCreateFields() : stamp.toFields()),
        },
      );
      writes++;
    }
    if (batch != null && writes > 0) await batch.commit();
    // 2) 予定に入れる
    final rows = {for (final r in week.rows) r.key: r};
    final applied = <String>{}, byHand = <String>{};
    final noTime = <String>[];
    final byDate = <int, Map<String, SchoolTimeAction>>{};
    for (final MapEntry(key: (k, wd), value: c) in cells.entries) {
      if (c.isUnset) continue;
      final kids = rows[k]?.kids[wd] ?? const [];
      if (kids.isEmpty) continue;
      final a = actionOf(k, c);
      if (a == null) {
        noTime.add('${k.school} ${k.grade}（${_wd[wd - 1]}）');
        continue;
      }
      final m = byDate[wd] ??= {};
      for (final kid in kids) {
        m[kid.id] = a;
      }
    }
    for (final MapEntry(key: wd, value: actions) in byDate.entries) {
      final date = DateTime(week.monday.year, week.monday.month, week.monday.day + wd - 1);
      final o = await WeeklyScheduleService.instance.applySchoolTimes(date, actions,
          customerOf: CustomerService.instance.getCustomerById, stamp: stamp);
      applied.addAll(o.applied);
      byHand.addAll(o.byHand);
    }
    return TimetableSaveResult(applied, byHand, noTime);
  }

  static const _wd = ['月', '火', '水', '木', '金', '土', '日'];

  /// 今日より先の日に保存した、型の選択（[schoolName] を渡せばその学校だけ）
  Future<List<(DateTime, TimetableRowKey, DayChoice)>> futureTypeChoices(
      {required DateTime today, String? schoolName}) async {
    if (!FacilityContext.instance.isAttached) return const [];
    final snap = await _col.where('date', isGreaterThan: dateOnlyToString(today)).get();
    final n = schoolName == null ? null : SchoolTimetable.normalizeName(schoolName);
    return [
      for (final d in snap.docs)
        if (readString(d.data()['kind']) == 'type' &&
            (n == null || readString(d.data()['school']) == n) &&
            dateOnlyFromString(d.data()['date']) != null &&
            readString(d.data()['school']) != null &&
            readString(d.data()['grade']) != null)
          (
            dateOnlyFromString(d.data()['date'])!,
            TimetableRowKey(readString(d.data()['school'])!, readString(d.data()['grade'])!),
            DayChoice.read(d.data()),
          ),
    ];
  }

  /// 学校の表（下校時刻・迎えに行くまでの分）を直したあと、今日より先の日に時間割の入力で
  /// 入れた予定の時刻を直す（担当者が必要）。手で入れた時刻・まとめて入れた時刻は直さない
  Future<TimetableSaveResult> reapplyFuture(
      {required DateTime today, String? schoolName, AuditStamp? stamp}) async {
    final choices = await futureTypeChoices(today: today, schoolName: schoolName);
    final applied = <String>{}, byHand = <String>{};
    final noTime = <String>[];
    if (choices.isEmpty) return TimetableSaveResult(applied, byHand, noTime);
    final st = stamp ?? await StaffSession.instance.requireStamp();
    final w = WeeklyScheduleService.instance;
    final customers = CustomerService.instance;
    final byDate = <DateTime, Map<String, SchoolTimeAction>>{};
    for (final (date, k, c) in choices) {
      await w.ensureWeek(WeekUtil.weekKeyFromDate(date));
      final a = actionOf(k, c);
      if (a == null) {
        noTime.add('${k.school} ${k.grade}（${date.month}/${date.day}）');
        continue;
      }
      for (final e in w.getAllEntriesForDate(date)) {
        final kid = customers.getCustomerById(e.customerId);
        if (kid == null ||
            SchoolTimetable.normalizeName(kid.school) != k.school ||
            kid.grade != k.grade) {
          continue;
        }
        (byDate[date] ??= {})[kid.id] = a;
      }
    }
    for (final MapEntry(key: date, value: actions) in byDate.entries) {
      final o = await w.applySchoolTimes(date, actions,
          customerOf: customers.getCustomerById, onlySchoolSource: true, stamp: st);
      applied.addAll(o.applied);
      byHand.addAll(o.byHand);
    }
    return TimetableSaveResult(applied, byHand, noTime);
  }
}
