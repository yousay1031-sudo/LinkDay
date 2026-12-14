import 'dart:async';

// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/account_session.dart';
import '../models/app_settings.dart';
import '../models/staff.dart';
import '../models/time_punch.dart';
import '../services/settings_service.dart';
import '../services/staff_service.dart';
import '../services/time_clock_service.dart';
import '../theme/app_theme.dart';
import 'time_sheet_screen.dart';
import '../widgets/app_bar_buttons.dart';

/// 職員ごとの色の候補（名前の札と押す画面の名前の枠で同じ色。間違えて他の人の分を
/// 押さないための目印）。赤・ピンク・オレンジ・黄（エラー・注意・帯の色に近いもの）は入れない
/// （2026-12-14。赤の人の画面がエラーの画面に見えた）。test/screens/time_clock_test.dart で確かめる
const staffColors = <Color>[
  Color(0xFF1565C0), // 青
  Color(0xFF2E7D32), // 緑
  Color(0xFF6A1B9A), // 紫
  Color(0xFF00838F), // 青緑
  Color(0xFF37474F), // 灰青
  Color(0xFF558B2F), // 黄緑
  Color(0xFF283593), // 藍
];

/// 「1時間5分」「55分」
String spanLabel(int minutes) =>
    minutes >= 60 ? '${minutes ~/ 60}時間${minutes % 60 == 0 ? '' : '${minutes % 60}分'}' : '$minutes分';

/// 退勤のときの休憩の分が、出勤から退勤までの時間以上なら確かめる（2026-12-14）。
/// 記録してよければ true（短いとき・出勤の時刻がわからないときは聞かずに true）。
/// 「休憩に入る・戻る」を押す形では使わない（分を入れないため）
Future<bool> confirmLongBreak(BuildContext context,
    {required int breakMinutes, required DateTime? inAt, required DateTime outAt}) async {
  if (inAt == null || breakMinutes <= 0) return true;
  final span = outAt.difference(inAt).inMinutes;
  if (span < 0 || breakMinutes < span) return true;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('休憩の分を確かめてください'),
      content: Text('休憩 $breakMinutes分は、働いた時間 ${spanLabel(span)}'
          '${breakMinutes == span ? 'と同じです' : 'より長くなっています'}。'
          'このまま記録しますか'),
      actions: [
        TextButton(
          key: const Key('breakLongBack'),
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('休憩の分を直す'),
        ),
        FilledButton(
          key: const Key('breakLongOk'),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('このまま記録する'),
        ),
      ],
    ),
  );
  return ok == true;
}

Color staffColorOf(String staffId) {
  const colors = staffColors;
  var h = 0;
  for (final c in staffId.codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  return colors[h % colors.length];
}

/// 今の状態の言葉（「出勤中 8:58〜」など）
String presenceLabel(StaffPresence? p, DateTime now, {required int noOutHours}) {
  if (p == null) return PresenceState.off.label;
  final st = p.effectiveState(now, noOutHours: noOutHours);
  switch (st) {
    case PresenceState.off:
      return st.label;
    case PresenceState.working:
      return '${st.label} ${hmOf(p.inAt)}〜';
    case PresenceState.onBreak:
      return '${st.label} ${hmOf(p.breakStartAt)}〜';
    case PresenceState.done:
      return '${st.label} ${hmOf(p.inAt)}〜${hmOf(p.outAt)}';
  }
}

/// 出勤簿（2026-12-14 段A1・A2）: 今日の出勤の状況（全員）と、打刻の入口。
///
/// - 共用の端末: 名前の札を押す → その人の画面で、今押せるボタンだけを出す。
/// - 個人のスマホ: 自分の札だけ押せる（ほかの人は状況を見るだけ）。
/// - 月の出勤簿: 本人は「自分の出勤簿」、管理者は「全員の出勤簿」。共用の端末では見られない。
class TimeClockScreen extends StatefulWidget {
  const TimeClockScreen({super.key});

  @override
  State<TimeClockScreen> createState() => _TimeClockScreenState();
}

class _TimeClockScreenState extends State<TimeClockScreen> {
  StreamSubscription<Map<String, StaffPresence>>? _sub;
  Map<String, StaffPresence> _presence = {};
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _sub = TimeClockService.instance.watchPresence().listen((m) {
      if (mounted) setState(() => _presence = m);
    }, onError: (Object e) {});
    // 「出勤中」から「退勤なし」に変わる・日付が変わるのを、開いたまま反映する
    _tick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
    StaffService.instance.addListener(_changed);
    SettingsService.instance.addListener(_changed);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _tick?.cancel();
    StaffService.instance.removeListener(_changed);
    SettingsService.instance.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _open(Staff s) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => TimePunchScreen(staff: s, presence: _presence[s.id])),
    );
  }

  @override
  Widget build(BuildContext context) {
    final acc = AccountSession.instance;
    final settings = SettingsService.instance.getSettings();
    final now = TimeClockService.instance.now();
    final staff = StaffService.instance.getActiveStaff();
    final me = acc.isPersonal ? acc.staffId : null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('出勤簿'),
        actions: [
          if (acc.isPersonal && me != null)
            AppBarTextButton(
              key: const Key('timeClockMySheet'),
              onPressed: () {
                final s = StaffService.instance.getById(me);
                Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => TimeSheetScreen(staffId: me, staffName: s?.name ?? '')));
              },
              icon: const Icon(Icons.calendar_month_outlined),
              label: const Text('自分の出勤簿'),
            ),
          if (acc.isAdmin)
            AppBarTextButton(
              key: const Key('timeClockAllSheets'),
              onPressed: () => Navigator.push(
                  context, MaterialPageRoute(builder: (_) => const TimeSheetAllScreen())),
              icon: const Icon(Icons.groups_outlined),
              label: const Text('全員の出勤簿'),
            ),
        ],
      ),
      body: LayoutBuilder(builder: (context, c) {
        final cols = c.maxWidth >= 1100 ? 4 : c.maxWidth >= 800 ? 3 : c.maxWidth >= 560 ? 2 : 1;
        final cardW = (c.maxWidth - 32 - 12 * (cols - 1)) / cols;
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              '今日 ${now.month}月${now.day}日（${TimeSheetMonth.weekdays[now.weekday - 1]}）の出勤の状況',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              acc.isPersonal
                  ? '自分の名前を押すと、出勤・退勤を押せます'
                  : '自分の名前を押してから、出勤・退勤を押してください',
              style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final s in staff)
                  SizedBox(
                    width: cardW,
                    child: _card(s, now, settings.noOutHours,
                        enabled: !acc.isPersonal || s.id == me),
                  ),
              ],
            ),
            if (staff.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('職員が登録されていません（職員管理で登録します）'),
              ),
            const SizedBox(height: 16),
            if (!acc.isPersonal)
              const Text(
                '月の出勤簿は、自分の Google アカウントでログインすると見られます。',
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
          ],
        );
      }),
    );
  }

  Widget _card(Staff s, DateTime now, int noOutHours, {required bool enabled}) {
    final p = _presence[s.id];
    final st = p?.effectiveState(now, noOutHours: noOutHours) ?? PresenceState.off;
    final color = staffColorOf(s.id);
    final stale = p?.isStale(now, noOutHours: noOutHours) ?? false;
    final active = st == PresenceState.working || st == PresenceState.onBreak;
    return Semantics(
      button: enabled,
      label: '${s.name} ${presenceLabel(p, now, noOutHours: noOutHours)}',
      excludeSemantics: true,
      child: Material(
        color: active ? color.withValues(alpha: 0.10) : AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: active ? color : AppColors.divider, width: active ? 2 : 1),
        ),
        child: InkWell(
          key: Key('timeClockStaff_${s.id}'),
          borderRadius: BorderRadius.circular(12),
          onTap: enabled ? () => _open(s) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 64),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(children: [
                Container(
                  width: 8,
                  height: 40,
                  decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4)),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(s.name,
                          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                          overflow: TextOverflow.ellipsis),
                      Text(presenceLabel(p, now, noOutHours: noOutHours),
                          style: TextStyle(
                              fontSize: 14,
                              color: active ? color : AppColors.onSurfaceVariant,
                              fontWeight: active ? FontWeight.w600 : FontWeight.normal)),
                      if (stale)
                        const Text('前回の退勤が押されていません',
                            style: TextStyle(fontSize: 12, color: AppColors.primaryDark)),
                      if (p?.pending ?? false)
                        const Text('未送信（電波が戻ると送ります）',
                            style: TextStyle(fontSize: 12, color: AppColors.primaryDark)),
                    ],
                  ),
                ),
                if (enabled) const Icon(Icons.chevron_right),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// 休憩の分を入れる欄（いつもの分が最初から入っている）
class BreakMinutesField extends StatelessWidget {
  const BreakMinutesField({super.key, required this.controller});

  final TextEditingController controller;

  void _step(int d) {
    final v = int.tryParse(controller.text.trim()) ?? 0;
    final n = (v + d).clamp(0, TimePunch.maxBreakMinutes);
    controller.text = '$n';
  }

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      IconButton.outlined(
        key: const Key('breakMinus'),
        tooltip: '5分へらす',
        onPressed: () => _step(-5),
        icon: const Icon(Icons.remove),
      ),
      const SizedBox(width: 8),
      Expanded(
        child: TextField(
          key: const Key('breakMinutes'),
          controller: controller,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(3)],
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
          decoration: const InputDecoration(labelText: '休憩', suffixText: '分'),
        ),
      ),
      const SizedBox(width: 8),
      IconButton.outlined(
        key: const Key('breakPlus'),
        tooltip: '5分ふやす',
        onPressed: () => _step(5),
        icon: const Icon(Icons.add),
      ),
    ]);
  }
}

/// 1 人の打刻の画面（名前を大きく、今押せるボタンだけ。押したあと数秒「取り消す」）
class TimePunchScreen extends StatefulWidget {
  const TimePunchScreen({super.key, required this.staff, this.presence, this.undoWindow});

  final Staff staff;
  final StaffPresence? presence;

  /// テスト用: 取り消しを出しておく時間
  final Duration? undoWindow;

  @override
  State<TimePunchScreen> createState() => _TimePunchScreenState();
}

class _TimePunchScreenState extends State<TimePunchScreen> {
  late StaffPresence? _presence = widget.presence;
  StreamSubscription<Map<String, StaffPresence>>? _sub;
  late final TextEditingController _break = TextEditingController(
      text: '${SettingsService.instance.getSettings().defaultBreakMinutes}');
  PunchResult? _result;
  int? _usedBreak;
  bool _undone = false;
  Timer? _timer;
  int _left = 0;

  Duration get _window => widget.undoWindow ?? TimeClockService.undoWindow;

  @override
  void initState() {
    super.initState();
    _sub = TimeClockService.instance.watchPresence().listen((m) {
      if (mounted) setState(() => _presence = m[widget.staff.id]);
    }, onError: (Object e) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    _break.dispose();
    super.dispose();
  }

  Future<void> _press(PunchKind k) async {
    final s = SettingsService.instance.getSettings();
    int? br;
    if (k == PunchKind.clockOut && !s.pressBreaks) {
      br = (int.tryParse(_break.text.trim()) ?? s.defaultBreakMinutes)
          .clamp(0, TimePunch.maxBreakMinutes);
      // 休憩が出勤から退勤までの時間以上なら確かめる（「直す」なら押していないことにする）
      final ok = await confirmLongBreak(context,
          breakMinutes: br, inAt: _presence?.inAt, outAt: TimeClockService.instance.now());
      if (!ok || !mounted) return;
    }
    final r = TimeClockService.instance.punch(widget.staff, k,
        current: _presence, breakMinutes: br, noOutHours: s.noOutHours);
    setState(() {
      _result = r;
      _usedBreak = br;
      _undone = false;
      _presence = r.after;
      _left = _window.inSeconds;
    });
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return;
      if (_left <= 1) {
        t.cancel();
        Navigator.of(context).maybePop();
        return;
      }
      setState(() => _left--);
    });
  }

  void _undo() {
    final r = _result;
    if (r == null || _undone) return;
    TimeClockService.instance.undo(widget.staff, r);
    _timer?.cancel();
    setState(() {
      _undone = true;
      _presence = r.before;
    });
    Timer(const Duration(seconds: 2), () {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = SettingsService.instance.getSettings();
    final now = TimeClockService.instance.now();
    final color = staffColorOf(widget.staff.id);
    return Scaffold(
      appBar: AppBar(
        // 帯はふだんの色のまま（職員ごとの色は名前の枠だけ）
        title: const Text('出勤・退勤'),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Container(
              padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: color, width: 2),
              ),
              child: Column(children: [
                Text(widget.staff.name,
                    key: const Key('punchStaffName'),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, color: color)),
                const SizedBox(height: 4),
                Text(presenceLabel(_presence, now, noOutHours: s.noOutHours),
                    style: const TextStyle(fontSize: 16)),
              ]),
            ),
            const SizedBox(height: 20),
            if (_result != null) _resultView(_result!) else ..._actions(s, now),
          ],
        ),
      ),
    );
  }

  List<Widget> _actions(AppSettings s, DateTime now) {
    final p = _presence ?? StaffPresence.offOf(widget.staff.id, widget.staff.name);
    final acts = p.actions(now, noOutHours: s.noOutHours, pressBreaks: s.pressBreaks);
    final stale = p.isStale(now, noOutHours: s.noOutHours);
    final st = p.effectiveState(now, noOutHours: s.noOutHours);
    return [
      if (stale)
        _note(
          '前回（${p.inAt == null ? '' : '${p.inAt!.month}/${p.inAt!.day}'}）の退勤が押されていません。'
          '出勤はこのまま押せます。前回の分は、あとで「自分の出勤簿」から直すか、管理者に頼んでください。',
          AppColors.warning,
        ),
      if (st == PresenceState.done)
        _note('今日はもう退勤しています。もう一度働くときは「出勤」を押してください。',
            AppColors.onSurfaceVariant),
      if (acts.contains(PunchKind.clockOut) && !s.pressBreaks) ...[
        const Text('休憩の分（いつもと違う日だけ直してください）', style: TextStyle(fontSize: 14)),
        const SizedBox(height: 8),
        BreakMinutesField(controller: _break),
        const SizedBox(height: 16),
      ],
      for (final k in acts) ...[
        SizedBox(
          height: k == acts.first ? 72 : 56,
          child: k == acts.first
              ? FilledButton(
                  key: Key('punch_${k.code}'),
                  style: FilledButton.styleFrom(
                      backgroundColor: _colorOf(k),
                      textStyle: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
                  onPressed: () => _press(k),
                  child: Text(k.label),
                )
              : OutlinedButton(
                  key: Key('punch_${k.code}'),
                  style: OutlinedButton.styleFrom(
                      textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  onPressed: () => _press(k),
                  child: Text(k.label),
                ),
        ),
        const SizedBox(height: 12),
      ],
    ];
  }

  static Color _colorOf(PunchKind k) => switch (k) {
        PunchKind.clockIn => const Color(0xFF2E7D32),
        PunchKind.clockOut => const Color(0xFF1565C0),
        _ => const Color(0xFF6D4C41),
      };

  Widget _note(String t, Color c) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: c.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: c.withValues(alpha: 0.5)),
          ),
          child: Text(t, style: const TextStyle(fontSize: 14, height: 1.4)),
        ),
      );

  Widget _resultView(PunchResult r) {
    final pending = _presence?.pending ?? false;
    final br = r.kind == PunchKind.clockOut && _usedBreak != null ? '（休憩 $_usedBreak分）' : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(_undone ? Icons.undo : Icons.check_circle, size: 56,
            color: _undone ? AppColors.onSurfaceVariant : AppColors.success),
        const SizedBox(height: 8),
        Text(
          _undone
              ? '取り消しました'
              : '${r.kind.label} ${hmOf(r.at)} を記録しました$br',
          key: const Key('punchResult'),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
        ),
        if (pending && !_undone)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text('未送信（電波が戻ると送ります）',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppColors.primaryDark)),
          ),
        if (r.staleBefore != null && !_undone)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: _note('前回の退勤が押されていません。あとで直してください。', AppColors.warning),
          ),
        const SizedBox(height: 20),
        if (!_undone)
          SizedBox(
            height: 56,
            child: OutlinedButton.icon(
              key: const Key('punchUndo'),
              onPressed: _undo,
              icon: const Icon(Icons.undo),
              label: Text('押し間違えたので取り消す（あと$_left秒）',
                  style: const TextStyle(fontSize: 16)),
            ),
          ),
        const SizedBox(height: 12),
        SizedBox(
          height: 48,
          child: TextButton(
            key: const Key('punchDone'),
            onPressed: () => Navigator.of(context).maybePop(),
            child: const Text('戻る'),
          ),
        ),
      ],
    );
  }
}

/// 個人のスマホのホームのいちばん上: 今押せるボタンを 1 つ（2026-12-14）
class TimeClockHomeBar extends StatefulWidget {
  const TimeClockHomeBar({super.key, required this.margin});

  final EdgeInsets margin;

  @override
  State<TimeClockHomeBar> createState() => _TimeClockHomeBarState();
}

class _TimeClockHomeBarState extends State<TimeClockHomeBar> {
  StreamSubscription<Map<String, StaffPresence>>? _sub;
  StaffPresence? _p;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _sub = TimeClockService.instance.watchPresence().listen((m) {
      final me = AccountSession.instance.staffId;
      if (mounted) {
        setState(() {
          _p = me == null ? null : m[me];
          _loaded = true;
        });
      }
    }, onError: (Object e) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _press(Staff me, PunchKind k) async {
    final s = SettingsService.instance.getSettings();
    int? br;
    if (k == PunchKind.clockOut && !s.pressBreaks) {
      // 休憩が出勤から退勤までの時間以上なら確かめる。「直す」なら休憩の欄をもう一度
      var ask = s.defaultBreakMinutes;
      while (true) {
        br = await _askBreak(ask);
        if (br == null || !mounted) return;
        final ok = await confirmLongBreak(context,
            breakMinutes: br, inAt: _p?.inAt, outAt: TimeClockService.instance.now());
        if (!mounted) return;
        if (ok) break;
        ask = br;
      }
    }
    final r = TimeClockService.instance
        .punch(me, k, current: _p, breakMinutes: br, noOutHours: s.noOutHours);
    if (!mounted) return;
    setState(() => _p = r.after);
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      duration: TimeClockService.undoWindow,
      content: Text('${k.label} ${hmOf(r.at)} を記録しました'
          '${r.staleBefore != null ? '（前回の退勤が押されていません）' : ''}'),
      action: SnackBarAction(
        label: '取り消す',
        onPressed: () {
          TimeClockService.instance.undo(me, r);
          if (mounted) setState(() => _p = r.before);
        },
      ),
    ));
  }

  Future<int?> _askBreak(int def) =>
      showDialog<int>(context: context, builder: (_) => _BreakDialog(initial: def));

  @override
  Widget build(BuildContext context) {
    final acc = AccountSession.instance;
    final me = acc.isPersonal && acc.staffId != null ? StaffService.instance.getById(acc.staffId!) : null;
    if (me == null || !_loaded) return const SizedBox.shrink();
    final s = SettingsService.instance.getSettings();
    final now = TimeClockService.instance.now();
    final p = _p ?? StaffPresence.offOf(me.id, me.name);
    final acts = p.actions(now, noOutHours: s.noOutHours, pressBreaks: s.pressBreaks);
    final main = acts.first;
    final st = p.effectiveState(now, noOutHours: s.noOutHours);
    return Padding(
      padding: widget.margin,
      child: Material(
        color: staffColorOf(me.id).withValues(alpha: 0.08),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: staffColorOf(me.id).withValues(alpha: 0.5)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Text(
                '出勤簿　${presenceLabel(p, now, noOutHours: s.noOutHours)}'
                '${p.isStale(now, noOutHours: s.noOutHours) ? '（前回の退勤なし）' : ''}',
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              FilledButton.icon(
                key: Key('homePunch_${main.code}'),
                style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: () => _press(me, main),
                icon: Icon(main == PunchKind.clockIn ? Icons.login : Icons.logout),
                label: Text(switch (main) {
                  PunchKind.clockIn => st == PresenceState.done ? 'もう一度出勤する' : '出勤する',
                  PunchKind.clockOut => '退勤する',
                  _ => main.label,
                }),
              ),
              for (final k in acts.skip(1))
                OutlinedButton(
                  key: Key('homePunch_${k.code}'),
                  style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: () => _press(me, k),
                  child: Text(k.label),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 個人のスマホの退勤: 休憩の分を聞く。入力欄はダイアログが持つ（閉じる途中で捨てない）
class _BreakDialog extends StatefulWidget {
  const _BreakDialog({required this.initial});

  final int initial;

  @override
  State<_BreakDialog> createState() => _BreakDialogState();
}

class _BreakDialogState extends State<_BreakDialog> {
  late final TextEditingController _ctrl = TextEditingController(text: '${widget.initial}');

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('退勤'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('休憩の分（いつもと違う日だけ直してください）'),
          const SizedBox(height: 12),
          BreakMinutesField(controller: _ctrl),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
          FilledButton(
            key: const Key('homeBreakOk'),
            onPressed: () => Navigator.pop(context,
                (int.tryParse(_ctrl.text.trim()) ?? widget.initial).clamp(0, TimePunch.maxBreakMinutes)),
            child: const Text('退勤する'),
          ),
        ],
      );
}
