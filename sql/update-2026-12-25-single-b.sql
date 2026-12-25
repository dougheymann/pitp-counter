-- =====================================================================
-- Dec 25 change: one mezzanine post (B) instead of B1 and B2; no gift post (F).
--
-- Run once in Supabase: SQL Editor > New query > paste this whole file > Run.
-- Safe to run more than once. Your PIN is not touched.
-- Taps already recorded at B1, B2 or F are kept in the data but no longer
-- shown; anyone signed in at those posts is signed out and picks again.
-- =====================================================================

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

-- Sign out anyone still holding a retired post.
update pitp.shifts
   set ended_at = now(), ended_how = 'signed_out'
 where ended_at is null and post in ('B1', 'B2', 'F');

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
