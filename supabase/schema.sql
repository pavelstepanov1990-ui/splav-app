-- Групповой сплав: таблицы и функции для Supabase.
-- Как применить: Supabase → проект → SQL Editor → New query →
-- вставить весь этот файл → Run. Повторный запуск безопасен.
--
-- Таблицы закрыты (RLS без политик): приложение работает только через
-- функции ниже, которые проверяют код группы и секрет участника.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.trip_groups (
  code          text primary key,
  name          text not null,
  leader_id     text not null,
  route         jsonb not null,
  route_version int  not null default 1,
  created_at    timestamptz not null default now()
);

create table if not exists public.trip_members (
  group_code    text not null references public.trip_groups(code) on delete cascade,
  member_id     text not null,
  token_hash    text not null,
  name          text not null,
  lat           double precision,
  lon           double precision,
  accuracy_m    double precision,
  along_m       double precision,
  remaining_m   double precision,
  avg_speed_kmh double precision,
  started_at    timestamptz,
  position_at   timestamptz,
  joined_at     timestamptz not null default now(),
  primary key (group_code, member_id)
);

alter table public.trip_groups  enable row level security;
alter table public.trip_members enable row level security;

-- Проверяет, что участник состоит в группе и знает свой секрет.
create or replace function public._trip_check(p_code text, p_member_id text, p_token text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (
    select 1 from trip_members
    where group_code = upper(p_code) and member_id = p_member_id
      and token_hash = encode(digest(p_token, 'sha256'), 'hex')
  ) then
    raise exception 'not a member' using errcode = '42501';
  end if;
end $$;

-- Ведущий создаёт группу со своим маршрутом. Возвращает код из 6 символов.
create or replace function public.trip_create_group(
  p_name text, p_member_id text, p_token text, p_member_name text, p_route jsonb)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare
  v_code text;
  v_abc  text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(v_abc, 1 + floor(random() * length(v_abc))::int, 1);
    end loop;
    exit when not exists (select 1 from trip_groups where code = v_code);
  end loop;
  insert into trip_groups (code, name, leader_id, route)
    values (v_code, left(p_name, 80), p_member_id, p_route);
  insert into trip_members (group_code, member_id, token_hash, name)
    values (v_code, p_member_id, encode(digest(p_token, 'sha256'), 'hex'), left(p_member_name, 40));
  return v_code;
end $$;

-- Участник входит по коду. Возвращает группу с маршрутом.
create or replace function public.trip_join_group(
  p_code text, p_member_id text, p_token text, p_member_name text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  v_group trip_groups;
  v_hash  text := encode(digest(p_token, 'sha256'), 'hex');
begin
  select * into v_group from trip_groups where code = upper(trim(p_code));
  if not found then
    raise exception 'group not found' using errcode = 'P0002';
  end if;
  insert into trip_members (group_code, member_id, token_hash, name)
    values (v_group.code, p_member_id, v_hash, left(p_member_name, 40))
  on conflict (group_code, member_id) do update
    set name = excluded.name
    where trip_members.token_hash = v_hash;
  perform _trip_check(v_group.code, p_member_id, p_token);
  return jsonb_build_object(
    'code', v_group.code, 'name', v_group.name, 'leader_id', v_group.leader_id,
    'route', v_group.route, 'route_version', v_group.route_version);
end $$;

-- Ведущий меняет маршрут группы.
create or replace function public.trip_update_route(
  p_code text, p_member_id text, p_token text, p_route jsonb)
returns int language plpgsql security definer set search_path = public, extensions as $$
declare v_version int;
begin
  perform _trip_check(p_code, p_member_id, p_token);
  update trip_groups set route = p_route, route_version = route_version + 1
    where code = upper(p_code) and leader_id = p_member_id
    returning route_version into v_version;
  if v_version is null then
    raise exception 'only the leader can change the route' using errcode = '42501';
  end if;
  return v_version;
end $$;

-- Телефон отправляет свою позицию и прогресс.
create or replace function public.trip_report(
  p_code text, p_member_id text, p_token text,
  p_lat double precision, p_lon double precision, p_accuracy_m double precision,
  p_along_m double precision, p_remaining_m double precision,
  p_avg_speed_kmh double precision, p_started_at timestamptz, p_position_at timestamptz)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  update trip_members set
    lat = p_lat, lon = p_lon, accuracy_m = p_accuracy_m,
    along_m = p_along_m, remaining_m = p_remaining_m,
    avg_speed_kmh = p_avg_speed_kmh, started_at = p_started_at,
    position_at = least(p_position_at, now())
  where group_code = upper(p_code) and member_id = p_member_id
    and (position_at is null or position_at <= p_position_at);
end $$;

-- Состояние группы: все участники с последними точками.
create or replace function public.trip_status(p_code text, p_member_id text, p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  return (
    select jsonb_build_object(
      'code', g.code, 'name', g.name, 'leader_id', g.leader_id,
      'route_version', g.route_version, 'server_time', now(),
      'members', coalesce((
        select jsonb_agg(jsonb_build_object(
          'member_id', m.member_id, 'name', m.name,
          'lat', m.lat, 'lon', m.lon, 'accuracy_m', m.accuracy_m,
          'along_m', m.along_m, 'remaining_m', m.remaining_m,
          'avg_speed_kmh', m.avg_speed_kmh,
          'started_at', m.started_at, 'position_at', m.position_at)
          order by m.joined_at)
        from trip_members m where m.group_code = g.code), '[]'::jsonb))
    from trip_groups g where g.code = upper(p_code));
end $$;

-- Маршрут группы (когда ведущий его поменял).
create or replace function public.trip_route(p_code text, p_member_id text, p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  return (select jsonb_build_object('route', route, 'route_version', route_version)
          from trip_groups where code = upper(p_code));
end $$;

-- Выйти из группы.
create or replace function public.trip_leave(p_code text, p_member_id text, p_token text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  delete from trip_members where group_code = upper(p_code) and member_id = p_member_id;
end $$;

revoke all on function public._trip_check(text, text, text) from public, anon, authenticated;
grant execute on function public.trip_create_group(text, text, text, text, jsonb) to anon;
grant execute on function public.trip_join_group(text, text, text, text) to anon;
grant execute on function public.trip_update_route(text, text, text, jsonb) to anon;
grant execute on function public.trip_report(text, text, text, double precision, double precision,
  double precision, double precision, double precision, double precision, timestamptz, timestamptz) to anon;
grant execute on function public.trip_status(text, text, text) to anon;
grant execute on function public.trip_route(text, text, text) to anon;
grant execute on function public.trip_leave(text, text, text) to anon;
