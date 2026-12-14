import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../models/shift.dart';

/// シフトの表の印刷の中身（画面の表と同じ並び。A4 横・1 か月 1 枚）
class ShiftPrintData {
  final int year;
  final int month;
  final String facilityName;
  final List<CalendarDay> days;

  /// 職員の名前（表の並び）と、日ごとのマスの文字
  final List<({String name, List<String> cells})> staff;

  /// 日ごとの出勤の人数
  final List<int> counts;

  const ShiftPrintData({
    required this.year,
    required this.month,
    required this.facilityName,
    required this.days,
    required this.staff,
    required this.counts,
  });

  String get title => 'シフト表　$year年$month月';

  /// 曜日の欄（祝日は「祝」）
  static String weekdayCell(CalendarDay d) =>
      d.holidayName != null ? '祝' : weekdayLabels[d.date.weekday - 1];

  /// 開所日の欄（開所は ○）
  /// 印刷のマスの行の分け方（種類と時刻の間・「〜」のあとで改行し、数字の途中で折り返さない）
  static String cellLines(String t) {
    final parts = t.split(' ');
    final out = <String>[];
    for (final p in parts) {
      final i = p.indexOf('〜');
      if (p.length > 6 && i > 0 && i < p.length - 1) {
        out..add(p.substring(0, i + 1))..add(p.substring(i + 1));
      } else {
        out.add(p);
      }
    }
    // 3 行になるとき（種類＋から〜まで）は、2 行目に時刻をまとめる
    return out.length <= 2 ? out.join('\n') : '${out.first}\n${out.skip(1).join()}';
  }

  static String openCell(CalendarDay d) => d.open ? '○' : '';
}

typedef ShiftPrinter = Future<void> Function(ShiftPrintData data);

class ShiftPdfService {
  ShiftPdfService._();

  static Future<Uint8List> buildPdf(ShiftPrintData d,
      {required pw.Font regular, required pw.Font bold}) async {
    final doc = pw.Document(theme: pw.ThemeData.withFont(base: regular, bold: bold));
    final n = d.days.length;
    const nameW = 64.0;
    // A4 横（842pt）から余白を引いた幅に、日の列を並べる
    const pageW = 842.0 - 2 * 20;
    final dayW = (pageW - nameW) / n;
    final rowsCount = 4 + d.staff.length + 1;
    final rowH = ((595.0 - 2 * 20 - 40) / rowsCount).clamp(12.0, 22.0);
    const small = 7.0;
    const grid = PdfColors.grey600;

    PdfColor? tint(CalendarDay day) {
      if (!day.open) return PdfColors.grey300;
      if (day.holidayName != null || day.date.weekday == DateTime.sunday) return PdfColors.red50;
      if (day.date.weekday == DateTime.saturday) return PdfColors.blue50;
      return null;
    }

    pw.Widget box(String text,
            {double? w, PdfColor? color, bool b = false, double size = small, pw.Alignment? align}) =>
        pw.Container(
          width: w,
          height: rowH,
          alignment: align ?? pw.Alignment.center,
          padding: const pw.EdgeInsets.symmetric(horizontal: 1),
          decoration: pw.BoxDecoration(
            color: color,
            border: pw.Border.all(color: grid, width: 0.4),
          ),
          child: pw.Text(text,
              maxLines: 2,
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: size, fontWeight: b ? pw.FontWeight.bold : null)),
        );

    pw.Widget row(String head, List<String> cells, {bool b = false, double size = small}) => pw.Row(
          children: [
            box(head, w: nameW, b: true, align: pw.Alignment.centerLeft, size: size),
            for (var i = 0; i < n; i++)
              () {
                final t = ShiftPrintData.cellLines(cells[i]);
                final long = t.split('\n').any((l) => l.length >= 6);
                return box(t, w: dayW, color: tint(d.days[i]), b: b, size: long ? size - 1.5 : size);
              }(),
          ],
        );

    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.all(20),
      build: (_) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text(d.title, style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold)),
              pw.Text(d.facilityName, style: const pw.TextStyle(fontSize: 9)),
            ],
          ),
          pw.SizedBox(height: 6),
          row('日', [for (final x in d.days) '${x.day}'], b: true),
          row('曜日', [for (final x in d.days) ShiftPrintData.weekdayCell(x)]),
          row('開所日', [for (final x in d.days) ShiftPrintData.openCell(x)], b: true),
          row('予定', [for (final x in d.days) x.event ?? ''], size: 5.5),
          for (final s in d.staff) row(s.name, s.cells),
          row('出勤の人数', [for (final c in d.counts) '$c'], b: true),
          pw.SizedBox(height: 4),
          pw.Text('何も入っていない開所日は出勤。灰色は休業日。',
              style: const pw.TextStyle(fontSize: 7, color: PdfColors.grey700)),
        ],
      ),
    ));
    return doc.save();
  }

  /// 印刷画面を開く（フォントは今ある PDF と同じく Google のフォント配信から取る）
  static Future<void> printShift(ShiftPrintData d) async {
    final regular = await PdfGoogleFonts.notoSansJPRegular();
    final bold = await PdfGoogleFonts.notoSansJPBold();
    final bytes = await buildPdf(d, regular: regular, bold: bold);
    await Printing.layoutPdf(
      onLayout: (_) async => bytes,
      name: 'シフト_${d.year}${d.month.toString().padLeft(2, '0')}.pdf',
    );
  }
}
