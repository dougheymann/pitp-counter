-- =====================================================================
-- Test data: a simulated afternoon with about 1,000 guests through the door,
-- so the dashboard can be checked with realistic numbers.
-- Run in Supabase SQL Editor AFTER setup.sql. Clear it with reset.sql.
-- =====================================================================

do $$
declare
  v_counts jsonb := '{"A":1000,"B1":470,"B2":430,"C1":410,"C2":380,"D1":250,"D2":230,"E":420,"F":310}';
  v_post text;
  v_n int;
  v_shift uuid;
begin
  for v_post, v_n in select key, value::int from jsonb_each_text(v_counts) loop
    insert into pitp.shifts (post, volunteer, device_id, started_at, ended_at, ended_how)
    values (v_post, 'Test volunteer', 'test-device-' || v_post,
            now() - interval '3 hours', now() - interval '1 minute', 'signed_out')
    returning shift_id into v_shift;

    insert into pitp.events (id, tapped_at, post, volunteer, shift_id, device_id)
    select gen_random_uuid(),
           now() - interval '3 hours' + (interval '3 hours' - interval '2 minutes') * (g::float / v_n),
           v_post, 'Test volunteer', v_shift, 'test-device-' || v_post
      from generate_series(1, v_n) g;
  end loop;
end $$;
