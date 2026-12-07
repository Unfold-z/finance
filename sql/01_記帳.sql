-- =====================================================
-- 記帳系統 第一期：記帳資料表 + 給 iPhone 捷徑呼叫的 API
-- 使用方式：Supabase 後台 → SQL Editor → 貼上全部 → Run
-- =====================================================

-- 1) 私密 schema：放捷徑用的密碼（不會透過 API 對外公開）
create schema if not exists private;

create table if not exists private.app_secret (
  id    int  primary key default 1 check (id = 1),
  token text not null default replace(gen_random_uuid()::text, '-', '')
);
insert into private.app_secret (id) values (1) on conflict do nothing;


-- 2) 記帳資料表
create table if not exists public.transactions (
  id          bigint generated always as identity primary key,
  occurred_at timestamptz not null default now(),          -- 記帳時間（自動帶入）
  type        text not null default 'expense'
              check (type in ('expense', 'income')),         -- 支出 / 收入
  amount      numeric(12,2) not null check (amount > 0),     -- 金額
  category    text not null,                                 -- 分類
  note        text,                                          -- 備註
  source      text not null default 'shortcut',              -- 來源（捷徑 / 網頁）
  created_at  timestamptz not null default now()
);
create index if not exists transactions_occurred_at_idx
  on public.transactions (occurred_at desc);

-- 開啟 RLS 且不開任何權限：外部無法直接讀寫這張表，只能透過下面的函式
alter table public.transactions enable row level security;


-- 3) 新增一筆（捷徑呼叫這個）
create or replace function public.add_transaction(
  p_token    text,
  p_amount   numeric,
  p_category text,
  p_note     text default null,
  p_type     text default 'expense'
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cat         text;
  v_id          bigint;
  v_month_total numeric;
  v_month_start timestamptz;
begin
  if p_token is distinct from (select token from private.app_secret where id = 1) then
    raise exception '密碼錯誤' using errcode = '28000';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception '金額要大於 0';
  end if;

  -- 去掉分類前面的 emoji，例如「☕️ 餐費」→「餐費」
  v_cat := btrim(regexp_replace(coalesce(p_category, ''), '^[^一-龥A-Za-z0-9]+', ''));
  if v_cat = '' then
    raise exception '缺少分類';
  end if;

  insert into public.transactions (amount, category, note, type)
  values (p_amount, v_cat, nullif(btrim(p_note), ''), coalesce(p_type, 'expense'))
  returning id into v_id;

  -- 本月（台灣時間）累計支出
  v_month_start := date_trunc('month', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei';
  select coalesce(sum(amount), 0) into v_month_total
  from public.transactions
  where type = 'expense' and occurred_at >= v_month_start;

  return json_build_object(
    'id', v_id,
    'category', v_cat,
    'amount', p_amount,
    'month_total', v_month_total,
    'message', format('已記 %s $%s｜本月支出 $%s',
                      v_cat,
                      trim(to_char(p_amount, 'FM999,999,990')),
                      trim(to_char(v_month_total, 'FM999,999,990')))
  );
end;
$$;


-- 4) 刪除最後一筆（記錯時用，可以另外做一個「刪除上一筆」捷徑）
create or replace function public.undo_last(p_token text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cat    text;
  v_amount numeric;
begin
  if p_token is distinct from (select token from private.app_secret where id = 1) then
    raise exception '密碼錯誤' using errcode = '28000';
  end if;

  delete from public.transactions
  where id = (select max(id) from public.transactions)
  returning category, amount into v_cat, v_amount;

  if v_cat is null then
    return json_build_object('message', '沒有可以刪除的紀錄');
  end if;
  return json_build_object(
    'message', format('已刪除 %s $%s', v_cat, trim(to_char(v_amount, 'FM999,999,990')))
  );
end;
$$;


-- 5) 權限：只開放執行這兩個函式
revoke all on function public.add_transaction(text, numeric, text, text, text) from public;
revoke all on function public.undo_last(text) from public;
grant execute on function public.add_transaction(text, numeric, text, text, text) to anon, authenticated;
grant execute on function public.undo_last(text) to anon, authenticated;


-- 6) 顯示捷徑要用的密碼（複製起來，等一下填進捷徑）
select token as "捷徑密碼" from private.app_secret;
