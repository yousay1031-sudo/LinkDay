// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/app_theme.dart';

/// 折りたためる欄の「開いているか」（2026-12-11）。
///
/// [storageKey] があれば、開いている欄をその端末に覚えておく（SharedPreferences。
/// 事業所の設定とは別に、この端末だけに残す。ほかの端末・ほかの職員には影響しない）。
/// 覚えた値が無いときは [initiallyOpen] を使う。
class FoldState extends ChangeNotifier {
  FoldState({this.storageKey, Set<String> initiallyOpen = const {}})
      : _open = {...initiallyOpen} {
    if (storageKey != null) _load();
  }

  final String? storageKey;
  Set<String> _open;

  /// 読み込みの前に開閉されたら、読み込んだ値で上書きしない
  bool _touched = false;
  bool _disposed = false;

  bool isOpen(String id) => _open.contains(id);

  void set(String id, bool open) {
    if (isOpen(id) == open) return;
    open ? _open.add(id) : _open.remove(id);
    _changed();
  }

  void toggle(String id) => set(id, !isOpen(id));

  void setAll(Iterable<String> ids, bool open) {
    _open = open ? {..._open, ...ids} : (_open..removeAll(ids));
    _changed();
  }

  /// 保存しようとした欄などを開く（覚えておく値は変えない）
  void reveal(Iterable<String> ids) {
    final before = _open.length;
    _open.addAll(ids);
    if (_open.length != before) notifyListeners();
  }

  void _changed() {
    _touched = true;
    notifyListeners();
    _persist();
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(storageKey!);
      if (list == null || _touched || _disposed) return;
      _open = list.toSet();
      notifyListeners();
    } catch (_) {
      // 覚えた値が読めない（テストの環境など）: 最初の状態のまま
    }
  }

  Future<void> _persist() async {
    final key = storageKey;
    if (key == null) return;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setStringList(key, _open.toList()..sort());
    } catch (_) {
      // 覚えられなくても、開閉そのものはできる
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 閉じているときに見出しの横（下）へ出す、今の値と「保存していない変更」
typedef FoldHeadInfo = ({String? summary, bool dirty});

/// 見出しを押して開閉できる欄。
///
/// 閉じても中身は作ったまま残す（[Visibility.maintainState]）ので、入力途中の値は消えない。
/// [info] は [listenable] が変わるたびに見出しだけ作り直して出す。
class FoldSection extends StatelessWidget {
  const FoldSection({
    super.key,
    required this.fold,
    required this.id,
    required this.title,
    required this.icon,
    required this.child,
    this.info,
    this.listenable,
    this.padding = const EdgeInsets.all(16),
    this.margin,
    this.elevation = 1,
    this.iconSize = 20,
    this.titleSize = 15,
  });

  final FoldState fold;
  final String id;
  final String title;
  final IconData icon;
  final Widget child;
  final FoldHeadInfo Function()? info;
  final Listenable? listenable;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final double? elevation;
  final double iconSize;
  final double titleSize;

  @override
  Widget build(BuildContext context) {
    final body = child;
    return Card(
      key: ValueKey('foldCard_$id'),
      margin: margin,
      elevation: elevation,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.cardBorderRadius),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListenableBuilder(
        listenable: Listenable.merge([fold, if (listenable != null) listenable]),
        builder: (context, _) {
          final open = fold.isOpen(id);
          final i = info?.call() ?? (summary: null, dirty: false);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _head(context, open, i),
              Visibility(
                key: ValueKey('foldBody_$id'),
                visible: open,
                maintainState: true,
                child: Padding(
                  padding: padding.resolve(TextDirection.ltr).copyWith(top: 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Divider(height: 1),
                      const SizedBox(height: 12),
                      body,
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _head(BuildContext context, bool open, FoldHeadInfo i) {
    final p = padding.resolve(TextDirection.ltr);
    return Semantics(
      button: true,
      expanded: open,
      child: InkWell(
        key: ValueKey('fold_$id'),
        onTap: () => fold.toggle(id),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: EdgeInsets.fromLTRB(p.left, 10, 8, 10),
            child: Row(
              children: [
                Icon(icon, color: AppColors.primary, size: iconSize),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: titleSize,
                              fontWeight: FontWeight.w700,
                              color: AppColors.onSurface,
                            ),
                          ),
                          if (i.dirty)
                            Container(
                              key: ValueKey('foldDirty_$id'),
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: AppColors.warning.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                    color: AppColors.warning.withValues(alpha: 0.6)),
                              ),
                              child: const Text(
                                '保存していない変更あり',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFF8A5300),
                                ),
                              ),
                            ),
                        ],
                      ),
                      // 閉じているときだけ今の値を出す（開いていれば中に出ている）
                      if (!open && i.summary != null && i.summary!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          i.summary!,
                          key: ValueKey('foldSummary_$id'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  open ? Icons.expand_less : Icons.expand_more,
                  color: AppColors.onSurfaceVariant,
                  semanticLabel: open ? '閉じる' : '開く',
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「すべて開く」「すべて閉じる」
class FoldAllButtons extends StatelessWidget {
  const FoldAllButtons({
    super.key,
    required this.fold,
    required this.ids,
    required this.keyPrefix,
  });

  final FoldState fold;
  final List<String> ids;
  final String keyPrefix;

  @override
  Widget build(BuildContext context) {
    final style = TextButton.styleFrom(
      minimumSize: const Size(48, 48),
      visualDensity: VisualDensity.standard,
      tapTargetSize: MaterialTapTargetSize.padded,
    );
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 4,
      children: [
        TextButton.icon(
          key: Key('${keyPrefix}OpenAll'),
          style: style,
          icon: const Icon(Icons.unfold_more),
          label: const Text('すべて開く'),
          onPressed: () => fold.setAll(ids, true),
        ),
        TextButton.icon(
          key: Key('${keyPrefix}CloseAll'),
          style: style,
          icon: const Icon(Icons.unfold_less),
          label: const Text('すべて閉じる'),
          onPressed: () => fold.setAll(ids, false),
        ),
      ],
    );
  }
}
