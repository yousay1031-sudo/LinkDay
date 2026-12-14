import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/account_session.dart';
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../data/staff_session.dart';
import '../models/shift.dart';

/// 事業所の暦とシフトの表（2026-12-14 段B0・B1）。
///
/// 読むのは事業所の全員（共用の端末を含む）。書くのは管理者（個人アカウント）だけ
/// （firestore.rules でも同じ）。1 日・1 マスずつ、ほかの日・マスを書き換えない形で書く
/// （set の merge で、変える日・マスの中だけを書く。空にするときは消す）。
class ShiftService {
  ShiftService._();
  static final ShiftService instance = ShiftService._();

  CollectionReference<Map<String, dynamic>> get _cal =>
      FacilityContext.instance.col(FsPaths.calendarMonths);
  CollectionReference<Map<String, dynamic>> get _shift =>
      FacilityContext.instance.col(FsPaths.shiftMonths);

  /// 書けるか（管理者の個人アカウント）
  static bool get canEdit => AccountSession.instance.isPersonal && AccountSession.instance.isAdmin;

  // ── 読む ───────────────────────────────────────────────

  Stream<Map<int, CalendarOverride>> watchCalendar(int year, int month) =>
      _cal.doc(monthKeyOf(year, month)).snapshots().map((s) => calendarFrom(s.data()));

  static Map<int, CalendarOverride> calendarFrom(Map<String, dynamic>? d) {
    final out = <int, CalendarOverride>{};
    final days = d?['days'];
    if (days is Map) {
      days.forEach((k, v) {
        final day = int.tryParse('$k');
        final o = CalendarOverride.fromMap(v);
        if (day != null && day >= 1 && day <= 31 && o != null) out[day] = o;
      });
    }
    return out;
  }

  Stream<ShiftMonth> watchShift(int year, int month) => _shift
      .doc(monthKeyOf(year, month))
      .snapshots()
      .map((s) => ShiftMonth.fromFirestore(year, month, s.data()));

  /// 1 回だけ読む（前の月から写すとき）
  Future<ShiftMonth> readShift(int year, int month) async {
    final s = await _shift.doc(monthKeyOf(year, month)).get();
    return ShiftMonth.fromFirestore(year, month, s.data());
  }

  // ── 書く（管理者だけ）────────────────────────────────────

  Future<Map<String, dynamic>> _stamp() async {
    if (!canEdit) throw StateError('シフトと暦を直せるのは管理者です');
    final s = await StaffSession.instance.requireStamp();
    return s.toFields();
  }

  /// 開所・休業を切り替える。[open] が null ならふだんの設定（曜日・祝日の扱い）に戻す
  Future<void> setOpen(int year, int month, int day, bool? open) async {
    final st = await _stamp();
    DataErrors.send(
      _cal.doc(monthKeyOf(year, month)).set({
        'days': {
          dayKeyOf(day): {'open': open ?? FieldValue.delete()},
        },
        ...st,
      }, SetOptions(merge: true)),
      what: '事業所の暦（開所日）',
    );
  }

  static const int maxEventLength = 20;

  /// 行事の名前（空なら消す）
  Future<void> setEvent(int year, int month, int day, String? event) async {
    final st = await _stamp();
    var e = (event ?? '').trim();
    if (e.runes.length > maxEventLength) e = String.fromCharCodes(e.runes.take(maxEventLength));
    DataErrors.send(
      _cal.doc(monthKeyOf(year, month)).set({
        'days': {
          dayKeyOf(day): {'event': e.isEmpty ? FieldValue.delete() : e},
        },
        ...st,
      }, SetOptions(merge: true)),
      what: '事業所の暦（行事）',
    );
  }

  static Object _cellValue(ShiftCell? c) => c == null || c.isEmpty
      ? FieldValue.delete()
      : {
          'k': c.kind ?? FieldValue.delete(),
          'from': c.from ?? FieldValue.delete(),
          'to': c.to ?? FieldValue.delete(),
        };

  /// 1 マスを書く（null・空なら消す＝開所日は出勤）
  Future<void> setCell(int year, int month, String staffId, int day, ShiftCell? cell) =>
      setCells(year, month, {
        staffId: {day: cell}
      });

  /// いくつかのマスをまとめて書く（写し・下書き）。書かないマスはそのまま
  Future<void> setCells(int year, int month, Map<String, Map<int, ShiftCell?>> cells) async {
    if (cells.values.every((m) => m.isEmpty)) return;
    final st = await _stamp();
    DataErrors.send(
      _shift.doc(monthKeyOf(year, month)).set({
        'cells': {
          for (final e in cells.entries)
            if (e.value.isNotEmpty)
              e.key: {for (final c in e.value.entries) dayKeyOf(c.key): _cellValue(c.value)},
        },
        ...st,
      }, SetOptions(merge: true)),
      what: 'シフト',
    );
  }
}
