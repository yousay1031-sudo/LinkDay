import 'package:flutter/foundation.dart';

/// 利用当日の確認の状態（段3-C。2026-12-10）。
///
/// 保存の値は Functions（functions/src/dayConfirm.ts の ConfirmStatus）と同じ。
/// [beforeSend] は保存しない（まだ記録の無い児童の表示だけ）。
enum PickupConfirmState {
  /// 送る前（まだ記録が無い。LINE とつながっている）
  beforeSend('送る前'),

  /// 送った（返事待ち）
  sent('送った'),

  /// 再送した（返事待ち）
  resent('再送した'),

  /// はい
  yes('はい'),

  /// 「いいえ」を押して、「本当によろしいですか」を確かめ中
  confirmingNo('いいえを確認中'),

  /// 中止（LINE または電話）
  cancelled('中止'),

  /// 電話待ち（返事が無い・送れなかった）
  phoneWait('電話待ち'),

  /// 職員が電話で確認した
  phoneOk('電話で確認済み'),

  /// LINE とつながっていない（送らない）
  notLinked('LINE 未連携');

  const PickupConfirmState(this.label);
  final String label;

  static PickupConfirmState? fromStored(Object? v) {
    switch (v) {
      case 'sent':
        return sent;
      case 'resent':
        return resent;
      case 'yes':
        return yes;
      case 'confirming_no':
        return confirmingNo;
      case 'cancelled':
        return cancelled;
      case 'phone_wait':
        return phoneWait;
      case 'phone_ok':
        return phoneOk;
      case 'not_linked':
        return notLinked;
    }
    return null;
  }

  /// 職員が「電話で確認した」を付けられる
  bool get canMarkPhoneOk => this != cancelled && this != phoneOk && this != yes;

  /// 職員が「電話で中止」にできる
  bool get canCancelByPhone => this != cancelled;

  /// 返事を待っている（送った・再送した・いいえを確認中）
  bool get waiting => this == sent || this == resent || this == confirmingNo;
}

/// 職員が付けた電話の結果
@immutable
class PickupStaffAction {
  /// phone_ok / phone_cancel
  final String kind;
  final DateTime? at;
  final String staffName;
  const PickupStaffAction({required this.kind, this.at, required this.staffName});

  bool get isCancel => kind == 'phone_cancel';
}

/// facilities/{f}/pickupConfirmations/{日}_{児童}（Functions が書く。職員は電話の欄だけ）
@immutable
class PickupConfirmation {
  final String id;
  final String date;
  final String customerId;
  final String customerName;
  final PickupConfirmState state;

  /// 送ったお迎えの時刻（"14:40"。お迎えなし・時刻の無い児童は null）
  final String? pickupTime;
  final bool noPickup;
  final int sendCount;
  final DateTime? firstSentAt;
  final DateTime? lastSentAt;
  final DateTime? answeredAt;

  /// 選び直せる締め切り
  final DateTime? cutoffAt;

  /// 中止のもと（line / phone）
  final String? cancelSource;

  /// 電話待ちの理由（no_answer / send_failed / quota）
  final String? phoneWaitReason;
  final PickupStaffAction? staffAction;

  const PickupConfirmation({
    required this.id,
    required this.date,
    required this.customerId,
    required this.customerName,
    required this.state,
    this.pickupTime,
    this.noPickup = false,
    this.sendCount = 0,
    this.firstSentAt,
    this.lastSentAt,
    this.answeredAt,
    this.cutoffAt,
    this.cancelSource,
    this.phoneWaitReason,
    this.staffAction,
  });

  static const String collection = 'pickupConfirmations';

  static String docId(String dateKey, String customerId) => '${dateKey}_$customerId';

  /// 中止が電話で付いた
  bool get cancelledByPhone =>
      state == PickupConfirmState.cancelled &&
      (cancelSource == 'phone' || (staffAction?.isCancel ?? false));

  /// 電話待ちの理由の表示
  String? get phoneWaitReasonLabel {
    if (state != PickupConfirmState.phoneWait) return null;
    switch (phoneWaitReason) {
      case 'quota':
        return '月の上限で送れませんでした';
      case 'send_failed':
        return '送れませんでした（ブロックなど）';
      case 'no_answer':
        return '返事がありません';
    }
    return null;
  }

  static PickupConfirmation? fromFirestore(String id, Map<String, dynamic> d,
      {required DateTime? Function(Object?) readTime}) {
    final state = PickupConfirmState.fromStored(d['status']);
    final cid = d['customerId'];
    final date = d['date'];
    if (state == null || cid is! String || date is! String) return null;
    final sa = d['staffAction'];
    return PickupConfirmation(
      id: id,
      date: date,
      customerId: cid,
      customerName: d['customerName'] is String ? d['customerName'] as String : '',
      state: state,
      pickupTime: d['pickupTime'] is String ? d['pickupTime'] as String : null,
      noPickup: d['noPickup'] == true,
      sendCount: d['sendCount'] is num ? (d['sendCount'] as num).toInt() : 0,
      firstSentAt: readTime(d['firstSentAt']),
      lastSentAt: readTime(d['lastSentAt']),
      answeredAt: readTime(d['answeredAt']),
      cutoffAt: readTime(d['cutoffAt']),
      cancelSource: d['cancelSource'] is String ? d['cancelSource'] as String : null,
      phoneWaitReason: d['phoneWaitReason'] is String ? d['phoneWaitReason'] as String : null,
      staffAction: sa is Map && sa['kind'] is String
          ? PickupStaffAction(
              kind: sa['kind'] as String,
              at: readTime(sa['at']),
              staffName: sa['staffName'] is String ? sa['staffName'] as String : '',
            )
          : null,
    );
  }
}

/// 当日の確認の一覧の 1 行（予定のある児童と、記録のある児童を合わせたもの）
@immutable
class PickupConfirmRow {
  final String customerId;
  final String name;
  final PickupConfirmState state;

  /// 記録（まだ送る前・未連携で記録が無ければ null）
  final PickupConfirmation? record;

  /// 予定のお迎えの時刻（記録が無いときの表示用。"14:40"）
  final String? plannedPickupTime;

  /// 古い形の連携だけ（当日の確認の対象外）
  final bool legacyOnly;

  const PickupConfirmRow({
    required this.customerId,
    required this.name,
    required this.state,
    this.record,
    this.plannedPickupTime,
    this.legacyOnly = false,
  });

  /// お迎えの時刻の表示（送ったもの → 予定 → なし）
  String get pickupLabel {
    final r = record;
    if (r != null && (r.firstSentAt != null || r.pickupTime != null || r.noPickup)) {
      if (r.noPickup) return 'お迎えなし';
      return r.pickupTime == null ? '時刻なし' : r.pickupTime!;
    }
    return plannedPickupTime == null ? '時刻なし' : '${plannedPickupTime!}（予定）';
  }

  /// 一覧に出すお迎えの説明。中止（LINE・電話）は、中止の前の時刻を「〜の予定でした」で残す
  String get pickupText {
    if (state != PickupConfirmState.cancelled) return 'お迎え $pickupLabel';
    final r = record;
    final sent = r != null && (r.firstSentAt != null || r.pickupTime != null || r.noPickup);
    if (sent && r.noPickup) return 'お迎えなしの予定でした';
    final t = sent && r.pickupTime != null ? r.pickupTime : plannedPickupTime;
    return t == null ? 'お迎えの時刻は決まっていませんでした' : 'お迎え $t の予定でした';
  }
}
