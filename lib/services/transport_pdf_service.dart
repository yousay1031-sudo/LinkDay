import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../models/transport_load.dart';
import '../models/transport_plan.dart';
import '../utils/clock_time.dart';
import 'pickup_plan.dart';
import 'settings_service.dart';

/// 送迎ルート表 PDF 出力サービス（A4縦）
class TransportPdfService {
  TransportPdfService._();
  static final TransportPdfService instance = TransportPdfService._();

  /// 事業所名（設定の事業所名。未設定なら「事業所名 未設定」。ホームの上のバーと同じ）
  static String get facilityName =>
      SettingsService.instance.getSettings().facilityLabel;

  /// 指定日の送迎ルート表 PDF を印刷プレビューで開く
  Future<void> printTransportSheet(
    String dateKey,
    List<TransportVehicleRoute> routes, {
    Set<String> absentIds = const {},
    Set<String> noPickupIds = const {},
    Set<String> pickupChangedIds = const {},
    bool includeDropoff = true,
    Map<String, String?> pickupTimes = const {},
    List<String> notRiding = const [],
  }) async {
    final bytes = await buildPdf(dateKey, routes,
        notRiding: notRiding,
        includeDropoff: includeDropoff,
        absentIds: absentIds,
        noPickupIds: noPickupIds,
        pickupChangedIds: pickupChangedIds,
        pickupTimes: pickupTimes,
        regular: await PdfGoogleFonts.notoSansJPRegular(),
        bold: await PdfGoogleFonts.notoSansJPBold());
    await Printing.layoutPdf(
      onLayout: (format) async => bytes,
      name: '送迎ルート表_$dateKey.pdf',
    );
  }

  /// 送迎ルート表の PDF を作る（フォントは呼ぶ側が渡す。テストでも作れるように）
  ///
  /// [absentIds] の児童（その日お休み）は、車の乗る人数・定員超過の計算に入れない。
  /// お迎え（2026-12-01）: 停留所はルートを作ったときのお迎え先（呼び名と住所）を出す。
  /// [noPickupIds]（あとで「お迎えなし」にした）は人数に入れず印を付け、
  /// [pickupChangedIds]（あとでお迎え先を変えた）は印と、上に注意を出す。
  /// 便（2026-12-02）: お迎えは便ごとに分けて出し、停留所にお迎えの時刻を出す
  /// （[pickupTimes]: 児童 ID → その日の予定の時刻。無ければルートを作ったときの写し）
  static Future<Uint8List> buildPdf(
    String dateKey,
    List<TransportVehicleRoute> routes, {
    Set<String> absentIds = const {},
    Set<String> noPickupIds = const {},
    Set<String> pickupChangedIds = const {},
    bool includeDropoff = true,
    Map<String, String?> pickupTimes = const {},
    List<String> notRiding = const [],
    required pw.Font regular,
    required pw.Font bold,
  }) async {
    final doc = pw.Document();

    final font = regular;
    final boldFont = bold;

    final baseStyle = pw.TextStyle(font: font, fontSize: 9);
    final boldStyle = pw.TextStyle(
      font: boldFont,
      fontSize: 9,
      fontWeight: pw.FontWeight.bold,
    );
    final titleStyle = pw.TextStyle(
      font: boldFont,
      fontSize: 14,
      fontWeight: pw.FontWeight.bold,
    );
    final headerStyle = pw.TextStyle(
      font: boldFont,
      fontSize: 8,
      fontWeight: pw.FontWeight.bold,
    );

    // 日付を日本語表示
    final date = DateTime.tryParse(dateKey) ?? DateTime.now();
    final dateJP = DateFormat('yyyy年M月d日(E)', 'ja').format(date);

    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        build: (context) {
          final widgets = <pw.Widget>[
            // タイトル
            pw.Center(child: pw.Text('送迎ルート表', style: titleStyle)),
            pw.SizedBox(height: 6),
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text('事業所: $facilityName', style: baseStyle),
                pw.Text('日付: $dateJP', style: baseStyle),
                pw.Text('出力: ${_today()}', style: baseStyle),
              ],
            ),
            pw.SizedBox(height: 4),
            pw.Divider(thickness: 0.5),
            pw.SizedBox(height: 8),
            // 車が足りない・定員を超えている車があるときの注意（画面の上と同じ）
            if (pickupChangedIds.isNotEmpty || noPickupIds.isNotEmpty)
              pw.Container(
                margin: const pw.EdgeInsets.only(bottom: 4),
                padding:
                    const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: pw.BoxDecoration(
                  border: pw.Border.all(color: PdfColors.red800, width: 1),
                ),
                child: pw.Text(
                    '注意　ルートを作ったあとでお迎え先が変わった児童がいます。'
                    'ルートを直してから使ってください',
                    style: boldStyle.copyWith(color: PdfColors.red800)),
              ),
            // どの便にも乗れていない児童（画面の上と同じ）
            if (notRiding.isNotEmpty)
              pw.Container(
                margin: const pw.EdgeInsets.only(bottom: 4),
                padding:
                    const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: pw.BoxDecoration(
                  border: pw.Border.all(color: PdfColors.red800, width: 1),
                ),
                child: pw.Text(
                    '注意　お迎え：乗れていない児童 ${notRiding.length}名（${notRiding.join('、')}）',
                    style: boldStyle.copyWith(color: PdfColors.red800)),
              ),
            for (final note in TransportShortage.notes(routes,
                absentIds: absentIds,
                noPickupIds: noPickupIds,
                types: typesFor(includeDropoff)))
              pw.Container(
                margin: const pw.EdgeInsets.only(bottom: 4),
                padding:
                    const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: pw.BoxDecoration(
                  border: pw.Border.all(color: PdfColors.red800, width: 1),
                ),
                child: pw.Text('注意　$note',
                    style: boldStyle.copyWith(color: PdfColors.red800)),
              ),
          ];

          // お迎え・お送りをセクションで分ける
          final pickups = routes
              .where((r) => r.transportType == TransportType.pickup)
              .toList();
          // 設定で帰りのお送りを行わないときは、お送りの部分を出さない
          final dropoffs = includeDropoff
              ? routes
                  .where((r) => r.transportType == TransportType.dropoff)
                  .toList()
              : const <TransportVehicleRoute>[];

          if (pickups.isNotEmpty) {
            widgets.add(_sectionHeader('【お迎え】', boldStyle));
            widgets.add(pw.SizedBox(height: 4));
            final trips = {for (final r in pickups) r.trip}.toList()..sort();
            for (final trip in trips) {
              final inTrip = [for (final r in pickups) if (r.trip == trip) r];
              widgets.add(pw.Text(
                  tripTitle(trip, inTrip, pickupTimes), style: boldStyle));
              widgets.add(pw.SizedBox(height: 3));
              for (final route in inTrip) {
                widgets.addAll(_buildRouteBlock(route, absentIds, baseStyle,
                    boldStyle, headerStyle,
                    noPickupIds: noPickupIds,
                    pickupChangedIds: pickupChangedIds,
                    pickupTimes: pickupTimes));
                widgets.add(pw.SizedBox(height: 10));
              }
            }
          }

          if (dropoffs.isNotEmpty) {
            widgets.add(pw.SizedBox(height: 4));
            widgets.add(_sectionHeader('【お送り】', boldStyle));
            widgets.add(pw.SizedBox(height: 4));
            for (final route in dropoffs) {
              widgets.addAll(_buildRouteBlock(
                  route, absentIds, baseStyle, boldStyle, headerStyle));
              widgets.add(pw.SizedBox(height: 10));
            }
          }

          return widgets;
        },
      ),
    );
    return doc.save();
  }

  /// 印刷する区分（お送りを行わないときはお迎えだけ）
  static List<TransportType> typesFor(bool includeDropoff) => includeDropoff
      ? TransportType.values
      : const [TransportType.pickup];

  /// 印刷する見出し（テスト用にも使う）。ルートのある区分だけ
  static List<String> sectionTitles(List<TransportVehicleRoute> routes,
          {bool includeDropoff = true}) =>
      [
        for (final t in typesFor(includeDropoff))
          if (routes.any((r) => r.transportType == t))
            t == TransportType.pickup ? '【お迎え】' : '【お送り】'
      ];

  /// 停留所のお迎えの時刻（その日の予定の時刻。無ければルートを作ったときの写し）
  static String? stopTime(TransportStop s, Map<String, String?> pickupTimes) =>
      pickupTimes[s.customerId] ?? s.pickupTime;

  /// 便の見出し（「1便　14:40〜15:00」。時刻が無ければ「1便」）
  static String tripTitle(int trip, List<TransportVehicleRoute> routes,
      Map<String, String?> pickupTimes) {
    final range = ClockTime.range([
      for (final r in routes)
        for (final s in r.stops)
          if (ClockTime.toMinutes(stopTime(s, pickupTimes)) case final m?) m
    ]);
    // 戻ってから出るので児童の時刻より遅れる車（2026-12-04）
    final late = <int>{
      for (final r in routes)
        if (PickupPlan.departureOf(r,
                timeOf: (s) => stopTime(s, pickupTimes), maxWaitMinutes: 0)
            case final d?)
          d.departure
    }.toList()
      ..sort();
    final dep = late.isEmpty ? '' : '　出られるのは${late.map(ClockTime.format).join('・')}ごろ';
    return range == null ? '$trip便$dep' : '$trip便　$range$dep';
  }

  static pw.Widget _sectionHeader(String title, pw.TextStyle style) {
    return pw.Container(
      color: PdfColors.blueGrey200,
      padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: pw.Text(title, style: style),
    );
  }

  static List<pw.Widget> _buildRouteBlock(
    TransportVehicleRoute route,
    Set<String> absentIds,
    pw.TextStyle baseStyle,
    pw.TextStyle boldStyle,
    pw.TextStyle headerStyle, {
    Set<String> noPickupIds = const {},
    Set<String> pickupChangedIds = const {},
    Map<String, String?> pickupTimes = const {},
  }) {
    final widgets = <pw.Widget>[];
    final load =
        RouteLoad.of(route, absentIds: absentIds, noPickupIds: noPickupIds);
    final isPickupRoute = route.transportType == TransportType.pickup;

    // 車両ヘッダー
    widgets.add(
      pw.Container(
        color: PdfColors.orange50,
        padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: pw.Row(
          children: [
            pw.Text(
                isPickupRoute
                    ? '${route.tripLabel}　${route.vehicleName}'
                    : route.vehicleName,
                style: boldStyle),
            pw.SizedBox(width: 16),
            pw.Text(
              '${load.riding}名 / ${load.capacity}名',
              style: baseStyle,
            ),
            if (load.overLabel != null) ...[
              pw.SizedBox(width: 8),
              pw.Text(load.overLabel!,
                  style: boldStyle.copyWith(color: PdfColors.red800)),
            ],
            pw.Spacer(),
            pw.Text(
              '総距離: ${route.totalDistanceLabel}  '
              '所要時間: ${route.totalDurationLabel}',
              style: baseStyle,
            ),
          ],
        ),
      ),
    );
    widgets.add(pw.SizedBox(height: 3));

    if (route.stops.isEmpty) {
      widgets.add(pw.Padding(
        padding: const pw.EdgeInsets.all(4),
        child: pw.Text('停留所なし', style: baseStyle),
      ));
      return widgets;
    }

    // ルートテーブル
    final settings = SettingsService.instance.getSettings();
    final facilityName = TransportPdfService.facilityName;
    // お迎え: 事業所(出発) → 停留所1 → ... → 停留所N → 事業所(帰着)
    // お送り: 事業所(出発) → 停留所1 → ... → 停留所N → 事業所(帰着)
    // 両区分ともラウンドトリップ構成
    final rows = <pw.TableRow>[];

    // ── ヘッダー行
    rows.add(pw.TableRow(
      decoration: const pw.BoxDecoration(color: PdfColors.blueGrey100),
      children: [
        _cell('#', headerStyle),
        _cell('利用者', headerStyle),
        _cell('住所', headerStyle),
        if (isPickupRoute) _cell('お迎えの時刻', headerStyle),
        _cell('予定時刻', headerStyle),
        _cell('前停留所から', headerStyle),
      ],
    ));

    // ── 出発点: 事業所（お迎え・お送り両方）
    final isPickup = route.transportType == TransportType.pickup;
    final departureTime = isPickup
        ? _calcPickupDepartureTime(route, settings.defaultPickupStart)
        : settings.defaultDropoffEnd;
    rows.add(pw.TableRow(
      decoration: const pw.BoxDecoration(color: PdfColors.lightBlue50),
      children: [
        _cell('出発', boldStyle),
        _cell(facilityName, boldStyle),
        _cell(settings.facilityAddress, baseStyle),
        if (isPickupRoute) _cell('—', baseStyle),
        _cell(departureTime, baseStyle),
        _cell('—', baseStyle),
      ],
    ));

    // ── 各停留所
    for (int i = 0; i < route.stops.length; i++) {
      final stop = route.stops[i];
      final rowColor = i.isEven ? PdfColors.white : PdfColors.grey50;
      rows.add(pw.TableRow(
        decoration: pw.BoxDecoration(color: rowColor),
        children: [
          _cell('${i + 1}', baseStyle),
          _cell(
              stop.customerName +
                  (!isPickupRoute
                      ? ''
                      : noPickupIds.contains(stop.customerId)
                          ? '（お迎えなし）'
                          : pickupChangedIds.contains(stop.customerId)
                              ? '（お迎え先変更）'
                              : ''),
              boldStyle),
          _cell(
              stop.address.isEmpty
                  ? '住所未設定'
                  : isPickupRoute
                      ? PickupPlan.stopPlaceText(stop)
                      : stop.address,
              baseStyle),
          if (isPickupRoute)
            _cell(stopTime(stop, pickupTimes) ?? '時刻未設定', boldStyle),
          _cell(stop.scheduledTime ?? '—', baseStyle),
          _cell(
            stop.distanceFromPrevMeters != null
                ? '${stop.distanceLabel} / ${stop.durationLabel}'
                : '—',
            baseStyle,
          ),
        ],
      ));
    }

    // ── 帰着点: 事業所（お迎え・お送り両方）
    final arrivalTime = _calcArrivalTime(route);
    rows.add(pw.TableRow(
      decoration: const pw.BoxDecoration(color: PdfColors.lightBlue50),
      children: [
        _cell('帰着', boldStyle),
        _cell(facilityName, boldStyle),
        _cell(settings.facilityAddress, baseStyle),
        if (isPickupRoute) _cell('—', baseStyle),
        _cell(arrivalTime ?? '—', baseStyle),
        _cell('—', baseStyle),
      ],
    ));

    widgets.add(pw.Table(
      border: pw.TableBorder.all(color: PdfColors.grey400, width: 0.5),
      columnWidths: isPickupRoute
          ? const {
              0: pw.FixedColumnWidth(30),
              1: pw.FlexColumnWidth(1.5),
              2: pw.FlexColumnWidth(3),
              3: pw.FixedColumnWidth(55),
              4: pw.FixedColumnWidth(55),
              5: pw.FlexColumnWidth(1.5),
            }
          : const {
              0: pw.FixedColumnWidth(30),
              1: pw.FlexColumnWidth(1.5),
              2: pw.FlexColumnWidth(3),
              3: pw.FixedColumnWidth(55),
              4: pw.FlexColumnWidth(1.5),
            },
      children: rows,
    ));

    // Google Maps URL
    if (route.googleMapsUrl != null) {
      widgets.add(pw.SizedBox(height: 2));
      widgets.add(pw.Text(
        'ナビ: ${route.googleMapsUrl}',
        style: pw.TextStyle(
          font: baseStyle.font,
          fontSize: 6.5,
          color: PdfColors.blue700,
        ),
      ));
    }

    return widgets;
  }

  static pw.Widget _cell(String text, pw.TextStyle style) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 3, vertical: 2),
      child: pw.Text(text, style: style, overflow: pw.TextOverflow.clip),
    );
  }

  static String _today() {
    return DateFormat('yyyy/M/d HH:mm').format(DateTime.now());
  }

  /// お迎えの事業所「出発」時刻を逆算で求める
  /// = 最初の停留所の scheduledTime - 事業所→最初停留所 の durationFromPrevSeconds
  static String _calcPickupDepartureTime(
      TransportVehicleRoute route, String defaultPickupStart) {
    if (route.stops.isEmpty) return defaultPickupStart;
    final firstStop = route.stops.first;
    if (firstStop.scheduledTime == null ||
        firstStop.durationFromPrevSeconds == null) {
      return defaultPickupStart;
    }
    try {
      final parts = firstStop.scheduledTime!.split(':');
      final base =
          DateTime(2000, 1, 1, int.parse(parts[0]), int.parse(parts[1]));
      final departure =
          base.subtract(Duration(seconds: firstStop.durationFromPrevSeconds!));
      return '${departure.hour.toString().padLeft(2, '0')}:'
          '${departure.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return defaultPickupStart;
    }
  }

  /// 帰着時刻を推定する
  /// = 最終停留所の scheduledTime + 最終停留所→事業所 の durationFromPrevSeconds
  /// （最終 leg の duration は route.totalDurationSeconds - 全停留所間 duration の合計）
  static String? _calcArrivalTime(TransportVehicleRoute route) {
    if (route.stops.isEmpty) return null;
    final lastStop = route.stops.last;
    if (lastStop.scheduledTime == null) return null;

    // 最終 leg の duration を求める
    // = totalDurationSeconds - 各停留所の durationFromPrevSeconds の合計
    int? lastLegDuration;
    if (route.totalDurationSeconds != null) {
      int stopDurSum = 0;
      for (final s in route.stops) {
        stopDurSum += s.durationFromPrevSeconds ?? 0;
      }
      final remaining = route.totalDurationSeconds! - stopDurSum;
      if (remaining > 0) lastLegDuration = remaining;
    }

    if (lastLegDuration == null) return null;

    try {
      final parts = lastStop.scheduledTime!.split(':');
      final base =
          DateTime(2000, 1, 1, int.parse(parts[0]), int.parse(parts[1]));
      final arrival = base.add(Duration(seconds: lastLegDuration));
      return '${arrival.hour.toString().padLeft(2, '0')}:'
          '${arrival.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return null;
    }
  }
}
