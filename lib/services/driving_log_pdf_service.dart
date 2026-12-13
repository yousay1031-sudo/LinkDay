import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../models/driving_log.dart';
import 'driving_log_service.dart';

/// 運転日誌の月の印刷の中身（PDF とは別に持ち、テストで中身と並びを確かめる）。
///
/// 今の Excel と同じ並び: 日付・曜日・車・メーター・キロ数・出発・帰社・迎え/送り・利用者。
/// 2 台まとめて日付順に 1 枚（決めること3）。取り消しの印の行と、出発していない行は出さない。
class DrivingMonthPrintData {
  final String title;
  final String facilityName;
  final List<List<String>> rows;

  /// 車ごとの月のキロ数の合計（「車両A　123 km（20 回）」）
  final List<String> totals;

  const DrivingMonthPrintData({
    required this.title,
    required this.facilityName,
    required this.rows,
    required this.totals,
  });

  static const List<String> headers = [
    '日付', '曜日', '車', 'メーター', 'キロ数', '出発', '帰社', '迎え/送り', '利用者',
  ];

  static const List<String> _weekdays = ['月', '火', '水', '木', '金', '土', '日'];

  /// 1 行（[headers] と同じ並び）
  static List<String> rowOf(DrivingLog l) {
    final d = l.date;
    final returned = l.returnedAt != null;
    final names = (returned ? l.riders : l.planned).map((r) => r.name).join('、');
    return [
      '${d.month}/${d.day}',
      _weekdays[d.weekday - 1],
      l.vehicleName,
      DrivingLog.num3(l.odometer),
      l.km == null ? '' : DrivingLog.num3(l.km),
      DrivingLog.hm(l.departedAt),
      returned ? DrivingLog.hm(l.returnedAt) : '（帰社なし）',
      l.kind.label,
      names,
    ];
  }

  /// 印刷に出す行か（取り消し・出発していない行は出さない）
  static bool printable(DrivingLog l) => !l.voided && l.departedAt != null;

  factory DrivingMonthPrintData.from({
    required int year,
    required int month,
    required List<DrivingLog> logs,
    required String facilityName,
  }) {
    final list = DrivingLogService.sortForMonth([...logs.where(printable)]);
    return DrivingMonthPrintData(
      title: '運転日誌　$year年$month月',
      facilityName: facilityName.trim(),
      rows: [for (final l in list) rowOf(l)],
      totals: [
        for (final t in DrivingLogService.monthTotals(list))
          '${t.name}　${DrivingLog.num3(t.km)} km（${t.count} 回）'
      ],
    );
  }

  /// 印刷に出る文字を上から順に並べたもの（テスト用）
  List<String> get lines => [
        title,
        '事業所名　$facilityName',
        ...headers,
        for (final r in rows) ...r,
        '車ごとの月のキロ数',
        ...totals,
      ];
}

/// 運転日誌の月の PDF（A4 横の表）を作り、印刷画面を開く
class DrivingLogPdfService {
  DrivingLogPdfService._();

  static Future<Uint8List> buildPdf(
    DrivingMonthPrintData d, {
    required pw.Font regular,
    required pw.Font bold,
  }) async {
    final doc = pw.Document(title: d.title);
    final small = pw.TextStyle(font: regular, fontSize: 8.5);
    final th = pw.TextStyle(font: bold, fontSize: 8.5);
    final base = pw.TextStyle(font: regular, fontSize: 10);
    final head = pw.TextStyle(font: bold, fontSize: 11);
    final titleStyle = pw.TextStyle(font: bold, fontSize: 15);
    pw.Widget cell(String t, pw.TextStyle s, {pw.Alignment? align}) => pw.Container(
        alignment: align,
        padding: const pw.EdgeInsets.symmetric(horizontal: 3, vertical: 2.5),
        child: pw.Text(t, style: s));
    const right = pw.Alignment.centerRight;
    const center = pw.Alignment.center;
    final aligns = <int, pw.Alignment>{1: center, 3: right, 4: right, 5: center, 6: center, 7: center};
    doc.addPage(pw.MultiPage(
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      header: (ctx) => pw.Column(children: [
        pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            pw.Text(d.title, style: titleStyle),
            pw.Text('事業所名　${d.facilityName}', style: base),
          ],
        ),
        pw.SizedBox(height: 6),
      ]),
      footer: (ctx) => pw.Align(
        alignment: pw.Alignment.centerRight,
        child: pw.Text('${ctx.pageNumber} / ${ctx.pagesCount}', style: small),
      ),
      build: (ctx) => [
        pw.Table(
          border: pw.TableBorder.all(color: PdfColors.grey600, width: 0.5),
          columnWidths: const {
            0: pw.FixedColumnWidth(34),
            1: pw.FixedColumnWidth(22),
            2: pw.FixedColumnWidth(58),
            3: pw.FixedColumnWidth(54),
            4: pw.FixedColumnWidth(36),
            5: pw.FixedColumnWidth(34),
            6: pw.FixedColumnWidth(60),
            7: pw.FixedColumnWidth(48),
            8: pw.FlexColumnWidth(),
          },
          children: [
            pw.TableRow(
              repeat: true,
              decoration: const pw.BoxDecoration(color: PdfColors.grey200),
              children: [
                for (final h in DrivingMonthPrintData.headers) cell(h, th, align: center)
              ],
            ),
            for (final r in d.rows)
              pw.TableRow(children: [
                for (var i = 0; i < r.length; i++) cell(r[i], small, align: aligns[i])
              ]),
          ],
        ),
        if (d.rows.isEmpty)
          pw.Padding(
              padding: const pw.EdgeInsets.only(top: 8),
              child: pw.Text('（この月の運行の記録はありません）', style: base)),
        // 見出しと合計を同じページに置く（ページの境目で離さない）
        pw.Container(
          padding: const pw.EdgeInsets.only(top: 10),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text('車ごとの月のキロ数', style: head),
              pw.SizedBox(height: 4),
              if (d.totals.isEmpty) pw.Text('（なし）', style: base),
              for (final t in d.totals) pw.Text(t, style: base),
            ],
          ),
        ),
      ],
    ));
    return doc.save();
  }

  /// 印刷画面を開く（フォントは今ある PDF と同じく Google のフォント配信から取る）
  static Future<void> printMonth(DrivingMonthPrintData d, int year, int month) async {
    final regular = await PdfGoogleFonts.notoSansJPRegular();
    final bold = await PdfGoogleFonts.notoSansJPBold();
    final bytes = await buildPdf(d, regular: regular, bold: bold);
    await Printing.layoutPdf(
      onLayout: (_) async => bytes,
      name: '運転日誌_$year${month.toString().padLeft(2, '0')}.pdf',
    );
  }
}
