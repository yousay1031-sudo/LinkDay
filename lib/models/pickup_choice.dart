/// お迎え先の選択（送迎場所 1〜3 のどれか、または「お迎えなし」）。
///
/// 事業所が行うのはお迎えだけで、帰りは保護者が迎えに来る運用に合わせたもの。
/// - 児童の「ふだんのお迎え先」（Customer.usualPickupIndex / usualNoPickup）
/// - 予定 1 件ごとの「その日のお迎え先」（ScheduleEntry.transportLocationIndex /
///   noPickup）
/// のどちらもこの形で扱う。[index] は Customer.transportLocations の番号（0 始まり）。
class PickupChoice {
  const PickupChoice.location(int this.index);
  const PickupChoice.none() : index = null;

  /// 送迎場所の番号（0 始まり）。null は「お迎えなし」
  final int? index;

  bool get isNone => index == null;

  /// 候補1（何も決まっていないときの値）
  static const PickupChoice first = PickupChoice.location(0);

  /// 「お迎えなし」の表示
  static const String noneLabel = 'お迎えなし';

  /// 送迎場所 [i] の呼び名（呼び名が空なら「送迎場所N」）
  static String placeName(List<String?> labels, int i) {
    final l = i < labels.length ? labels[i]?.trim() ?? '' : '';
    return l.isEmpty ? '送迎場所${i + 1}' : l;
  }

  @override
  bool operator ==(Object other) =>
      other is PickupChoice && other.index == index;

  @override
  int get hashCode => index.hashCode;

  @override
  String toString() => isNone ? 'PickupChoice.none' : 'PickupChoice($index)';
}
