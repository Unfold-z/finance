-- 測試用：記錄 iPhone 傳來的原始交易資料（正式流程用不到，重建時可略過）
create table if not exists private.applepay_log (
  id bigint generated always as identity primary key,
  raw text,
  created_at timestamptz not null default now()
);

create or replace function public.applepay_raw(p_token text, p_raw text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.check_token(p_token);
  insert into private.applepay_log (raw) values (p_raw);
  return json_build_object('message', '收到：' || left(coalesce(p_raw, '(空的)'), 300));
end;
$$;

grant execute on function public.applepay_raw(text, text) to anon, authenticated;
notify pgrst, 'reload schema';
