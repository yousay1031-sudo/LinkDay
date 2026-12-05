import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../data/audit.dart';
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../data/fs_values.dart';
import '../data/staff_session.dart';
import '../models/school_timetable.dart';
import 'customer_service.dart';
import 'settings_service.dart';

/// 学校ごとの下校時刻の表（段2。2026-12-05）
///
/// 保存先: facilities/{facilityId}/schools/{id}（1 校 1 文書。表は小さいので全体を購読する）。
/// 書き込みは 1 校の文書ごと（同じ学校を 2 台で同時に直すと後勝ち）。担当者が必要。
class SchoolService extends ChangeNotifier {
  SchoolService._();
  static final SchoolService instance = SchoolService._();

  final Map<String, SchoolTimetable> _cache = {};
  final Map<String, Map<String, dynamic>> _base = {};
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _sub;
  bool _attached = false;
  bool get isAttached => _attached;

  CollectionReference<Map<String, dynamic>> get _col =>
      FacilityContext.instance.col(FsPaths.schools);

  Future<void> attach({Duration timeout = const Duration(seconds: 10)}) async {
    await detach();
    _attached = true;
    final first = Completer<void>();
    _sub = _col.snapshots().listen((snap) {
      var changed = false;
      for (final ch in snap.docChanges) {
        final id = ch.doc.id;
        if (ch.type == DocumentChangeType.removed) {
          changed |= _cache.remove(id) != null;
          _base.remove(id);
          continue;
        }
        final d = ch.doc.data();
        if (d == null) continue;
        final s = SchoolTimetable.fromFirestore(id, d);
        final normalized = s.toFirestoreData();
        final known = _base[id];
        if (known != null && fsChangedFields(known, normalized).isEmpty) continue;
        _base[id] = normalized;
        _cache[id] = s;
        changed = true;
      }
      if (!first.isCompleted) first.complete();
      if (changed) notifyListeners();
    }, onError: (Object e) {
      DataErrors.report('学校の下校時刻の表を読み込めませんでした（${DataErrors.describe(e)}）');
      if (!first.isCompleted) first.complete();
    });
    await first.future.timeout(timeout, onTimeout: () {});
  }

  Future<void> detach() async {
    await _sub?.cancel();
    _sub = null;
    _cache.clear();
    _base.clear();
    _attached = false;
  }

  /// 登録した学校（名前の順）
  List<SchoolTimetable> get schools =>
      _cache.values.toList()..sort((a, b) => a.name.compareTo(b.name));

  SchoolTimetable? byId(String id) => _cache[id];

  /// 学校名で探す（前後の空白・全角の空白は無視）
  SchoolTimetable? byName(String? name) {
    final n = SchoolTimetable.normalizeName(name);
    if (n.isEmpty) return null;
    for (final s in _cache.values) {
      if (s.name == n) return s;
    }
    return null;
  }

  /// 一覧に出す学校名: 登録した学校と、在籍中の児童に入っている学校（名前の順）
  List<String> allSchoolNames() {
    final set = <String>{
      for (final s in _cache.values) s.name,
      for (final c in CustomerService.instance.getAllCustomers())
        if (SchoolTimetable.normalizeName(c.school).isNotEmpty)
          SchoolTimetable.normalizeName(c.school),
    };
    return set.toList()..sort();
  }

  /// その学校の、在籍中の児童の人数
  int childrenOf(String name) {
    final n = SchoolTimetable.normalizeName(name);
    return CustomerService.instance
        .getAllCustomers()
        .where((c) => SchoolTimetable.normalizeName(c.school) == n)
        .length;
  }

  /// 全体の「下校から何分後に迎えに行くか」
  int get globalOffset => SettingsService.instance.getSettings().pickupAfterDismissalMinutes;

  /// 学校を登録する（同じ名前があればそれを返す。担当者が必要）
  Future<SchoolTimetable> ensure(String name, {AuditStamp? stamp}) async {
    final have = byName(name);
    if (have != null) return have;
    final s = SchoolTimetable.create(const Uuid().v4(), name);
    if (s.name.isEmpty) throw ArgumentError('学校名が空です');
    await save(s, stamp: stamp, isNew: true);
    return s;
  }

  /// 1 校の表を保存する（担当者が必要）。変わっていなければ書かない
  Future<void> save(SchoolTimetable s, {AuditStamp? stamp, bool isNew = false}) async {
    final data = s.toFirestoreData();
    final base = _base[s.id];
    if (base != null && fsChangedFields(base, data).isEmpty) return;
    final st = stamp ?? await StaffSession.instance.requireStamp();
    final create = isNew || base == null;
    _cache[s.id] = s;
    _base[s.id] = data;
    notifyListeners();
    if (!FacilityContext.instance.isAttached) return;
    DataErrors.send(
      _col.doc(s.id).set({...data, ...(create ? st.toCreateFields() : st.toFields())},
          SetOptions(merge: true)),
      what: '学校の下校時刻（${s.name}）',
    );
  }
}
