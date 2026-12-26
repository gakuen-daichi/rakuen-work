-- 楽縁WORK (RAKUEN WORK) - 006 Stripe 本番決済 (Connect / Edge Functions)
-- 001〜005 の後に SQL Editor / CLI で実行してください。
--
-- 背景・理由 (本番化パック §3 / 2026-12-23 本人決定):
--  Phase 3 までの疑似決済 (provider='mock') はそのまま維持し、本番決済は
--  Supabase Edge Functions (supabase/functions/) が service_role 経由でのみ
--  書き込む。アプリ (ブラウザ) から stripe レコードを書く経路は作らない
--  (005 の設計を維持)。
--
--  本 SQL の内容:
--   1) profiles に Stripe Connect 接続アカウントの参照・状態列を追加
--      (口座番号等の金融情報は保存しない。Stripe 側 ID と状態フラグのみ)
--   2) payment_records に Stripe オブジェクト ID 列を追加
--      (001 で provider_payment_id / provider_event_id / idempotency_key は定義済み。
--       ここでは Checkout Session / PaymentIntent / Charge / Refund / Transfer の
--       個別 ID と、destination charge 用の fee / 送金先を保持する列のみ追加)
--   3) stripe_events テーブル新設 (webhook 冪等性: イベントID の重複排除)
--   4) profiles 特権カラム保護トリガー (002) の対象に Stripe 列を追加
--      (service_role = Edge Functions からの更新は許可)
--   5) payment_records の状態遷移ガードトリガー (前方遷移のみ許可。
--      アプリ側 paymentTransition 表と webhook の遷移ルールを DB でも担保)
--
-- 注意:
--  この SQL を実行しなくても既存アプリ (疑似決済) は従来どおり動作する。
--  Edge Functions をデプロイする前に実行すること。

-- ============ 1) profiles: Stripe Connect 参照・状態 ============
alter table profiles
  add column if not exists stripe_account_id text,
  add column if not exists stripe_account_type text not null default 'express',
  add column if not exists stripe_details_submitted boolean not null default false,
  add column if not exists stripe_charges_enabled boolean not null default false,
  add column if not exists stripe_payouts_enabled boolean not null default false,
  add column if not exists stripe_requirements jsonb not null default '{}'::jsonb,
  add column if not exists stripe_status_synced_at timestamptz;

create unique index if not exists profiles_stripe_account_id_key
  on profiles (stripe_account_id) where stripe_account_id is not null;

comment on column profiles.stripe_account_id is
  'Stripe Connect 接続アカウント ID (acct_...)。口座情報そのものは保存しない';
comment on column profiles.stripe_requirements is
  'Stripe account.updated の requirements 要約 (currently_due 等)。webhook で同期';

-- ============ 2) payment_records: Stripe オブジェクト ID ============
alter table payment_records
  add column if not exists stripe_checkout_session_id text,
  add column if not exists stripe_payment_intent_id text,
  add column if not exists stripe_charge_id text,
  add column if not exists stripe_refund_id text,
  add column if not exists stripe_transfer_id text,
  add column if not exists application_fee_amount int,
  add column if not exists destination_account_id text,
  add column if not exists stripe_metadata jsonb not null default '{}'::jsonb;

create unique index if not exists payment_records_stripe_session_key
  on payment_records (stripe_checkout_session_id) where stripe_checkout_session_id is not null;
create unique index if not exists payment_records_stripe_pi_key
  on payment_records (stripe_payment_intent_id) where stripe_payment_intent_id is not null;
create index if not exists payment_records_stripe_charge_idx
  on payment_records (stripe_charge_id) where stripe_charge_id is not null;

comment on column payment_records.application_fee_amount is
  'destination charge の application_fee_amount (= サービス手数料スナップショット)';
comment on column payment_records.destination_account_id is
  '送金先の作業者 Connect アカウント ID (acct_...)';

-- ============ 3) stripe_events: webhook 冪等性 ============
-- 受信した Stripe イベント ID を主キーで記録する。同じイベントの再送は
-- 主キー競合で検出し、処理をスキップする (webhook 側で on conflict 相当)。
-- RLS を有効化し、authenticated / anon へのポリシーは作らない
-- (service_role のみが読み書きする)。
create table if not exists stripe_events (
  id text primary key,               -- Stripe イベント ID (evt_...)
  type text not null,
  livemode boolean not null default false,
  related_contract_id uuid references contracts(id),
  related_payment_id uuid references payment_records(id),
  status text not null default 'received'
    check (status in ('received','processed','ignored','failed')),
  error text not null default '',
  received_at timestamptz not null default now(),
  processed_at timestamptz
);

alter table stripe_events enable row level security;
revoke all on stripe_events from anon, authenticated;
grant select, insert, update on stripe_events to service_role;

-- ============ 4) profiles 特権カラム保護: Stripe 列を追加 ============
-- 002 の protect_profile_privileged_columns() を置き換える。
-- 変更点: 保護対象に stripe_* 列を追加し、service_role
-- (Edge Functions / サーバー側) からの更新を明示的に許可する。
create or replace function protect_profile_privileged_columns()
returns trigger language plpgsql as $$
begin
  if (new.role is distinct from old.role
      or new.status is distinct from old.status
      or new.identity_status is distinct from old.identity_status
      or new.rating_avg is distinct from old.rating_avg
      or new.review_count is distinct from old.review_count
      or new.completed_count is distinct from old.completed_count
      or new.identity_document_ref is distinct from old.identity_document_ref
      or new.stripe_account_id is distinct from old.stripe_account_id
      or new.stripe_details_submitted is distinct from old.stripe_details_submitted
      or new.stripe_charges_enabled is distinct from old.stripe_charges_enabled
      or new.stripe_payouts_enabled is distinct from old.stripe_payouts_enabled)
     and not is_admin()
     and coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'privileged profile columns can only be changed by admin';
  end if;
  return new;
end; $$;
-- トリガー profiles_protect_privileged 自体は 002 で作成済み (関数差し替えのみ)

-- ============ 5) payment_records 状態遷移ガード (前方遷移のみ) ============
-- 許可する遷移 (アプリ側 paymentTransition 表 + webhook の遷移と一致させる):
--   unpaid            -> authorized / captured / failed
--   authorized        -> captured / failed / refunded
--   captured          -> refunded / partially_refunded
--   partially_refunded-> refunded
--   failed / refunded -> (終端。戻さない)
-- status が変わらない更新 (ID 列の付与など) は常に許可する。
create or replace function guard_payment_status_transition()
returns trigger language plpgsql as $$
begin
  if new.status is distinct from old.status then
    if not (
      (old.status = 'unpaid'             and new.status in ('authorized','captured','failed'))
      or (old.status = 'authorized'      and new.status in ('captured','failed','refunded'))
      or (old.status = 'captured'        and new.status in ('refunded','partially_refunded'))
      or (old.status = 'partially_refunded' and new.status = 'refunded')
    ) then
      raise exception 'invalid payment status transition: % -> %', old.status, new.status;
    end if;
  end if;
  return new;
end; $$;

drop trigger if exists payment_records_guard_transition on payment_records;
create trigger payment_records_guard_transition
  before update on payment_records
  for each row execute function guard_payment_status_transition();
