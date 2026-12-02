-- SYNTHETIC benchmark: fake users/groups/votes, then times the scoreboard for one session.
-- Run ONLY on a scratch database (it needs to insert into auth.users). Any number it
-- produces is a synthetic-load measurement on that machine; label it that way if quoted.
-- Load: 8,000 users, 2,000 groups x 4 members, 3 sessions each (6,000), 6 options each,
-- ~85% of member/option pairs voted  =>  ~100k votes.
\timing on
insert into auth.users (id) select gen_random_uuid() from generate_series(1, 8000);
create temp table u as select id, row_number() over () as rn from auth.users;
insert into public.profiles (id, display_name) select id, 'u' || rn from u;

create temp table g as
  with ins as (
    insert into public.groups (name, created_by)
    select 'g' || n, (select id from u where rn = n) from generate_series(1, 2000) n
    returning id, name)
  select id, substr(name, 2)::int as n from ins;

insert into public.group_members (group_id, user_id)
select g.id, u.id from g join u on u.rn in (g.n, g.n + 2000, g.n + 4000, g.n + 6000);

create temp table s as
  with ins as (
    insert into public.vote_sessions (group_id, created_by, status)
    select g.id, (select id from u where rn = g.n), 'closed' from g cross join generate_series(1, 3)
    returning id, group_id)
  select * from ins;

insert into public.session_options (session_id, spot_id)
select s.id, sp.id from s
cross join lateral (select id from public.spots order by random() limit 6) sp;

insert into public.votes (session_id, user_id, spot_id, value)
select so.session_id, gm.user_id, so.spot_id, case when random() < 0.65 then 1 else -1 end
from public.session_options so
join s on s.id = so.session_id
join public.group_members gm on gm.group_id = s.group_id
where random() < 0.85;

analyze;
select (select count(*) from public.votes) as votes,
       (select count(*) from public.vote_sessions) as sessions;

-- Timed query: scoreboard for one session (run a few times; first run is cold)
select id as sample_session from s limit 1 \gset
explain (analyze, buffers, timing on) select * from public.session_scoreboard where session_id = :'sample_session';
explain (analyze, buffers, timing on) select * from public.session_scoreboard where session_id = :'sample_session';
