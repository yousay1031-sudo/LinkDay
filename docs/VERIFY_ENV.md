# ローカル検証環境（Day 15 / エミュレータ方式。2026-11-19 Firestore 移行に合わせて更新）

本番の認証・データ・Hosting に一切触れず、通常のログイン画面を通して画面を確認するための構成。

## 1. 起動・データ投入・終了
```bash
tool/verify/start_emulators.sh          # Auth 127.0.0.1:9099 / Firestore 127.0.0.1:8080 / Functions 127.0.0.1:5001（所属の関数だけ。§1.5）
node tool/verify/seed.mjs               # 認証ユーザー + 事業所・所属・職員・業務データ・slots（認証情報は ~/.linkday_verify/credentials.json、表示しない）
node tool/verify/seed.mjs --reset       # エミュレータ内の Auth/Firestore を全消去して入れ直す
node tool/verify/seed.mjs --reset --data empty   # 業務データなし（空の状態の確認用。事業所・所属・職員は入る）
tool/verify/build_verify.sh             # build/verify_web に出力（MODE=profile も可）
tool/verify/serve_verify.sh             # 127.0.0.1:8765（標準 Chrome で開けるポート。5060 は不可）
tool/verify/test_rules.sh               # ルールテスト（最初に、エミュレータが今の firestore.rules で判定しているか確かめる）
# 終了（配信 8765 も止まる）
tool/verify/stop_emulators.sh
```
- 外部公開しない: エミュレータ・配信とも 127.0.0.1 のみ。共有プレビューが必要なときだけ `BIND=0.0.0.0` と GetServiceUrl を使う。

### 保存先（すべて Firestore、`facilities/{facilityId}/` の下）
| 種類 | ドキュメント | 備考 |
|---|---|---|
| 顧客 | `customers/{顧客ID}` | 在籍終了 = `isActive:false`（削除しない）。「在籍終了の顧客」から在籍に戻せる |
| 週間利用計画 | `scheduleEntries/{YYYY-MM-DD}_{顧客ID}`、`scheduleWeeks/{weekKey}` | マス 1 件 = 1 ドキュメント。週の目印があれば作り直さない。まだ無い週は開いたときに「自動」で作る（通信できなければ作らず再試行） |
| 出席 | `attendance/{YYYY-MM-DD}_{顧客ID}` | 入室・退室・欠席・欠席の取り消しはトランザクション。通信できなければ記録せず「再試行」 |
| 送迎計画 | `transportRoutes/{YYYY-MM-DD}_{pickup|dropoff}_{車両番号}` | 停留所の並びはルートの中 |
| 設定 | `settings/app` | Maps の API キーは置かない（端末の SharedPreferences） |
| 職員 | `staff/{職員ID}` | 担当者の選択用・職員管理。在籍終了 = `isActive:false`。管理者・ログインの許可などは管理者だけが変えられる（ステップ2） |
| 職員の Google メールアドレス | `staffAccounts/{職員ID}` | 管理者だけが読み書きできる（ステップ2） |
| ログイン履歴 | `loginHistory/{uid}_{auth_time}` | 追記だけ。読めるのは管理者だけ（ステップ2） |

- 最上位: 事業所 `facilities/demo-facility`、検証ユーザーの所属 `memberships/{uid}`（クライアントからは書けない）。
- すべての書き込みに `updatedAt`（サーバー時刻）・`updatedByStaffId`・`updatedByStaffName` が付く。自動処理は「自動」、最初の職員登録は「初期設定」、`seed.mjs` の投入は「検証データ」。
- **Hive に残るのは通知履歴（`notification_logs`、端末ごと）だけ**。検証アプリが起動時に投入する（`lib/verify/verify_seed.dart`）。

### seed.mjs が投入するもの（無いときだけ作る。画面で変えた内容は再投入で戻らない）
- 事業所・所属・架空の職員 3 名（職員 春子／夏男／秋子）
- 顧客 61 名（在籍中 60 + 在籍終了 1）… `tool/verify/dummy_customers.mjs`
- 週間利用計画（先週・今週・来週）… `dummy_schedule.mjs`
- 出席（直近 5 日の実績 + 今日の予定/在室/退室済/欠席）… `dummy_attendance.mjs`
- 送迎計画（今日のお迎え 3 台・お送り 2 台）… `dummy_transport.mjs`
- 設定（架空の事業所）… `dummy_settings.mjs`
- Firestore の slots（出席画面の「LINE応募」表示用）
- 規則は `lib/verify/verify_seed.dart` の `buildCustomer` / `buildDemoWeeks` と同じ（ID・氏名・今日の予定がそろう）。片方を変えたらもう片方も変える。

### 画面での動き
- ログイン後は所属事業所を確認してからホーム画面に進む。所属が無いアカウントは「事業所に登録されていません」画面になる。
- 画面上部の帯で担当者を選ぶ。選んだ担当者は「選んだ日」と一緒に端末へ保存し、日付が変わると未選択に戻る。ログアウトすると端末の保存も消える。未選択で記録を変える操作をすると選択を求められ、選ばなければ何も保存しない。
- 他の端末の変更は、画面を開き直さずに届く。
- ログアウト時、まだ送信されていない記録があればログアウトを止めて知らせる（黙って消さない）。送信済みなら端末内の Firestore キャッシュも消す。
- ルールのテスト: `tool/verify/test_rules.sh`（起動中のエミュレータに別プロジェクトID `demo-linkday-rules` で接続。検証データは消さない）。
  - 最初に `tool/verify/check_rules_loaded.mjs` が、いまの firestore.rules を検証用（demo-linkday）とテスト用（demo-linkday-rules）の両方に読み込ませ、検証用で「所属は読める／所属なし・未認証は拒否／担当者の記録がない書き込みは拒否」を実際に試す。古いルールのままなら NG で止まり、ルールテストは実行しない。判定だけ試すときは `--check-only`。

## 1.5 ステップ2（Google ログインと職員管理。2026-11-25 追加）

### Functions エミュレータ（所属の関数だけ・LINE の関数は読み込まない）
- `start_emulators.sh` は Functions エミュレータ（127.0.0.1:5001）も起動する。読み込むのは `tool/verify/functions_account/`（`functions/lib/account` だけを読み込む入口）で、`firebase.emulator.json` の Functions はこの入口だけを指す。**LINE の関数（sendVacancyNotice / lineWebhook）は検証環境では読み込まれもしない。**
  - 起動前に `npm --prefix functions run build` を行い、入口から `functions/node_modules` へのリンクを作る（リンクは git に入れない）。`functions/node_modules` が無ければ先に `(cd functions && npm ci --no-audit --no-fund --ignore-scripts)`。
- **秘密情報を渡さない**: `functions/.secret.local` などがあれば起動を中断する。`LINE_CHANNEL_*` の環境変数も外す。
- **外部への接続を止めて記録する**: `tool/verify/block_external.cjs` を `NODE_OPTIONS=--require` で読み込ませ、エミュレータの Node の処理（firebase-tools 本体・Functions の実行環境・npm）がループバック以外へ接続しようとしたら止めて `/tmp/linkday_emulator_net.log` に記録する（宛先・ポートだけ。中身は記録しない）。起動時に件数を表示する。合格条件は 0 件。
  - 2026-11-25 に見つけて止めたもの（送信されていない）: firebase-tools が資格情報を探す GCE の metadata サーバー（169.254.169.254・metadata.google.internal）と、Functions の SDK の最新版を調べる `npm show`（registry.npmjs.org）。`METADATA_SERVER_DETECTION=none` と `npm_config_offline=true` で、試みないようにした。
  - 起動時に firebase-tools が `firebase-public.firebaseio.com:443` へ接続を試みることがある（2026-11-26 に 1 件）。資格情報やデータは含まず、`block_external.cjs` が止めていて送信されていない（設定は変えていない）。
  - 検証環境で `firebase-public.firebaseio.com` への接続が試みられて遮断されることがあるが、設定は変えず遮断のままでよい。
- 古い構成（Functions なし）で起動中なら、`start_emulators.sh` は止まるよう案内する。`stop_emulators.sh` → `start_emulators.sh` で起動し直す。

### Google ログインの模擬（本物の Google には接続しない）
- 検証ビルドのログイン画面で「Googleでログイン」を押すと、「検証用：Google ログインの模擬」の画面が出る。ダミーのアドレスを入れると、Auth エミュレータへ署名のない JSON を Google の ID トークンとして渡してログインする（`AuthService.signInWithEmulatorGoogle`）。本番のポップアップ（`signInWithPopup`）は検証環境では確かめられない（手順書の公開後の確認に入れた）。
- seed.mjs の職員（アドレスは実在しない `.invalid`）:

| 職員 | 管理者 | ログインの許可 | Google メールアドレス |
|---|---|---|---|
| 職員 春子 | はい（最初の管理者） | はい | `haruko@example.invalid` |
| 職員 夏男 | いいえ | はい | `natsuo@example.invalid` |
| 職員 秋子 | いいえ | いいえ | なし（共用端末だけを使う） |

- 登録の無いアドレス（例 `stranger@example.invalid`）でログインすると「このアカウントは事業所に登録されていません」になる。
- 共用端末アカウント（従来のメールアドレスとパスワード）の動きは変えていない。

## 1.6 ステップ3（業務日誌と個別支援計画。2026-11-26 追加）

- `seed.mjs` が追加で投入するもの（無いときだけ作る）：
  - 業務日誌（`tool/verify/dummy_journals.mjs`）：昨日と一昨日の 2 件。今日の分は置かない（画面から新しく作る確認のため）。一昨日の分には、設定の選択肢に無い名前を入れてある（選択肢を消しても過去の日誌に名前が残る確認用）。
  - 個別支援計画（`tool/verify/dummy_plans.mjs`。文章はすべて架空）：作成年月日を、投入した日から数えてずらしてある（更新時期の知らせの確認用）。
    - 001：アセスメントの時期（期限まで約 1 か月）
    - 002：期限が近い（約 1 週間）
    - 003：期限を過ぎている
    - 004：新しい計画と古い計画の 2 件（知らせなし・履歴の確認用）
    - 005：作成中だけ（作成中の作成年月日を仮の起点にした知らせ）
    - 006：必須の行が足りない作成中（足りない点の表示の確認用）
    - 007〜058：知らせなし
    - 059・060：計画なし
  - 作成年月日は投入した日から数えるので、日がたつと知らせの種類が変わる。始めからやり直すときは `seed.mjs --reset`。
- 印刷：検証用のアプリでも「印刷」は Google のフォント配信（`fonts.gstatic.com`。認められた宛先）から日本語のフォントを取る。ブラウザの印刷画面は自動操作では確かめていない（作られた PDF を取り出して中身を確かめた。`docs/stage_reports/step3_stage4_support_plan_print.md`）。
- 自動操作の注意：Flutter の Web では、入力欄に入っている文字は読み上げの要素（`aria-label`）からは読めない。また、一覧の画面の外の行は読み上げの要素が無い。確かめるときは、保存先の中身を読むか、スクロールしてから探す。

## 1.7 ステップ4（翌日予約選択。2026-11-26 追加）

- 新しいダミーデータは足していない。翌日予約選択は、`seed.mjs` が入れる週間利用計画（先週・今週・来週）の予定をそのまま使う。検証データは定員（20 人）より予定が多い日があるので、「○人超えています」の表示も確かめられる。
- 確認の記録（`dayConfirmations`）はルールでは消せない。確かめ直すときは、エミュレータの管理者の権限（`Authorization: Bearer owner` の REST）で消すか、`seed.mjs --reset` で始めからやり直す。
- 翌日の出席管理・送迎計画を確かめるときは、ブラウザの時計を翌日にする（自動操作では、ページを読み込む前に `Date` を差し替えた）。時計をずらして開いた出席管理は、その日の出席の記録を作るので、確かめた後に消しておく。

## 1.8 段3-0（保護者向け LINE の土台。2026-12-09 追加）

- 道具 `tool/verify/line_base_emulator.cjs`（Functions の本体をエミュレータの Firestore につないで直接呼ぶ。LINE への送信は `setLineApiForTest` で記録するだけ。`demo-` のプロジェクト・ループバックだけ。`block_external.cjs` を `NODE_OPTIONS` で読み込む）。先に `npm --prefix functions run build`。
  - 引数なし: 別のプロジェクト `demo-linkday-line-base`（検証データには触れない）で、連携コード → 保護者ごとのつながり（きょうだい・保護者 2 人・事業所の違うコード）→ 空き枠のお知らせ（アプリが渡した LINE の ID を使わない・きょうだいは 1 通で児童ごとのボタン）→ 月の通数の上限（3 通にして止まること）→ 応募 → ブロック → 外す → 履歴に生の ID が無い → 10 分ごとの処理（時刻を進めて呼ぶ）→ 送る回の印（本物の create で 2 度目が断られる）を通す。
  - `LINKDAY_LINE_PROJECT=demo-linkday … --app`: 検証データの事業所で、ダミーの保護者（形式だけの架空の LINE の ID）を連携コードの処理からつなぐ。児童の ID の順で先頭から、きょうだい（同じ保護者に 2 人）・保護者 2 人・ブロック中・古い形の連携（`line_linkage` と顧客の `lineUserId`）を作る。名前は出力に出る（ダミーの名前）。
  - `… --app-usage <通数>`: 今月の通数を書く（4,050 以上でホームに知らせが出る。4,500 以上で「止めた」。0 で消す）。
  - `… --tick <ISO の時刻>`: 10 分ごとの処理をその時刻として 1 回呼ぶ（段3-0 では送るものは無い）。
- Functions エミュレータには LINE の関数を読み込まないまま（アプリの画面から空き枠のお知らせを送る・連携を外す操作は、検証環境では Functions に届かない。今までと同じ）。
- 新しいルールを読み込むには、エミュレータを起動し直す（`stop_emulators.sh` → `start_emulators.sh`）。`check_rules_loaded.mjs` で今のルールで判定していることを確かめる。

## 1.9 段3-C（利用当日の確認。2026-12-10 追加）

- 道具 `tool/verify/day_confirm_emulator.cjs`（§1.8 と同じ作り。Functions の本体をエミュレータの Firestore につないで直接呼ぶ。LINE への送信は記録するだけ。`demo-` のプロジェクト・ループバックだけ。`block_external.cjs` を読み込む）。先に `npm --prefix functions run build`。
  - 引数なし: 別のプロジェクト `demo-linkday-day-confirm`（検証データには触れない）で、2026-12-14（月）の日本時間の時刻を進めながら通す:
    設定が「使わない」（既定・自動送信だけ使う・当日の確認だけ使う）なら**何も送らず記録も作らない** → 両方「使う」で 11:00 に送る（きょうだいは 1 通・保護者 2 人は最初に連携した人だけ・時刻のある児童／無い児童で文面が違う・未連携は記録だけ）→ 10 分後に 2 度送らない → はい → ほかの人のボタンは断る → いいえ →「本当によろしいですか」→ 中止（予定はお休み・出席は欠席）→ 締め切り前の取り消し（元に戻る）→ 締め切り後は断る → 12:01 に 1 回再送 → 13:02 に電話待ち → 通数は push だけ → 生の LINE の ID が無い。
  - `LINKDAY_LINE_PROJECT=demo-linkday … --app`: 検証データの事業所で、**今日**の当日の確認の状態を作る。設定の「自動送信を使う」「当日の確認を使う」を「使う」にする（ほかの設定はそのまま）。今日の予定のある児童の ID の順で先頭から 4 人に、架空の保護者をつないで、**はい・中止・電話待ち・送った**を作り、ほかの児童は **LINE 未連携**。時刻は今日の 11:00〜13:05（日本時間）として呼ぶ。名前は出力に出る（ダミーの名前）。
    1. `node tool/verify/seed.mjs --reset`（作り直すとき）→（任意）`line_base_emulator.cjs --app` → `day_confirm_emulator.cjs --app`。
    2. 画面: ホームの「当日の確認」の帯に「電話待ち 1名」「当日の中止 1名」。押すと当日の確認の一覧（状態・お迎えの時刻・送った／再送／答えた時刻）。電話待ちの児童に「電話で確認した」「電話で中止」、中止の児童に「空き枠のお知らせ」（今ある画面が開く。検証環境では送っても Functions に届かない）。
    3. 送迎計画（今日）の上に「当日の中止 N名」の帯（ルートからは自動で外さない）。出席の画面で中止の児童が欠席（理由「保護者が LINE で中止（当日）」）。
    4. 設定 →「LINE の自動送信を開く」→「当日の確認」の欄（使う・送る時刻・時刻の無い児童の締め切り）と文面（時刻入り・時刻なし・中止の確かめ・方針）。顧客の編集で保護者 2 人の児童に「当日の確認を送る保護者」。
- 10 分ごとの処理（`lineTick`）は検証環境では動かない（Functions エミュレータに読み込まない）。時刻を進めた処理は上の道具とテストで確かめる。

## 1.10 段3-A（週の依頼・保護者の入力ページ・提出状況。2026-12-10 追加）

- 道具 `tool/verify/weekly_request_emulator.cjs`（§1.9 と同じ作り。Functions の本体をエミュレータの Firestore につないで直接呼ぶ。LINE への送信は記録するだけ。入力ページの本人の確かめは偽物（ID トークン `verify:<1〜9>` → 形式だけの架空の LINE の ID）。`demo-` のプロジェクト・ループバックだけ。`block_external.cjs` を読み込む）。先に `npm --prefix functions run build`。
  - 引数なし: 別のプロジェクト `demo-linkday-weekly`（検証データには触れない）で、2026-12-12（土）〜14（月）の日本時間の時刻を進めながら通す:
    設定が「使わない」（既定・自動送信だけ使う・週の依頼だけ使う）なら**何も送らず記録も作らない** → 入力ページの ID が無ければ送らない・手での送り直しも断る → 土 19:00 に依頼（きょうだいは 1 通・保護者 2 人は両方・未連携は記録だけ）→ 2 度送らない → 偽の ID トークン・ID トークン無しは断る → 自分の児童だけ読める → ほかの家庭の児童を混ぜた提出は全体を断る → 提出（申請として保存・予定には書かない）→ 再送は未提出だけ → 日曜の再送で「最後の知らせ」の印 → 期日のあとは「遅れ」→ 月曜は断る → 手での送り直し（1 人 1 日 1 回・所属の無い人は断る）→ 通数 → 生の LINE の ID が無い。
  - `LINKDAY_LINE_PROJECT=demo-linkday … --app`: 検証データの事業所で、**来週**の提出状況を作る。設定の「自動送信を使う」「週の依頼を使う」を入れ、**期日を「今日の今の時刻の 20 分前」に変える**（期日を過ぎた未提出を見るため。ほかの設定はそのまま。日本時間の 0:30 より後に実行）。児童の ID の順で先頭から 7 人に架空の保護者をつなぎ、**提出済み・提出済み（2 回目・保護者 2 人の後の方）・遅れ・期日を過ぎた未提出（知らせ 2 回）・LINE 未連携（ブロック中）**を作る。ほかの児童は「LINE 未連携」。保護者の番号と児童の名前（ダミー）は出力に出る。
    1. `node tool/verify/seed.mjs --reset`（作り直すとき）→ `weekly_request_emulator.cjs --app`。
    2. アプリの画面: ホームに「来週の予定：提出 N/M名・承認待ち N名」の帯（2026-12-11 から。週の依頼を使う設定の間は 0 名でも出す。未提出が期日を過ぎたら赤で「未提出 N名」）。週間利用計画の上の「保護者の提出状況」「申請の承認」からも、表示している週を開ける。押すと週の提出状況（期日を過ぎた未提出が上で赤・提出済み（承認待ち）・遅れ・知らせの回数・「中身を見る」・「知らせを送り直す」）。前の週へ切り替えられる。**検証環境では「知らせを送り直す」は Functions に届かない**（LINE の関数をエミュレータに読み込まないため。送り直しは上の道具とテストで確かめる）。設定 →「LINE の自動送信を開く」→「週の入力」に「週の依頼を使う」。
- **入力ページを検証用の入口で開く**: `tool/verify/liff_verify_server.cjs`（`liff/public` をそのまま配り、LINE の LIFF の SDK だけを偽物に差し替える。`/api/weeklyForm` は Functions の本体をエミュレータにつないで呼ぶ。待ち受けは 127.0.0.1:8766 だけ。本番の `index.html` と Hosting の設定には切り替えを置かない）。
  ```bash
  npm --prefix functions run build
  LINKDAY_LINE_PROJECT=demo-linkday NODE_OPTIONS="--require $(pwd)/tool/verify/block_external.cjs" node tool/verify/liff_verify_server.cjs
  ```
  - 出力の URL `http://127.0.0.1:8766/?f=<事業所>&as=1` をブラウザで開く。`as` は保護者の番号（`--app` の出力。1 = きょうだい 2 人、2・3 = 保護者 2 人の児童、5・6 = 未提出）。`as=x` は偽の ID トークン（「LINE で本人を確かめられませんでした」で止まる）。
  - 狭い幅で見るとき（ヘッドレスのブラウザは窓を 500px より狭くできない）: `http://127.0.0.1:8766/__verify/frame?w=390&f=<事業所>&as=1`。
  - 送るとアプリの週の提出状況がすぐ変わる（同じエミュレータ）。期日を過ぎていれば「遅れ」。
- 入力ページの中身の決まり（先週と同じ・確かめ・送る形・見直しの文）: `node --test liff/test/*.test.cjs`。
- 10 分ごとの処理（`lineTick`）は検証環境では動かない。時刻を進めた処理は上の道具とテストで確かめる。

## 1.11 段3-B（週の申請の承認。2026-12-10 追加）

- 道具は §1.10 と同じ `tool/verify/weekly_request_emulator.cjs`（先に `npm --prefix functions run build`）。
  - 引数なし（`demo-linkday-weekly`）: §1.10 の流れのあとに、**承認の結果の知らせ**を Functions の本体（`weeklyApprovalNotice`）で通す:
    見送り・直しのある家庭だけ・きょうだいは 1 通（すべて申請どおりの家庭には送らない）→ 文面に児童ごとの見送り・直し → 同じ承認は 2 度知らせない → 知らせの記録 → 所属の無い人は断る → 承認のあとに出し直すと承認の欄は残り、申請の回が進む（承認待ちに戻る）。承認の欄はアプリが書く形を道具が置く。
  - `LINKDAY_LINE_PROJECT=demo-linkday … --app`: §1.10 の提出状況に加えて、**承認の画面で注意の 4 種類と「出し直し」がそれぞれ出る**ダミーを作る（出力に児童の名前と日が出る）:
    - **職員が変更済み**: きょうだいの 1 人目。来週の予定のある最初の日に「お迎え 15:10」を申請し、その日の予定のお迎えの時刻を職員が手で 13:00 にした形にする。
    - **契約していない曜日**と**定員を超える日（赤）**: きょうだいの 2 人目。定期利用曜日に無い日を「使う」で申請し、**設定の「1 日の最大人数」をその日の今の予定の人数に変える**（足すと超える。ほかの画面の定員の表示も変わる。元に戻すときは設定 → 運営時間で直す）。
    - **遅れ**: 期日のあとに提出した児童（§1.10 と同じ）。
    - **出し直し**: 保護者 2 人の児童。1 人目の提出を、アプリの承認と同じ書き方ですべて承認（予定に入れ・承認の欄を書く）してから、2 人目が出し直す →「出し直し（承認待ち）」・「前の承認」との違い。前に承認して入れた「利用」を「使わない」にした日は、今の予定が「利用」・印が「休む」になる（承認するとお休み）。
  - アプリの画面: ホームの帯の「承認へ」（または週間利用計画の「申請の承認」）→ 承認の画面（週・児童ごとの行・注意の無い日をまとめて承認）→ 児童を押すと日ごとの申請・今の予定・違い・注意と「承認」「直す」「見送る」。週の提出状況の一覧からも「承認の画面を開く」「承認する」で開ける。設定 → 文面に「承認の結果（見送り・直しがあったとき）」。
  - **検証環境では承認の結果の知らせは Functions に届かない**（「保護者への知らせを送れませんでした」と出る。承認と予定への書き込みはエミュレータに入る）。知らせは上の道具と Functions のテストで確かめる。
- 時間割の入力（週の予定 → 時間割の入力）: 同じ学校・学年の児童がみな申請を出していて、その日に使う児童の型（または時刻）がそろっている日があるときだけ、行に「申請をこの行に使う」が出る（押すとその日のマスに入る。保存は今までどおり「保存」）。

## 1.12 出勤簿（段A1・A2。2026-12-14 追加）

- `seed.mjs` が追加で投入するもの（無いときだけ作る。`dummy_time_clock.mjs`）：
  - 今日：職員 夏男は「出勤中 8:55〜」（個人のスマホで押した形）、職員 秋子は「退勤済み 8:30〜12:00」、職員 春子は未出勤。
  - 今月の前の日（日曜を除いて 8 日まで）：職員 春子に「1 日に 2 回出勤」「直した行（本人が退勤を足した・管理者が休憩を直した）」「有休」「休み」。職員 夏男に「退勤なし」「時計がずれている（15 分進んでいる）」「あとで送った（50 分あとに届いた）」。
  - 設定の「出勤簿を使う」は検証では「使う」（休憩は退勤のときに分で入れる・いつもの 60 分）。
- 見方：
  - **共用の端末**：いつものメールアドレスとパスワードでログイン → ホーム「出勤簿」→ 名前の札 → 出勤・退勤（退勤のときに休憩の分）。月の出勤簿の入口は出ない（共用の端末からは読めない）。
  - **個人アカウント（本人）**：ログイン画面の「Googleでログイン」→ 模擬の画面で `natsuo@example.invalid`（職員 夏男）→ ホームのいちばん上に「退勤する」。出勤簿 →「自分の出勤簿」。
  - **管理者**：同じく `haruko@example.invalid`（職員 春子・管理者）→ 出勤簿 →「全員の出勤簿」→ 職員を押すと職員ごとの月の出勤簿。行を押して直す。「全員分を印刷」。

## 1.13 事業所の暦とシフト（段B0・B1。2026-12-14 追加）

- `seed.mjs` が追加で投入するもの（無いときだけ作る。`dummy_shift.mjs`）：今月と次の月の暦とシフト。
  - 暦：3 回目の土曜は休業日、その次の日曜は行事で開所（架空の季節の会）、3 回目の水曜に行事（架空の避難訓練）。1 月は 1/1〜1/3 を休業日。祝日は設定の祝日の一覧から「祝」と出る（1 月は元日・成人の日）。
  - シフト：職員 春子は毎週水曜に「休」・2 回目の金曜に「有休」。職員 夏男は開所の土曜に「休」・3 回目の月曜に「希望休」。職員 秋子は毎週火曜「〜15:00」・4 回目の木曜に「研修」（設定で足した種類・出勤として数える）。
  - 設定の「シフトを使う」は検証では「使う」（開所は月〜土・祝日は曜日のとおり・足した種類「研修」キー T）。
- 見方：
  - **管理者**：ログイン画面の「Googleでログイン」→ 模擬の画面で `haruko@example.invalid`（職員 春子・管理者）→ ホーム「シフト」。パソコンの幅ではマスを押して選ぶ・矢印と Y/U/K/S/T・Delete・Enter。開所日の行・予定の行を押すとその日を直せる。右上の「︙」に写す・下書き・並び順。「印刷」で A4 横。
  - スマホの幅（390）：表は見るだけ。下の「日ごとに直す」「人ごとに直す」から直す。
  - **共用の端末**：いつものメールアドレスとパスワードでログイン → ホーム「シフト」→ 全員分が見えるだけ（押しても開かない・メニューは出ない）。
  - **月の出勤簿**：出勤簿 →「自分の出勤簿」（夏男）／「全員の出勤簿」→ 職員（春子）で、各行の右に「シフトの予定」。

## 2. 本番へ誤接続しない仕組み
- 切替は `--dart-define=LINKDAY_VERIFY=true`（コンパイル時。debug 限定ではなく release/profile 可）。通常ビルドは `const false` で検証コードは tree-shake される。
- プロジェクトIDは `demo-*` 必須・`linkday-proud` 拒否・ホストはループバックのみ（`VerifyConfig.validate`）。
- 起動時にエミュレータへ事前疎通。失敗したら `VerifyFailureApp` を出して終了し、本番へはフォールバックしない。
- 検証構成は `FirebaseOptions` もダミー（apiKey `demo-api-key`）。Functions はループバック宛、LINE 送信は `remoteEnabled:false` で遮断。Functions エミュレータは所属の関数だけを読み込み、LINE の関数は読み込まない（§1.5）。
- seed.mjs は `guard.mjs` で対象を検証し、本番ID・非ループバック・エミュレータ未設定を拒否。
- 検証ビルド出力は `build/verify_web`。Hosting の `public` は `build/web` なので混在しない。**検証ビルドを `firebase deploy` しないこと。**
- 画面下に Firebase SDK の「Running in emulator mode」バナーと検証ストリップが出る。

## 3. 状態の再現手順
| 状態 | 手順 |
|---|---|
| 通常 | `node tool/verify/seed.mjs --reset`（業務データは Firestore。`?verify_data=normal` は Hive の通知履歴だけを入れ直す） |
| 空 | `node tool/verify/seed.mjs --reset --data empty`（`?verify_data=empty` は Hive の通知履歴だけを空にする） |
| 通信が切れた状態 | Chrome の開発者ツールでオフライン（入室・退室・まだ無い週の作成は「再試行」になる。顧客・週間計画などの編集は端末に残り、通信が戻ると送られる） |
| 読込（スケルトン） | localStorage `flutter.verify_delay_ms` = `3000` |
| エラー | localStorage `flutter.verify_faults` = `"attendance"`（他: usage / weekly / transport / settings）。解除してから「再試行」 |
| Firestore側エラー | Firestore エミュレータを停止 |

## 4. 既知の問題（原因未確定のものは断定しない）
- **【対応済み 2026-11-19】再読み込みで認証が本番エンドポイントへ出ていた**（main=bc3ca0c の検証ビルドでも再現していた）
  - 原因: Web 版 firebase_auth は `Firebase.initializeApp` の中で Auth を作り、保存済みログインの確認 `accounts:lookup` をその場で始める。`useAuthEmulator` はその後なので、ログイン状態が保存されていると最初の通信が本物の `identitytoolkit.googleapis.com` へ出て、エミュレータ設定は黙って失敗する（プラグインがエラーを握りつぶす）。以後のログイン `accounts:signInWithPassword` も本物宛てになる。Google が 400 を返すとログアウト状態になり再ログインも失敗する。Google へ届かない環境（通信失敗）ではログイン状態が保たれたままホーム画面に進み、ログアウト→再読み込み→再ログインはエミュレータで成功する（保存済みログインが無い起動ではエミュレータ設定が間に合うため）。
  - 対策（検証構成のみ）: `lib/verify/verify_auth_guard*.dart`。`Firebase.initializeApp` の前に、Auth の JS モジュールが `window.firebase_auth` に入る時点で `initializeAuth` を包み、Auth を作った直後（通信前）に `connectAuthEmulator` を呼ぶ。仕掛けられない・働かなかった場合は起動失敗画面で止める（本番へフォールバックしない）。通常ビルドの出力は変わらない（main.dart.js が同一であることを確認）。
  - 確認方法: Chrome の通信記録（CDP。ページ・Service Worker・WebSocket）で、ログイン→担当者選択→再読み込み→ログアウト→再読み込み→再ログイン→再読み込みの間 `*.googleapis.com` 宛て 0 件。
  - 修正前に、検証用のダミー資格情報が本物の宛先へ送られた可能性があるため作り直した（下記の手順）。
- **ダミー資格情報の作り直し**: `rm ~/.linkday_verify/credentials.json && node tool/verify/seed.mjs --reset`（エミュレータ内の Auth/Firestore を全消去し、新しいパスワードで作り直す。値は表示しない）。
- **外部通信の合格条件（2026-11-19 承認）**: 「資格情報やデータを含む外部通信が 0 件」。検証中に1件でも出たら作業を止めて相談する。確かめ方は Chrome の通信記録（CDP。ページ・Service Worker・WebSocket）で、ループバック（127.0.0.1）以外の宛先を一覧にする。
- **認められている外部取得（静的ファイルのみ。資格情報・データを含まない）**: 検証ビルドも通常ビルドと同じく、次を Google の配信元から取得する。これ以外の宛先（特に `*.googleapis.com`）が出たら条件違反。
  - `www.gstatic.com/flutter-canvaskit/…`（画面描画エンジン）
  - `www.gstatic.com/firebasejs/11.9.1/…`（Firebase JS SDK）
  - `fonts.gstatic.com/s/roboto/…`、`fonts.gstatic.com/s/notosansjp/…`（フォント）
  - `fonts.gstatic.com/s/notosanssc/…`、`…/notosanstc/…`、`…/notosanshk/…`、`…/notosanskr/…`（2026-11-19 承認）: 中国語（簡体・繁体・香港）・韓国語の Noto フォント。通信が切れていて日本語フォントを読めない間に、描画エンジンが代わりのフォントとして取りに行くとみられる（推測）。日本語フォントと同じ配信元の静的なフォントファイルで、**資格情報・データを含まない**（URL はフォントのファイルを指すだけ）。
  - `www.google.com/images/cleardot.gif?zx=<乱数>`（2026-11-19 承認）: **通信が切れている間だけ**出る Firestore JS SDK の接続確認とみられる取得。ヘッダーは Referer（`http://127.0.0.1:8765/`）・User-Agent・sec-ch-ua だけで、**資格情報・データ・Cookie は含まない**。検証ではブラウザがオフラインのため送信されなかった（ERR_INTERNET_DISCONNECTED）。
- **エミュレータのルールが古いまま残ることがある**（2026-11-19、原因未確定）: ブランチの書き直し（rebase）で firestore.rules が一時的に古い版へ戻った後、エミュレータは「Rules updated」と表示しながら、main の旧ルール（業務データ全面拒否）のまま判定していた。ファイルを touch しても直らず、`stop_emulators.sh` → `start_emulators.sh` → `seed.mjs` で解消した。ログイン後に「データを読み込めませんでした」になり、エラーに `false for 'get' @ L129` のような旧ルールの行番号が出たら、エミュレータを起動し直す。
- **Service Worker 初回再読込**: 新規プロファイルの初回訪問で canvaskit.js / canvaskit.wasm / main.dart.js が `ERR_ABORTED` になり再読込される。記録のみ。根拠なく削除・改修しない。
- **テンキー「−」例外**: keydown key='-' code='NumpadSubtract' location=3 で `TypeError: Cannot read properties of null (reading 'toString')`。スタック: main.dart.js:45055 ← 44913 ← 45075 ← 51302 ← 45009 ← 45021 ← 44943/44949 ← 7433。エンジン側マップ `[45,null,null,8589935149]` が関与する可能性はあるが、原因は未確定でエンジン不具合とは断定しない。
- **setSelectionRange InvalidStateError**: ログイン画面の email 入力中にコンソールへ出る（main.dart.js:49400）。原因未確認。画面操作は継続できた。
- **自動入力で先頭1文字欠落**: Tab 直後の即時入力で発生。500ms 待てば回避。実機での再現は未確認。
- パスワードに `-` を含めると上記テンキー例外に当たるため、生成パスワードは英数字のみ。

## Day15 追補: 入力不具合の切り分け結果（docs/day15_input_investigation/）
- 先頭1文字欠落: ログイン画面で Tab 直後に即入力すると、セマンティクスON時のみ再現（待機0/ON: 11/24 失敗、待機100ms/ON: 0/16、待機0/OFF: 0/16）。
  Tab 後に focusout/focusin が 21〜33ms 遅れて届き、その間の文字が前の入力欄に入る。エンジン側フォーカス遅延と自動入力速度の組合せを示唆。アプリ不具合は未確立。人手入力・日本語IMEは未確認。
- setSelectionRange 例外: セマンティクスON + type=email の DOM 入力で発生（ON 12/12、OFF 0/12）。コンソールのみ・値と保存は影響なし。
- テンキー「−」例外: puppeteer press('NumpadSubtract') が keydown location=3 / keyup location=1 を送り、エンジンの kWebLogicalLocationMap が null となり TypeError。CDP の isKeypad:true を両方に付けると発生しない。実機テンキーは未確認。
- スクリプトは docs/day15_input_investigation/scripts/（認証情報は含まない）。
