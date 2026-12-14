import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../models/time_punch.dart';

/// 月の出勤簿の 1 行（画面と印刷で同じ文字を使う）
class TimeSheetRow {
  final String dayKey;

  /// その日の 2 回目からの勤務の行
  final bool extra;
  final bool holiday;
  final bool saturday;
  final bool sunday;
  final List<String> cells;
  final WorkSession? session;
  final TimeSheetDay day;

  const TimeSheetRow({
    required this.dayKey,
    required this.extra,
    required this.holiday,
    required this.saturday,
    required this.sunday,
    required this.cells,
    required this.day,
    this.session,
  });
}

/// 月の出勤簿の印刷の中身（PDF とは別に持ち、テストで中身と並びを確かめる）。
///
/// 並び（今の Excel に合わせる）: 日付・曜日・休み・出勤・退勤・休憩・働いた時間・印。
/// 1 日に 2 回出勤した日は、その日の下に行を足す。下に直しの記録の一覧を付ける。
class TimeSheetPrintData {
  final String title;
  final String staffName;
  final String facilityName;
  final List<TimeSheetRow> rows;
  final List<String> totals;
  final List<List<String>> editRows;

  const TimeSheetPrintData({
    required this.title,
    required this.staffName,
    required this.facilityName,
    required this.rows,
    required this.totals,
    required this.editRows,
  });

  static const List<String> headers = [
    '日付', '曜日', '休み', '出勤', '退勤', '休憩', '働いた時間', '印',
  ];

  static const List<String> editHeaders = ['日付', '直した内容', '理由', '直した人', '直した日時'];

  /// 退勤の文字（勤務の日より後の日なら「翌」を付ける）
  static String outLabel(WorkSession s) {
    final o = s.outAt;
    if (o == null) return s.ongoing ? '（勤務中）' : '（退勤なし）';
    return dateKeyOf(o) == s.workDate ? hmOf(o) : '翌 ${hmOf(o)}';
  }

  /// 印の言葉（[forAdmin] は「本人が直した」を出す）
  static List<String> marksOf(TimeSheetDay day, WorkSession? s,
      {required bool first, bool forAdmin = true}) {
    return [
      if (s != null && s.noOut) '退勤なし',
      if (s != null && s.inAt == null) '出勤なし',
      if (first && day.editCount > 0) '直した${day.editCount}回',
      if (first && forAdmin && day.selfEdited) '本人が直した',
      if (s != null && s.lateSent) 'あとで送った',
      if (s != null && s.clockSkew) '時計がずれている',
      if (s != null && s.pending) '未送信',
    ];
  }

  static List<TimeSheetRow> rowsOf(TimeSheetMonth m, {bool forAdmin = true}) {
    final out = <TimeSheetRow>[];
    for (final d in m.days) {
      final wd = TimeSheetMonth.weekdays[d.date.weekday - 1];
      final holiday = d.holidayName != null;
      final sessions = d.sessions.isEmpty ? <WorkSession?>[null] : d.sessions;
      for (var i = 0; i < sessions.length; i++) {
        final s = sessions[i];
        final first = i == 0;
        out.add(TimeSheetRow(
          dayKey: d.key,
          extra: !first,
          holiday: holiday,
          saturday: d.isSaturday,
          sunday: d.isSunday,
          day: d,
          session: s,
          cells: [
            first ? '${d.date.month}/${d.date.day}' : '',
            first ? (holiday ? '$wd・祝' : wd) : '',
            first ? (d.leave?.label ?? '') : '',
            s == null ? '' : (s.inAt == null ? '' : hmOf(s.inAt)),
            s == null ? '' : outLabel(s),
            s == null || s.outAt == null ? '' : minutesLabel(s.breakMinutes),
            s?.workedMinutes == null ? '' : minutesLabel(s!.workedMinutes!),
            marksOf(d, s, first: first, forAdmin: forAdmin).join('・'),
          ],
        ));
      }
    }
    return out;
  }

  /// 勤務の日（YYYY-MM-DD）を表の日付と同じ M/D に
  static String dayOf(String workDate) {
    final p = workDate.split('-');
    return p.length == 3 ? '${int.tryParse(p[1]) ?? p[1]}/${int.tryParse(p[2]) ?? p[2]}' : workDate;
  }

  static String editWhen(DateTime? t) => t == null
      ? '（未送信）'
      : '${t.month}/${t.day} ${hmOf(t)}';

  static String editWhat(TimePunchEdit e) {
    final ba = e.before.isEmpty ? e.after : '${e.before} → ${e.after}';
    return '${e.action.label}：$ba';
  }

  static List<String> totalsOf(TimeSheetTotals t) => [
        '出勤日数　${t.workDays}日',
        '働いた時間　${minutesLabel(t.workedMinutes)}',
        '休憩　${minutesLabel(t.breakMinutes)}',
        '休み　${t.offDays}日',
        '有休　${t.paidDays}日',
        if (t.noOutCount > 0) '退勤なし　${t.noOutCount}回',
      ];

  factory TimeSheetPrintData.from(TimeSheetMonth m, {required String facilityName}) =>
      TimeSheetPrintData(
        title: '出勤簿　${m.year}年${m.month}月',
        staffName: m.staffName,
        facilityName: facilityName.trim(),
        rows: rowsOf(m),
        totals: totalsOf(m.totals),
        editRows: [
          for (final e in m.edits)
            [
              dayOf(e.workDate),
              editWhat(e),
              e.reason,
              '${e.byStaffName}（${e.bySelf ? '本人' : '管理者'}）',
              editWhen(e.createdAt),
            ]
        ],
      );

  /// 印刷に出る文字を上から順に並べたもの（テスト用）
  List<String> get lines => [
        title,
        '氏名　$staffName',
        '事業所名　$facilityName',
        ...headers,
        for (final r in rows) ...r.cells,
        '月の合計',
        ...totals,
        '直しの記録',
        if (editRows.isNotEmpty) ...editHeaders,
        for (final r in editRows) ...r,
      ];
}

/// 月の出勤簿の PDF（A4 縦・職員 1 人 1 枚）を作り、印刷画面を開く
class TimeSheetPdfService {
  TimeSheetPdfService._();

  static Future<Uint8List> buildPdf(
    List<TimeSheetPrintData> sheets, {
    required pw.Font regular,
    required pw.Font bold,
  }) async {
    final doc = pw.Document(
        title: sheets.length == 1 ? '${sheets.first.title}　${sheets.first.staffName}' : '出勤簿');
    final small = pw.TextStyle(font: regular, fontSize: 8);
    final th = pw.TextStyle(font: bold, fontSize: 8);
    final base = pw.TextStyle(font: regular, fontSize: 9.5);
    final head = pw.TextStyle(font: bold, fontSize: 10.5);
    final titleStyle = pw.TextStyle(font: bold, fontSize: 14);
    pw.Widget cell(String t, pw.TextStyle s, {pw.Alignment? align}) => pw.Container(
        alignment: align,
        padding: const pw.EdgeInsets.symmetric(horizontal: 3, vertical: 1.6),
        child: pw.Text(t, style: s));
    const center = pw.Alignment.center;
    const right = pw.Alignment.centerRight;
    final aligns = <int, pw.Alignment>{0: center, 1: center, 2: center, 3: center, 4: center, 5: right, 6: right};
    for (final d in sheets) {
      doc.addPage(pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.symmetric(horizontal: 30, vertical: 24),
        header: (ctx) => pw.Column(children: [
          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text(d.title, style: titleStyle),
              pw.Text('氏名　${d.staffName}', style: head),
            ],
          ),
          pw.Align(
            alignment: pw.Alignment.centerRight,
            child: pw.Text('事業所名　${d.facilityName}', style: small),
          ),
          pw.SizedBox(height: 4),
        ]),
        footer: (ctx) => pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.Text('${d.staffName}　${ctx.pageNumber} / ${ctx.pagesCount}', style: small),
        ),
        build: (ctx) => [
          pw.Table(
            border: pw.TableBorder.all(color: PdfColors.grey600, width: 0.5),
            columnWidths: const {
              0: pw.FixedColumnWidth(32),
              1: pw.FixedColumnWidth(30),
              2: pw.FixedColumnWidth(30),
              3: pw.FixedColumnWidth(36),
              4: pw.FixedColumnWidth(54),
              5: pw.FixedColumnWidth(32),
              6: pw.FixedColumnWidth(44),
              7: pw.FlexColumnWidth(),
            },
            children: [
              pw.TableRow(
                repeat: true,
                decoration: const pw.BoxDecoration(color: PdfColors.grey200),
                children: [for (final h in TimeSheetPrintData.headers) cell(h, th, align: center)],
              ),
              for (final r in d.rows)
                pw.TableRow(
                  decoration: (r.holiday || r.sunday)
                      ? const pw.BoxDecoration(color: PdfColors.red50)
                      : r.saturday
                          ? const pw.BoxDecoration(color: PdfColors.blue50)
                          : null,
                  children: [
                    for (var i = 0; i < r.cells.length; i++) cell(r.cells[i], small, align: aligns[i])
                  ],
                ),
            ],
          ),
          // 見出しと合計を同じページに置く
          pw.Container(
            padding: const pw.EdgeInsets.only(top: 8),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text('月の合計', style: head),
                pw.SizedBox(height: 3),
                pw.Wrap(spacing: 16, runSpacing: 2, children: [
                  for (final t in d.totals) pw.Text(t, style: base),
                ]),
              ],
            ),
          ),
          pw.Container(
            padding: const pw.EdgeInsets.only(top: 10, bottom: 4),
            child: pw.Text('直しの記録', style: head),
          ),
          if (d.editRows.isEmpty)
            pw.Text('（この月の直しはありません）', style: base)
          else
            pw.Table(
              border: pw.TableBorder.all(color: PdfColors.grey600, width: 0.5),
              columnWidths: const {
                0: pw.FixedColumnWidth(32),
                1: pw.FlexColumnWidth(3),
                2: pw.FlexColumnWidth(2),
                3: pw.FixedColumnWidth(90),
                4: pw.FixedColumnWidth(58),
              },
              children: [
                pw.TableRow(
                  repeat: true,
                  decoration: const pw.BoxDecoration(color: PdfColors.grey200),
                  children: [
                    for (final h in TimeSheetPrintData.editHeaders) cell(h, th, align: center)
                  ],
                ),
                for (final r in d.editRows)
                  pw.TableRow(children: [for (final c in r) cell(c, small)]),
              ],
            ),
        ],
      ));
    }
    return doc.save();
  }

  /// 印刷画面を開く（フォントは今ある PDF と同じく Google のフォント配信から取る）
  static Future<void> printSheets(List<TimeSheetPrintData> sheets, int year, int month) async {
    final regular = await PdfGoogleFonts.notoSansJPRegular();
    final bold = await PdfGoogleFonts.notoSansJPBold();
    final bytes = await buildPdf(sheets, regular: regular, bold: bold);
    final who = sheets.length == 1 ? '_${sheets.first.staffName}' : '_全員';
    await Printing.layoutPdf(
      onLayout: (_) async => bytes,
      name: '出勤簿_$year${month.toString().padLeft(2, '0')}$who.pdf',
    );
  }
}
