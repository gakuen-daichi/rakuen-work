-- 楽縁WORK (RAKUEN WORK) - 003 Phase 2 integration
-- 001_init.sql / 002_app_integration.sql の後に SQL Editor / CLI で実行してください。
--
-- 背景・理由:
--  1) reviews には SELECT / INSERT ポリシーしかなく、UPDATE ができない。
--     そのため「双方投稿完了 or 期限経過で is_published を true にする」
--     「管理者が不適切レビューを非表示にする」がアプリから実行できない。
--     → 本人 (自分のレビュー) と管理者に限定した UPDATE ポリシーを追加する。
--        公開フラグの一括切替は 3) の security definer 関数が担う。
--  2) reviews の INSERT ポリシーは reviewer_id = auth.uid() のみで、
--     契約当事者以外でも任意の reviewee へ投稿できてしまう。
--     → 契約の当事者同士であることを必須にするポリシーに差し替える。
--  3) 口コミの公開判定 (双方投稿完了 / 完了確認から14日経過) と、
--     プロフィール評価 (rating_avg / review_count) の反映を DB 側で担保する。
--     profiles の評価カラムは 002 の特権保護トリガーで一般ユーザーが
--     変更できないため、統計再計算は security definer 関数＋トリガーで行い、
--     保護トリガーは「統計再計算中」のセッションフラグだけを例外とする。
--  4) messages は既読更新 (相手のメッセージの read_at を入れる) が
--     既存ポリシーの WITH CHECK (sender_id = auth.uid()) で弾かれる。
--     → 会話当事者に UPDATE を許可するポリシーを追加する。
--        (Phase 2 では本文編集も技術的には可能になる。改ざん対策は
--         本番前に「read_at のみ変更可」のトリガーで絞ること)
--  5) work_reports は 1契約1レコード、conversations は 1契約1会話に
--     統一する (アプリ側の重複作成を DB でも防ぐ)。

-- ============ 1) reviews UPDATE ポリシー (本人 / 管理者) ============
create policy reviews_update_own on reviews
  for update using (reviewer_id = auth.uid() or is_admin())
  with check (reviewer_id = auth.uid() or is_admin());

-- ============ 2) reviews INSERT を契約当事者同士に限定 ============
drop policy if exists reviews_insert on reviews;
create policy reviews_insert_party on reviews
  for insert with check (
    reviewer_id = auth.uid()
    and exists (
      select 1 from contracts c
      where c.id = contract_id
        and ((c.client_id = auth.uid() and reviewee_id = c.worker_id)
          or (c.worker_id = auth.uid() and reviewee_id = c.client_id))
    )
  );

-- ============ 3) 口コミ公開判定 + 評価統計の反映 ============
-- 3-a) 特権保護トリガーに統計再計算だけの例外を追加
create or replace function protect_profile_privileged_columns()
returns trigger language plpgsql as $$
begin
  -- 統計再計算関数 (security definer) が立てるトランザクション内フラグ
  if current_setting('app.allow_privileged', true) = 'on' then
    return new;
  end if;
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

-- 3-b) 評価統計の再計算 (公開済みレビューのみ集計)
create or replace function recompute_profile_rating(pid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.allow_privileged', 'on', true);
  update profiles p set
    rating_avg = coalesce((select round(avg(rating)::numeric, 2)
                             from reviews where reviewee_id = pid and is_published), 0),
    review_count = (select count(*) from reviews
                     where reviewee_id = pid and is_published)
  where p.id = pid;
end; $$;

-- 3-c) 仕事完了件数の再計算 (報酬確定した work_reports を数える)
create or replace function recompute_profile_completed(pid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.allow_privileged', 'on', true);
  update profiles p set
    completed_count = (select count(*)
                         from work_reports w
                         join contracts c on c.id = w.contract_id
                        where c.worker_id = pid
                          and w.status in ('confirmed','auto_confirmed'))
  where p.id = pid;
end; $$;

-- 3-d) トリガー: レビュー公開時に評価を反映 / 報酬確定時に完了件数を反映
create or replace function trg_reviews_stats()
returns trigger language plpgsql as $$
begin
  if (tg_op = 'INSERT' and new.is_published)
     or (tg_op = 'UPDATE' and new.is_published is distinct from old.is_published) then
    perform recompute_profile_rating(new.reviewee_id);
    if tg_op = 'UPDATE' and old.reviewee_id is distinct from new.reviewee_id then
      perform recompute_profile_rating(old.reviewee_id);
    end if;
  end if;
  return new;
end; $$;
drop trigger if exists reviews_stats on reviews;
create trigger reviews_stats
  after insert or update of is_published, reviewee_id on reviews
  for each row execute function trg_reviews_stats();

create or replace function trg_work_reports_stats()
returns trigger language plpgsql as $$
declare wid uuid;
begin
  select worker_id into wid from contracts where id = new.contract_id;
  if wid is not null then
    perform recompute_profile_completed(wid);
  end if;
  return new;
end; $$;
drop trigger if exists work_reports_stats on work_reports;
create trigger work_reports_stats
  after insert or update of status on work_reports
  for each row execute function trg_work_reports_stats();

-- 3-e) 公開期限が来たレビューを公開する (アプリが画面表示時に呼ぶ)
--  公開条件: 同じ契約のレビューが2件揃った (双方投稿完了)
--            または 報酬確定 (完了確認) から14日が経過した
create or replace function publish_due_reviews()
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update reviews r set is_published = true
  where not r.is_published
    and (
      (select count(*) from reviews r2 where r2.contract_id = r.contract_id) >= 2
      or exists (
        select 1 from work_reports w
        where w.contract_id = r.contract_id
          and coalesce(w.client_confirmed_at, w.auto_confirm_at, w.completed_at) is not null
          and coalesce(w.client_confirmed_at, w.auto_confirm_at, w.completed_at)
              + interval '14 days' < now()
      )
    );
  get diagnostics n = row_count;
  return n;
end; $$;
grant execute on function publish_due_reviews() to authenticated;

-- ============ 4) messages: 会話当事者の UPDATE (既読) を許可 ============
create policy messages_update_party on messages
  for update using (
    is_admin() or exists (select 1 from conversations c
      where c.id = conversation_id
        and (c.client_id = auth.uid() or c.worker_id = auth.uid()))
  )
  with check (
    is_admin() or exists (select 1 from conversations c
      where c.id = conversation_id
        and (c.client_id = auth.uid() or c.worker_id = auth.uid()))
  );

-- ============ 5) 1契約1レコードの保証 ============
create unique index if not exists work_reports_contract_unique
  on work_reports(contract_id);
create unique index if not exists conversations_contract_unique
  on conversations(contract_id) where contract_id is not null;
