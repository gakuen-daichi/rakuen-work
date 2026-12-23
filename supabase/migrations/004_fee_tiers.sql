-- 楽縁WORK (RAKUEN WORK) - 004 段階手数料 (fee tiers)
-- 001_init.sql / 002_app_integration.sql / 003_phase2.sql の後に SQL Editor / CLI で実行してください。
--
-- 背景・理由 (2026-12-23 ユーザー決定):
--  サービス手数料を単一率 (service_fee_rate = 10%) から、報酬額に応じた段階制に変更する。
--  案件ごとに該当する1つの率を適用するフラット方式 (累進ではない):
--    報酬 〜5,000円      : 20%
--    報酬 5,001〜10,000円: 15%
--    報酬 10,001円〜     : 10%
--
-- 形式:
--  platform_settings の value は jsonb。境界は円単位の数値、
--  率は「パーセント数値」(20 = 20%) で保存する。
--  アプリ側 (index.html の loadCategoriesAndSettings) は 1 より大きい率を
--  パーセント表記として解釈するため、小数 (0.20) で保存しても同じ結果になる。
--  旧キー service_fee_rate は互換のため残すが、アプリの計算には使わない。
--
-- 注意:
--  この SQL を実行しなくても、アプリは上記のデフォルト値で段階手数料を計算する
--  (フォールバック実装済み)。実行すると管理画面から境界・率を変更できるようになる。
--  既存契約の金額は contracts.terms_snapshot に保存された合意時点の料率・金額が
--  優先されるため、この設定変更で既存契約の手数料は変わらない。

insert into platform_settings (key, value) values
  ('fee_tier1_limit', '5000'::jsonb),
  ('fee_tier1_rate',  '20'::jsonb),
  ('fee_tier2_limit', '10000'::jsonb),
  ('fee_tier2_rate',  '15'::jsonb),
  ('fee_tier3_rate',  '10'::jsonb)
on conflict (key) do update set value = excluded.value, updated_at = now();
