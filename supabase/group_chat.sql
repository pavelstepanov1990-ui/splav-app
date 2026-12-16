-- Чат в группе.
-- Как применить: Supabase → проект → SQL Editor → New query →
-- вставить весь этот файл → Run. Сначала schema.sql (и остальные файлы).
-- Повторный запуск безопасен.
--
-- Таблица закрыта (RLS без политик): писать и читать можно только через
-- функции ниже, они проверяют код группы и секрет участника.

create table if not exists public.trip_messages (
  id          bigint generated always as identity primary key,
  group_code  text not null references public.trip_groups(code) on delete cascade,
  member_id   text not null,
  client_id   text not null,
  name        text not null,
  body        text not null,
  created_at  timestamptz not null default now(),
  -- Когда человек нажал «Отправить» (без сети это могло быть давно).
  written_at  timestamptz,
  unique (group_code, client_id)
);

create index if not exists trip_messages_group_id on public.trip_messages (group_code, id);

alter table public.trip_messages enable row level security;

-- Отправить сообщение. client_id придумывает телефон: если связь оборвалась
-- и телефон отправил то же сообщение ещё раз, второй копии не будет.
create or replace function public.trip_send_message(
  p_code text, p_member_id text, p_token text,
  p_client_id text, p_body text, p_written_at timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  v_code text := upper(p_code);
  v_body text := left(trim(p_body), 2000);
  v_msg  trip_messages;
begin
  perform _trip_check(v_code, p_member_id, p_token);
  if v_body = '' then
    raise exception 'empty message' using errcode = '22023';
  end if;
  insert into trip_messages (group_code, member_id, client_id, name, body, written_at)
    select v_code, p_member_id, left(p_client_id, 64), m.name, v_body,
           least(coalesce(p_written_at, now()), now())
    from trip_members m where m.group_code = v_code and m.member_id = p_member_id
  on conflict (group_code, client_id) do nothing;
  select * into v_msg from trip_messages
    where group_code = v_code and client_id = left(p_client_id, 64);
  return jsonb_build_object(
    'id', v_msg.id, 'member_id', v_msg.member_id, 'client_id', v_msg.client_id,
    'name', v_msg.name, 'body', v_msg.body,
    'created_at', v_msg.created_at, 'written_at', v_msg.written_at);
end $$;

-- Сообщения группы новее p_after_id (по порядку), не больше p_limit.
create or replace function public.trip_messages_since(
  p_code text, p_member_id text, p_token text,
  p_after_id bigint default 0, p_limit int default 200)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', t.id, 'member_id', t.member_id, 'client_id', t.client_id,
        'name', t.name, 'body', t.body,
        'created_at', t.created_at, 'written_at', t.written_at) order by t.id)
    from (
      select * from trip_messages
      where group_code = upper(p_code) and id > coalesce(p_after_id, 0)
      order by id
      limit least(greatest(coalesce(p_limit, 200), 1), 500)
    ) t), '[]'::jsonb);
end $$;

revoke all on table public.trip_messages from anon, authenticated;
grant execute on function public.trip_send_message(text, text, text, text, text, timestamptz) to anon, authenticated;
grant execute on function public.trip_messages_since(text, text, text, bigint, int) to anon, authenticated;
