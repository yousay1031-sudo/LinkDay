import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/customer.dart';
import '../models/notification_log.dart';
import '../models/weekly_schedule.dart';
import '../services/weekly_schedule_service.dart';
import '../utils/week_util.dart';
import 'verify_config.dart';

/// 検証構成限定のダミーデータ投入（Hive 側）。
///
/// 【Firestore 移行中】顧客（段階3）・週間利用計画（段階4）・出席（段階5）・送迎計画（段階6）は
/// Firestore へ移した（設定は段階7）。それらの投入は tool/verify/seed.mjs（[buildCustomer] /
/// [buildDemoWeeks] と同じ規則・同じ ID）。ここは Hive に残す通知履歴だけを投入する
/// （通知履歴は端末ごとのまま。設計判断点⑧）。
///
/// 【なぜアプリ内で投入するか】
/// 通知履歴（notification_logs）だけは Hive（ブラウザの IndexedDB、端末ごと）に残すため、
/// Node スクリプトからは投入できず、検証構成のアプリ自身が書き込む。
/// Firestore 側（事業所・顧客・週間計画・出席・送迎・設定・slots）は tool/verify/seed.mjs。
///
/// 【安全】
///  - `VerifyConfig.enabled` のときだけ呼ばれる（通常ビルドでは到達不能）。
///  - 書き込み先はブラウザのローカル IndexedDB のみ。ネットワークへは出ない。
///  - 実在の個人情報・LINE userId・秘密情報は使わない（全て架空・規則的な値）。
///
/// 【切替】URL クエリ `?verify_data=` :
///  - なし    : 未投入なら normal を投入。投入済みなら何もしない（編集内容を保持）
///  - normal  : 通知履歴を全消去して再投入（業務データは seed.mjs --reset）
///  - empty   : 通知履歴を空にする（業務データは seed.mjs --reset --data empty）
class VerifySeed {
  VerifySeed._();

  static const String stateKey = 'verify_seed_state';

  /// ダミー顧客の件数（>50）
  static const int customerCount = 60;

  /// 検証用の ID 接頭辞（スクリプト側と一致）
  static const String idPrefix = 'dummy-c';

  static String customerId(int n) => '$idPrefix${n.toString().padLeft(3, '0')}';

  /// 当日に欠席にする顧客番号（Firestore 側 slots の sourceAbsent と対応）
  static const List<int> todayAbsentNumbers = [3, 7];

  static Future<void> runFromUrl() async {
    assert(VerifyConfig.enabled, 'VerifySeed は検証構成専用です');
    if (!VerifyConfig.enabled) return;
    final mode = Uri.base.queryParameters['verify_data'];
    final prefs = await SharedPreferences.getInstance();
    final state = prefs.getString(stateKey);
    switch (mode) {
      case 'empty':
        await clearAll();
        await prefs.setString(stateKey, 'empty');
        debugPrint('[VerifySeed] cleared (empty)');
      case 'normal':
        await clearAll();
        await seedNormal(DateTime.now());
        await prefs.setString(stateKey, 'normal');
        debugPrint('[VerifySeed] seeded normal');
      default:
        if (state == null) {
          await seedNormal(DateTime.now());
          await prefs.setString(stateKey, 'normal');
          debugPrint('[VerifySeed] first run: seeded normal');
        } else {
          debugPrint('[VerifySeed] keep existing data (state=$state)');
        }
    }
  }

  /// 検証用 Hive ボックスを全消去（設定は既定値に戻る）
  static Future<void> clearAll() async {
    await Hive.box<NotificationLog>('notification_logs').clear();
  }

  // ── 架空データ ──────────────────────────────────────────────

  static const List<String> _surnames = [
    '検証', 'テスト', '見本', '試験', '仮名', '例示',
  ];
  static const List<(String, String)> _given = [
    ('一郎', 'イチロウ'), ('花子', 'ハナコ'), ('次郎', 'ジロウ'), ('桃子', 'モモコ'),
    ('三郎', 'サブロウ'), ('梅子', 'ウメコ'), ('四郎', 'シロウ'), ('菊子', 'キクコ'),
    ('五郎', 'ゴロウ'), ('藤子', 'フジコ'),
  ];
  static const List<String> _surnameKana = [
    'ケンショウ', 'テスト', 'ミホン', 'シケン', 'カメイ', 'レイジ',
  ];

  /// 住所（架空・帯広市周辺の地名のみ。番地は実在しない値）
  static const List<String> _areas = [
    '帯広市西2条南9丁目（検証用）', '帯広市東3条南5丁目（検証用）',
    '帯広市稲田町西2線（検証用）', '帯広市大空町3丁目（検証用）',
    '帯広市西19条南4丁目（検証用）', '音更町木野大通西（検証用）',
    '帯広市柏林台西町（検証用）', '帯広市自由が丘（検証用）',
  ];

  static Customer buildCustomer(int n, DateTime now) {
    final sur = _surnames[n % _surnames.length];
    final g = _given[(n ~/ 2) % _given.length];
    var name = '$sur ${g.$1}';
    var kana = '${_surnameKana[n % _surnameKana.length]} ${g.$2}';
    // 可読性確認用に長い氏名・数字を混ぜる
    if (n % 15 == 0) {
      name = '検証用ダミーの非常に長い氏名 ${g.$1}ジョセフ';
      kana = 'ケンショウヨウダミー ${g.$2}';
    }
    const dayPatterns = <List<int>>[
      [1, 3, 5],
      [2, 4],
      [1, 2, 3, 4, 5],
      [6],
      [1, 5, 6],
      [3, 4, 5],
    ];
    final days = dayPatterns[n % dayPatterns.length];
    final area = _areas[n % _areas.length];
    final locations = [
      '$area $n番',
      if (n % 4 == 0) '帯広市（検証用・祖父母宅）${n + 100}番',
      // 第五中学校は 8 の倍数の児童が共通（同じお迎え先の児童が同じ車に入るかの確認用）
      if (n % 8 == 0) '帯広市（検証用・第五中学校）',
    ];
    // お迎え先の呼び名（3 人に 1 人は送迎場所1 の呼び名を空にする）
    final labels = <String?>[n % 3 == 0 ? null : '自宅', '祖父母宅', '五中']
        .take(locations.length)
        .toList();
    final usual = _usualPickupOf(n);
    // 座標: 解決済み / 手動 / 未解決 / 失敗 を混ぜる（位置確認画面の確認用）
    final lats = <double?>[];
    final lngs = <double?>[];
    final status = <String>[];
    for (var i = 0; i < locations.length; i++) {
      final k = (n + i) % 5;
      if (i == 2) {
        // 第五中学校（全員同じ位置）
        lats.add(42.935);
        lngs.add(143.215);
        status.add(Customer.locResolved);
      } else if (k == 0 || k == 1) {
        lats.add(42.92 + (n % 9) * 0.004 + i * 0.002);
        lngs.add(143.19 + (n % 7) * 0.005 + i * 0.002);
        status.add(Customer.locResolved);
      } else if (k == 2) {
        lats.add(42.91 + (n % 6) * 0.005);
        lngs.add(143.20 + (n % 5) * 0.004);
        status.add(Customer.locManual);
      } else if (k == 3) {
        lats.add(null);
        lngs.add(null);
        status.add(Customer.locFailed);
      } else {
        lats.add(null);
        lngs.add(null);
        status.add(Customer.locUnresolved);
      }
    }
    // 月間支給量: 一部は少なめ（残日数・超過表示の確認用）
    final available = n % 9 == 0 ? 8 : (n % 11 == 0 ? 12 : 23);
    // 受給者証期限: 一部は 30 日以内（ホームの期限警告の確認用）
    final expiry = n % 10 == 4
        ? now.add(Duration(days: 5 + n % 20))
        : now.add(Duration(days: 200 + n));
    return Customer(
      id: customerId(n),
      name: name,
      nameKana: kana,
      birthday: DateTime(2012 + n % 6, 1 + n % 12, 1 + n % 27),
      gender: n.isEven ? '男児' : '女児',
      phone: null,
      // 架空の規則的な LINE userId（U + 32桁16進。実在しない）。
      // 連携済みの見た目確認用。検証構成では LINE 送信は遮断される。
      lineUserId: n % 3 == 0
          ? 'U${'0' * 24}${n.toRadixString(16).padLeft(8, '0')}'
          : null,
      guardianName: '保護者$n（ダミー）',
      guardianPhone: '090-0000-${n.toString().padLeft(4, '0')}',
      recipientCertNumber: (1000000000 + n).toString(),
      recipientCertExpiry: expiry,
      monthlyAvailableDays: available,
      currentMonthUsedDays: 0,
      regularDays: days,
      transportLocations: locations,
      notes: n % 7 == 0 ? 'ダミー備考: アレルギー確認の表示テスト用' : null,
      createdAt: now.subtract(Duration(days: 400 - n)),
      updatedAt: now,
      transportLocationLats: lats,
      transportLocationLngs: lngs,
      transportLocationStatus: status,
      transportLocationLabels: labels,
      usualPickupIndex: usual.$1,
      usualNoPickup: usual.$2,
      school: schoolOf(n).$1,
      grade: schoolOf(n).$2,
    );
  }

  /// 学校と学年（tool/verify/dummy_customers.mjs の schoolOf と同じ規則。学校名は架空）
  static const List<String> schools = [
    '検証第一小学校', '検証第二小学校', '第五中学校（検証用）', '検証高等学校',
  ];
  static (String, String) schoolOf(int n) {
    final k = n % 8 == 0 ? 2 : n % 4;
    final grade = k <= 1
        ? '小${1 + n % 6}'
        : k == 2
            ? '中${1 + n % 3}'
            : '高${1 + n % 3}';
    return (schools[k], grade);
  }

  /// お迎えの時刻（tool/verify/dummy_schedule.mjs の pickupTimeOf と同じ規則）
  static String? pickupTimeOf(int n, DateTime date) {
    if (n % 13 == 0) return null;
    String at(int h, int m) =>
        '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
    final m = (n % 4) * 5;
    switch (date.weekday) {
      case 6:
        return at(10, (n % 3) * 5);
      case 2:
      case 3:
        return at(14, 40 + m);
      case 7:
        return null;
    }
    return schoolOf(n).$1.contains('小学校') ? at(14, 40 + m) : at(16, m);
  }

  /// ふだんのお迎え先（tool/verify/dummy_customers.mjs の usualPickupOf と同じ規則）。
  /// 10 人に 1 人は「お迎えなし」、8 の倍数は送迎場所3（五中）、12 で割って 4 余る児童は
  /// 送迎場所2（祖父母宅）、ほかは未設定（送迎場所1）
  static (int?, bool) _usualPickupOf(int n) {
    if (n % 10 == 7) return (null, true);
    if (n % 8 == 0) return (2, false);
    if (n % 12 == 4) return (1, false);
    return (null, false);
  }

  /// 先週・今週・来週の週間利用計画（tool/verify/dummy_schedule.mjs と同じ規則）。
  ///
  /// 定期利用曜日から作り、見た目確認用の時刻を入れ、今日のスロットに最低 14 件
  /// （日曜など定期利用が無い日も画面を埋める）を「追加」で足し、最後の 1 件を
  /// 「キャンセル」にする。
  static List<WeeklySchedule> buildDemoWeeks(
    DateTime today,
    List<Customer> active,
  ) {
    final monday = WeekUtil.weekStartFromDate(today);
    final weeks = <WeeklySchedule>[];
    for (final off in [-7, 0, 7]) {
      final ws = DateTime(monday.year, monday.month, monday.day + off);
      final sched = WeeklyScheduleService.buildFromRegularDays(
          ws, WeekUtil.weekKeyFromDate(ws), active);
      // 見た目確認用の時刻・追加・キャンセルを混ぜる
      for (final slot in sched.dailySlots) {
        var i = 0;
        for (final e in slot.entries) {
          e.plannedStartTime ??= i.isEven ? '10:00' : '13:30';
          e.plannedEndTime ??= i.isEven ? '16:00' : '17:30';
          // お迎えの時刻は先週と今週だけ（来週は前の週の同じ曜日から引き継いで出る）
          final n = int.tryParse(e.customerId.replaceFirst('dummy-c', ''));
          final t = off <= 0 && n != null ? pickupTimeOf(n, slot.date) : null;
          e
            ..pickupTime = t
            ..pickupTimeSource = t == null
                ? null
                : (n! % 5 == 0 ? PickupTimeSource.manual : PickupTimeSource.group);
          i++;
        }
      }
      weeks.add(sched);
    }
    final slot = weeks[1].slotForDate(today)!;
    final have = slot.entries.map((e) => e.customerId).toSet();
    final mustHave = <String>{
      for (final n in todayAbsentNumbers) customerId(n),
    };
    var added = 0;
    for (final c in active) {
      if (slot.entries.length >= 14 && mustHave.every(have.contains)) break;
      if (have.contains(c.id)) continue;
      if (slot.entries.length >= 14 && !mustHave.contains(c.id)) continue;
      slot.entries.add(ScheduleEntry(
        customerId: c.id,
        customerName: c.name,
        status: ScheduleStatus.additional,
        plannedStartTime: added.isEven ? '10:00' : '13:30',
        plannedEndTime: added.isEven ? '16:00' : '17:30',
      ));
      have.add(c.id);
      added++;
    }
    if (slot.entries.length > 3) {
      slot.entries[slot.entries.length - 1].status = ScheduleStatus.cancelled;
    }
    return weeks;
  }

  static Future<void> seedNormal(DateTime now) async {
    final today = DateTime(now.year, now.month, now.day);

    // ── 顧客 ──
    // 顧客は Firestore（tool/verify/seed.mjs が同じ ID・氏名で投入する）。
    // ここでは出席・週間計画など Hive 側のデータを作るために同じ一覧を組み立てるだけ。
    final customers = <Customer>[
      for (var n = 1; n <= customerCount; n++) buildCustomer(n, now),
    ];
    // 退所済み（一覧の「在籍中のみ」確認用）
    customers.add(buildCustomer(customerCount + 1, now)..isActive = false);

    // 設定（段階7）・週間利用計画（段階4）・出席（段階5）・送迎計画（段階6）は Firestore。
    // tool/verify/seed.mjs が dummy_settings.mjs / dummy_schedule.mjs /
    // dummy_attendance.mjs / dummy_transport.mjs で投入する。

    // ── 通知履歴（過去 6 日・成功/失敗/重複/ID不正）──
    final logBox = Hive.box<NotificationLog>('notification_logs');
    const statuses = [
      NotificationStatus.sent,
      NotificationStatus.sent,
      NotificationStatus.failed,
      NotificationStatus.duplicate,
      NotificationStatus.invalidLineUserId,
    ];
    for (var back = 1; back <= 6; back++) {
      final d = today.subtract(Duration(days: back));
      final dk = NotificationLog.makeDateKey(d);
      for (var j = 0; j < 4; j++) {
        final n = back * 5 + j + 1;
        final st = statuses[(back + j) % statuses.length];
        final log = NotificationLog(
          id: 'dummy-log-$back-$j',
          customerId: customerId(n),
          childName: buildCustomer(n, now).name,
          dateKey: dk,
          status: st,
          sentAt: DateTime(d.year, d.month, d.day, 9, 10 + j),
          httpStatus: st == NotificationStatus.failed ? 500 : 200,
          error: st == NotificationStatus.failed ? '検証用ダミーエラー' : null,
          lineUserIdSuffix: '0000${n.toString().padLeft(4, '0')}',
          message: '【ダミー】空き枠のお知らせ（検証用・実送信なし）',
        );
        await logBox.put(log.boxKey, log);
      }
    }
  }
}
