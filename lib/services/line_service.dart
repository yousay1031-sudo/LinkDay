import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../data/audit.dart';
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/line_automation_settings.dart';

/// 児童の LINE の連携の状態（アプリの表示用）
enum LineLinkState {
  /// 保護者ごとのつながりがある（ブロックしていない保護者が 1 人以上）
  linked,

  /// 古い形の連携だけ（段3-0 より前の連携・取り込みの LINE の ID）。Functions が予備として送る
  legacy,

  /// つながりはあるが、保護者が全員ブロックしている
  blocked,

  /// 連携していない
  none,
}

/// 保護者向け LINE の土台（段3-0。2026-12-09）
///
///  - facilities/{f}/lineLinkStatus（児童ごとの「連携しているか」）を購読する。
///    生の LINE の ID はアプリに来ない（lineContacts はルールで読めない）。
///  - facilities/{f}/lineUsage/{今月}（月の通数）を購読し、上限に近い・止めたときに職員へ知らせる。
///  - 事業所の設定の文書の `lineAutomation`（自動送信の設定）を読み書きする。
///    設定の他の項目（SettingsService）とは別の項目だけを書くので、互いに上書きしない。
class LineService extends ChangeNotifier {
  LineService._();
  static final LineService instance = LineService._();

  /// 時計（月の通数の月を決める。テストで差し替える）
  static DateTime Function() now = DateTime.now;

  static const String colLinkStatus = 'lineLinkStatus';
  static const String colUsage = 'lineUsage';
  static const String colMessageLog = 'lineMessageLog';
  static const String fieldAutomation = 'lineAutomation';

  final Map<String, LineLinkStatus> _status = {};
  LineAutomationSettings _automation = const LineAutomationSettings();
  bool _settingsDocExists = false;
  LineUsage? _usage;
  final List<StreamSubscription<Object?>> _subs = [];
  bool _attached = false;
  bool get isAttached => _attached;

  /// 日本時間の月（"YYYY-MM"。Functions の monthKeyJst と同じ）
  static String monthKeyJst(DateTime t) {
    final j = t.toUtc().add(const Duration(hours: 9));
    return '${j.year.toString().padLeft(4, '0')}-${j.month.toString().padLeft(2, '0')}';
  }

  DocumentReference<Map<String, dynamic>> get _settingsDoc =>
      FacilityContext.instance.col(FsPaths.settings).doc(FsPaths.settingsDocId);

  Future<void> attach({Duration timeout = const Duration(seconds: 10)}) async {
    await detach();
    _attached = true;
    final ctx = FacilityContext.instance;
    final waits = <Future<void>>[];
    Completer<void> firstOf(Stream<void> s, void Function(Object) onError) {
      final c = Completer<void>();
      _subs.add(s.listen((_) {
        if (!c.isCompleted) c.complete();
      }, onError: (Object e) {
        onError(e);
        if (!c.isCompleted) c.complete();
      }));
      return c;
    }

    waits.add(firstOf(ctx.col(colLinkStatus).snapshots().map((snap) {
      var changed = false;
      for (final ch in snap.docChanges) {
        if (ch.type == DocumentChangeType.removed) {
          changed |= _status.remove(ch.doc.id) != null;
          continue;
        }
        final d = ch.doc.data();
        if (d == null) continue;
        _status[ch.doc.id] = LineLinkStatus.fromFirestore(ch.doc.id, d, readTime: readTimestamp);
        changed = true;
      }
      if (changed) notifyListeners();
    }), (e) => DataErrors.report('LINE の連携状況を読み込めませんでした（${DataErrors.describe(e)}）'))
        .future);

    waits.add(firstOf(_settingsDoc.snapshots().map((snap) {
      _settingsDocExists = snap.exists;
      final next = LineAutomationSettings.read(snap.data()?[fieldAutomation]);
      if (next != _automation) {
        _automation = next;
        notifyListeners();
      }
    }), (e) {}).future);

    final month = monthKeyJst(now());
    waits.add(firstOf(ctx.col(colUsage).doc(month).snapshots().map((snap) {
      final d = snap.data();
      final next = d == null
          ? null
          : LineUsage(
              month: month,
              count: d['count'] is num ? (d['count'] as num).toInt() : 0,
              limit: d['limit'] is num ? (d['limit'] as num).toInt() : _automation.monthlyLimit,
              stoppedAt: readTimestamp(d['stoppedAt']),
            );
      _usage = next;
      notifyListeners();
    }), (e) => DataErrors.report('LINE の通数を読み込めませんでした（${DataErrors.describe(e)}）'))
        .future);

    await Future.wait(waits).timeout(timeout, onTimeout: () => const []);
  }

  Future<void> detach() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _status.clear();
    _automation = const LineAutomationSettings();
    _settingsDocExists = false;
    _usage = null;
    _attached = false;
  }

  // ── 連携の状態 ──────────────────────────────────────────────

  LineLinkStatus? statusOf(String customerId) => _status[customerId];

  static final RegExp _lineUserId = RegExp(r'^U[0-9a-fA-F]{32}$');

  /// 古い形の連携（顧客の文書の lineUserId）があるか
  static bool hasLegacyLink(Customer c) => _lineUserId.hasMatch((c.lineUserId ?? '').trim());

  LineLinkState stateOf(Customer c) {
    final s = _status[c.id];
    if (s != null && s.linked) return LineLinkState.linked;
    if (s != null && s.contacts.isNotEmpty) return LineLinkState.blocked;
    if (hasLegacyLink(c)) return LineLinkState.legacy;
    return LineLinkState.none;
  }

  /// 空き枠のお知らせを送れる（新しいつながり、または古い形の連携）
  bool canNotify(Customer c) {
    final st = stateOf(c);
    return st == LineLinkState.linked || st == LineLinkState.legacy;
  }

  /// 一覧などに出す短い言葉
  String labelOf(Customer c) {
    final s = _status[c.id];
    switch (stateOf(c)) {
      case LineLinkState.linked:
        final n = s!.activeCount;
        return n >= 2 ? 'LINE 連携済み（保護者 $n人）' : 'LINE 連携済み';
      case LineLinkState.legacy:
        return 'LINE 連携済み（古い形）';
      case LineLinkState.blocked:
        return 'LINE ブロック中';
      case LineLinkState.none:
        return 'LINE 未連携';
    }
  }

  // ── 月の通数 ────────────────────────────────────────────────

  /// 今月の通数（まだ 1 通も送っていなければ null）
  LineUsage? get usage => _usage;

  /// 上限に近い・止めた（職員に知らせる）
  bool get usageNeedsAttention => _usage?.needsAttention ?? false;

  // ── 自動送信の設定 ──────────────────────────────────────────

  LineAutomationSettings get automation => _automation;

  /// 自動送信の設定を保存する（担当者が必要。lineAutomation の項目だけを書く）
  Future<void> saveAutomation(LineAutomationSettings s) async {
    final next = s.normalized();
    final stamp = await StaffSession.instance.requireStamp();
    _automation = next;
    notifyListeners();
    if (!FacilityContext.instance.isAttached) return;
    DataErrors.send(
      _settingsDoc.set({
        fieldAutomation: next.toMap(),
        ...(_settingsDocExists ? stamp.toFields() : stamp.toCreateFields()),
      }, SetOptions(merge: true)),
      what: '設定（LINE の自動送信）',
    );
  }

  /// テスト用: 保存先を使わずに状態を入れる
  @visibleForTesting
  void debugSet({Map<String, LineLinkStatus>? status, LineUsage? usage, LineAutomationSettings? automation}) {
    if (status != null) {
      _status
        ..clear()
        ..addAll(status);
    }
    _usage = usage;
    if (automation != null) _automation = automation;
    notifyListeners();
  }
}
