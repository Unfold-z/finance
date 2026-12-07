-- =====================================================
-- 記帳系統 第五期：分類可設定「固定支出」
-- 使用方式：Supabase 後台 → SQL Editor → 貼上全部 → Run
-- =====================================================

alter table public.categories add column if not exists fixed boolean not null default false;

update public.categories set fixed = true
where name in ('住房', '水費', '電費', '瓦斯費', '電信網路', '保險', '稅金');

-- 網頁用：全部分類（多回傳 fixed）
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
      'sort_order', c.sort_order, 'hidden', c.hidden, 'fixed', c.fixed,
      'count', coalesce(u.cnt, 0)
    ) order by c.type, c.sort_order, c.id)
    from public.categories c
    left join (select category, count(*) as cnt from public.transactions group by category) u
      on u.category = c.name
  ), '[]'::json);
end;
$$;

-- 網頁用：新增 / 修改分類（多一個 p_fixed）
drop function if exists public.save_category(text, text, text, text, boolean, bigint);

create or replace function public.save_category(
  p_token  text,
  p_name   text,
  p_icon   text default null,
  p_type   text default null,
  p_hidden boolean default null,
  p_id     bigint default null,
  p_fixed  boolean default null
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
      insert into public.categories (name, type, icon, sort_order, hidden, fixed)
      values (v_name, coalesce(p_type, 'expense'), coalesce(nullif(btrim(p_icon), ''), '🏷️'),
              (select coalesce(max(sort_order), 0) + 1 from public.categories),
              coalesce(p_hidden, false), coalesce(p_fixed, false))
      returning id into v_id;
    else
      update public.categories
      set name   = v_name,
          icon   = coalesce(nullif(btrim(p_icon), ''), icon),
          type   = coalesce(p_type, type),
          hidden = coalesce(p_hidden, hidden),
          fixed  = coalesce(p_fixed, fixed)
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

revoke all on function public.save_category(text, text, text, text, boolean, bigint, boolean) from public;
grant execute on function public.save_category(text, text, text, text, boolean, bigint, boolean) to anon, authenticated;
grant execute on function public.list_categories(text) to anon, authenticated;

notify pgrst, 'reload schema';
