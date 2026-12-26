# 楽縁WORK Edge Functions（Stripe 本番決済）

Phase 3 までの疑似決済（`MockPaymentAdapter`）とは別に、本番決済を
サーバー側で処理するための Supabase Edge Functions 一式。
**このフォルダはコードと手順書のみで、まだデプロイしていない。**

前提マイグレーション：`../migrations/006_stripe_production.sql`
（`profiles` の Stripe 列、`payment_records` の Stripe ID 列、
`stripe_events` テーブル、状態遷移ガード）を先に実行すること。

## 関数一覧

| 関数 | 役割 | 認証 |
|---|---|---|
| `create-prepayment` | 依頼主の前払い用 Stripe Checkout セッション作成。金額は契約スナップショットのみから決定。作業者 Connect 口座への destination charge（`application_fee_amount`＝手数料） | Supabase Auth JWT（依頼主本人のみ） |
| `stripe-webhook` | 決済完了・失敗・返金・Connect 口座状態のイベント処理。イベント ID で重複排除し、前方遷移のみで状態を更新 | Stripe 署名検証（JWT 検証は無効化してデプロイ） |
| `create-refund` | 依頼主または管理者の返金（報酬確定前・異議なし のみ）。状態の確定は webhook 経由 | Supabase Auth JWT |
| `create-connect-account` | 作業者の Connect Express アカウント作成（冪等）＋オンボーディングリンク発行＋状態同期 | Supabase Auth JWT（本人または管理者） |
| `_shared/payment.ts` | 環境変数・Stripe/Supabase クライアント、金額スナップショット検証、状態遷移表などの共通処理 | — |

## 環境変数（Supabase Secrets）

コードに秘密情報を直書きしない。すべて `supabase secrets set` で登録する。

| 変数 | 必須 | 内容 |
|---|---|---|
| `PAYMENT_MODE` | ○ | `test` または `live`。参照するキーの組を切り替える（コード変更なしで切替・ロールバック可能） |
| `STRIPE_SECRET_KEY_TEST` | ○（テスト時） | テスト用シークレットキー（`sk_test_...`） |
| `STRIPE_SECRET_KEY_LIVE` | ○（本番時） | 本番用シークレットキー（`sk_live_...`） |
| `STRIPE_WEBHOOK_SECRET_TEST` | ○（テスト時） | テスト用 webhook エンドポイントの署名シークレット（`whsec_...`） |
| `STRIPE_WEBHOOK_SECRET_LIVE` | ○（本番時） | 本番用 webhook 署名シークレット |
| `STRIPE_SECRET_KEY` / `STRIPE_WEBHOOK_SECRET` | 任意 | モード別キーが無い場合のフォールバック（どちらか一方の組で運用する場合のみ） |
| `APP_BASE_URL` | 任意 | Checkout の戻り先・Connect の return/refresh の基準 URL。未設定時は公開サイト URL |
| `SUPABASE_URL` / `SUPABASE_ANON_KEY` / `SUPABASE_SERVICE_ROLE_KEY` | 自動 | Edge Functions 実行環境に自動で入る（手動登録不要） |

安全装置：キーの接頭辞（`sk_test_` / `sk_live_`）と `PAYMENT_MODE` が
食い違う場合、関数はエラーを返して処理しない。

## Stripe ダッシュボード側の前提

1. **Connect を有効化**する（設定ガイド「Connect の使用を開始する」）。
   接続アカウントのタイプは **Express**、プラットフォームは日本。
2. **webhook エンドポイントをテスト／ライブで別々に登録**する。
   - URL：`https://<プロジェクトREF>.supabase.co/functions/v1/stripe-webhook`
   - イベント：`checkout.session.completed`、`checkout.session.async_payment_succeeded`、
     `checkout.session.expired`、`payment_intent.succeeded`、
     `payment_intent.payment_failed`、`charge.refunded`、
     `account.updated`、`payout.paid`、`payout.failed`
   - 登録後に表示される署名シークレットを Secrets に入れる。
3. 本番化の前に、楽縁WORK 専用 Stripe アカウントの本登録（本人確認・
   口座・審査）が完了していること（2026-12-23〜24 に実施済み）。

## デプロイ手順

> **Supabase アクセストークンが必要**（Supabase ダッシュボード →
> Account → Access Tokens で発行。本人が発行し、チャット等に貼らないこと）。

```bash
# 0) マイグレーション 006 を先に実行（SQL Editor でも可）
# 1) CLI ログインとプロジェクト紐付け
supabase login            # アクセストークンを求められたら入力
supabase link --project-ref ollzjptrxsqopbueeuuo

# 2) Secrets 登録（値はプレースホルダ。実際のキーをこのファイルに書かない）
supabase secrets set PAYMENT_MODE=test
supabase secrets set STRIPE_SECRET_KEY_TEST=sk_test_xxx
supabase secrets set STRIPE_WEBHOOK_SECRET_TEST=whsec_xxx
# 本番切替のときに LIVE 側も登録する

# 3) デプロイ
supabase functions deploy create-prepayment
supabase functions deploy create-refund
supabase functions deploy create-connect-account
supabase functions deploy stripe-webhook --no-verify-jwt   # ← webhook だけ JWT 検証オフ
```

アプリ画面側の接続（`index.html` の `StripePaymentAdapter` 実装と
`PaymentAdapter` の差し替え）はデプロイ後の別工程。現行の疑似決済は
`PAYMENT_MODE` に関係なく、画面側が差し替わるまで従来どおり動作する。

## テストモードでの検証手順・チェックリスト

前提：`PAYMENT_MODE=test`、テストキー登録済み、テスト用 webhook
エンドポイント登録済み、テストアカウント（worker@test.jp /
client@test.jp / admin@test.jp）が使えること。

- [ ] 作業者で `create-connect-account` を呼び、Express のテスト
      オンボーディングを完了 → `profiles.stripe_payouts_enabled=true` になる
- [ ] 依頼主で契約（双方同意済み）を作り、`create-prepayment` を呼ぶ →
      Checkout 画面の金額が「報酬＋段階手数料スナップショット」と一致する
- [ ] テストカード `4242 4242 4242 4242` で支払い →
      `payment_records.status=captured`、`stripe_payment_intent_id` と
      `stripe_charge_id` が入る
- [ ] Stripe ダッシュボードで destination charge になっていること
      （送金先＝作業者の Connect 口座、`application_fee_amount`＝手数料）
- [ ] 同じ契約で `create-prepayment` を再実行 → 既存レコードが返り、
      二重決済が作られない（`reused: true`）
- [ ] webhook を Stripe ダッシュボードから再送 → `stripe_events` に
      同じイベントが二重処理されず、状態が変わらない
- [ ] 報酬確定前に `create-refund` → `charge.refunded` webhook で
      `status=refunded` になる。返金後に再度前払いができる（サフィックス付き冪等キー）
- [ ] 作業完了→報酬確定の後に `create-refund` → 409 で拒否される
- [ ] 異議申立て中の契約で前払い・返金 → 409 で拒否される
- [ ] 金額改ざん耐性：リクエストボディに金額を入れても無視される
      （そもそも受け取らない）。webhook の金額不一致は `stripe_events`
      が `failed` になり、管理者ログにアラートが残る
- [ ] `PAYMENT_MODE=live` への切替手順と `test` へのロールバックを
      リハーサルする（本番キー登録前は切替えない）

## 未検証・既知の制限（2026-12-26 時点）

- 本フォルダのコードは **未デプロイ**。型チェックは Deno 2.9 の
  `deno check` で全関数パス済み（2026-12-26）。ただし実キー・実イベント
  での動作検証はデプロイ後にテストモードで行うこと。
- Stripe API バージョンは `_shared/payment.ts` で `2025-02-24.acacia`
  （stripe npm パッケージ 17.7.0 の想定版）に固定。パッケージ版を上げる
  ときは合わせて見直すこと。
- 早期払い（手数料3%）の本番 transfer 処理と週払いバッチは未実装
  （本番化パック §3-1 の `create-payout` 相当。destination charge により
  作業者残高への着金自体は決済時に行われるため、週払いの「見せ方」と
  実残高の整合は別途設計が必要）。
- 本人確認（Stripe Identity）の本番連携は未実装（法務確認後に判断）。
