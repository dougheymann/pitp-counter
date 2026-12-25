-- =====================================================================
-- Potluck in the Park counter: database setup
--
-- How to run (once):
--   1. Supabase dashboard > SQL Editor > New query
--   2. Paste this whole file
--   3. Change CHANGE-ME on the very last line to your event PIN
--      (at least 6 characters; letters and numbers are fine)
--   4. Click Run
--
-- Safe to run again: it keeps existing data and rebuilds the functions.
-- To change the PIN later, run only the last line with the new PIN.
-- =====================================================================

-- Private schema: never exposed through the Data API.
create schema if not exists pitp;
revoke all on schema pitp from public;

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------

create table if not exists pitp.config (
  id int primary key default 1 check (id = 1),
  pin_hash text not null,
  salt text not null
);

create table if not exists pitp.posts (
  code text primary key,
  name text not null,
  area text not null,
  sort int not null,
  active boolean not null default true
);
alter table pitp.posts add column if not exists active boolean not null default true;

insert into pitp.posts (code, name, area, sort) values
  ('A',  'Ticket distribution',                 'Tent',         1),
  ('B',  'Mezzanine entry',                     'Mezzanine',    2),
  ('C1', 'Right food line / ticket collection', 'Dining floor', 4),
  ('C2', 'Left food line / ticket collection',  'Dining floor', 5),
  ('D1', 'Exit to elevator',                    'Dining floor', 6),
  ('D2', 'Exit to stairs',                      'Dining floor', 7),
  ('E',  'Exit door to street',                 'Mezzanine',    8)
on conflict (code) do update
  set name = excluded.name, area = excluded.area, sort = excluded.sort, active = true;

-- Retired posts stay in the table so any taps already recorded at them are kept.
update pitp.posts set active = false where code in ('B1', 'B2', 'F');

-- One row per volunteer sign-in to a post.
create table if not exists pitp.shifts (
  shift_id   uuid primary key default gen_random_uuid(),
  post       text not null references pitp.posts(code),
  volunteer  text not null,
  device_id  text not null,
  started_at timestamptz not null default now(),
  ended_at   timestamptz,
  ended_how  text check (ended_how in ('signed_out', 'taken_over', 'moved')),
  ended_by   text
);

-- A post can have only one open shift at a time.
create unique index if not exists shifts_one_open_per_post
  on pitp.shifts (post) where ended_at is null;

-- One row per tap.
create table if not exists pitp.events (
  id          uuid primary key,              -- made on the phone, so resends never double-count
  tapped_at   timestamptz not null,          -- phone clock at the tap
  received_at timestamptz not null default now(),
  post        text not null references pitp.posts(code),
  volunteer   text not null,
  shift_id    uuid not null references pitp.shifts(shift_id),
  device_id   text not null
);
create index if not exists events_post_idx on pitp.events (post);
create index if not exists events_tapped_idx on pitp.events (tapped_at);

alter table pitp.config enable row level security;
alter table pitp.posts  enable row level security;
alter table pitp.shifts enable row level security;
alter table pitp.events enable row level security;

-- ---------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------

create or replace function pitp.set_pin(p_pin text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_salt text := md5(random()::text || clock_timestamp()::text);
begin
  if p_pin is null or p_pin = 'CHANGE-ME' then
    raise exception 'Edit the last line of the script: replace CHANGE-ME with your event PIN, then run again.';
  end if;
  if length(p_pin) < 6 then
    raise exception 'Please use a PIN of at least 6 characters.';
  end if;
  insert into pitp.config (id, pin_hash, salt)
  values (1, encode(sha256(convert_to(v_salt || p_pin, 'UTF8')), 'hex'), v_salt)
  on conflict (id) do update set pin_hash = excluded.pin_hash, salt = excluded.salt;
end;
$$;

create or replace function pitp.require_pin(p_pin text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_ok boolean;
begin
  select c.pin_hash = encode(sha256(convert_to(c.salt || coalesce(p_pin, ''), 'UTF8')), 'hex')
    into v_ok
    from pitp.config c
   where c.id = 1;
  if v_ok is not true then
    perform pg_sleep(1);  -- slows down guessing
    raise exception 'bad_pin';
  end if;
end;
$$;

create or replace function pitp.post_count(p_post text)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select count(*) from pitp.events e where e.post = p_post;
$$;

-- ---------------------------------------------------------------------
-- API functions (called by the web pages)
-- ---------------------------------------------------------------------

-- Is this PIN right?
create or replace function public.pitp_check(p_pin text)
returns json
language plpgsql security definer set search_path = ''
as $$
begin
  perform pitp.require_pin(p_pin);
  return json_build_object('ok', true);
end;
$$;

-- All posts, who holds each, and each post's count.
create or replace function public.pitp_posts(p_pin text, p_device text)
returns json
language plpgsql security definer set search_path = ''
as $$
declare
  v json;
begin
  perform pitp.require_pin(p_pin);
  select json_agg(json_build_object(
           'code',   p.code,
           'name',   p.name,
           'area',   p.area,
           'holder', s.volunteer,
           'since',  s.started_at,
           'mine',   coalesce(s.device_id = p_device, false),
           'count',  pitp.post_count(p.code))
         order by p.sort)
    into v
    from pitp.posts p
    left join pitp.shifts s on s.post = p.code and s.ended_at is null
   where p.active;
  return v;
end;
$$;

-- Claim a post. If someone else holds it, returns ok:false with who,
-- unless p_force is true, which takes it over.
create or replace function public.pitp_claim(
  p_pin text, p_post text, p_name text, p_device text, p_force boolean default false)
returns json
language plpgsql security definer set search_path = ''
as $$
declare
  v_name text := left(btrim(coalesce(p_name, '')), 40);
  v_open pitp.shifts;
  v_new  uuid;
begin
  perform pitp.require_pin(p_pin);
  if v_name = '' then raise exception 'name_required'; end if;
  if coalesce(p_device, '') = '' then raise exception 'device_required'; end if;

  -- Lock the post so two phones can't claim it at the same moment.
  perform 1 from pitp.posts where code = p_post and active for update;
  if not found then raise exception 'unknown_post'; end if;

  select * into v_open from pitp.shifts where post = p_post and ended_at is null;
  if found then
    if v_open.device_id = p_device and v_open.volunteer = v_name then
      -- Same phone, same person: carry on with the open shift.
      return json_build_object('ok', true, 'shift_id', v_open.shift_id, 'post', p_post,
                               'post_name', (select name from pitp.posts where code = p_post),
                               'count', pitp.post_count(p_post), 'resumed', true);
    elsif v_open.device_id <> p_device and not coalesce(p_force, false) then
      return json_build_object('ok', false, 'held_by', v_open.volunteer, 'since', v_open.started_at);
    else
      update pitp.shifts
         set ended_at = now(), ended_how = 'taken_over', ended_by = v_name
       where shift_id = v_open.shift_id;
    end if;
  end if;

  -- A phone holds one post at a time: close any other open shift on it.
  update pitp.shifts
     set ended_at = now(), ended_how = 'moved'
   where device_id = p_device and ended_at is null;

  insert into pitp.shifts (post, volunteer, device_id)
  values (p_post, v_name, p_device)
  returning shift_id into v_new;

  return json_build_object('ok', true, 'shift_id', v_new, 'post', p_post,
                           'post_name', (select name from pitp.posts where code = p_post),
                           'count', pitp.post_count(p_post), 'resumed', false);
end;
$$;

-- Save a batch of taps for a shift: p_taps = [{"id": uuid, "t": iso time}, ...].
-- Taps made after the shift was taken over are dropped, so two people never
-- double-count one post. Also used with [] as a heartbeat.
create or replace function public.pitp_log(p_pin text, p_shift uuid, p_device text, p_taps json)
returns json
language plpgsql security definer set search_path = ''
as $$
declare
  v_s    pitp.shifts;
  v_new  int := 0;
  v_late int := 0;
begin
  perform pitp.require_pin(p_pin);
  select * into v_s from pitp.shifts where shift_id = p_shift;
  if not found or v_s.device_id <> p_device then raise exception 'unknown_shift'; end if;

  with t as (
    select (x ->> 'id')::uuid as id,
           case when (x ->> 't')::timestamptz between now() - interval '1 day'
                                                  and now() + interval '10 minutes'
                then (x ->> 't')::timestamptz
                else now() end as ts            -- guard against a wildly wrong phone clock
      from json_array_elements(coalesce(p_taps, '[]'::json)) x
  ), late as (
    select count(*) as n from t where v_s.ended_at is not null and t.ts > v_s.ended_at
  ), ins as (
    insert into pitp.events (id, tapped_at, post, volunteer, shift_id, device_id)
    select t.id, t.ts, v_s.post, v_s.volunteer, v_s.shift_id, v_s.device_id
      from t
     where v_s.ended_at is null or t.ts <= v_s.ended_at
    on conflict (id) do nothing
    returning 1
  )
  select (select count(*) from ins), (select n from late) into v_new, v_late;

  return json_build_object(
    'saved',     v_new,
    'late',      v_late,
    'count',     pitp.post_count(v_s.post),
    'active',    v_s.ended_at is null,
    'ended_how', v_s.ended_how,
    'ended_by',  v_s.ended_by,
    'ended_at',  v_s.ended_at);
end;
$$;

-- Sign out: frees the post.
create or replace function public.pitp_signout(p_pin text, p_shift uuid, p_device text)
returns json
language plpgsql security definer set search_path = ''
as $$
begin
  perform pitp.require_pin(p_pin);
  update pitp.shifts
     set ended_at = now(), ended_how = 'signed_out'
   where shift_id = p_shift and device_id = p_device and ended_at is null;
  return json_build_object('ok', true);
end;
$$;

-- Everything the dashboard shows, with the spec sheet's formulas.
create or replace function public.pitp_dashboard(p_pin text)
returns json
language plpgsql security definer set search_path = ''
as $$
declare
  c  json;
  a  bigint; b bigint; c1 bigint; c2 bigint;
  d1 bigint; d2 bigint; e  bigint;
  v_roster json;
begin
  perform pitp.require_pin(p_pin);

  select json_object_agg(p.code, (select count(*) from pitp.events ev where ev.post = p.code))
    into c
    from pitp.posts p
   where p.active;

  a  := coalesce((c ->> 'A')::bigint, 0);  b  := coalesce((c ->> 'B')::bigint, 0);
  c1 := coalesce((c ->> 'C1')::bigint, 0); c2 := coalesce((c ->> 'C2')::bigint, 0);
  d1 := coalesce((c ->> 'D1')::bigint, 0); d2 := coalesce((c ->> 'D2')::bigint, 0);
  e  := coalesce((c ->> 'E')::bigint, 0);

  select json_agg(json_build_object(
           'code',     p.code,
           'name',     p.name,
           'holder',   s.volunteer,
           'since',    s.started_at,
           'count',    (c ->> p.code)::bigint,
           'last_tap', (select max(ev.tapped_at) from pitp.events ev where ev.post = p.code))
         order by p.sort)
    into v_roster
    from pitp.posts p
    left join pitp.shifts s on s.post = p.code and s.ended_at is null
   where p.active;

  return json_build_object(
    'server_time', now(),
    'counts', c,
    'metrics', json_build_object(
      'tickets_distributed', a,
      'waiting_outside',     a - b,
      'mezz_total',          b - (c1 + c2),
      'meals_served',        c1 + c2,
      'dining',              (c1 + c2) - (d1 + d2),
      'in_building',         b - e),
    'roster', v_roster);
end;
$$;

-- Every tap, for the CSV download.
create or replace function public.pitp_export(p_pin text)
returns json
language plpgsql security definer set search_path = ''
as $$
declare
  v json;
begin
  perform pitp.require_pin(p_pin);
  select coalesce(json_agg(json_build_object(
           'tapped_at',   ev.tapped_at,
           'received_at', ev.received_at,
           'post',        ev.post,
           'volunteer',   ev.volunteer,
           'shift_id',    ev.shift_id,
           'id',          ev.id)
         order by ev.tapped_at), '[]'::json)
    into v
    from pitp.events ev;
  return v;
end;
$$;

-- ---------------------------------------------------------------------
-- Permissions: the web pages (anon role) may call the API functions only.
-- ---------------------------------------------------------------------

revoke all on all functions in schema pitp from public;
revoke all on all tables in schema pitp from public;

revoke all on function public.pitp_check(text)                                 from public;
revoke all on function public.pitp_posts(text, text)                           from public;
revoke all on function public.pitp_claim(text, text, text, text, boolean)      from public;
revoke all on function public.pitp_log(text, uuid, text, json)                 from public;
revoke all on function public.pitp_signout(text, uuid, text)                   from public;
revoke all on function public.pitp_dashboard(text)                             from public;
revoke all on function public.pitp_export(text)                                from public;

grant execute on function public.pitp_check(text)                              to anon, authenticated;
grant execute on function public.pitp_posts(text, text)                        to anon, authenticated;
grant execute on function public.pitp_claim(text, text, text, text, boolean)   to anon, authenticated;
grant execute on function public.pitp_log(text, uuid, text, json)              to anon, authenticated;
grant execute on function public.pitp_signout(text, uuid, text)                to anon, authenticated;
grant execute on function public.pitp_dashboard(text)                          to anon, authenticated;
grant execute on function public.pitp_export(text)                             to anon, authenticated;

-- ---------------------------------------------------------------------
-- Set the event PIN. Replace CHANGE-ME, keep the quotes.
-- ---------------------------------------------------------------------
select pitp.set_pin('CHANGE-ME');
