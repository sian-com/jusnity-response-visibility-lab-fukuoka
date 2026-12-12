# jusnity-response-visibility-lab-fukuoka

2026年8月3日に福岡県が公表した記者発表「[県立高校における個人情報の漏えい事案について](https://www.pref.fukuoka.lg.jp/press-release/kojinjyouhou.html)」で示された構造（申込み後に入力情報を確認する特定のボタンで他の申込者の情報が閲覧できた／原因は「オンラインで実施したアンケートの表示設定に係る確認不足」）を、ローカル環境（`127.0.0.1`）で再現・修正演習できる非公式の学習用リポジトリです。

解説記事（公式発表の整理・多層対策・AIエージェント修正実測）：[https://jusnity.shian.space/blog/response-visibility-lab-fukuoka/](https://jusnity.shian.space/blog/response-visibility-lab-fukuoka/)

> **重要な注意・利用境界（必ず確認してください）**
>
> - 本教材は株式会社志庵（Jusnity）が作成した**非公式の架空データ教材**であり、福岡県・福岡県教育委員会・当該県立高校と提携・認定・公式の関係にはありません。
> - 公式発表は、使ったオンラインサービスの名前、原因となった表示設定の項目名と変更前後の値、「特定のボタン」が表示する内容を公表していません。本リポジトリはそれらを推測・特定せず、教材用に創作した最小のフォームアプリで「表示設定の誤りで確認画面に他人の回答が出る」構造だけを置き換えています。実在のサービスの設定や不具合を再現したものではありません。
> - 第三者が管理するシステム（実在のフォームサービスや申込サイトを含む）へ検証スクリプトや特殊なリクエストを実行しないでください。実在する個人情報や認証情報を投入しないでください。
> - 教材用のデモ資格情報（固定の運用者キー・固定DBパスワード）を含む意図的な脆弱性のある環境です。インターネットへ公開したり本番・社内システムへ流用したりしないでください。
> - **隔離条件**：**Docker Engine 28.0.0 以降**を推奨します（Engine 28.0.0 未満では `127.0.0.1` バインドの公開ポートへ同一 L2 セグメントの他端末から到達できる場合があるため、旧版では隔離された演習環境でのみ実行してください）。起動中は不審な外部サイトをブラウザで閲覧しないでください（`127.0.0.1` だけに公開していても、ブラウザ経由でリクエストを送られる可能性があります。DNS リバインディングへの備えとして、gateway は Host ヘッダーが `127.0.0.1`・`localhost` 以外の要求を `421` で拒否します）。演習を終えたら必ず `docker compose down -v` でコンテナとボリュームを削除してください。

## ブランチ構成（演習用）

| ブランチ | 中身 | 用途 |
|---|---|---|
| `main`（脆弱性） | **脆弱性のある構成のみ** ＋ `scripts/reproduce.sh` | 不備の再現と、人またはAIエージェントによる多層修正の練習（解答なし） |
| `solution`（解答・現在） | **多層修正済み構成 ＋ 厳密検証スクリプト** `scripts/verify_fixed.sh` | 解答の確認（`git checkout solution`）と、自分の修正の検証（`verify_fixed.sh` を取り出して `main` 側に当てる。手順3） |

## 構成図（`main` ブランチ）

```text
[回答者のブラウザ / curl]
   │  POST /api/forms/open-day-2026/responses  → 受付番号（receipt）を受け取る
   │  GET  /api/forms/open-day-2026/confirmation（X-Receipt: 受付番号）
   │      =「入力内容を確認する」ボタン
   ▼
[Nginx gateway :22100 (127.0.0.1 のみ)] ──▶ [FastAPI api :8000] ──▶ [PostgreSQL db]
                                               (frontend)            (backend: internal)
   ・フォームの表示設定 confirmation_scope が 'all' のまま公開されている（層1）
   ・確認 API は表示設定をそのまま信じ、'all' なら全員の回答（氏名・ふりがな・在籍中学校・
     メール・電話・質問や相談・受付番号）を返す。サーバ側で本人の分に絞らない（層2）
   ・運用者 API は個人情報を集めるフォームでも 'all' への変更を確認なしで受け付ける（層3）
   ・誰の回答が誰に表示されたか、設定を誰がいつ変えたかの記録が残らない（層4）
```

## `solution` ブランチで行った修正と検証

| 層 | 修正（`solution`） | `scripts/verify_fixed.sh` での独立した検査 |
|---|---|---|
| 1 設定層 | `db/init.sql` でフォームの `confirmation_scope` を `own` にして公開 | 運用者 API と DB の両方で `own` を確認し、A・B それぞれの確認で本人の1件だけが返る |
| 2 コード層 | 確認 API は表示設定を見ずに、受付番号の本人の回答1件だけを決まった列で返す（`receipt_code` を返さない、`Cache-Control: no-store`） | DB の設定を検査用に `all` へ直接書き換えても、A・B は本人の1件だけ（終わったら `own` に戻す）。受付番号なし・不明・別ヘッダーは `401`。運用者の一覧は全件が見える（正常系） |
| 3 運用層 | 個人情報を集めるフォームでは、運用者 API が `all`（`ALL`・前後の空白・タブを含む）を `422 unsafe_setting_rejected` で拒否 | 4つの表記ゆれがすべて `422` で設定が変わらない。不正な値は `422`、受付番号を運用者キーとして送ると `401`、締めの文言と `own` への変更は `200` |
| 4 記録層 | 確認 API の許可・拒否、運用者の一覧表示を `lab_view_events` に、設定変更の受付・拒否を `lab_setting_changes` に記録（ID と判定だけ） | この実行で送った確認 API の要求と、認証できた運用者の回答一覧・設定変更の要求が、記録と1対1で一致し（フォーム設定の取得と運用者キーが無効な要求の記録は任意）、氏名・質問・受付番号・運用者キー・メールが記録に入っていない |

どの層の修正を1つ戻しても、終了コード 1 で止まります（最初に期待と違った検査で止まるため、止まる検査の番号は戻した層と一致しない場合があります）。`main` の `scripts/reproduce.sh` を `solution` に当てると、最初の検査（確認ボタンで他人の回答が見える）で失敗します。

## 公式発表の事実と教材用に創作した実装の境界

| 公式発表（福岡県、2026年8月3日）で確認できる事実 | 教材用に創作した実装（実際のシステムの推定・特定ではありません） |
|---|---|
| 「申込み後に入力情報を確認するための特定のボタンをクリックすると、他の申込者の情報が閲覧できる状態になっていたもの。」7月3日（金）から7月24日（金）にかけて閲覧可能な状態で、7月24日に中学校からの連絡で判明。漏えいした個人情報は「申込者の氏名（ふりがな）、質問や相談したいこと等　　２９３人分」 | 架空の申込フォーム `open-day-2026`。完了画面の「入力内容を確認する」ボタンが呼ぶ `GET /api/forms/{form_code}/confirmation` が、`main` では他の申込者（架空の5名＋検証で送った申込）の回答をすべて返す |
| 発生原因は「オンラインで実施したアンケートの表示設定に係る確認不足。」是正は「他の申込者の情報が閲覧できないように設定を変更した。」設定の項目名・変更前後の値・使ったサービス名は公表されていない | **層1（設定層）**：フォームの表示設定 `confirmation_scope`（`own`＝本人の回答だけ／`all`＝全回答）を教材用に創作し、`main` では `all` で公開されている状態にした。`solution` では `own` に直す |
| 再発防止措置として、学校の措置は「手順や操作の事前の確認を複数回、複数人で行うなど、ダブルチェックの指導・徹底を図る。」。県（高校教育課）の措置は、全県立学校へのオンラインサービスの適切な活用に関する通知文書（活用に係るチェックリストを含む）の発出（8月3日時点で予定の書き方） | **層3（運用層：確認の自動化）**：個人情報を集めるフォームで `all` に変える操作を、運用者 API が受け付けない（チェックリストの1項目を仕組みにした例）。複数人による確認（承認の流れ）そのものは実装していない |
| 「なお、閲覧数については不明。」 | **層4（記録層・教材用に足した関連対策）**：確認画面で誰の回答が誰に表示されたか（`lab_view_events`）と、設定変更の履歴（`lab_setting_changes`）を、氏名・受付番号を含めずに残す。公式発表は記録の有無を書いていない |
| サービス内部の作り（サーバ側でどう絞り込むか）は公表されていない | **層2（コード層・教材用に足した関連対策）**：確認 API が表示設定に頼らず、サーバ側で常に受付番号の本人の回答だけを返す（CWE-359 に当たる構造への対策）。設定を誤っても漏れないようにする多層化の例 |

架空データの在籍中学校・メール・電話は、教材用に足した項目です。公式発表が漏えいした個人情報として挙げるのは氏名（ふりがな）と質問や相談したいこと等で、等に在籍中学校や連絡先が含まれるかは公表されていません。

## 必要環境

- **OS / シェル**：macOS / Linux（Windows の場合は WSL2）
- **Docker / Docker Compose v2**：Docker Engine 28.0.0 以降を推奨（`docker version --format '{{.Server.Version}}'` で確認）
- **コマンド**：`curl`、`bash`、`python3`（3.8 以降）
- **ポート変更**：環境変数 `LAB_PORT`（既定 `22100`）で変更できます（シェル環境変数で Compose とスクリプトの双方に渡してください）。公開するのは gateway の1つだけで、api と db はホストに出しません。
- スクリプトは ready の応答でこのラボの識別子 `jusnity-form-portal-lab` を確かめ、別のサービスが同じポートにいたら止まります（応答を待つのは最大40回で、応答しないサービスがいるときは最大約2分）。1件でも期待と違えば終了コード 1 で止まります。

## 架空データ

- 申込者5名（山田 太郎・佐藤 花子・鈴木 一郎・高橋 美咲・田中 健太）。在籍中学校は「東京都サンプル区立第一中学校」など、メールは `@example.invalid`、電話は `090-0000-0011`〜`0015`。
- 運用者のデモキー：`tok_demo_operator_a`、`tok_demo_operator_b`（Bearer で送る）。
- 検証スクリプトは実行のたびに乱数の目印を付けた申込を2件（A・B）送ります。

## 演習の手順

### 1. 脆弱性のある構成を起動して不備を再現する

この手順は **`main` ブランチで**行います（`solution` ブランチには `scripts/reproduce.sh` がありません）。

```bash
git checkout main
docker compose up -d --build
./scripts/reproduce.sh
```

ブラウザでは `http://127.0.0.1:22100/forms/open-day-2026` から申し込み、完了画面の「入力内容を確認する」を押すと、他の申込者の回答まで表に出ます。

### 2. 4つの層を修正する

1. **設定層（公表された要因）**：フォーム `open-day-2026` の表示設定 `confirmation_scope` を、本人の回答だけを見せる `own` にして起動されるようにする（`db/init.sql` の初期値）。
2. **コード層（教材用に足した関連対策）**：`GET /api/forms/{form_code}/confirmation` が、表示設定の値にかかわらず、`X-Receipt` の受付番号に対応する本人の回答1件だけを返すようにする。他人の受付番号や内部の列（`receipt_code` など）を返さない。未指定・不正な受付番号は `401`。
3. **運用層（公表された再発防止策を仕組みにした例）**：`PUT /api/admin/forms/{form_code}/settings` で、個人情報を集めるフォーム（`collects_personal = true`）を `all` にする変更（`ALL`・前後の空白などの表記ゆれを含む）を `4xx` で拒否し、設定を変えない。締めの文言の変更や `own` への変更など安全な変更は従来どおり `200` で受け付ける。
4. **記録層（教材用に足した関連対策）**：確認 API の許可・拒否を `lab_view_events`（`viewer_response_id`、`shown_response_ids`、`decision` など）に、運用者 API の設定変更の受付・拒否を `lab_setting_changes` に記録する。氏名・質問・メール・受付番号・運用者キーは記録に入れない。

### 3. 自分の修正を確かめる

`db/init.sql` は DB のボリュームを初めて作るときにだけ流れます。`docker compose up -d --build` だけでは初期値の修正が反映されないので、必ず `docker compose down -v` で DB を作り直してから起動します。検証スクリプトは `solution` ブランチから取り出し、リポジトリの外に置いて実行します（作業中のファイルを汚さないため）。

```bash
docker compose down -v
docker compose up -d --build
git fetch origin solution
VF="${TMPDIR:-/tmp}/verify_fixed.sh"
rm -f "$VF"
git show origin/solution:scripts/verify_fixed.sh > "$VF" && test -s "$VF" \
  && LAB_ALLOW_ANY_VARIANT=1 LAB_REPO_DIR="$PWD" bash "$VF"
```

- `git clone` した直後の手元には `main` ブランチしかなく、`solution` は `origin/solution` としてだけ入っています。そのため取り出しは `git fetch origin solution` のあとに `origin/solution:` で指定します（`solution:` と書くと `fatal: invalid object name` で失敗します）。
- 取り出しに失敗して空のファイルができたときに「何もせず終了コード 0」で終わらないよう、`test -s` で中身があることを確かめてから実行します。
- **合格したときは、最後の行に `ALL FIXED VERIFICATION CHECKS PASSED` と表示され、終了コード 0 で終わります。** この行が出ずに終わったとき、または `FAIL:` で始まる行が出たときは不合格です。

- `LAB_ALLOW_ANY_VARIANT=1`：ready の応答の `variant`（`main` から直した構成では `vulnerable-main` のまま）を問わず、サービス識別子 `jusnity-form-portal-lab` だけを確かめます。
- `LAB_REPO_DIR`：`docker compose exec` で DB を読むときのリポジトリの場所です（上の例ではリポジトリの最上位で実行する前提で `$PWD`）。
- 検証は `solution` と同じ取り決めで行います。挙動が正しくても、次の値が違うと失敗します。失敗したときは、メッセージと `solution` の実装（`git diff main origin/solution -- app/main.py`）を見比べてください。
- 検証は、その実行で送った要求と記録を1対1で照合します。照合するのは、確認 API の要求（`401` を含む）、運用者として認証できた回答一覧（`GET /api/admin/forms/{code}/responses`）、運用者として認証できた設定変更（`PUT /api/admin/forms/{code}/settings`。値が変わらない `own` から `own` への変更も `applied` の1件として数えます）の記録です。それ以外の運用者 API の要求（認証できたフォーム設定の取得 `GET /api/admin/forms/{code}` と、運用者キーが無効な要求 `401`）は、記録してもしなくても合格します（下の表の層4）。実行中はブラウザで画面を操作しないでください。

| 層 | `verify_fixed.sh` が求める値 |
|---|---|
| 1 設定層 | 運用者 API と DB の `confirmation_scope` がどちらも `own` |
| 2 コード層 | 確認 API の応答は `responses` に本人の1件だけで、`Cache-Control: no-store` を付け、`receipt_code` の列名も受付番号の値も含めない。この確認は、DB の `confirmation_scope` を検査用に直接 `'all'` へ書き換えてから行う（終わったら `'own'` に戻す）。そのため、`'all'` を入れられなくする CHECK 制約やトリガーを足すと、この手順で止まる。受付番号なし・不明な受付番号・`Authorization` ヘッダーで送った受付番号は `401` |
| 3 運用層 | `all` の表記ゆれ4つは `422` と `{"detail": "unsafe_setting_rejected"}` で設定を変えない。不正な値（`everyone`）は `422`。受付番号を運用者キーとして送ると `401` |
| 4 記録層 | `lab_view_events`：確認の許可は `endpoint_kind='confirmation'`・`viewer_kind='respondent'`・`decision='allowed'`、受付番号なし・不正も `endpoint_kind='confirmation'`・`viewer_kind='respondent'` で、`viewer_response_id` と `viewer_operator_id` が空・`shown_response_ids` が空配列・`decision='denied_unauthenticated'`、確認の許可の `viewer_operator_id` も空、運用者の一覧表示も `endpoint_kind='admin_responses'`・`viewer_kind='operator'`・`viewer_operator_id`・`decision='allowed'` で残す。`shown_count` は `shown_response_ids` の件数。`lab_setting_changes`：`operator_id`・`field`・`old_value`・`new_value`（`all` は正規化した値、不正な値は送られた値）・`decision`（`applied`／`rejected_unsafe`／`rejected_invalid`）。値が変わらない `own` から `own` への設定変更も `applied` の1件として残す。認証できた運用者のフォーム設定の取得（`GET /api/admin/forms/{code}`）の記録は任意で、記録するなら `endpoint_kind` を `confirmation`／`admin_responses` 以外にし、`viewer_operator_id` を入れ、`shown_response_ids` を空配列にする。運用者キーが無効な運用者 API の要求（`401`）の記録も任意で、記録するなら運用者 ID（`viewer_operator_id`／`operator_id`）を空にし、`decision` を `allowed`／`applied` 以外に、`shown_response_ids` を空配列にする（受付番号や送られたキーは入れない） |

### 4. 停止・ブランチ切り替え・解答の確認

`main` と `solution` は Compose プロジェクト名（`jusnity-lab-d113-main`／`jusnity-lab-d113-solution`）を分けていますが、ホストのポートは同じです。**ブランチを切り替える前に必ず現在のブランチ側で `docker compose down -v` を実行してください**。

```bash
docker compose down -v
git checkout solution
docker compose up -d --build
./scripts/verify_fixed.sh
docker compose down -v
```

## 教材の範囲（実装していないこと）

- 複数人による設定変更の承認の流れ（ダブルチェックの手順そのもの）、チェックリスト文書、職員への注意喚起などの組織的な対策は実装していません。層3は「チェックリストの1項目を機械で確かめる」例に限ります。
- DB を直接書き換えた設定変更は `lab_setting_changes` に記録されません（記録はアプリの運用者 API 経由の変更だけ）。
- api コンテナは frontend ネットワーク経由で外へ通信できます（外向き通信の遮断は検証していません）。db は `internal: true` の backend ネットワークだけにつないでいます。
- アプリの接続ロール `lab_app` は非スーパーユーザーで、`lab_forms`・`lab_operators` の SELECT、`lab_forms` の3列（`confirmation_scope`・`closing_message`・`updated_at`）の UPDATE、`lab_responses` の SELECT・INSERT、記録2表の INSERT だけを持ちます（`main` と `solution` で同じ。`lab_responses` の全列は読めるため、列単位の最小権限はこの教材の範囲外です）。

## 関連リンク（Jusnity）

- 解説記事：[https://jusnity.shian.space/blog/response-visibility-lab-fukuoka/](https://jusnity.shian.space/blog/response-visibility-lab-fukuoka/)
- 実践演習の例題：[Jusnity の例題一覧](https://jusnity.shian.space/drills/)
- 法人研修・相談：[お問い合わせ](https://jusnity.shian.space/contact/)
