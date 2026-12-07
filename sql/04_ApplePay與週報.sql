-- =====================================================
-- 記帳系統 第四期：Apple Pay 自動記帳 + 每週摘要
-- 使用方式：Supabase 後台 → SQL Editor → 貼上全部 → Run
-- =====================================================

-- ---------- 商家 → 分類 對應（Apple Pay 用） ----------
create table if not exists public.merchant_rules (
  id         bigint generated always as identity primary key,
  pattern    text not null unique,      -- 商家名稱或關鍵字，例如「全家」
  category   text not null references public.categories(name) on update cascade on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.merchant_rules enable row level security;

-- 共用：從「NT$1,234.00」這類文字取出數字
create or replace function private.parse_amount(p text)
returns numeric
language sql
immutable
set search_path = ''
as $$ select nullif(regexp_replace(coalesce(p, ''), '[^0-9.]', '', 'g'), '')::numeric $$;
revoke all on function private.parse_amount(text) from public;

-- 共用：金額格式
create or replace function private.money(p numeric)
returns text
language sql
immutable
set search_path = ''
as $$ select '$' || trim(to_char(coalesce(p, 0), 'FM999,999,990')) $$;
revoke all on function private.money(numeric) from public;


-- ---------- 捷徑用：Apple Pay 刷卡 ----------
-- 沒帶分類：認得商家就直接記，不認得就回傳 status = ask 和分類清單
-- 有帶分類：直接記，並記住這家商家的分類
create or replace function public.applepay(
  p_token    text,
  p_amount   text,
  p_merchant text default null,
  p_card     text default null,
  p_category text default null
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_amt numeric := private.parse_amount(p_amount);
  v_m   text    := btrim(coalesce(p_merchant, ''));
  v_cat text;
  v_res json;
begin
  perform private.check_token(p_token);
  if v_amt is null or v_amt <= 0 then
    raise exception '讀不到金額：%', p_amount;
  end if;

  if nullif(btrim(p_category), '') is not null then
    v_cat := private.ensure_category(p_category, 'expense');
    if v_m <> '' then
      insert into public.merchant_rules (pattern, category) values (v_m, v_cat)
      on conflict (pattern) do update set category = excluded.category;
    end if;
  else
    select r.category into v_cat
    from public.merchant_rules r
    where v_m <> '' and position(lower(r.pattern) in lower(v_m)) > 0
    order by length(r.pattern) desc
    limit 1;

    if v_cat is null then
      return json_build_object(
        'status', 'ask',
        'list', public.shortcut_categories(p_token) -> 'list',
        'message', format('%s %s，選一個分類', coalesce(nullif(v_m, ''), 'Apple Pay'), private.money(v_amt))
      );
    end if;
  end if;

  v_res := public.add_transaction(
    p_token, v_amt, v_cat,
    nullif(concat_ws('・', nullif(v_m, ''), nullif(btrim(p_card), '')), ''),
    'expense', null, 'applepay'
  );
  return json_build_object('status', 'done', 'category', v_cat, 'message', v_res ->> 'message');
end;
$$;


-- ---------- 網頁用：商家對應 列表 / 修改 / 刪除 ----------
create or replace function public.list_merchant_rules(p_token text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  return coalesce((
    select json_agg(json_build_object('id', id, 'pattern', pattern, 'category', category) order by pattern)
    from public.merchant_rules
  ), '[]'::json);
end;
$$;

create or replace function public.save_merchant_rule(
  p_token text, p_pattern text, p_category text, p_id bigint default null
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_p   text := btrim(coalesce(p_pattern, ''));
  v_cat text;
begin
  perform private.check_token(p_token);
  if v_p = '' then raise exception '請輸入商家名稱或關鍵字'; end if;
  v_cat := private.ensure_category(p_category, 'expense');
  begin
    if p_id is null then
      insert into public.merchant_rules (pattern, category) values (v_p, v_cat);
    else
      update public.merchant_rules set pattern = v_p, category = v_cat where id = p_id;
      if not found then raise exception '找不到這個對應'; end if;
    end if;
  exception when unique_violation then
    raise exception '「%」已經有對應了', v_p;
  end;
  return json_build_object('ok', true);
end;
$$;

create or replace function public.delete_merchant_rule(p_token text, p_id bigint)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  delete from public.merchant_rules where id = p_id;
  return json_build_object('ok', true);
end;
$$;


-- ---------- 捷徑用：每週摘要（週一到今天，台灣時間） ----------
create or replace function public.week_summary(p_token text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today     date := private.today();
  v_start     date := v_today - (extract(isodow from v_today)::int - 1);
  v_from      timestamptz := v_start::timestamp at time zone 'Asia/Taipei';
  v_prev_from timestamptz := (v_start - 7)::timestamp at time zone 'Asia/Taipei';
  v_total     numeric;
  v_cnt       int;
  v_prev      numeric;
  v_top       text;
  v_msg       text;
begin
  perform private.check_token(p_token);

  select coalesce(sum(amount), 0), count(*) into v_total, v_cnt
  from public.transactions where type = 'expense' and occurred_at >= v_from;

  select coalesce(sum(amount), 0) into v_prev
  from public.transactions where type = 'expense' and occurred_at >= v_prev_from and occurred_at < v_from;

  select string_agg(category || ' ' || private.money(s), '、' order by s desc) into v_top
  from (
    select category, sum(amount) as s from public.transactions
    where type = 'expense' and occurred_at >= v_from
    group by category order by s desc limit 3
  ) t;

  v_msg := format('本週（%s–%s）花了 %s，共 %s 筆',
                  to_char(v_start, 'FMMM/FMDD'), to_char(v_today, 'FMMM/FMDD'), private.money(v_total), v_cnt);
  if v_top is not null then
    v_msg := v_msg || E'\n最多：' || v_top;
  end if;
  if v_prev > 0 then
    v_msg := v_msg || E'\n上週整週 ' || private.money(v_prev)
             || case when v_total <= v_prev then '，這週少 ' || private.money(v_prev - v_total)
                     else '，這週多 ' || private.money(v_total - v_prev) end;
  end if;

  return json_build_object('message', v_msg, 'total', v_total, 'count', v_cnt);
end;
$$;


-- ---------- 權限 ----------
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.applepay(text, text, text, text, text)',
    'public.list_merchant_rules(text)',
    'public.save_merchant_rule(text, text, text, bigint)',
    'public.delete_merchant_rule(text, bigint)',
    'public.week_summary(text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
end;
$$;

notify pgrst, 'reload schema';
