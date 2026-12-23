# 楽縁WORK（RAKUEN WORK）

**「働く場所にも、いい縁を。」**

企業・個人事業主・現場事業者と、仕事を受けたい個人をつなぐ業務委託・現場仕事マッチングサービスです。
清掃、設備点検、水質調査、配送、軽作業など地域の現場仕事を中心に、単発の仕事から継続的な業務委託まで対応を目指します。

> **現在の状態: Phase 1 Supabase 接続版**
> `index.html` 単一ファイルの Web アプリが Supabase（PostgreSQL + Auth + RLS）に接続済みです。
> データは Supabase に保存され、どの端末からでも同じデータを表示します（端末内 localStorage には保存しません）。
> 本番決済・本人確認・電子契約は未実装で、表示はテストモードです。

## 接続先（Supabase）

- Project URL: `https://ollzjptrxsqopbueeuuo.supabase.co`
- アプリは公開用 anon key のみを使用します（`index.html` 内の `SUPABASE_URL` / `SUPABASE_ANON_KEY` 定数）。
  行レベルのアクセス制御は RLS ポリシーが担います。
- **service_role key はブラウザ側コードに絶対に入れません**（サーバー側処理でのみ使用するキーです）。

## DB セットアップ（実行順）

Supabase ダッシュボードの SQL Editor で以下を順に実行してください。

1. `supabase/migrations/001_init.sql` — スキーマ（24テーブル）+ RLS + 初期データ（カテゴリー6件・設定6件）※実行済み
2. `supabase/migrations/002_app_integration.sql` — アプリ接続に必要な追加設定 ※**実行が必要**
   - テーブル権限（GRANT）の付与（001だけでは PostgREST が `permission denied` になり接続できません）
   - 通知を相手宛に作成できる insert ポリシー
   - profiles の特権カラム（role / status / 評価等）を本人が書き換えられないようにする保護トリガー
   - サインアップ時に profiles を自動作成するトリガー（role は worker / client のみ。admin の自己昇格は不可）
3. （任意）`supabase/seed.sql` — サンプル案件5件の投入。先に `client@test.jp` を依頼主として登録してから実行してください。

Auth 設定: メール確認は OFF（登録直後にログイン可能）。

## Phase 1 の動かし方

### ローカルサーバーで開く
```bash
cd rakuen_work
python3 -m http.server 8000
# http://localhost:8000 をスマホ幅で開く
```

### GitHub Pages
リポジトリ `gakuen-daichi/rakuen-work` の Settings → Pages で `main` ブランチを公開すると、
`https://gakuen-daichi.github.io/rakuen-work/` で配信できます（静的ファイルのみ。データは Supabase 側に保存されます）。

## テストアカウント

Supabase 接続版ではテストアカウントは自動作成されません。初回にアプリの「無料登録」から作成してください。

| ロール | メールアドレス | 登録方法 |
|---|---|---|
| 作業者 | worker@test.jp | 無料登録で「作業者」を選択（パスワードは test1234 推奨） |
| 依頼主 | client@test.jp | 無料登録で「依頼主」を選択 |
| 管理者 | admin@test.jp | 下記の手順で role を admin に変更 |

### 管理者の作り方（初期管理者）

アプリ側に管理者の裏口はありません。以下の手順で付与します。

1. アプリの「無料登録」から `admin@test.jp` を登録する（区分は作業者/依頼主どちらでも可）
2. Supabase ダッシュボード → SQL Editor で実行:
   ```sql
   update profiles set role = 'admin' where email = 'admin@test.jp';
   ```
   （または Table Editor → profiles で該当行の role を `admin` に変更）
3. アプリで再ログインすると管理者画面が表示されます

※ 002 の保護トリガーにより、アプリ経由で一般ユーザーが自分の role を admin に変更することはできません。

## 実装済み機能 (Phase 1 / Supabase 接続版)

- トップページ（サービス説明、カテゴリー、新着案件＝Supabase の公開案件、利用方法、安心・安全、FAQ、規約/プライバシー本文）
- ユーザー登録・ログイン/ログアウト（Supabase Auth。パスワードは Auth が管理し、アプリDBに保存しない）
- セッション復元（再読み込みしてもログイン状態を維持）
- 作業者ホーム / 依頼主ホーム（下部4メニュー、KPI、評価表示）
- 作業者プロフィール編集（worker_profiles）/ 依頼主プロフィール編集（businesses）
- 案件登録（jobs。全項目、下書き/公開/編集/募集停止/再開/終了/削除、手数料と受取予定額の分離表示。手数料率は platform_settings から取得）
- 案件検索（キーワード/カテゴリー/エリア/日/報酬形式/未経験歓迎/車両不要/単発・継続）と案件詳細
- 応募（job_applications。メッセージ付き、二重応募は DB の UNIQUE 制約で防止）→ 依頼主の採用/不採用
- 日程・条件交渉（application_negotiations。提案→承認/拒否/再提案→双方合意で agreed_terms を保存）
- 契約（contracts。条件合意後に契約レコードを作成し、双方の同意日時を保存。双方同意で契約確定。電子署名と断定しない注記あり）
- アプリ内通知（notifications。新規応募、採用/不採用、日程変更、契約確定、案件条件変更）と未読バッジ・既読化
- 管理者画面（profiles.role='admin' のみ。ユーザー一覧と停止/復旧、案件一覧と公開停止、応募状況、platform_settings の変更、カテゴリーの公開有効/無効）
- 建設・土木カテゴリーの公開無効化（初期状態で無効。管理者が有効化するまで作成・公開不可）
- カテゴリー・プラットフォーム設定は DB（categories / platform_settings）から読み取り、管理者の変更を DB に書き戻し
- 接続エラー時は「サーバーに接続できませんでした」と表示し、ローカルへ保存して成功に見せることはしません
- XSS 対策として全描画で入力値をエスケープ

## 未実装機能 (Phase 2 / 3)

Phase 2: 契約後のメッセージ、作業開始・完了報告と自動確認、相互口コミと公開タイミング制御、口コミランキング、お気に入り、有料指名デモ、報酬管理画面、週払い予定表示、早期払いデモ、売上集計、通報管理

Phase 3: 本人確認サービス、電子契約サービス、マーケットプレイス決済（依頼主の事前決済・作業者への分配・週払い処理・早期払い）、メール/プッシュ通知、高度な管理分析、Next.js への移行

決済は Payment Adapter として分離設計し、Phase 2 は疑似決済のみ。実決済は決済事業者の承認と法務確認が完了するまで有効化しません。
カード情報・銀行口座情報は自社 DB に保存しません。

## デプロイ手順

- Phase 1: GitHub Pages（上記）
- 本番（Phase 3）: Vercel 等に GitHub リポジトリを接続。本番/開発環境を分ける

## 本番公開前に必要な法務・セキュリティ確認事項

- 職業安定法、労働者派遣法、建設業法、フリーランス法、資金決済法、個人情報保護法、電子契約関連法令、特定商取引法等の専門家確認
- 利用規約・プライバシーポリシー・キャンセルポリシー・支払いルール・トラブル対応規定の確定（アプリ内文面はドラフト）
- Supabase RLS ポリシーの再確認（特に profiles の公開範囲、businesses の連絡先情報、002 の通知 insert ポリシーの宛先制限）、本人確認書類の非公開管理、レート制限、監査ログの運用確認
- 決済事業者（Stripe Connect / PAY.JP Platform 等）の利用審査と、業務委託マッチングモデルでの利用可否の承認

## ディレクトリ

```
index.html                        Phase 1 アプリ本体 (単一ファイル / Supabase 接続版)
supabase/migrations/001_init.sql  DB スキーマ + RLS ポリシー
supabase/migrations/002_app_integration.sql  アプリ接続用の追加SQL (GRANT/通知/保護トリガー/Authトリガー)
supabase/seed.sql                 サンプル案件の投入SQL
docs/architecture.md              移行設計・Payment Adapter・週払い計算・法務リスト
.env.example                      環境変数の例 (実値なし。Next.js 移行時用)
```
