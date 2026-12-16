-- Аккаунты: облачные маршруты, привязка групп к аккаунту, удаление аккаунта.
-- Как применить: Supabase → проект → SQL Editor → New query →
-- вставить весь этот файл → Run. Сначала должен быть применён schema.sql.
-- Повторный запуск безопасен.

-- «Мои маршруты» в облаке. Каждый видит и меняет только свои.
create table if not exists public.user_routes (
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  id         text not null,
  data       jsonb,
  deleted    boolean not null default false,
  updated_at timestamptz not null,
  primary key (user_id, id)
);

alter table public.user_routes enable row level security;

drop policy if exists "own routes: read"   on public.user_routes;
drop policy if exists "own routes: add"    on public.user_routes;
drop policy if exists "own routes: change" on public.user_routes;
create policy "own routes: read"   on public.user_routes for select to authenticated
  using (user_id = (select auth.uid()));
create policy "own routes: add"    on public.user_routes for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy "own routes: change" on public.user_routes for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

grant select, insert, update on public.user_routes to authenticated;

-- Группы: запоминаем, какой аккаунт стоит за участником (если он вошёл).
alter table public.trip_groups  add column if not exists leader_user_id uuid references auth.users(id) on delete set null;
alter table public.trip_members add column if not exists user_id uuid references auth.users(id) on delete set null;

create or replace function public._trip_link_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'trip_groups' then
    new.leader_user_id := coalesce(new.leader_user_id, auth.uid());
  elsif tg_op = 'INSERT' or old.user_id is null then
    -- On update only fill an empty link (someone signed in mid-trip); never
    -- put back a link that was cleared because the account was deleted.
    new.user_id := coalesce(new.user_id, auth.uid());
  end if;
  return new;
end $$;

drop trigger if exists trip_groups_link_user on public.trip_groups;
create trigger trip_groups_link_user before insert on public.trip_groups
  for each row execute function public._trip_link_user();
drop trigger if exists trip_members_link_user on public.trip_members;
create trigger trip_members_link_user before insert or update on public.trip_members
  for each row execute function public._trip_link_user();

-- Вошедший пользователь ходит на сервер как «authenticated», а не «anon»:
-- даём ему те же групповые функции.
grant execute on function public.trip_create_group(text, text, text, text, jsonb) to authenticated;
grant execute on function public.trip_join_group(text, text, text, text) to authenticated;
grant execute on function public.trip_update_route(text, text, text, jsonb) to authenticated;
grant execute on function public.trip_report(text, text, text, double precision, double precision,
  double precision, double precision, double precision, double precision, timestamptz, timestamptz) to authenticated;
grant execute on function public.trip_status(text, text, text) to authenticated;
grant execute on function public.trip_route(text, text, text) to authenticated;
grant execute on function public.trip_leave(text, text, text) to authenticated;

-- Удалить свой аккаунт и всё, что с ним связано (обязательно для App Store).
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public, auth as $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  delete from public.user_routes where user_id = v_uid;
  delete from auth.users where id = v_uid;
end $$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
revoke all on function public._trip_link_user() from public, anon, authenticated;
