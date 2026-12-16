-- Профиль: фото (аватар) и «о себе». Всё, кроме email, по желанию.
-- Как применить: Supabase → проект → SQL Editor → New query →
-- вставить весь этот файл → Run. Сначала schema.sql и auth.sql.
-- Повторный запуск безопасен.
--
-- Кто что видит:
--   * свой профиль целиком видит и меняет только сам человек;
--   * участники общей группы видят имя, фото, возраст, пол, увлечения и
--     профессию; телефон только если человек включил «Показывать телефон».

create table if not exists public.profiles (
  user_id     uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  name        text check (char_length(name) <= 60),
  avatar_path text check (char_length(avatar_path) <= 200),
  birth_year  int  check (birth_year between 1900 and 2100),
  gender      text check (gender in ('male', 'female')),
  phone       text check (char_length(phone) <= 30),
  show_phone  boolean not null default false,
  hobbies     text check (char_length(hobbies) <= 500),
  profession  text check (char_length(profession) <= 100),
  updated_at  timestamptz not null default now()
);

alter table public.profiles enable row level security;

drop policy if exists "own profile: read"   on public.profiles;
drop policy if exists "own profile: add"    on public.profiles;
drop policy if exists "own profile: change" on public.profiles;
create policy "own profile: read"   on public.profiles for select to authenticated
  using (user_id = (select auth.uid()));
create policy "own profile: add"    on public.profiles for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy "own profile: change" on public.profiles for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

grant select, insert, update on public.profiles to authenticated;

-- ---------- Фото: хранилище avatars ----------
-- Файл лежит по пути <id пользователя>/<случайное имя>.jpg. Загрузить и
-- удалить можно только в своей папке. Ссылки открыты (бакет public), но
-- имя файла случайное. Лимит 5 МБ, только картинки.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "avatars: upload own" on storage.objects;
create policy "avatars: upload own" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "avatars: see own" on storage.objects;
create policy "avatars: see own" on storage.objects for select to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "avatars: delete own" on storage.objects;
create policy "avatars: delete own" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- ---------- Профили участников группы ----------
-- Для тех участников, кто вошёл в аккаунт. Проверяет код группы и секрет.
create or replace function public.trip_member_profiles(p_code text, p_member_id text, p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'member_id', m.member_id,
      'name', p.name,
      'avatar_path', p.avatar_path,
      'age', case when p.birth_year is null then null
                  else extract(year from now())::int - p.birth_year end,
      'gender', p.gender,
      'hobbies', p.hobbies,
      'profession', p.profession,
      'phone', case when p.show_phone then p.phone end))
    from trip_members m join profiles p on p.user_id = m.user_id
    where m.group_code = upper(p_code)), '[]'::jsonb);
end $$;

grant execute on function public.trip_member_profiles(text, text, text) to anon, authenticated;
