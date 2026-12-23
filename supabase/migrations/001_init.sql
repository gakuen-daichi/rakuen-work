-- 楽縁WORK (RAKUEN WORK) - Initial schema
-- PostgreSQL / Supabase
-- 設計方針:
--  * UUID 主キー, created_at / updated_at を全テーブルに保持
--  * 金額は整数 (円) で管理する。端数は発生させない
--  * 取引・契約・支払い履歴は原則削除しない (論理削除 / ステータス管理)
--  * 重複応募防止: job_applications (job_id, worker_id) UNIQUE
--  * 決済冪等性: payment_records.idempotency_key UNIQUE, 外部イベントID UNIQUE
--  * 本人確認書類は一般公開しない。書類ファイル自体は Supabase Storage の
--    非公開バケットに置き、DBには参照とステータスのみを持つ。本人と管理者のみ参照可。
--  * カード情報・銀行口座の生情報は自社DBに保存しない。
--    bank_account_references には決済事業者側の参照IDのみを保存する。
--  * RLS を全テーブルで有効化する。本番運用前に各ポリシーを専門家と再確認すること。

create extension if not exists "pgcrypto";

-- ============ Enums ============
create type user_role as enum ('worker','client','admin');
create type account_status as enum ('active','suspended','withdrawn');
create type identity_status as enum ('not_submitted','pending','verified','rejected');
create type job_status as enum ('draft','published','paused','closed');
create type reward_type as enum ('daily','hourly','fixed');
create type application_status as enum ('applied','negotiating','agreed','rejected','contracted','cancelled');
create type negotiation_status as enum ('pending','accepted','rejected');
create type contract_status as enum ('pending_agreement','agreed','cancelled','disputed');
create type work_report_status as enum ('not_started','started','completed_reported','confirmed','auto_confirmed','disputed');
create type payment_status as enum ('unpaid','authorized','captured','failed','refunded','partially_refunded');
create type payout_status as enum ('scheduled','processing','paid','failed','on_hold');
create type dispute_status as enum ('open','under_review','resolved','rejected');

-- ============ Helper: updated_at ============
create or replace function set_updated_at() returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end; $$;

-- ============ profiles (auth.users と 1:1) ============
create table profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null unique,
  nickname text not null,
  role user_role not null,
  phone text,
  avatar_url text,
  identity_status identity_status not null default 'not_submitted',
  -- 本人確認書類の Storage 参照 (非公開バケット内パス)。URLを公開しないこと。
  identity_document_ref text,
  status account_status not null default 'active',
  terms_agreed_at timestamptz,
  terms_version text,
  rating_avg numeric(3,2) not null default 0,
  review_count int not null default 0,
  completed_count int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ businesses (依頼主プロフィール) ============
create table businesses (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null unique references profiles(id) on delete cascade,
  company_name text not null default '',
  business_type text not null default 'individual', -- corporation / individual / sole_proprietor 等
  contact_name text not null default '',
  address text not null default '',
  phone text not null default '',
  email text,
  description text not null default '',
  logo_url text,
  verification_status identity_status not null default 'not_submitted',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ worker_profiles (作業者プロフィールの詳細) ============
-- 仕様書の profiles/businesses に加え、作業者属性を分離して保持する
create table worker_profiles (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null unique references profiles(id) on delete cascade,
  bio text not null default '',
  area text not null default '',
  category_ids text[] not null default '{}',
  qualifications text not null default '',
  experience_years int not null default 0 check (experience_years >= 0),
  availability text not null default '',
  has_vehicle boolean not null default false,
  has_tools boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ categories ============
create table categories (
  id text primary key,
  name text not null,
  is_public_enabled boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
insert into categories (id,name,is_public_enabled,sort_order) values
 ('cleaning','清掃・定期清掃',true,1),
 ('inspection','設備点検・調査',true,2),
 ('water','水質調査・サンプル回収',true,3),
 ('delivery','配送・軽貨物',true,4),
 ('lightwork','軽作業・その他',true,5),
 -- 建設・土木は法務確認 (職業安定法/労働者派遣法/建設業法) が終わるまで公開無効
 ('construction','建設・土木関係',false,6)
on conflict (id) do nothing;

-- ============ jobs ============
create table jobs (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references profiles(id),
  category_id text not null references categories(id),
  title text not null,
  description text not null default '',
  work_place text not null default '',
  meeting_place text not null default '',
  work_date date not null,
  start_time time not null,
  end_time time not null,
  break_minutes int not null default 0 check (break_minutes >= 0),
  reward_amount int not null check (reward_amount >= 0), -- 円・整数
  reward_type reward_type not null default 'daily',
  tax_included boolean not null default true,
  capacity int not null default 1 check (capacity >= 1),
  application_deadline date,
  required_qualifications text not null default '',
  experience_requirement text not null default '',
  clothing text not null default '',
  required_tools text not null default '',
  vehicle_required boolean not null default false,
  beginner_ok boolean not null default false,
  is_single boolean not null default true,
  transport_fee text not null default '',
  parking text not null default '',
  notes text not null default '',
  cancel_policy text not null default '',
  status job_status not null default 'draft',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index jobs_status_idx on jobs(status, work_date);
create index jobs_category_idx on jobs(category_id);
create index jobs_client_idx on jobs(client_id);

-- ============ job_applications ============
create table job_applications (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references jobs(id),
  worker_id uuid not null references profiles(id),
  message text not null default '',
  status application_status not null default 'applied',
  agreed_terms jsonb, -- 双方合意した最新条件 (日付/時間/メモ/合意日時)
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (job_id, worker_id) -- 重複応募防止
);

-- ============ application_negotiations ============
create table application_negotiations (
  id uuid primary key default gen_random_uuid(),
  application_id uuid not null references job_applications(id) on delete cascade,
  proposed_by uuid not null references profiles(id),
  proposed_date date,
  proposed_start_time time,
  proposed_end_time time,
  note text not null default '',
  status negotiation_status not null default 'pending',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ contracts ============
create table contracts (
  id uuid primary key default gen_random_uuid(),
  application_id uuid not null unique references job_applications(id),
  job_id uuid not null references jobs(id),
  client_id uuid not null references profiles(id),
  worker_id uuid not null references profiles(id),
  terms_snapshot jsonb not null, -- 合意時点の業務内容/日時/場所/報酬/支払条件/キャンセル条件
  status contract_status not null default 'pending_agreement',
  client_agreed_at timestamptz,
  worker_agreed_at timestamptz,
  -- チェックによる確認は電子署名と断定しない。電子契約サービス連携時はその参照を保持する
  external_contract_ref text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ work_reports ============
create table work_reports (
  id uuid primary key default gen_random_uuid(),
  contract_id uuid not null references contracts(id),
  worker_id uuid not null references profiles(id),
  status work_report_status not null default 'not_started',
  started_at timestamptz,
  completed_at timestamptz,
  memo text not null default '',
  photo_urls text[] not null default '{}',
  client_confirmed_at timestamptz,
  auto_confirm_at timestamptz, -- 完了報告 + platform_settings.auto_confirm_hours
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ reviews ============
create table reviews (
  id uuid primary key default gen_random_uuid(),
  contract_id uuid not null references contracts(id),
  reviewer_id uuid not null references profiles(id),
  reviewee_id uuid not null references profiles(id),
  rating int not null check (rating between 1 and 5),
  category_scores jsonb not null default '{}'::jsonb, -- 項目別評価 (時間/品質/対応 等)
  comment text not null default '',
  is_published boolean not null default false, -- 双方投稿完了 or 期限経過後に公開
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (contract_id, reviewer_id) -- 1契約につき片方向1回
);

-- ============ review_reports / user_reports ============
create table review_reports (
  id uuid primary key default gen_random_uuid(),
  review_id uuid not null references reviews(id),
  reporter_id uuid not null references profiles(id),
  reason text not null,
  status dispute_status not null default 'open',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table user_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references profiles(id),
  reported_user_id uuid not null references profiles(id),
  job_id uuid references jobs(id),
  reason text not null,
  status dispute_status not null default 'open',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ favorites / nominations ============
create table favorites (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references profiles(id),
  worker_id uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  unique (client_id, worker_id)
);
create table nominations (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references profiles(id),
  worker_id uuid not null references profiles(id),
  job_id uuid references jobs(id),
  nomination_fee int not null default 1000 check (nomination_fee >= 0), -- 円
  worker_share_rate numeric(5,4) not null default 0.8,
  status text not null default 'requested', -- requested/accepted/declined/cancelled/refunded
  -- 決済は Phase 3 で事業者承認後に有効化。それまではデモ (is_demo=true)
  is_demo boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ conversations / messages ============
create table conversations (
  id uuid primary key default gen_random_uuid(),
  job_id uuid references jobs(id),
  contract_id uuid references contracts(id),
  client_id uuid not null references profiles(id),
  worker_id uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references conversations(id) on delete cascade,
  sender_id uuid not null references profiles(id),
  body text not null default '',
  image_url text,
  read_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ notifications ============
create table notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles(id),
  type text not null,
  title text not null default '',
  body text not null default '',
  related_job_id uuid references jobs(id),
  related_application_id uuid references job_applications(id),
  is_read boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ payments (Payment Adapter 経由のみ。生カード情報は保存しない) ============
create table payment_records (
  id uuid primary key default gen_random_uuid(),
  contract_id uuid not null references contracts(id),
  payer_id uuid not null references profiles(id),
  reward_amount int not null check (reward_amount >= 0),
  service_fee int not null check (service_fee >= 0),
  total_amount int not null check (total_amount >= 0),
  status payment_status not null default 'unpaid',
  provider text, -- stripe_connect / payjp_platform / mock 等
  provider_payment_id text unique,
  idempotency_key text not null unique, -- 冪等性: 二重決済防止
  provider_event_id text unique,       -- Webhook 重複処理防止
  is_test boolean not null default true, -- 疑似決済と本番を明確に区別
  paid_at timestamptz,
  refunded_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ payouts ============
create table payout_records (
  id uuid primary key default gen_random_uuid(),
  worker_id uuid not null references profiles(id),
  period_start date not null, -- 月曜
  period_end date not null,   -- 日曜
  total_amount int not null default 0 check (total_amount >= 0),
  status payout_status not null default 'scheduled',
  scheduled_date date, -- 通常は金曜
  paid_at timestamptz,
  failure_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table payout_requests ( -- 早期払い申請
  id uuid primary key default gen_random_uuid(),
  worker_id uuid not null references profiles(id),
  contract_id uuid references contracts(id),
  amount int not null check (amount >= 0),
  fee_amount int not null default 0 check (fee_amount >= 0),
  status payout_status not null default 'scheduled',
  requested_at timestamptz not null default now(),
  scheduled_date date,
  is_demo boolean not null default true, -- Phase 2 はデモ
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table bank_account_references (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null unique references profiles(id) on delete cascade,
  provider text not null, -- 決済事業者名
  provider_account_ref text not null, -- 事業者側の口座参照IDのみ。口座番号そのものは保存しない
  status text not null default 'registered',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ============ disputes / admin_logs / platform_settings ============
create table disputes (
  id uuid primary key default gen_random_uuid(),
  contract_id uuid references contracts(id),
  reporter_id uuid not null references profiles(id),
  reason text not null,
  status dispute_status not null default 'open',
  resolution_note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table admin_logs (
  id uuid primary key default gen_random_uuid(),
  admin_id uuid not null references profiles(id),
  action text not null,
  target_type text not null default '',
  target_id text not null default '',
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table platform_settings (
  key text primary key,
  value jsonb not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
insert into platform_settings (key,value) values
 ('service_fee_rate','0.10'::jsonb),
 ('nomination_fee','1000'::jsonb),
 ('nomination_worker_share','0.80'::jsonb),
 ('early_pay_fee_rate','0.03'::jsonb),
 ('ranking_min_reviews','10'::jsonb),
 ('auto_confirm_hours','48'::jsonb)
on conflict (key) do nothing;

-- ============ updated_at triggers ============
do $$
declare t text;
begin
  foreach t in array array['profiles','businesses','worker_profiles','categories','jobs','job_applications','application_negotiations','contracts','work_reports','reviews','review_reports','user_reports','nominations','conversations','messages','notifications','payment_records','payout_records','payout_requests','bank_account_references','disputes','admin_logs','platform_settings']
  loop
    execute format('create trigger %I_updated_at before update on %I for each row execute function set_updated_at();', t, t);
  end loop;
end $$;

-- ============ RLS ============
alter table profiles enable row level security;
alter table businesses enable row level security;
alter table worker_profiles enable row level security;
alter table categories enable row level security;
alter table jobs enable row level security;
alter table job_applications enable row level security;
alter table application_negotiations enable row level security;
alter table contracts enable row level security;
alter table work_reports enable row level security;
alter table reviews enable row level security;
alter table review_reports enable row level security;
alter table user_reports enable row level security;
alter table favorites enable row level security;
alter table nominations enable row level security;
alter table conversations enable row level security;
alter table messages enable row level security;
alter table notifications enable row level security;
alter table payment_records enable row level security;
alter table payout_records enable row level security;
alter table payout_requests enable row level security;
alter table bank_account_references enable row level security;
alter table disputes enable row level security;
alter table admin_logs enable row level security;
alter table platform_settings enable row level security;

-- 管理者判定ヘルパー (service_role は RLS をバイパスするのでサーバー側のみで使用すること)
create or replace function is_admin() returns boolean language sql stable as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'admin' and status = 'active');
$$;

-- profiles: 本人は参照/更新可、他人の公開プロフィール (ニックネーム/評価等) は認証ユーザーが参照可
-- ※ identity_document_ref はアプリ側で一般画面に出さないこと。列レベルの分離は本番前に要検討。
create policy profiles_select on profiles for select using (auth.uid() is not null);
create policy profiles_update_self on profiles for update using (id = auth.uid() or is_admin());
create policy profiles_insert_self on profiles for insert with check (id = auth.uid());

create policy businesses_select on businesses for select using (profile_id = auth.uid() or is_admin());
create policy businesses_write_self on businesses for all using (profile_id = auth.uid() or is_admin()) with check (profile_id = auth.uid() or is_admin());
create policy worker_profiles_select on worker_profiles for select using (auth.uid() is not null);
create policy worker_profiles_write_self on worker_profiles for all using (profile_id = auth.uid() or is_admin()) with check (profile_id = auth.uid() or is_admin());

create policy categories_select on categories for select using (true);
create policy categories_admin on categories for all using (is_admin()) with check (is_admin());

-- jobs: 公開中は全員参照可、下書き等は依頼主本人と管理者のみ
create policy jobs_select on jobs for select using (status = 'published' or client_id = auth.uid() or is_admin());
create policy jobs_write_client on jobs for all using (client_id = auth.uid() or is_admin()) with check (client_id = auth.uid() or is_admin());

create policy applications_party on job_applications for all using (
  worker_id = auth.uid() or is_admin() or exists (select 1 from jobs j where j.id = job_id and j.client_id = auth.uid())
) with check (
  worker_id = auth.uid() or is_admin() or exists (select 1 from jobs j where j.id = job_id and j.client_id = auth.uid())
);
create policy negotiations_party on application_negotiations for all using (
  is_admin() or exists (select 1 from job_applications a join jobs j on j.id = a.job_id where a.id = application_id and (a.worker_id = auth.uid() or j.client_id = auth.uid()))
) with check (
  is_admin() or exists (select 1 from job_applications a join jobs j on j.id = a.job_id where a.id = application_id and (a.worker_id = auth.uid() or j.client_id = auth.uid()))
);
create policy contracts_party on contracts for all using (client_id = auth.uid() or worker_id = auth.uid() or is_admin()) with check (client_id = auth.uid() or worker_id = auth.uid() or is_admin());
create policy work_reports_party on work_reports for all using (
  worker_id = auth.uid() or is_admin() or exists (select 1 from contracts c where c.id = contract_id and c.client_id = auth.uid())
) with check (
  worker_id = auth.uid() or is_admin() or exists (select 1 from contracts c where c.id = contract_id and c.client_id = auth.uid())
);
-- reviews: 公開済みは参照可、未公開は本人と管理者のみ (評価の不正防止)
create policy reviews_select on reviews for select using (is_published or reviewer_id = auth.uid() or reviewee_id = auth.uid() or is_admin());
create policy reviews_insert on reviews for insert with check (reviewer_id = auth.uid());
create policy reports_party on review_reports for all using (reporter_id = auth.uid() or is_admin()) with check (reporter_id = auth.uid() or is_admin());
create policy user_reports_party on user_reports for all using (reporter_id = auth.uid() or is_admin()) with check (reporter_id = auth.uid() or is_admin());
create policy favorites_self on favorites for all using (client_id = auth.uid() or is_admin()) with check (client_id = auth.uid() or is_admin());
create policy nominations_party on nominations for all using (client_id = auth.uid() or worker_id = auth.uid() or is_admin()) with check (client_id = auth.uid() or worker_id = auth.uid() or is_admin());
create policy conversations_party on conversations for all using (client_id = auth.uid() or worker_id = auth.uid() or is_admin()) with check (client_id = auth.uid() or worker_id = auth.uid() or is_admin());
create policy messages_party on messages for all using (
  is_admin() or exists (select 1 from conversations c where c.id = conversation_id and (c.client_id = auth.uid() or c.worker_id = auth.uid()))
) with check (
  sender_id = auth.uid() or is_admin()
);
create policy notifications_self on notifications for all using (user_id = auth.uid() or is_admin()) with check (user_id = auth.uid() or is_admin());
create policy payments_party on payment_records for select using (payer_id = auth.uid() or is_admin() or exists (select 1 from contracts c where c.id = contract_id and c.worker_id = auth.uid()));
create policy payouts_self on payout_records for select using (worker_id = auth.uid() or is_admin());
create policy payout_requests_self on payout_requests for all using (worker_id = auth.uid() or is_admin()) with check (worker_id = auth.uid() or is_admin());
create policy bank_refs_self on bank_account_references for all using (profile_id = auth.uid() or is_admin()) with check (profile_id = auth.uid() or is_admin());
create policy disputes_party on disputes for all using (reporter_id = auth.uid() or is_admin()) with check (reporter_id = auth.uid() or is_admin());
create policy admin_logs_admin on admin_logs for all using (is_admin()) with check (is_admin());
create policy platform_settings_select on platform_settings for select using (true);
create policy platform_settings_admin on platform_settings for all using (is_admin()) with check (is_admin());
