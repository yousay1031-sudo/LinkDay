// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../utils/clock_time.dart';

/// 時刻を選んだ結果（[time] が null は「空にする」）
class ClockPick {
  final String? time;
  const ClockPick(this.time);
}

/// 時刻を選ぶ（段2。下校時刻・手で入れるお迎えの時刻）。分は 5 分きざみ。
/// [allowClear] のとき「空にする」を出す。閉じたら null。押せる範囲は 48 以上
Future<ClockPick?> showClockTimePicker(
  BuildContext context, {
  required String title,
  String? initial,
  String? help,
  bool allowClear = true,
  String clearLabel = '空にする',
}) =>
    showDialog<ClockPick>(
      context: context,
      builder: (_) => _ClockTimePicker(
        title: title,
        initial: initial,
        help: help,
        allowClear: allowClear,
        clearLabel: clearLabel,
      ),
    );

class _ClockTimePicker extends StatefulWidget {
  const _ClockTimePicker({
    required this.title,
    required this.initial,
    required this.help,
    required this.allowClear,
    required this.clearLabel,
  });

  final String title;
  final String? initial;
  final String? help;
  final bool allowClear;
  final String clearLabel;

  @override
  State<_ClockTimePicker> createState() => _ClockTimePickerState();
}

class _ClockTimePickerState extends State<_ClockTimePicker> {
  late int _hour;
  late int _minute;

  @override
  void initState() {
    super.initState();
    final m = ClockTime.toMinutes(widget.initial) ?? 14 * 60 + 30;
    _hour = m ~/ 60;
    _minute = m % 60;
  }

  List<int> get _hours {
    final l = [for (var h = 6; h <= 21; h++) h];
    if (!l.contains(_hour)) l.add(_hour);
    return l..sort();
  }

  List<int> get _minutes {
    final l = [for (var x = 0; x < 60; x += 5) x];
    if (!l.contains(_minute)) l.add(_minute);
    return l..sort();
  }

  Widget _dropdown(Key key, int value, List<int> items, String unit, ValueChanged<int> set) =>
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48, minWidth: 96),
        child: DropdownButtonFormField<int>(
          key: key,
          initialValue: value,
          isExpanded: true,
          decoration: InputDecoration(
            suffixText: unit,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          ),
          items: [
            for (final v in items)
              DropdownMenuItem(
                value: v,
                child: Text(unit == '分' ? v.toString().padLeft(2, '0') : '$v'),
              ),
          ],
          onChanged: (v) {
            if (v != null) setState(() => set(v));
          },
        ),
      );

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.help != null) ...[
              Text(widget.help!, style: const TextStyle(fontSize: 13)),
              const SizedBox(height: 12),
            ],
            Row(children: [
              Expanded(
                  child: _dropdown(const Key('clockPickHour'), _hour, _hours, '時',
                      (v) => _hour = v)),
              const SizedBox(width: 12),
              Expanded(
                  child: _dropdown(const Key('clockPickMinute'), _minute, _minutes, '分',
                      (v) => _minute = v)),
            ]),
          ],
        ),
      ),
      actions: [
        if (widget.allowClear)
          TextButton(
            key: const Key('clockPickClear'),
            style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(context).pop(const ClockPick(null)),
            child: Text(widget.clearLabel),
          ),
        TextButton(
          key: const Key('clockPickCancel'),
          style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('やめる'),
        ),
        FilledButton(
          key: const Key('clockPickOk'),
          style: FilledButton.styleFrom(minimumSize: const Size(64, 48)),
          onPressed: () =>
              Navigator.of(context).pop(ClockPick(ClockTime.format(_hour * 60 + _minute))),
          child: const Text('決める'),
        ),
      ],
    );
  }
}
