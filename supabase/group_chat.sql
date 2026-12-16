-- Чат в группе: текст, фото и короткие видео, удаление сообщений.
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

-- Фото или видео: {"path", "kind": "photo"|"video", "bytes", "duration_ms"}.
alter table public.trip_messages add column if not exists media jsonb;
-- Удалённое сообщение: текст и файл стёрты, остаётся отметка, чтобы
-- телефоны участников тоже убрали его у себя.
alter table public.trip_messages add column if not exists deleted_at timestamptz;

create index if not exists trip_messages_group_id on public.trip_messages (group_code, id);
create index if not exists trip_messages_group_deleted on public.trip_messages (group_code, deleted_at)
  where deleted_at is not null;

alter table public.trip_messages enable row level security;

-- ---------- Файлы: хранилище trip-media ----------
-- Файл лежит по пути <КОД ГРУППЫ>/<случайное имя>. Загрузить можно только
-- по «билету», который выдаёт trip_media_ticket участнику группы.
-- Ссылки на файлы открыты (бакет public), но угадать случайное имя нельзя.
-- Лимит одного файла 25 МБ, только фото и видео.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('trip-media', 'trip-media', true, 26214400,
        array['image/jpeg', 'image/png', 'image/heic', 'video/mp4', 'video/quicktime'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

create table if not exists public.trip_media_tickets (
  path        text primary key,
  group_code  text not null references public.trip_groups(code) on delete cascade,
  member_id   text not null,
  expires_at  timestamptz not null
);
alter table public.trip_media_tickets enable row level security;

-- Билет на загрузку одного файла, действует сутки.
create or replace function public.trip_media_ticket(
  p_code text, p_member_id text, p_token text, p_ext text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare
  v_ext  text := lower(coalesce(p_ext, ''));
  v_path text;
begin
  perform _trip_check(p_code, p_member_id, p_token);
  if v_ext not in ('jpg', 'jpeg', 'png', 'heic', 'mp4', 'mov') then
    raise exception 'bad media type' using errcode = '22023';
  end if;
  delete from trip_media_tickets where expires_at < now() - interval '7 days';
  v_path := upper(p_code) || '/' || replace(gen_random_uuid()::text, '-', '') || '.' || v_ext;
  insert into trip_media_tickets (path, group_code, member_id, expires_at)
    values (v_path, upper(p_code), p_member_id, now() + interval '1 day');
  return v_path;
end $$;

-- Можно ли загрузить файл с таким именем (для правила хранилища).
create or replace function public.trip_media_allowed(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from trip_media_tickets where path = p_name and expires_at > now());
$$;

-- Файлы удалённых сообщений: телефон стирает их из хранилища.
create table if not exists public.trip_media_trash (
  path        text primary key,
  group_code  text not null,
  deleted_at  timestamptz not null default now()
);
alter table public.trip_media_trash enable row level security;

create or replace function public.trip_media_deletable(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from trip_media_trash where path = p_name);
$$;

drop policy if exists "trip media: see trash" on storage.objects;
create policy "trip media: see trash" on storage.objects
  for select to anon, authenticated
  using (bucket_id = 'trip-media' and public.trip_media_deletable(name));
drop policy if exists "trip media: delete trash" on storage.objects;
create policy "trip media: delete trash" on storage.objects
  for delete to anon, authenticated
  using (bucket_id = 'trip-media' and public.trip_media_deletable(name));

drop policy if exists "trip media: upload by ticket" on storage.objects;
create policy "trip media: upload by ticket" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'trip-media' and public.trip_media_allowed(name));

-- Отправить сообщение. client_id придумывает телефон: если связь оборвалась
-- и телефон отправил то же сообщение ещё раз, второй копии не будет.
drop function if exists public.trip_send_message(text, text, text, text, text, timestamptz);
create or replace function public.trip_send_message(
  p_code text, p_member_id text, p_token text,
  p_client_id text, p_body text, p_written_at timestamptz default null,
  p_media jsonb default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  v_code text := upper(p_code);
  v_body text := left(trim(coalesce(p_body, '')), 2000);
  v_media jsonb;
  v_msg  trip_messages;
begin
  perform _trip_check(v_code, p_member_id, p_token);
  if p_media is not null then
    if not exists (select 1 from trip_media_tickets
                   where path = p_media->>'path' and group_code = v_code and member_id = p_member_id) then
      raise exception 'bad media' using errcode = '22023';
    end if;
    v_media := jsonb_build_object(
      'path', p_media->>'path',
      'kind', case when p_media->>'kind' = 'video' then 'video' else 'photo' end,
      'bytes', (p_media->>'bytes')::bigint,
      'duration_ms', (p_media->>'duration_ms')::bigint);
  end if;
  if v_body = '' and v_media is null then
    raise exception 'empty message' using errcode = '22023';
  end if;
  insert into trip_messages (group_code, member_id, client_id, name, body, written_at, media)
    select v_code, p_member_id, left(p_client_id, 64), m.name, v_body,
           least(coalesce(p_written_at, now()), now()), v_media
    from trip_members m where m.group_code = v_code and m.member_id = p_member_id
  on conflict (group_code, client_id) do nothing;
  select * into v_msg from trip_messages
    where group_code = v_code and client_id = left(p_client_id, 64);
  return jsonb_build_object(
    'id', v_msg.id, 'member_id', v_msg.member_id, 'client_id', v_msg.client_id,
    'name', v_msg.name, 'body', v_msg.body, 'media', v_msg.media,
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
        'name', t.name, 'body', t.body, 'media', t.media,
        'created_at', t.created_at, 'written_at', t.written_at) order by t.id)
    from (
      select * from trip_messages
      where group_code = upper(p_code) and id > coalesce(p_after_id, 0) and deleted_at is null
      order by id
      limit least(greatest(coalesce(p_limit, 200), 1), 500)
    ) t), '[]'::jsonb);
end $$;

revoke all on table public.trip_messages from anon, authenticated;
-- Удалить сообщение: своё, или любое, если ты ведущий. Возвращает путь
-- файла (если был), чтобы телефон стёр его из хранилища.
create or replace function public.trip_delete_message(
  p_code text, p_member_id text, p_token text, p_message_id bigint)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  v_code text := upper(p_code);
  v_msg  trip_messages;
begin
  perform _trip_check(v_code, p_member_id, p_token);
  select * into v_msg from trip_messages where id = p_message_id and group_code = v_code;
  if not found then
    return jsonb_build_object('path', null);
  end if;
  if v_msg.member_id <> p_member_id
     and not exists (select 1 from trip_groups where code = v_code and leader_id = p_member_id) then
    raise exception 'not allowed to delete' using errcode = '42501';
  end if;
  if v_msg.media ? 'path' and v_msg.media->>'path' is not null then
    insert into trip_media_trash (path, group_code) values (v_msg.media->>'path', v_code)
      on conflict (path) do nothing;
  end if;
  update trip_messages set body = '', media = null, deleted_at = coalesce(deleted_at, now())
    where id = v_msg.id;
  return jsonb_build_object('path', v_msg.media->>'path');
end $$;

-- Какие сообщения удалены после p_since (null: все).
create or replace function public.trip_deleted_messages(
  p_code text, p_member_id text, p_token text, p_since timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  return jsonb_build_object(
    'server_time', now(),
    'ids', coalesce((select jsonb_agg(id) from trip_messages
                     where group_code = upper(p_code) and deleted_at is not null
                       and (p_since is null or deleted_at >= p_since)), '[]'::jsonb));
end $$;

revoke all on table public.trip_media_trash from anon, authenticated;
grant execute on function public.trip_delete_message(text, text, text, bigint) to anon, authenticated;
grant execute on function public.trip_deleted_messages(text, text, text, timestamptz) to anon, authenticated;
grant execute on function public.trip_media_deletable(text) to anon, authenticated;
revoke all on table public.trip_media_tickets from anon, authenticated;
grant execute on function public.trip_send_message(text, text, text, text, text, timestamptz, jsonb) to anon, authenticated;
grant execute on function public.trip_media_ticket(text, text, text, text) to anon, authenticated;
grant execute on function public.trip_media_allowed(text) to anon, authenticated;
grant execute on function public.trip_messages_since(text, text, text, bigint, int) to anon, authenticated;
