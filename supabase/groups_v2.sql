-- Несколько групп: у каждой свои даты сплава (начало и конец), список «мои группы»,
-- ведущий может переименовать группу, сменить дату и завершить сплав.
-- Как применить: Supabase → проект → SQL Editor → New query →
-- вставить весь этот файл → Run. Сначала schema.sql и auth.sql.
-- Повторный запуск безопасен.

alter table public.trip_groups add column if not exists trip_date   date;
alter table public.trip_groups add column if not exists finished_at timestamptz;
alter table public.trip_groups add column if not exists trip_end_date date;

-- Создание группы теперь с датой (старые сборки приложения без даты тоже работают).
drop function if exists public.trip_create_group(text, text, text, text, jsonb);
drop function if exists public.trip_create_group(text, text, text, text, jsonb, date);
create or replace function public.trip_create_group(
  p_name text, p_member_id text, p_token text, p_member_name text, p_route jsonb,
  p_trip_date date default null, p_trip_end_date date default null)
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
  insert into trip_groups (code, name, leader_id, route, trip_date, trip_end_date)
    values (v_code, left(p_name, 80), p_member_id, p_route, p_trip_date,
            case when p_trip_end_date >= p_trip_date then p_trip_end_date end);
  insert into trip_members (group_code, member_id, token_hash, name)
    values (v_code, p_member_id, encode(digest(p_token, 'sha256'), 'hex'), left(p_member_name, 40));
  return v_code;
end $$;

-- Вход: отдаём и дату, и отметку о завершении.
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
    'route', v_group.route, 'route_version', v_group.route_version,
    'trip_date', v_group.trip_date, 'trip_end_date', v_group.trip_end_date,
    'finished_at', v_group.finished_at);
end $$;

-- Состояние группы: плюс дата и завершение.
create or replace function public.trip_status(p_code text, p_member_id text, p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  return (
    select jsonb_build_object(
      'code', g.code, 'name', g.name, 'leader_id', g.leader_id,
      'route_version', g.route_version, 'server_time', now(),
      'trip_date', g.trip_date, 'trip_end_date', g.trip_end_date, 'finished_at', g.finished_at,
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

-- Все группы этого телефона.
create or replace function public.trip_my_groups(p_member_id text, p_token text)
returns jsonb language sql security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'code', g.code, 'name', g.name, 'leader_id', g.leader_id,
      'route_version', g.route_version,
      'trip_date', g.trip_date, 'trip_end_date', g.trip_end_date, 'finished_at', g.finished_at,
      'members', (select count(*) from trip_members x where x.group_code = g.code))
    order by g.trip_date nulls last, g.created_at), '[]'::jsonb)
  from trip_members m join trip_groups g on g.code = m.group_code
  where m.member_id = p_member_id
    and m.token_hash = encode(digest(p_token, 'sha256'), 'hex');
$$;

-- Ведущий меняет название, даты или завершает сплав (p_finished).
-- Даты меняются парой: начало и конец (конец можно не указывать).
drop function if exists public.trip_update_group(text, text, text, text, date, boolean, boolean);
create or replace function public.trip_update_group(
  p_code text, p_member_id text, p_token text,
  p_name text default null, p_trip_date date default null,
  p_clear_date boolean default false, p_finished boolean default null,
  p_trip_end_date date default null)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _trip_check(p_code, p_member_id, p_token);
  update trip_groups set
    name = coalesce(left(nullif(trim(p_name), ''), 80), name),
    trip_date = case when p_clear_date then null else coalesce(p_trip_date, trip_date) end,
    trip_end_date = case
      when p_clear_date then null
      when p_trip_date is not null then
        case when p_trip_end_date >= p_trip_date then p_trip_end_date end
      else trip_end_date end,
    finished_at = case
      when p_finished is null then finished_at
      when p_finished then coalesce(finished_at, now())
      else null end
  where code = upper(p_code) and leader_id = p_member_id;
  if not found then
    raise exception 'only the leader can change the group' using errcode = '42501';
  end if;
end $$;

grant execute on function public.trip_create_group(text, text, text, text, jsonb, date, date) to anon, authenticated;
grant execute on function public.trip_join_group(text, text, text, text) to anon, authenticated;
grant execute on function public.trip_status(text, text, text) to anon, authenticated;
grant execute on function public.trip_my_groups(text, text) to anon, authenticated;
grant execute on function public.trip_update_group(text, text, text, text, date, boolean, boolean, date) to anon, authenticated;
