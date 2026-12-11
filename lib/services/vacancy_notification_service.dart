import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:hive_flutter/hive_flutter.dart';

import '../models/app_settings.dart';
import '../models/notification_log.dart';
import 'attendance_service.dart';
import '../data/facility_context.dart';
import 'customer_service.dart';
import 'line_service.dart';
import 'monthly_usage_service.dart';
import 'settings_service.dart';

/// 空き枠通知の候補 1 件
///
/// 【「候補」の定義（Day 11 最終仕様）】
/// 欠席が出た日付 [date] について、以下すべてを満たす児童。
///   a. その日の出席レコードが存在しない
///      （scheduled / present / departed / absent のいずれも無い）
///      → 「予定」だけでも入っている児童は既にその日来る予定なので対象外。
///   b. 欠席者本人ではない
///   c. MonthlyUsageService の remainingProjected > 0（支給量に余裕がある）
///   d. 在籍中（isActive）
/// そのうち LINE とつながっているものが送信対象（[canNotify] == true）。
/// つながっていないものは「LINE未連携」として分離表示し、電話案内の参考にする。
///
/// 段3-0（2026-12-09）: つながりは保護者ごと（facilities/{f}/lineLinkStatus）。送り先の LINE の ID は
/// Functions が引くので、アプリは児童だけを渡す。古い形の連携（顧客の文書の lineUserId）も
/// 「連携済み（古い形）」として送れる（Functions が予備として読む）。
@immutable
class VacancyCandidate {
  final String customerId;
  final String childName;

  /// 古い形の連携の LINE userId（段3-0 より前の連携・取り込み。無ければ null。送信には使わない）
  final String? lineUserId;

  /// 段3-0: 保護者ごとのつながりがある（ブロックしていない保護者が 1 人以上）
  final bool linkedByContact;

  /// 段3-0: つながっている保護者の数（ブロック中を除く）
  final int contactCount;

  /// 見込み残日数（MonthlyUsage.remainingProjected）
  final int remainingProjected;

  /// 定期利用曜日（1=月 … 6=土）
  final List<int> regularDays;

  /// この日付に既に通知を送った記録（なければ null）
  final NotificationLog? existingLog;

  const VacancyCandidate({
    required this.customerId,
    required this.childName,
    required this.lineUserId,
    required this.remainingProjected,
    required this.regularDays,
    this.existingLog,
    this.linkedByContact = false,
    this.contactCount = 0,
  });

  /// LINE 連携済みか（保護者ごとのつながり、または古い形の連携）
  bool get isLinked =>
      linkedByContact || (lineUserId != null && lineUserId!.trim().isNotEmpty);

  /// 一覧に出す連携の言葉（生の LINE の ID は出さない）
  String get linkLabel {
    if (linkedByContact) {
      return contactCount >= 2 ? 'LINE 連携済み（保護者 $contactCount人）' : 'LINE 連携済み';
    }
    if (isLinked) return 'LINE 連携済み（古い形）';
    return 'LINE 未連携';
  }

  /// 既に通知済み（クライアント側の二重送信ブロック対象）
  bool get alreadyNotified {
    final log = existingLog;
    return log != null && log.blocksResend;
  }

  /// 送信可能（連携済み かつ 未通知）
  bool get canNotify => isLinked && !alreadyNotified;

  /// 定期曜日の表示ラベル（例: 月・水・金）
  String get regularDaysLabel {
    if (regularDays.isEmpty) return '定期なし';
    const names = ['月', '火', '水', '木', '金', '土', '日'];
    final sorted = [...regularDays]..sort();
    return sorted
        .where((d) => d >= 1 && d <= 7)
        .map((d) => names[d - 1])
        .join('・');
  }

  @override
  String toString() => 'VacancyCandidate($childName, '
      'remain=$remainingProjected, linked=$isLinked, '
      'notified=$alreadyNotified)';
}

/// 候補抽出の結果
@immutable
class VacancyCandidateResult {
  /// 対象日
  final DateTime date;

  /// その日の欠席者（抽出の除外対象）
  final List<String> absentCustomerIds;

  /// LINE 連携済みの候補（送信対象。既に通知済みのものも含む）
  final List<VacancyCandidate> linked;

  /// LINE 未連携の候補（送信対象外。電話案内の参考）
  final List<VacancyCandidate> unlinked;

  const VacancyCandidateResult({
    required this.date,
    required this.absentCustomerIds,
    required this.linked,
    required this.unlinked,
  });

  /// 送信可能（連携済みかつ未通知）な候補
  List<VacancyCandidate> get notifiable =>
      linked.where((c) => c.canNotify).toList();

  /// 既に通知済みの候補
  List<VacancyCandidate> get alreadyNotified =>
      linked.where((c) => c.alreadyNotified).toList();

  /// 候補が 1 件もない
  bool get isEmpty => linked.isEmpty && unlinked.isEmpty;

  int get totalCount => linked.length + unlinked.length;

  @override
  String toString() => 'VacancyCandidateResult(${_dateKey(date)}, '
      'linked=${linked.length}, notifiable=${notifiable.length}, '
      'unlinked=${unlinked.length})';
}

/// 送信結果 1 件
@immutable
class VacancySendResultItem {
  final String customerId;
  final String childName;
  final NotificationStatus status;
  final int? httpStatus;
  final String? error;

  const VacancySendResultItem({
    required this.customerId,
    required this.childName,
    required this.status,
    this.httpStatus,
    this.error,
  });
}

/// 送信結果まとめ
@immutable
class VacancySendResult {
  final List<VacancySendResultItem> items;

  /// 送信そのものが失敗した場合のエラー（認証切れ・通信断など）
  final String? fatalError;

  /// 段3-0: 月の通数の上限に達して、送らずに止めたものがある
  final bool quotaStopped;

  const VacancySendResult({required this.items, this.fatalError, this.quotaStopped = false});

  int get sentCount =>
      items.where((e) => e.status == NotificationStatus.sent).length;
  int get failedCount =>
      items.where((e) => e.status == NotificationStatus.failed).length;
  int get duplicateCount =>
      items.where((e) => e.status == NotificationStatus.duplicate).length;
  int get invalidCount => items
      .where((e) => e.status == NotificationStatus.invalidLineUserId)
      .length;

  bool get hasFatalError => fatalError != null;

  String get summaryLabel {
    if (hasFatalError) return '送れませんでした';
    final parts = <String>['送った $sentCount件'];
    if (failedCount > 0) parts.add('送れなかった $failedCount件');
    if (duplicateCount > 0) parts.add('前に送ってあった $duplicateCount件');
    if (invalidCount > 0) parts.add('LINE の連携がなく送っていない $invalidCount件');
    if (quotaStopped) parts.add('月の通数の上限のため一部を送っていません');
    return parts.join(' / ');
  }
}

String _dateKey(DateTime d) => NotificationLog.makeDateKey(d);

/// 空き枠 LINE 通知サービス（Day 11）
///
/// 【責務】
/// 1. 欠席発生日の「空き枠を埋められる候補」抽出（[findCandidates]）
/// 2. Callable Function `sendVacancyNotice` の呼び出し（[sendNotices]）
/// 3. 送信記録の端末内保存（Hive box 'notification_logs'）
/// 4. LINE 連携コードの発行・連携状況の同期（Firestore）
///
/// 【既存フローへの非干渉】
/// AttendanceService.markAbsent 本体には一切手を入れない。
/// 欠席保存後に本サービスを「フック」として呼ぶだけ。
/// 支給量の集計は MonthlyUsageService の公開 API 経由のみ
/// （Hive box を直接触らない）。
class VacancyNotificationService {
  VacancyNotificationService._();
  static final VacancyNotificationService instance =
      VacancyNotificationService._();

  static const String boxName = 'notification_logs';

  /// Functions のリージョン（functions/src/config.ts の REGION と一致必須）
  static const String functionsRegion = 'asia-northeast1';

  /// Callable Function 名
  static const String callableName = 'sendVacancyNotice';

  /// 段3-0: 児童と保護者のつながりを外す Callable
  static const String unlinkCallableName = 'lineUnlink';

  /// Firestore コレクション名（functions/src/config.ts と一致必須）
  static const String colLineLinkage = 'line_linkage';
  static const String colLinkingCodes = 'linking_codes';

  /// 連携コードの有効期限（7日）
  static const Duration linkingCodeTtl = Duration(days: 7);

  /// 一度に送れる宛先数の上限（Functions 側 MAX_RECIPIENTS と一致）
  static const int maxRecipients = 50;

  late Box<NotificationLog> _box;

  /// テスト・オフライン時に Firestore / Functions を使わないためのフラグ
  bool _remoteEnabled = true;

  /// LINE userId の形式（U + 32桁 16進英数字）
  static final RegExp lineUserIdPattern = RegExp(r'^U[0-9a-fA-F]{32}$');

  static bool isValidLineUserId(String? id) {
    if (id == null) return false;
    return lineUserIdPattern.hasMatch(id.trim());
  }

  // ── 初期化 ──────────────────────────────────────────────────

  Future<void> init({bool remoteEnabled = true}) async {
    _box = await Hive.openBox<NotificationLog>(boxName);
    _remoteEnabled = remoteEnabled;
    debugPrint('[VacancyNotification] initialized. logs=${_box.length}, '
        'remote=$_remoteEnabled');
  }

  /// テストでリモート呼び出しを止める
  @visibleForTesting
  void setRemoteEnabled(bool enabled) {
    _remoteEnabled = enabled;
  }

  // ── 候補抽出 ────────────────────────────────────────────────

  /// 空き枠通知の候補を抽出する
  ///
  /// [date] 欠席が発生した日（通常は当日）
  /// [absentCustomerIds] 今回欠席になった児童（明示指定。省略時は
  ///   その日の absent レコードから自動取得）
  /// [today] テスト用の基準日（省略時 DateTime.now()）
  Future<VacancyCandidateResult> findCandidates({
    required DateTime date,
    List<String>? absentCustomerIds,
    DateTime? today,
  }) async {
    final base = today ?? DateTime.now();
    final dateKey = _dateKey(date);
    final attendance = AttendanceService.instance;

    // 欠席者の特定
    final absentIds = <String>{
      ...?absentCustomerIds,
      ...attendance
          .getAbsentRecords(date)
          .map((r) => r.customerId),
    };

    // その日に出席レコードを持つ児童（status 問わず）
    // 「予定」だけの児童もその日来る予定なので候補から外す。
    final recordedIds = attendance
        .getRecordsByDate(date)
        .map((r) => r.customerId)
        .toSet();

    final customers = CustomerService.instance.getAllCustomers();
    final linked = <VacancyCandidate>[];
    final unlinked = <VacancyCandidate>[];

    for (final c in customers) {
      // d. 在籍中のみ（getAllCustomers は既定で isActive のみだが明示）
      if (!c.isActive) continue;

      // b. 欠席者本人は除外
      if (absentIds.contains(c.id)) continue;

      // a. その日に出席レコードがある児童は除外（予定含む）
      if (recordedIds.contains(c.id)) continue;

      // c. 支給量に余裕があるか（Day 9 の動的集計を使用）
      final usage = await MonthlyUsageService.instance.getUsage(
        c.id,
        date,
        today: base,
        // 候補抽出でキャッシュを書き換えない（副作用を持たせない）
        reconcileCache: false,
      );
      if (usage.remainingProjected <= 0) continue;

      final log = _box.get(NotificationLog.makeBoxKey(dateKey, c.id));
      final lineId = (c.lineUserId ?? '').trim();
      final status = LineService.instance.statusOf(c.id);
      final byContact = status != null && status.linked;

      final candidate = VacancyCandidate(
        customerId: c.id,
        childName: c.name,
        lineUserId: lineId.isEmpty ? null : lineId,
        linkedByContact: byContact,
        contactCount: byContact ? status.activeCount : 0,
        remainingProjected: usage.remainingProjected,
        regularDays: List<int>.unmodifiable(c.regularDays),
        existingLog: log,
      );

      if (candidate.isLinked) {
        linked.add(candidate);
      } else {
        unlinked.add(candidate);
      }
    }

    // 見込み残が多い＝枠を埋めやすい順に並べる
    linked.sort((a, b) {
      final r = b.remainingProjected.compareTo(a.remainingProjected);
      return r != 0 ? r : a.childName.compareTo(b.childName);
    });
    unlinked.sort((a, b) {
      final r = b.remainingProjected.compareTo(a.remainingProjected);
      return r != 0 ? r : a.childName.compareTo(b.childName);
    });

    final result = VacancyCandidateResult(
      date: date,
      absentCustomerIds: absentIds.toList(),
      linked: linked,
      unlinked: unlinked,
    );
    debugPrint('[VacancyNotification] findCandidates $dateKey: '
        'absent=${absentIds.length}, recorded=${recordedIds.length}, '
        'linked=${linked.length}(notifiable=${result.notifiable.length}), '
        'unlinked=${unlinked.length}');
    return result;
  }

  // ── 通知文面 ────────────────────────────────────────────────

  /// 通知文面を生成する（AppSettings の事業所名・期限時刻を差し込む）
  String buildMessage(DateTime date) {
    final s = SettingsService.instance.getSettings();
    return s.buildVacancyMessage(dateLabel: '${date.month}/${date.day}');
  }

  // ── 送信 ────────────────────────────────────────────────────

  /// 候補へ LINE 通知を送信する
  ///
  /// 【二重送信の二重ガード】
  /// 1. クライアント: Hive の送信済み記録を持つ宛先はリクエストに含めない
  /// 2. サーバー: notification_logs の create で ALREADY_EXISTS を検出
  ///
  /// [candidates] 送信対象（職員がチェックを外したものは渡さない）
  /// [sourceAbsentCustomerId] 欠席した児童の customerId（Day 13）
  ///   指定すると、保護者の LINE に「応募する」ボタン付きの通知が届き、
  ///   先着 1 名でその場で確定できる。未指定なら従来どおりテキストのみ。
  /// Callable `sendVacancyNotice` に渡すペイロードを組み立てる。
  ///
  /// 純粋関数（Firebase に依存しない）にしてあるのは、
  /// 「管理者 userId が設定済みのときだけ渡す」等を単体テストで固定するため。
  @visibleForTesting
  static Map<String, dynamic> buildCallablePayload({
    required String dateKey,
    required String message,
    required String? sourceAbsentCustomerId,
    required AppSettings settings,
    required List<VacancyCandidate> targets,
  }) {
    return {
      'date': dateKey,
      'message': message,
      if (sourceAbsentCustomerId != null && sourceAbsentCustomerId.isNotEmpty)
        'sourceAbsentCustomerId': sourceAbsentCustomerId,
      // Day 14: 応募の受付時間（設定画面で変更可能）。
      // サーバー側でも 1〜24 に丸められるため、改ざんされても安全。
      'slotTtlHours': settings.slotTtlHours,
      // Day 15: 管理者の LINE userId（設定済み・形式 OK のときのみ渡す）。
      // 応募の確定・取り消しを管理者へ通知する宛先。サーバー側でも形式検証する。
      if (settings.hasAdminLineUserId)
        'adminLineUserId': settings.adminLineUserId!.trim(),
      // 段3-0: 送り先の LINE の ID は渡さない（Functions が事業所のつながりから引く）
      'recipients': targets
          .map((c) => {
                'customerId': c.customerId,
                'childName': c.childName,
              })
          .toList(),
    };
  }

  Future<VacancySendResult> sendNotices({
    required DateTime date,
    required List<VacancyCandidate> candidates,
    String? messageOverride,
    String? sourceAbsentCustomerId,
  }) async {
    final dateKey = _dateKey(date);
    final message = messageOverride ?? buildMessage(date);

    // ── クライアント側ガード
    final targets = <VacancyCandidate>[];
    final blocked = <VacancySendResultItem>[];

    for (final c in candidates) {
      if (!c.isLinked) {
        blocked.add(VacancySendResultItem(
          customerId: c.customerId,
          childName: c.childName,
          status: NotificationStatus.invalidLineUserId,
          error: 'LINE未連携のため送信しませんでした。',
        ));
        continue;
      }
      if (!c.linkedByContact && !isValidLineUserId(c.lineUserId)) {
        blocked.add(VacancySendResultItem(
          customerId: c.customerId,
          childName: c.childName,
          status: NotificationStatus.invalidLineUserId,
          error: 'LINE の連携の記録が正しくありません（形式）。',
        ));
        continue;
      }
      final existing = _box.get(NotificationLog.makeBoxKey(dateKey, c.customerId));
      if (existing != null && existing.blocksResend) {
        debugPrint('[VacancyNotification] client-side duplicate blocked: '
            '${c.childName} $dateKey');
        blocked.add(VacancySendResultItem(
          customerId: c.customerId,
          childName: c.childName,
          status: NotificationStatus.duplicate,
          error: 'この日付・児童には既に通知済みです。',
        ));
        continue;
      }
      targets.add(c);
    }

    if (targets.isEmpty) {
      return VacancySendResult(items: blocked);
    }
    if (targets.length > maxRecipients) {
      return VacancySendResult(
        items: blocked,
        fatalError: '一度に送信できるのは $maxRecipients 件までです。'
            '（対象 ${targets.length} 件）',
      );
    }

    if (!_remoteEnabled) {
      return VacancySendResult(
        items: blocked,
        fatalError: 'オフラインのため送信できません。',
      );
    }

    // ── Callable Function 呼び出し
    try {
      final callable = FirebaseFunctions.instanceFor(region: functionsRegion)
          .httpsCallable(
        callableName,
        options: HttpsCallableOptions(timeout: const Duration(seconds: 90)),
      );

      final res = await callable.call<dynamic>(buildCallablePayload(
        dateKey: dateKey,
        message: message,
        sourceAbsentCustomerId: sourceAbsentCustomerId,
        settings: SettingsService.instance.getSettings(),
        targets: targets,
      ));

      final items = <VacancySendResultItem>[...blocked];
      final data = res.data;
      final quotaStopped = data is Map && data['quotaStopped'] == true;
      final rawResults = (data is Map) ? data['results'] : null;

      if (rawResults is List) {
        for (final r in rawResults) {
          if (r is! Map) continue;
          final customerId = (r['customerId'] ?? '').toString();
          final childName = (r['childName'] ?? '').toString();
          final status = NotificationLog.statusFromString(
              r['status']?.toString());
          final httpStatus = r['httpStatus'] is int
              ? r['httpStatus'] as int
              : int.tryParse('${r['httpStatus']}');
          final error = r['error']?.toString();

          items.add(VacancySendResultItem(
            customerId: customerId,
            childName: childName,
            status: status,
            httpStatus: httpStatus,
            error: (error == null || error == 'null') ? null : error,
          ));

          // 端末内にも記録（履歴表示・次回の二重送信ブロック）
          final target = targets.firstWhere(
            (t) => t.customerId == customerId,
            orElse: () => VacancyCandidate(
              customerId: customerId,
              childName: childName,
              lineUserId: null,
              remainingProjected: 0,
              regularDays: const [],
            ),
          );
          await _saveLog(NotificationLog(
            customerId: customerId,
            childName: childName.isEmpty ? target.childName : childName,
            dateKey: dateKey,
            status: status,
            httpStatus: httpStatus,
            error: (error == null || error == 'null') ? null : error,
            lineUserIdSuffix:
                target.linkedByContact ? null : _suffix(target.lineUserId),
            message: message,
          ));
        }
      }

      final out = VacancySendResult(items: items, quotaStopped: quotaStopped);
      debugPrint('[VacancyNotification] sendNotices $dateKey: ${out.summaryLabel}');
      return out;
    } on FirebaseFunctionsException catch (e) {
      debugPrint('[VacancyNotification] callable error: ${e.code} / ${e.message}');
      return VacancySendResult(
        items: blocked,
        fatalError: localizeSendError(e),
      );
    } on MissingPluginException catch (e) {
      // プラグイン未登録（古いビルド成果物が配信されている等）。
      // 通信状況の問題ではないので、再読み込み／再ビルドへ誘導する。
      debugPrint('[VacancyNotification] missing plugin: ${e.message}');
      return VacancySendResult(
        items: blocked,
        fatalError: localizeSendError(e),
      );
    } catch (e) {
      debugPrint('[VacancyNotification] unexpected error: $e');
      return VacancySendResult(
        items: blocked,
        fatalError: localizeSendError(e),
      );
    }
  }

  /// 送信失敗の原因を職員向けの文言に変換する。
  ///
  /// 「通信状況を確認して」の一律表示は誤診を招くため、
  /// プラグイン未登録 / 未デプロイ / 未認証 / 通信エラー を区別する。
  @visibleForTesting
  static String localizeSendError(Object e) {
    if (e is FirebaseFunctionsException) {
      return _localizeFunctionsException(e);
    }
    if (e is MissingPluginException) {
      return 'アプリの読み込みが不完全なため送信できません。'
          'ブラウザを再読み込み（Ctrl+Shift+R / Cmd+Shift+R）してから'
          '再度お試しください。改善しない場合は管理者に連絡してください。';
    }
    final text = e.toString();
    if (text.contains('MissingPluginException')) {
      return 'アプリの読み込みが不完全なため送信できません。'
          'ブラウザを再読み込み（Ctrl+Shift+R / Cmd+Shift+R）してから'
          '再度お試しください。改善しない場合は管理者に連絡してください。';
    }
    return '送信に失敗しました。時間をおいて再度お試しください。'
        '繰り返す場合は管理者に連絡してください。';
  }

  static String _localizeFunctionsException(FirebaseFunctionsException e) {
    switch (e.code) {
      case 'unauthenticated':
        return 'ログインの有効期限が切れています。再度サインインしてから送信してください。';
      case 'failed-precondition':
        return e.message ??
            'LINE の設定が未完了です。管理者に連絡してください。';
      case 'invalid-argument':
        return '送信内容が不正です（${e.message ?? ''}）。';
      case 'permission-denied':
        return '送信権限がありません。管理者に連絡してください。';
      case 'not-found':
        // 送信機能そのものが未デプロイ／リージョン不一致。現場では解決できない。
        return '送信機能がサーバーに見つかりません（未デプロイの可能性）。'
            '管理者に連絡してください。';
      case 'unavailable':
        return 'サーバーに接続できません。ネットワークを確認して再度お試しください。';
      case 'deadline-exceeded':
        return '送信がタイムアウトしました。'
            '一部が送信済みの可能性があるため、履歴を確認してから再度お試しください。';
      case 'resource-exhausted':
        return '送信回数の上限に達しました。時間をおいて再度お試しください。';
      case 'internal':
        return 'サーバー側でエラーが発生しました。管理者に連絡してください。';
      default:
        return '送信に失敗しました（${e.code}）。${e.message ?? ''}';
    }
  }

  // ── 送信記録（Hive）──────────────────────────────────────────

  Future<void> _saveLog(NotificationLog log) async {
    await _box.put(log.boxKey, log);
  }

  /// テスト・手動記録用（UI からは使わない）
  @visibleForTesting
  Future<void> saveLogForTest(NotificationLog log) => _saveLog(log);

  /// 指定日・指定児童の送信記録（なければ null）
  NotificationLog? getLog(DateTime date, String customerId) =>
      _box.get(NotificationLog.makeBoxKey(_dateKey(date), customerId));

  /// 指定日・指定児童が既に通知済みか（クライアント側の二重送信判定）
  bool isAlreadyNotified(DateTime date, String customerId) {
    final log = getLog(date, customerId);
    return log != null && log.blocksResend;
  }

  /// 指定日の送信記録一覧（送信時刻の降順）
  List<NotificationLog> getLogsByDate(DateTime date) {
    final key = _dateKey(date);
    return _box.values.where((l) => l.dateKey == key).toList()
      ..sort((a, b) => b.sentAt.compareTo(a.sentAt));
  }

  /// 全送信記録（日付降順 → 送信時刻降順）
  List<NotificationLog> getAllLogs() {
    final all = _box.values.toList();
    all.sort((a, b) {
      final d = b.dateKey.compareTo(a.dateKey);
      return d != 0 ? d : b.sentAt.compareTo(a.sentAt);
    });
    return all;
  }

  /// 日付でグルーピングした送信記録（履歴画面用）
  Map<String, List<NotificationLog>> getLogsGroupedByDate() {
    final out = <String, List<NotificationLog>>{};
    for (final l in getAllLogs()) {
      out.putIfAbsent(l.dateKey, () => []).add(l);
    }
    return out;
  }

  /// 送信記録を削除する（誤記録の修復用。履歴画面から操作）
  Future<void> deleteLog(DateTime date, String customerId) async {
    await _box.delete(NotificationLog.makeBoxKey(_dateKey(date), customerId));
  }

  // ── LINE 連携コード ──────────────────────────────────────────

  /// 6 桁の連携コードを生成する
  ///
  /// 紛らわしい文字（0/O, 1/I/L）を除外し、電話・紙で伝えても
  /// 間違えにくい文字集合にする。
  static String generateCode([Random? rnd]) {
    const chars = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
    final r = rnd ?? Random.secure();
    return List.generate(6, (_) => chars[r.nextInt(chars.length)]).join();
  }

  /// 連携コードを発行し Firestore に保存する
  ///
  /// 戻り値: 発行したコード
  /// 失敗時は [VacancyLinkageException] を投げる。
  Future<String> issueLinkingCode({
    required String customerId,
    required String childName,
    String? issuedBy,
  }) async {
    if (!_remoteEnabled) {
      throw const VacancyLinkageException(
          'オフラインのため連携コードを発行できません。');
    }
    final now = DateTime.now();
    final expiresAt = now.add(linkingCodeTtl);

    // 衝突したら最大 5 回まで再生成
    for (int attempt = 0; attempt < 5; attempt++) {
      final code = generateCode();
      final ref =
          FirebaseFirestore.instance.collection(colLinkingCodes).doc(code);
      try {
        await ref.set({
          'code': code,
          // 段3-0: 事業所を書く（LINE で連携したとき、この事業所の保護者ごとのつながりに入る）
          'facilityId': FacilityContext.instance.facilityId,
          'customerId': customerId,
          'childName': childName,
          'createdAt': Timestamp.fromDate(now),
          'expiresAt': Timestamp.fromDate(expiresAt),
          'issuedBy': issuedBy ?? '',
        });
        debugPrint('[VacancyNotification] linking code issued for $childName');
        return code;
      } on FirebaseException catch (e) {
        if (attempt == 4) {
          throw VacancyLinkageException(
              '連携コードの発行に失敗しました（${e.code}）。');
        }
      }
    }
    throw const VacancyLinkageException('連携コードの発行に失敗しました。');
  }

  /// 連携を外す（段3-0）。
  ///
  ///  - 保護者ごとのつながり: Functions（lineUnlink）で外す。[contactId] を指定すればその保護者だけ、
  ///    無ければその児童の保護者を全員外す（つながりはアプリから書けない）。
  ///  - 古い形の連携（最上位の line_linkage・顧客の文書の lineUserId）: [contactId] が無いときだけ、
  ///    今までどおりアプリが消す。
  Future<void> unlink(String customerId, {String? contactId}) async {
    if (_remoteEnabled) {
      try {
        await FirebaseFunctions.instanceFor(region: functionsRegion)
            .httpsCallable(unlinkCallableName,
                options: HttpsCallableOptions(timeout: const Duration(seconds: 30)))
            .call<dynamic>({
          'customerId': customerId,
          if (contactId != null) 'contactId': contactId,
        });
      } on FirebaseFunctionsException catch (e) {
        throw VacancyLinkageException(_localizeFunctionsException(e));
      } catch (e) {
        throw VacancyLinkageException(localizeSendError(e));
      }
      if (contactId == null) {
        try {
          await FirebaseFirestore.instance
              .collection(colLineLinkage)
              .doc(customerId)
              .delete();
        } on FirebaseException catch (e) {
          throw VacancyLinkageException('連携解除に失敗しました（${e.code}）。');
        }
      }
    }
    if (contactId == null) {
      final customer = CustomerService.instance.getCustomerById(customerId);
      if (customer != null && (customer.lineUserId ?? '').isNotEmpty) {
        customer.lineUserId = null;
        customer.updatedAt = DateTime.now();
        await CustomerService.instance.updateCustomer(customer);
      }
    }
    debugPrint('[VacancyNotification] unlinked: $customerId');
  }

  /// LINE userId の末尾 4 桁（表示・ログ用）
  static String? _suffix(String? lineUserId) {
    if (lineUserId == null || lineUserId.length < 4) return null;
    return lineUserId.substring(lineUserId.length - 4);
  }

  /// 表示用のマスク済み LINE userId（例: U...3f2a）
  static String maskLineUserId(String? lineUserId) {
    final s = _suffix(lineUserId);
    if (s == null) return '未連携';
    return 'U...$s';
  }
}

/// 連携コード発行・同期の失敗
class VacancyLinkageException implements Exception {
  final String message;
  const VacancyLinkageException(this.message);
  @override
  String toString() => message;
}
