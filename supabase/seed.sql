-- 楽縁WORK サンプル案件シード
-- 使い方:
--  1) アプリ (index.html) からテスト依頼主 client@test.jp を「無料登録 (依頼主)」で作成する
--     ※ 任意で client2@test.jp (依頼主) も作成すると、2件はそちらに割り当てます
--  2) Supabase ダッシュボードの SQL Editor で 001 → 002 を実行済みであることを確認する
--  3) この seed.sql を SQL Editor で実行する
-- jobs.client_id は auth ユーザーの UUID が必要なため、メールアドレスから
-- profiles を引いて投入します。対象ユーザーがいない案件はスキップし、NOTICE を出します。
-- 日付は実行日から見た未来日で計算します。

do $$
declare
  c1 uuid; c2 uuid;
begin
  select id into c1 from profiles where email = 'client@test.jp';
  select id into c2 from profiles where email = 'client2@test.jp';
  if c1 is null then
    raise notice 'client@test.jp のプロフィールが無いため、サンプル案件を投入できません。先にアプリから依頼主として登録してください。';
    return;
  end if;
  if c2 is null then c2 := c1; end if;

  insert into jobs (client_id, category_id, title, description, work_place, meeting_place,
    work_date, start_time, end_time, break_minutes, reward_amount, reward_type, tax_included,
    capacity, application_deadline, required_qualifications, experience_requirement,
    clothing, required_tools, vehicle_required, beginner_ok, is_single,
    transport_fee, parking, notes, cancel_policy, status)
  values
  (c1, 'water', '水質調査のサンプル回収サポート（堺市）',
   '堺市内の施設を巡回し、水質調査用のサンプル回収と記録票の記入をお願いします。先輩スタッフの手順書に沿って作業します。',
   '大阪府堺市堺区', '堺市内の集合地点（採用後に詳細共有）',
   current_date + 4, '09:00', '16:00', 60, 11000, 'daily', true,
   1, current_date + 3, '特になし', '未経験歓迎',
   '動きやすい服装', '不要（現場で貸与）', false, true, true,
   '実費支給（上限あり）', '近隣コインパーキングあり',
   '開始10分前に集合してください。', '前日までの連絡はキャンセル可。当日キャンセルは運営へご相談ください。', 'published'),
  (c2, 'cleaning', 'マンション共用部の定期清掃',
   'マンションのエントランス・廊下・ゴミ置き場の清掃です。道具は現場にあります。',
   '大阪府大阪市住吉区', '現地集合',
   current_date + 3, '08:00', '12:00', 0, 5500, 'fixed', true,
   1, current_date + 2, '特になし', '未経験歓迎',
   '動きやすい服装', '不要（現場で貸与）', false, true, true,
   '実費支給（上限あり）', 'なし',
   '開始10分前に集合してください。', '前日までの連絡はキャンセル可。当日キャンセルは運営へご相談ください。', 'published'),
  (c1, 'inspection', '設備点検の目視確認・写真記録補助',
   '受水槽・設備の目視点検に同行し、チェックリスト記入と写真記録を補助していただきます。資格不要、未経験歓迎。',
   '大阪府大阪市', '現地集合',
   current_date + 6, '09:30', '15:30', 60, 10000, 'daily', true,
   1, current_date + 5, '特になし', '未経験歓迎',
   '動きやすい服装', '不要（現場で貸与）', false, true, true,
   '実費支給（上限あり）', '近隣コインパーキングあり',
   '開始10分前に集合してください。', '前日までの連絡はキャンセル可。当日キャンセルは運営へご相談ください。', 'published'),
  (c2, 'delivery', '軽貨物配送ドライバー補助（短時間）',
   '軽バンでの配送に同行し、荷物の積み下ろしと伝票確認を補助します。車両不要（同乗のみ）。',
   '大阪府東大阪市', '営業所集合',
   current_date + 5, '13:00', '18:00', 0, 1200, 'hourly', true,
   1, current_date + 4, '特になし', '未経験歓迎',
   '動きやすい服装', '不要', false, true, true,
   '実費支給（上限あり）', '営業所駐車場あり',
   '開始10分前に集合してください。', '前日までの連絡はキャンセル可。当日キャンセルは運営へご相談ください。', 'published'),
  (c1, 'lightwork', '倉庫内 軽作業（仕分け・梱包）',
   '倉庫内で商品の仕分けと梱包を行う軽作業です。単発・未経験歓迎。',
   '大阪府堺市北区', '現地集合',
   current_date + 2, '10:00', '17:00', 60, 9500, 'daily', true,
   2, current_date + 1, '特になし', '未経験歓迎',
   '動きやすい服装', '不要（現場で貸与）', false, true, true,
   '実費支給（上限あり）', '近隣コインパーキングあり',
   '開始10分前に集合してください。', '前日までの連絡はキャンセル可。当日キャンセルは運営へご相談ください。', 'published');
  raise notice 'サンプル案件を投入しました (client=%, client2=%)', c1, c2;
end $$;
