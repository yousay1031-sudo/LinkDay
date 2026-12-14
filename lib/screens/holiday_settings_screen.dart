// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../data/jp_holidays.dart';
import '../data/staff_session.dart';
import '../models/time_punch.dart';
import '../services/settings_service.dart';
import '../theme/app_theme.dart';

/// 祝日の足し外し（出勤簿の「祝」の印。事業所ごと。2026-12-14）。
///
/// アプリに入っている年ごとの一覧（内閣府の発表）を出し、外す・足すができる。
/// 足した日・外した日は事業所の設定に残る。
class HolidaySettingsScreen extends StatefulWidget {
  const HolidaySettingsScreen({super.key, this.initialYear});

  final int? initialYear;

  @override
  State<HolidaySettingsScreen> createState() => _HolidaySettingsScreenState();
}

class _HolidaySettingsScreenState extends State<HolidaySettingsScreen> {
  late int _year = widget.initialYear ?? DateTime.now().year;

  static const _weekdays = ['月', '火', '水', '木', '金', '土', '日'];

  Future<void> _set(String key, String? name) async {
    try {
      await SettingsService.instance.setHoliday(key, name);
    } on StaffNotSelectedException {
      return;
    }
  }

  Future<void> _add() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(_year, DateTime.now().month, DateTime.now().day),
      firstDate: DateTime(_year, 1, 1),
      lastDate: DateTime(_year, 12, 31),
      helpText: '祝日にする日',
    );
    if (picked == null || !mounted) return;
    final ctrl = TextEditingController(text: '休業日');
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${picked.month}月${picked.day}日を祝日にする'),
        content: TextField(
          key: const Key('holidayName'),
          controller: ctrl,
          autofocus: true,
          maxLength: 30,
          decoration: const InputDecoration(labelText: '名前'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('やめる')),
          FilledButton(
            key: const Key('holidayAddSave'),
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('足す'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty) return;
    await _set(dateKeyOf(picked), name);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('祝日')),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('holidayAdd'),
        onPressed: _add,
        icon: const Icon(Icons.add),
        label: const Text('祝日を足す'),
      ),
      body: ListenableBuilder(
        listenable: SettingsService.instance,
        builder: (context, _) {
          final s = SettingsService.instance.getSettings();
          final prefix = '$_year-';
          final keys = <String>{
            ...jpHolidays.keys.where((k) => k.startsWith(prefix)),
            ...s.holidaysAdded.keys.where((k) => k.startsWith(prefix)),
          }.toList()
            ..sort();
          final hasBuiltIn = jpHolidayYears.contains(_year);
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
            children: [
              Row(children: [
                IconButton(
                  tooltip: '前の年',
                  onPressed: () => setState(() => _year--),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('$_year年',
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                IconButton(
                  tooltip: '次の年',
                  onPressed: () => setState(() => _year++),
                  icon: const Icon(Icons.chevron_right),
                ),
              ]),
              Text(
                hasBuiltIn
                    ? '内閣府の発表した国民の祝日が入っています。休業にしない日は外し、'
                        '事業所の休みの日は足してください。'
                    : 'この年の祝日はアプリにまだ入っていません。必要な日は足してください。',
                style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              for (final k in keys) _row(k, s.holidaysAdded, s.holidaysRemoved.toSet()),
              if (keys.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('（祝日はありません）'),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _row(String k, Map<String, String> added, Set<String> removed) {
    final d = dateOf(k);
    final builtIn = jpHolidays[k];
    final addedName = added[k];
    final isRemoved = removed.contains(k);
    final name = addedName ?? builtIn ?? '';
    final label = '${d.month}月${d.day}日（${_weekdays[d.weekday - 1]}）';
    if (builtIn != null && addedName == null) {
      return CheckboxListTile(
        key: Key('holiday_$k'),
        contentPadding: EdgeInsets.zero,
        value: !isRemoved,
        onChanged: (v) => _set(k, v == true ? builtIn : null),
        title: Text('$label　$name',
            style: TextStyle(
                decoration: isRemoved ? TextDecoration.lineThrough : null,
                color: isRemoved ? AppColors.onSurfaceVariant : null)),
        subtitle: isRemoved ? const Text('外しています（出勤簿に「祝」を出しません）') : null,
      );
    }
    return ListTile(
      key: Key('holiday_$k'),
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.event_available_outlined),
      title: Text('$label　$name'),
      subtitle: const Text('事業所で足した日'),
      trailing: IconButton(
        tooltip: '外す',
        icon: const Icon(Icons.close),
        onPressed: () => _set(k, null),
      ),
    );
  }

  static DateTime dateOf(String k) {
    final p = k.split('-');
    return DateTime(int.parse(p[0]), int.parse(p[1]), int.parse(p[2]));
  }
}
