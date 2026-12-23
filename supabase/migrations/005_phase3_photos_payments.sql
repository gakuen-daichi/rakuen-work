-- 楽縁WORK (RAKUEN WORK) - 005 Phase 3 (案件写真 / プロフィール画像 / 疑似決済)
-- 001_init.sql / 002_app_integration.sql / 003_phase2.sql / 004_fee_tiers.sql の後に
-- SQL Editor / CLI で実行してください。
--
-- 背景・理由 (2026-12-23 ユーザー決定):
--  Phase 3 として次の3点を有効化する。いずれもテスト範囲であり、
--  本番の資金移動・実在の決済事業者への送信は行わない。
--
--  1) 案件写真 (複数枚):
--     依頼主が案件登録・編集時に写真を最大5枚まで載せられるようにする
--     (現場の様子・働く人・設備が分かる写真を想定)。
--     実ファイルは Supabase Storage の公開バケット `job-photos` に置き、
--     jobs.image_urls (jsonb 配列) に公開URLを持つ。
--  2) 作業者の顔写真 (プロフィール画像):
--     profiles.avatar_url は 001 で定義済みのためカラム追加は不要。
--     画像実体は公開バケット `avatars` に置く。
--     (依頼主ロゴ用 businesses.logo_url も 001 で定義済み)
--  3) 疑似決済 (Payment Adapter / MockPaymentAdapter):
--     payment_records は 001 で定義済みだが、002 の GRANT は SELECT のみで
--     INSERT / UPDATE ポリシーも無く、アプリから決済レコードを作れない。
--     → provider='mock' かつ is_test=true のレコードに限定して、
--       契約の依頼主本人 (と管理者) の INSERT / UPDATE を許可する。
--       本番決済 (provider が stripe 等) の書き込みは引き続き不可であり、
--       本番化の際はサーバー側 (Edge Functions / service_role) 経由に限定する。
--
-- 注意:
--  この SQL を実行しなくてもアプリ全体は動作する (フォールバック実装済み)。
--  ただし写真の保存と疑似決済の実行には本 SQL の実行が必要。

-- ============ 1) jobs.image_urls ============
alter table jobs
  add column if not exists image_urls jsonb not null default '[]'::jsonb;

comment on column jobs.image_urls is
  '案件写真の公開URL配列 (Storage バケット job-photos)。最大5枚はアプリ側で制御';

-- ============ 2) Storage バケット (公開読み取り) ============
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('job-photos', 'job-photos', true, 5242880, array['image/jpeg', 'image/png', 'image/webp']),
  ('avatars',    'avatars',    true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- ============ 3) Storage ポリシー ============
-- パスは `{user_id}/ファイル名` 形式とし、書込は自分のフォルダのみ許可する。
-- 読み取りは公開バケットのため全員可 (顔写真・案件写真は公開前提の画像のみ)。
drop policy if exists "rakuen_photos_public_read" on storage.objects;
create policy "rakuen_photos_public_read" on storage.objects
  for select
  using (bucket_id in ('job-photos', 'avatars'));

drop policy if exists "rakuen_photos_insert_own" on storage.objects;
create policy "rakuen_photos_insert_own" on storage.objects
  for insert to authenticated
  with check (
    bucket_id in ('job-photos', 'avatars')
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "rakuen_photos_update_own" on storage.objects;
create policy "rakuen_photos_update_own" on storage.objects
  for update to authenticated
  using (
    bucket_id in ('job-photos', 'avatars')
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id in ('job-photos', 'avatars')
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "rakuen_photos_delete_own" on storage.objects;
create policy "rakuen_photos_delete_own" on storage.objects
  for delete to authenticated
  using (
    bucket_id in ('job-photos', 'avatars')
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ============ 4) payment_records: 疑似決済 (mock) の書込許可 ============
grant insert, update on payment_records to authenticated;

-- INSERT: 支払者 = 契約の依頼主本人、provider='mock'、is_test=true のみ
drop policy if exists payments_insert_mock on payment_records;
create policy payments_insert_mock on payment_records
  for insert with check (
    payer_id = auth.uid()
    and provider = 'mock'
    and is_test = true
    and exists (
      select 1 from contracts c
      where c.id = contract_id and c.client_id = auth.uid()
    )
  );

-- UPDATE: 管理者、または自分の mock (テスト) レコードのみ
-- (前払いの確定 captured 化・返金 refunded 化に使用)
drop policy if exists payments_update_mock on payment_records;
create policy payments_update_mock on payment_records
  for update
  using (
    is_admin()
    or (payer_id = auth.uid() and provider = 'mock' and is_test = true)
  )
  with check (
    is_admin()
    or (payer_id = auth.uid() and provider = 'mock' and is_test = true)
  );
