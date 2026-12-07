-- =====================================================
-- 第四期補充：Apple Pay 簡化版
-- 不認得的商家先記成「未分類」，在網頁改分類後自動記住這家店
-- 使用方式：Supabase 後台 → SQL Editor → 貼上全部 → Run
-- =====================================================

alter table public.transactions add column if not exists merchant text;

insert into public.categories (name, type, icon, sort_order, hidden)
values ('未分類', 'expense', '❓', 999, true)
on conflict (name) do nothing;

-- Apple Pay：一次呼叫就記好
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
  v_m   text    := nullif(btrim(coalesce(p_merchant, '')), '');
  v_cat text;
  v_res json;
  v_id  bigint;
begin
  perform private.check_token(p_token);
  if v_amt is null or v_amt <= 0 then
    raise exception '讀不到金額：%', p_amount;
  end if;

  if nullif(btrim(p_category), '') is not null then
    v_cat := private.ensure_category(p_category, 'expense');
  elsif v_m is not null then
    select r.category into v_cat
    from public.merchant_rules r
    where position(lower(r.pattern) in lower(v_m)) > 0
    order by length(r.pattern) desc
    limit 1;
  end if;

  v_res := public.add_transaction(
    p_token, v_amt, coalesce(v_cat, '未分類'),
    nullif(concat_ws('・', v_m, nullif(btrim(p_card), '')), ''),
    'expense', null, 'applepay'
  );
  v_id := (v_res ->> 'id')::bigint;
  update public.transactions set merchant = v_m where id = v_id;

  if v_cat is null then
    return json_build_object('status', 'unknown', 'message',
      format('已記 %s %s（未分類）｜打開記帳網頁點這筆選分類，下次這家店會自動分類',
             coalesce(v_m, 'Apple Pay'), private.money(v_amt)));
  end if;
  return json_build_object('status', 'done', 'message',
    (v_res ->> 'message') || coalesce('｜' || v_m, ''));
end;
$$;

-- 網頁改分類時：如果是 Apple Pay 的紀錄，順便記住這家店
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
  v_m   text;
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
  where id = p_id
  returning merchant into v_m;
  if not found then
    raise exception '找不到這筆資料';
  end if;

  if v_m is not null and v_cat <> '未分類' then
    insert into public.merchant_rules (pattern, category) values (v_m, v_cat)
    on conflict (pattern) do update set category = excluded.category;
  end if;
  return json_build_object('ok', true);
end;
$$;

grant execute on function public.applepay(text, text, text, text, text) to anon, authenticated;
grant execute on function public.update_transaction(text, bigint, numeric, text, text, timestamptz, text) to anon, authenticated;
notify pgrst, 'reload schema';
