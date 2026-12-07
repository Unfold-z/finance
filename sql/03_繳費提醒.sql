-- =====================================================
-- 記帳系統 第三期：繳費提醒
-- 使用方式：Supabase 後台 → SQL Editor → 貼上全部 → Run
-- =====================================================

-- ---------- 共用：台灣時間的今天 ----------
create or replace function private.today()
returns date
language sql
stable
set search_path = ''
as $$ select (now() at time zone 'Asia/Taipei')::date $$;

-- ---------- 共用：加 N 個月，保持同一天（遇到小月取月底） ----------
create or replace function private.add_months(p_date date, p_months int, p_anchor int)
returns date
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_base date := (date_trunc('month', p_date) + make_interval(months => p_months))::date;
  v_last int  := extract(day from (v_base + interval '1 month - 1 day'))::int;
begin
  return v_base + (least(p_anchor, v_last) - 1);
end;
$$;


-- ---------- 帳單 ----------
create table if not exists public.bills (
  id              bigint generated always as identity primary key,
  name            text not null,
  icon            text not null default '🧾',
  amount          numeric(12,2),                      -- 預估或固定金額（可空）
  interval_months int  not null default 1 check (interval_months between 1 and 24),
  due_day         int  not null check (due_day between 1 and 31),
  next_due        date not null,                      -- 下次到期日
  record_expense  boolean not null default true,      -- 繳費時要不要記成支出
  category        text references public.categories(name) on update cascade,
  auto_pay        boolean not null default false,     -- 自動扣款：到期自動標記已繳
  note            text,
  active          boolean not null default true,
  created_at      timestamptz not null default now()
);
alter table public.bills enable row level security;

-- ---------- 繳費紀錄 ----------
create table if not exists public.bill_payments (
  id             bigint generated always as identity primary key,
  bill_id        bigint not null references public.bills(id) on delete cascade,
  due_date       date not null,
  paid_at        timestamptz not null default now(),
  amount         numeric(12,2),
  transaction_id bigint references public.transactions(id) on delete set null,
  auto           boolean not null default false
);
alter table public.bill_payments enable row level security;
create index if not exists bill_payments_bill_idx on public.bill_payments (bill_id, due_date desc);


-- ---------- 預設帳單（照你提醒事項裡的，只有第一次會建立） ----------
insert into public.categories (name, type, icon, sort_order)
values ('瓦斯費', 'expense', '🔥', 17)
on conflict (name) do nothing;

insert into public.bills (name, icon, amount, interval_months, due_day, next_due, record_expense, category, auto_pay)
select * from (values
  ('大戶繳款',     '💳', null::numeric, 1,  2, date '2026-12-02', false, null::text,  false),
  ('Costco 卡繳款', '💳', null,          1,  9, date '2026-12-09', false, null,        false),
  ('Cube 卡繳款',   '💳', null,          1, 17, date '2026-12-17', false, null,        false),
  ('網路費',       '🌐', 1100,          1, 20, date '2026-12-20', true,  '電信網路', true),
  ('水費',         '🚰', null,          2, 21, date '2026-12-21', true,  '水費',     false),
  ('電費',         '🔌', null,          2, 26, date '2026-12-26', true,  '電費',     false),
  ('管理費',       '🏢', 4622,          2, 28, date '2026-12-28', true,  '住房',     false),
  ('天然氣費',     '🔥', null,          2,  6, date '2027-02-06', true,  '瓦斯費',   false)
) v
where not exists (select 1 from public.bills);


-- ---------- 內部：繳一期 ----------
create or replace function private.pay_bill_internal(
  p_bill_id bigint, p_amount numeric, p_paid_at timestamptz, p_auto boolean
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  b      public.bills;
  v_amt  numeric;
  v_cat  text;
  v_tx   bigint;
  v_next date;
begin
  select * into b from public.bills where id = p_bill_id and active for update;
  if not found then
    raise exception '找不到這筆帳單';
  end if;

  v_amt := coalesce(p_amount, b.amount);
  if b.record_expense then
    if v_amt is null or v_amt <= 0 then
      raise exception '請輸入這期的金額';
    end if;
    v_cat := private.ensure_category(coalesce(b.category, b.name), 'expense');
    insert into public.transactions (amount, category, note, type, occurred_at, source)
    values (v_amt, v_cat, b.name || '（' || to_char(b.next_due, 'FMMM/FMDD') || ' 期）', 'expense',
            coalesce(p_paid_at, now()), case when p_auto then 'autopay' else 'bill' end)
    returning id into v_tx;
  end if;

  insert into public.bill_payments (bill_id, due_date, paid_at, amount, transaction_id, auto)
  values (b.id, b.next_due, coalesce(p_paid_at, now()), v_amt, v_tx, p_auto);

  v_next := private.add_months(b.next_due, b.interval_months, b.due_day);
  update public.bills
  set next_due = v_next,
      amount   = case when v_amt > 0 then v_amt else amount end
  where id = b.id;

  return json_build_object('ok', true, 'recorded', v_tx is not null, 'next_due', v_next,
    'message', b.name || ' 已繳' || case when v_tx is not null then '，已記一筆支出' else '' end
               || '｜下次 ' || to_char(v_next, 'FMMM/FMDD'));
end;
$$;

-- ---------- 內部：處理到期的自動扣款 ----------
create or replace function private.process_autopay()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  r record;
  n int := 0;
begin
  loop
    select id, next_due into r
    from public.bills
    where active and auto_pay and next_due <= private.today()
      and (not record_expense or amount > 0)
    order by next_due
    limit 1;
    exit when not found or n >= 200;
    perform private.pay_bill_internal(r.id, null, (r.next_due + time '09:00') at time zone 'Asia/Taipei', true);
    n := n + 1;
  end loop;
  return n;
end;
$$;

revoke all on function private.today() from public;
revoke all on function private.add_months(date, int, int) from public;
revoke all on function private.pay_bill_internal(bigint, numeric, timestamptz, boolean) from public;
revoke all on function private.process_autopay() from public;


-- ---------- 網頁用：帳單清單（含最近 6 期紀錄） ----------
create or replace function public.list_bills(p_token text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  perform private.process_autopay();
  return coalesce((
    select json_agg(json_build_object(
      'id', b.id, 'name', b.name, 'icon', b.icon, 'amount', b.amount,
      'interval_months', b.interval_months, 'next_due', b.next_due,
      'days_left', b.next_due - private.today(),
      'record_expense', b.record_expense, 'category', b.category,
      'auto_pay', b.auto_pay, 'note', b.note,
      'history', coalesce((
        select json_agg(json_build_object('due_date', p.due_date, 'paid_at', p.paid_at,
                                          'amount', p.amount, 'auto', p.auto)
                        order by p.due_date desc)
        from (select * from public.bill_payments x where x.bill_id = b.id
              order by x.due_date desc limit 6) p
      ), '[]'::json)
    ) order by b.next_due, b.id)
    from public.bills b
    where b.active
  ), '[]'::json);
end;
$$;

-- ---------- 網頁用：新增 / 修改帳單 ----------
create or replace function public.save_bill(
  p_token           text,
  p_name            text,
  p_next_due        date,
  p_interval_months int     default 1,
  p_amount          numeric default null,
  p_icon            text    default null,
  p_record_expense  boolean default true,
  p_category        text    default null,
  p_auto_pay        boolean default false,
  p_note            text    default null,
  p_id              bigint  default null
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(coalesce(p_name, ''));
  v_cat  text;
  v_amt  numeric := case when p_amount > 0 then p_amount end;
  v_id   bigint := p_id;
begin
  perform private.check_token(p_token);
  if v_name = '' then raise exception '請輸入帳單名稱'; end if;
  if p_next_due is null then raise exception '請選下次到期日'; end if;
  if coalesce(p_auto_pay, false) and coalesce(p_record_expense, true) and v_amt is null then
    raise exception '自動扣款又要記支出，需要填金額';
  end if;
  if coalesce(p_record_expense, true) then
    v_cat := private.ensure_category(coalesce(nullif(btrim(p_category), ''), v_name), 'expense');
  end if;

  if v_id is null then
    insert into public.bills (name, icon, amount, interval_months, due_day, next_due,
                              record_expense, category, auto_pay, note)
    values (v_name, coalesce(nullif(btrim(p_icon), ''), '🧾'), v_amt, coalesce(p_interval_months, 1),
            extract(day from p_next_due)::int, p_next_due, coalesce(p_record_expense, true), v_cat,
            coalesce(p_auto_pay, false), nullif(btrim(p_note), ''))
    returning id into v_id;
  else
    update public.bills
    set name = v_name,
        icon = coalesce(nullif(btrim(p_icon), ''), icon),
        amount = v_amt,
        interval_months = coalesce(p_interval_months, interval_months),
        due_day = extract(day from p_next_due)::int,
        next_due = p_next_due,
        record_expense = coalesce(p_record_expense, record_expense),
        category = v_cat,
        auto_pay = coalesce(p_auto_pay, auto_pay),
        note = nullif(btrim(p_note), '')
    where id = v_id and active;
    if not found then raise exception '找不到這筆帳單'; end if;
  end if;
  return json_build_object('ok', true, 'id', v_id);
end;
$$;

-- ---------- 網頁用：刪除帳單（保留繳費紀錄） ----------
create or replace function public.delete_bill(p_token text, p_id bigint)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  update public.bills set active = false where id = p_id;
  if not found then raise exception '找不到這筆帳單'; end if;
  return json_build_object('ok', true);
end;
$$;

-- ---------- 網頁用：按「已繳」 ----------
create or replace function public.pay_bill(
  p_token text, p_bill_id bigint, p_amount numeric default null, p_paid_at timestamptz default null
)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  return private.pay_bill_internal(p_bill_id, case when p_amount > 0 then p_amount end, p_paid_at, false);
end;
$$;

-- ---------- 網頁用：復原上一次繳費（按錯時用） ----------
create or replace function public.undo_bill_payment(p_token text, p_bill_id bigint)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  p public.bill_payments;
begin
  perform private.check_token(p_token);
  select * into p from public.bill_payments
  where bill_id = p_bill_id order by due_date desc, id desc limit 1;
  if not found then raise exception '這筆帳單還沒有繳費紀錄'; end if;

  delete from public.bill_payments where id = p.id;
  if p.transaction_id is not null then
    delete from public.transactions where id = p.transaction_id;
  end if;
  update public.bills set next_due = p.due_date, due_day = extract(day from p.due_date)::int
  where id = p_bill_id;
  return json_build_object('ok', true);
end;
$$;

-- ---------- 捷徑用：每天檢查快到期的帳單 ----------
create or replace function public.bill_check(p_token text, p_days int default 3)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_msg text;
  v_cnt int;
begin
  perform private.check_token(p_token);
  perform private.process_autopay();

  select string_agg(
           case when d < 0 then '⚠️ ' || name || ' 已逾期 ' || (-d) || ' 天'
                when d = 0 then '今天要繳：' || name
                when d = 1 then '明天要繳：' || name
                else d || ' 天後要繳：' || name end
           || coalesce('（約 $' || trim(to_char(amount, 'FM999,999,990')) || '）', ''),
           E'\n' order by next_due),
         count(*)
  into v_msg, v_cnt
  from (
    select name, amount, next_due, next_due - private.today() as d
    from public.bills
    where active and not auto_pay and next_due <= private.today() + coalesce(p_days, 3)
  ) x;

  return json_build_object('count', v_cnt, 'message', coalesce(v_msg, ''));
end;
$$;


-- ---------- 權限 ----------
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.list_bills(text)',
    'public.save_bill(text, text, date, int, numeric, text, boolean, text, boolean, text, bigint)',
    'public.delete_bill(text, bigint)',
    'public.pay_bill(text, bigint, numeric, timestamptz)',
    'public.undo_bill_payment(text, bigint)',
    'public.bill_check(text, int)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
end;
$$;

notify pgrst, 'reload schema';
