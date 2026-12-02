// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../models/customer.dart';
import '../models/weekly_schedule.dart';
import '../services/weekly_schedule_service.dart';
import '../theme/app_theme.dart';
import '../utils/clock_time.dart';

/// お迎えの時刻を入れたときの結果
class PickupTimeResult {
  /// 入れた時刻（"14:40"）。null は「消す」
  final String? time;

  /// 同じ学校・同じ学年の児童にも同じ時刻を入れる
  final bool applyToGroup;

  const PickupTimeResult(this.time, {this.applyToGroup = false});
}

/// その日のお迎えの時刻を選ぶ（2026-12-02）
///
/// - 時と分を選ぶ（分は 5 分きざみ。いまの値が 5 分きざみでなければ、それも選べる）
/// - 「時刻を消す」で未設定にする（前の週の値も引き継がない）
/// - 学校と学年のある児童は「同じ学校・同じ学年の児童にも同じ時刻を入れる」を選べる。
///   入れる児童の名前と、手で入れてあるので変えない児童の名前を見せる
/// - 押せる範囲は 48 以上
Future<PickupTimeResult?> showPickupTimeDialog(
  BuildContext context, {
  required Customer customer,
  required String dateLabel,
  required PickupTimeInfo current,
  required GroupTimeTargets group,
}) {
  return showDialog<PickupTimeResult>(
    context: context,
    builder: (ctx) => _PickupTimeDialog(
      customer: customer,
      dateLabel: dateLabel,
      current: current,
      group: group,
    ),
  );
}

class _PickupTimeDialog extends StatefulWidget {
  const _PickupTimeDialog({
    required this.customer,
    required this.dateLabel,
    required this.current,
    required this.group,
  });

  final Customer customer;
  final String dateLabel;
  final PickupTimeInfo current;
  final GroupTimeTargets group;

  @override
  State<_PickupTimeDialog> createState() => _PickupTimeDialogState();
}

class _PickupTimeDialogState extends State<_PickupTimeDialog> {
  /// 選べる時（6 時〜21 時）
  static final List<int> _hours = [for (var h = 6; h <= 21; h++) h];

  late int _hour;
  late int _minute;
  bool _toGroup = false;

  @override
  void initState() {
    super.initState();
    final m = ClockTime.toMinutes(widget.current.time) ?? 14 * 60 + 30;
    _hour = m ~/ 60;
    _minute = m % 60;
  }

  List<int> get _minutes {
    final list = [for (var x = 0; x < 60; x += 5) x];
    if (!list.contains(_minute)) list.add(_minute);
    return list..sort();
  }

  List<int> get _hourList {
    final list = [..._hours];
    if (!list.contains(_hour)) list.add(_hour);
    return list..sort();
  }

  String get _picked => ClockTime.format(_hour * 60 + _minute);

  Widget _dropdown(Key key, int value, List<int> items, String unit,
          ValueChanged<int> onChanged) =>
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48, minWidth: 96),
        child: DropdownButtonFormField<int>(
          key: key,
          initialValue: value,
          isExpanded: true,
          decoration: InputDecoration(
            suffixText: unit,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          ),
          items: [
            for (final v in items)
              DropdownMenuItem(
                value: v,
                child: Text(unit == '分' ? v.toString().padLeft(2, '0') : '$v'),
              ),
          ],
          onChanged: (v) {
            if (v != null) setState(() => onChanged(v));
          },
        ),
      );

  @override
  Widget build(BuildContext context) {
    final c = widget.customer;
    final g = widget.group;
    final hasGroup = (c.school ?? '').trim().isNotEmpty && c.grade != null;
    String names(List<Customer> l) => l.map((x) => x.name).join('、');
    return AlertDialog(
      title: Text('${c.name}さんのお迎えの時刻（${widget.dateLabel}）'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('いまは ${widget.current.label}',
                  key: const Key('pickupTimeCurrent'),
                  style: const TextStyle(
                      fontSize: 13, color: AppColors.onSurfaceVariant)),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                    child: _dropdown(const Key('pickupTimeHour'), _hour,
                        _hourList, '時', (v) => _hour = v)),
                const SizedBox(width: 8),
                Expanded(
                    child: _dropdown(const Key('pickupTimeMinute'), _minute,
                        _minutes, '分', (v) => _minute = v)),
              ]),
              if (hasGroup) ...[
                const SizedBox(height: 12),
                CheckboxListTile(
                  key: const Key('pickupTimeToGroup'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _toGroup,
                  onChanged: g.targets.isEmpty
                      ? null
                      : (v) => setState(() => _toGroup = v ?? false),
                  title: Text(
                      '同じ学校・同じ学年（${c.school!.trim()}・${c.grade}）の児童にも同じ時刻を入れる',
                      style: const TextStyle(fontSize: 14)),
                ),
                Text(
                  g.targets.isEmpty
                      ? 'この日に入れられる児童はいません'
                      : '入れる児童（${g.targets.length}名）: ${names(g.targets)}',
                  key: const Key('pickupTimeGroupTargets'),
                  style: const TextStyle(fontSize: 13),
                ),
                if (g.byHand.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '手で入れてあるので変えない児童（${g.byHand.length}名）: ${names(g.byHand)}',
                      key: const Key('pickupTimeGroupByHand'),
                      style: const TextStyle(
                          fontSize: 13, color: AppColors.onSurfaceVariant),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('pickupTimeClear'),
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: widget.current.time == null
              ? null
              : () => Navigator.pop(context, const PickupTimeResult(null)),
          child: const Text('時刻を消す'),
        ),
        TextButton(
          key: const Key('pickupTimeCancel'),
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: () => Navigator.pop(context),
          child: const Text('やめる'),
        ),
        ElevatedButton(
          key: const Key('pickupTimeSave'),
          style: ElevatedButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: () => Navigator.pop(
              context, PickupTimeResult(_picked, applyToGroup: _toGroup)),
          child: const Text('入れる'),
        ),
      ],
    );
  }
}

/// 時刻を入れる（[showPickupTimeDialog] の結果を保存する）。画面から共通で呼ぶ。
/// 保存した内容の知らせの文（何もしなかったら null）を返す
Future<String?> applyPickupTimeResult({
  required DateTime date,
  required Customer customer,
  required PickupTimeResult result,
  required GroupTimeTargets group,
}) async {
  final w = WeeklyScheduleService.instance;
  await w.setPickupTime(date, customer.id, result.time);
  if (result.time == null) return '${customer.name}さんのお迎えの時刻を消しました';
  if (result.applyToGroup && group.targets.isNotEmpty) {
    await w.setPickupTimes(
        date, {for (final c in group.targets) c.id: result.time},
        source: PickupTimeSource.group);
    return '${customer.name}さんと、同じ学校・学年の${group.targets.length}名に'
        '${result.time}を入れました'
        '${group.byHand.isEmpty ? '' : '（手で入れてある${group.byHand.length}名は変えていません）'}';
  }
  return '${customer.name}さんのお迎えの時刻を${result.time}にしました';
}
