-- =====================================================
-- 記帳系統 第二期：分類管理 + 給手機網頁用的 API
-- 使用方式：Supabase 後台 → SQL Editor → 貼上全部 → Run
-- 執行後舊的捷徑照常可用；要改成「自動同步分類」再照步驟改捷徑
-- =====================================================

-- ---------- 共用：檢查密碼 ----------
create or replace function private.check_token(p_token text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_token is distinct from (select token from private.app_secret where id = 1) then
    raise exception '密碼錯誤' using errcode = '28000';
  end if;
end;
$$;
revoke all on function private.check_token(text) from public;


-- ---------- 分類表 ----------
create table if not exists public.categories (
  id         bigint generated always as identity primary key,
  name       text not null unique,
  type       text not null default 'expense' check (type in ('expense', 'income')),
  icon       text not null default '🏷️',
  sort_order int  not null default 0,
  hidden     boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.categories enable row level security;

-- 預設分類（照你原本捷徑的順序）
insert into public.categories (name, type, icon, sort_order) values
  ('餐費','expense','☕',1),  ('貓貓','expense','🐱',2),  ('蛇蛇','expense','🐍',3),
  ('交通','expense','🚗',4),  ('雜費','expense','📦',5),  ('飲料','expense','🥤',6),
  ('治裝','expense','👔',7),  ('住房','expense','🏠',8),  ('學費','expense','🎒',9),
  ('娛樂','expense','🎮',10), ('醫療','expense','💊',11), ('電信網路','expense','📱',12),
  ('水費','expense','🚰',13), ('電費','expense','🔌',14), ('保險','expense','🛡️',15),
  ('稅金','expense','💰',16),
  ('薪資','income','💼',101), ('獎金','income','🎁',102), ('投資收益','income','📈',103),
  ('其他收入','income','💵',104)
on conflict (name) do nothing;

-- 已經記過、但不在預設清單裡的分類，也一併加入
insert into public.categories (name, type, sort_order)
select distinct t.category, t.type, 50 from public.transactions t
on conflict (name) do nothing;

-- 紀錄的分類綁定分類表：分類改名時，舊紀錄自動跟著改
alter table public.transactions drop constraint if exists transactions_category_fkey;
alter table public.transactions
  add constraint transactions_category_fkey
  foreign key (category) references public.categories(name) on update cascade;
create index if not exists transactions_category_idx on public.transactions (category);


-- ---------- 共用：整理分類名稱，不存在就自動建立 ----------
create or replace function private.ensure_category(p_name text, p_type text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(regexp_replace(coalesce(p_name, ''), '^[^一-龥A-Za-z0-9]+', ''));
begin
  if v_name = '' then
    raise exception '缺少分類';
  end if;
  insert into public.categories (name, type, sort_order)
  values (v_name, coalesce(p_type, 'expense'),
          (select coalesce(max(sort_order), 0) + 1 from public.categories))
  on conflict (name) do nothing;
  return v_name;
end;
$$;
revoke all on function private.ensure_category(text, text) from public;


-- ---------- 新增一筆（捷徑、網頁共用） ----------
drop function if exists public.add_transaction(text, numeric, text, text, text);

create or replace function public.add_transaction(
  p_token       text,
  p_amount      numeric,
  p_category    text,
  p_note        text default null,
  p_type        text default 'expense',
  p_occurred_at timestamptz default null,
  p_source      text default 'shortcut'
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
  perform private.check_token(p_token);
  if p_amount is null or p_amount <= 0 then
    raise exception '金額要大於 0';
  end if;
  v_cat := private.ensure_category(p_category, coalesce(p_type, 'expense'));

  insert into public.transactions (amount, category, note, type, occurred_at, source)
  values (p_amount, v_cat, nullif(btrim(p_note), ''), coalesce(p_type, 'expense'),
          coalesce(p_occurred_at, now()), coalesce(p_source, 'shortcut'))
  returning id into v_id;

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


-- ---------- 捷徑用：分類清單（最近 30 天常用的排前面） ----------
create or replace function public.shortcut_categories(p_token text, p_type text default 'expense')
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  return json_build_object('list', coalesce((
    select json_agg(c.icon || ' ' || c.name order by coalesce(u.cnt, 0) desc, c.sort_order, c.id)
    from public.categories c
    left join (
      select category, count(*) as cnt
      from public.transactions
      where occurred_at >= now() - interval '30 days'
      group by category
    ) u on u.category = c.name
    where c.type = coalesce(p_type, 'expense') and not c.hidden
  ), '[]'::json));
end;
$$;


-- ---------- 網頁用：查詢紀錄（台灣時間，含頭含尾） ----------
create or replace function public.list_transactions(p_token text, p_from date, p_to date)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  return coalesce((
    select json_agg(t order by t.occurred_at desc, t.id desc)
    from (
      select id, occurred_at, type, amount, category, note, source
      from public.transactions
      where occurred_at >= (p_from::timestamp at time zone 'Asia/Taipei')
        and occurred_at <  ((p_to + 1)::timestamp at time zone 'Asia/Taipei')
    ) t
  ), '[]'::json);
end;
$$;


-- ---------- 網頁用：全部分類（含使用次數） ----------
drop function if exists public.list_categories(text);
create or replace function public.list_categories(p_token text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  return coalesce((
    select json_agg(json_build_object(
      'id', c.id, 'name', c.name, 'type', c.type, 'icon', c.icon,
      'sort_order', c.sort_order, 'hidden', c.hidden, 'count', coalesce(u.cnt, 0)
    ) order by c.type, c.sort_order, c.id)
    from public.categories c
    left join (select category, count(*) as cnt from public.transactions group by category) u
      on u.category = c.name
  ), '[]'::json);
end;
$$;


-- ---------- 網頁用：修改、刪除紀錄 ----------
create or replace function public.update_transaction(
  p_token       text,
  p_id          bigint,
  p_amount      numeric,
  p_category    text,
  p_note        text default null,
  p_occurred_at timestamptz default null,
  p_type        text default null
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cat text;
begin
  perform private.check_token(p_token);
  if p_amount is null or p_amount <= 0 then
    raise exception '金額要大於 0';
  end if;
  v_cat := private.ensure_category(p_category, coalesce(p_type, 'expense'));

  update public.transactions
  set amount      = p_amount,
      category    = v_cat,
      note        = nullif(btrim(p_note), ''),
      occurred_at = coalesce(p_occurred_at, occurred_at),
      type        = coalesce(p_type, type)
  where id = p_id;
  if not found then
    raise exception '找不到這筆資料';
  end if;
  return json_build_object('ok', true);
end;
$$;

create or replace function public.delete_transaction(p_token text, p_id bigint)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  delete from public.transactions where id = p_id;
  if not found then
    raise exception '找不到這筆資料';
  end if;
  return json_build_object('ok', true);
end;
$$;


-- ---------- 網頁用：新增 / 修改分類（改名會連動舊紀錄） ----------
create or replace function public.save_category(
  p_token  text,
  p_name   text,
  p_icon   text default null,
  p_type   text default null,
  p_hidden boolean default null,
  p_id     bigint default null
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(regexp_replace(coalesce(p_name, ''), '^[^一-龥A-Za-z0-9]+', ''));
  v_id   bigint := p_id;
begin
  perform private.check_token(p_token);
  if v_name = '' then
    raise exception '請輸入分類名稱';
  end if;

  begin
    if v_id is null then
      insert into public.categories (name, type, icon, sort_order, hidden)
      values (v_name, coalesce(p_type, 'expense'), coalesce(nullif(btrim(p_icon), ''), '🏷️'),
              (select coalesce(max(sort_order), 0) + 1 from public.categories),
              coalesce(p_hidden, false))
      returning id into v_id;
    else
      update public.categories
      set name   = v_name,
          icon   = coalesce(nullif(btrim(p_icon), ''), icon),
          type   = coalesce(p_type, type),
          hidden = coalesce(p_hidden, hidden)
      where id = v_id;
      if not found then
        raise exception '找不到這個分類';
      end if;
    end if;
  exception when unique_violation then
    raise exception '已經有「%」這個分類了', v_name;
  end;

  return json_build_object('ok', true, 'id', v_id);
end;
$$;


-- ---------- 網頁用：分類上移 / 下移 ----------
create or replace function public.move_category(p_token text, p_id bigint, p_dir int)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type  text;
  v_pos   int;
  v_other bigint;
begin
  perform private.check_token(p_token);
  select type into v_type from public.categories where id = p_id;
  if v_type is null then
    raise exception '找不到這個分類';
  end if;

  -- 先把同類型的排序重新編號成 1,2,3…
  with o as (
    select id, row_number() over (order by sort_order, id) as rn
    from public.categories where type = v_type
  )
  update public.categories c set sort_order = o.rn from o where c.id = o.id;

  select sort_order into v_pos from public.categories where id = p_id;
  select id into v_other from public.categories
  where type = v_type and sort_order = v_pos + (case when p_dir < 0 then -1 else 1 end);

  if v_other is not null then
    update public.categories set sort_order = v_pos where id = v_other;
    update public.categories set sort_order = v_pos + (case when p_dir < 0 then -1 else 1 end) where id = p_id;
  end if;
  return json_build_object('ok', true);
end;
$$;


-- ---------- 網頁用：刪除分類（有紀錄的只能隱藏） ----------
create or replace function public.delete_category(p_token text, p_id bigint)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text;
  v_cnt  int;
begin
  perform private.check_token(p_token);
  select name into v_name from public.categories where id = p_id;
  if v_name is null then
    raise exception '找不到這個分類';
  end if;
  select count(*) into v_cnt from public.transactions where category = v_name;
  if v_cnt > 0 then
    raise exception '「%」已有 % 筆紀錄，不能刪除，可以改成隱藏', v_name, v_cnt;
  end if;
  delete from public.categories where id = p_id;
  return json_build_object('ok', true);
end;
$$;


-- ---------- 權限：只開放執行這些函式 ----------
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.add_transaction(text, numeric, text, text, text, timestamptz, text)',
    'public.shortcut_categories(text, text)',
    'public.list_transactions(text, date, date)',
    'public.list_categories(text)',
    'public.update_transaction(text, bigint, numeric, text, text, timestamptz, text)',
    'public.delete_transaction(text, bigint)',
    'public.save_category(text, text, text, text, boolean, bigint)',
    'public.move_category(text, bigint, int)',
    'public.delete_category(text, bigint)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
end;
$$;

-- 讓 API 立刻認得新函式
notify pgrst, 'reload schema';
