// Flutter 3.50 で material.dart 全体が非推奨（既存画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../theme/app_theme.dart';

/// その日のお迎え先を選ぶダイアログ（翌日予約選択のカード・送迎計画の停留所の行から開く）。
///
/// 候補は児童の送迎場所 1〜3（呼び名と住所）と「お迎えなし」。選んだ値を返す（やめたら null）。
/// 行の高さ・ボタンは押せる範囲 48 以上。
Future<PickupChoice?> showPickupChoiceDialog(
  BuildContext context, {
  required Customer customer,
  required PickupChoice current,
  required String dateLabel,
}) {
  return showDialog<PickupChoice>(
    context: context,
    builder: (ctx) {
      Widget option(PickupChoice choice, String title, String? subtitle) {
        final selected = choice == current;
        return ListTile(
          key: Key('pickupOption_${choice.index ?? 'none'}'),
          minTileHeight: 56,
          leading: Icon(
            selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
            color: selected ? AppColors.primary : AppColors.onSurfaceVariant,
          ),
          title: Text(title,
              style: TextStyle(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
          subtitle: subtitle == null
              ? null
              : Text(subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5)),
          onTap: () => Navigator.of(ctx).pop(choice),
        );
      }

      return AlertDialog(
        key: const Key('pickupChoiceDialog'),
        title: Text('${customer.name}さんのお迎え先'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('$dateLabelのお迎え先を選びます。選ばなかった次の予定にも引き継がれます。',
                    style: const TextStyle(
                        fontSize: 13, color: AppColors.onSurfaceVariant)),
                const SizedBox(height: 8),
                if (customer.transportLocations.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text('送迎場所が登録されていません（顧客管理で登録できます）'),
                  ),
                for (var i = 0; i < customer.transportLocations.length; i++)
                  option(PickupChoice.location(i), customer.transportPlaceName(i),
                      customer.transportLocations[i]),
                option(const PickupChoice.none(), PickupChoice.noneLabel,
                    '送迎の車に乗せません（人数にも入れません）'),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('やめる'),
          ),
        ],
      );
    },
  );
}
