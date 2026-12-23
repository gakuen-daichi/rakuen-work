-- 楽縁WORK (RAKUEN WORK) - 002 App integration
-- 001_init.sql の後に SQL Editor / CLI で実行してください。
--
-- 背景・理由:
--  1) 001 はテーブルとRLSポリシーのみで、PostgREST が必要とする
--     テーブル権限 (GRANT) が無かった。実際、anon / authenticated ともに
--     全テーブルで "permission denied for table ..." (42501) となり、
--     RLS以前にアクセスできないことを API 実測で確認した (2026-12-23)。
--     → Supabase標準構成に倣い、テーブル権限を付与する。行レベルの制御は
--       引き続き 001 の RLS ポリシーが担う。
--  2) notifications は 001 のポリシーだと「自分の通知」しか insert できず、
--     応募時に依頼主へ通知する等、相手宛の通知が作れない。
--     → 認証済みユーザーによる insert を許可するポリシーを追加する。
--       (宛先の正当性チェックはアプリ側で行う前提。スパム対策として
--        本番前に「関係する案件/応募の当事者宛のみ」に絞ること)
--  3) profiles は本人更新ポリシーがあるため、そのままだと本人が
--     role / status / identity_status / 評価 を自分で書き換えられる
--     (管理者への昇格など)。→ 保護トリガーで、特権カラムの変更は
--     管理者 (is_admin()) 以外禁止する。通常のプロフィール編集
--     (nickname / phone / avatar_url 等) は従来どおり可能。
--  4) 登録直後の profiles 作成を確実にするため、auth.users への
--     トリガーを追加する。user_metadata の role は worker / client
--     以外を信用しない (admin の自己申告昇格を防ぐ)。管理者は
--     ダッシュボード (SQL) で role='admin' に変更する運用とする。

-- ============ 1) テーブル権限 (GRANT) ============
grant usage on schema public to anon, authenticated;

-- 公開参照 (RLSで公開範囲を制御)
grant select on categories, platform_settings to anon;
grant select on jobs to anon;

-- 認証済みユーザー (行制御はRLS)
grant select, insert, update on profiles to authenticated;
grant select, insert, update, delete on businesses, worker_profiles to authenticated;
grant select on categories, platform_settings to authenticated;
grant insert, update, delete on categories, platform_settings to authenticated;
grant select, insert, update, delete on jobs, job_applications,
  application_negotiations, contracts, notifications to authenticated;
-- Phase 2 以降で使うテーブルも、RLS前提で最小限付与しておく
grant select, insert, update, delete on work_reports, reviews, review_reports,
  user_reports, favorites, nominations, conversations, messages,
  payout_requests, bank_account_references, disputes to authenticated;
grant select on payment_records, payout_records to authenticated;
grant select, insert on admin_logs to authenticated;

-- ============ 2) 通知: 相手宛 insert を許可 ============
create policy notifications_insert_auth on notifications
  for insert with check (auth.uid() is not null);

-- ============ 3) profiles 特権カラム保護トリガー ============
create or replace function protect_profile_privileged_columns()
returns trigger language plpgsql as $$
begin
  if (new.role is distinct from old.role
      or new.status is distinct from old.status
      or new.identity_status is distinct from old.identity_status
      or new.rating_avg is distinct from old.rating_avg
      or new.review_count is distinct from old.review_count
      or new.completed_count is distinct from old.completed_count
      or new.identity_document_ref is distinct from old.identity_document_ref)
     and not is_admin() then
    raise exception 'privileged profile columns can only be changed by admin';
  end if;
  return new;
end; $$;

drop trigger if exists profiles_protect_privileged on profiles;
create trigger profiles_protect_privileged
  before update on profiles
  for each row execute function protect_profile_privileged_columns();

-- ============ 4) サインアップ時の profiles 自動作成 ============
create or replace function handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  r user_role;
begin
  r := case when meta->>'role' in ('worker','client')
            then (meta->>'role')::user_role else 'worker'::user_role end;
  insert into profiles (id, email, nickname, role, phone, terms_agreed_at, terms_version)
  values (
    new.id,
    new.email,
    coalesce(nullif(meta->>'nickname',''), split_part(new.email,'@',1)),
    r,
    nullif(meta->>'phone',''),
    case when (meta->>'terms_agreed') = 'true' then now() else null end,
    nullif(meta->>'terms_version','')
  )
  on conflict (id) do nothing;
  return new;
end; $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function handle_new_user();
