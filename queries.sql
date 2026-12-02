-- =====================================================================
-- Queries you can run in the Supabase SQL Editor (as the postgres role).
-- =====================================================================

-- 1) Live scoreboard for one session (this is what the app reads)
-- select * from public.session_scoreboard
-- where session_id = '<SESSION UUID>' order by position, distance_mi;

-- 2) Plan + timing for the scoreboard. Use YOUR numbers from this on a real session.
-- explain (analyze, buffers)
-- select * from public.session_scoreboard where session_id = '<SESSION UUID>';

-- 3) Analysis: does the group's winner tend to be closer than the options it beat?
--    Meaningful only after you have real closed sessions. Report n alongside any result.
with winners as (
  select session_id, spot_id, distance_mi, cuisine
  from public.session_scoreboard
  where position = 1
), pool as (
  select sb.session_id,
         percentile_cont(0.5) within group (order by sb.distance_mi) as median_option_distance,
         count(distinct sb.cuisine)                                   as cuisines_offered
  from public.session_scoreboard sb
  join public.vote_sessions vs on vs.id = sb.session_id and vs.status = 'closed'
  group by sb.session_id
)
select count(*)                                             as closed_sessions_n,
       round(avg(w.distance_mi), 2)                         as avg_winner_distance,
       round(avg(p.median_option_distance)::numeric, 2)     as avg_median_option_distance,
       round(avg(w.distance_mi - p.median_option_distance)::numeric, 2) as avg_gap
from winners w join pool p using (session_id);

-- 4) Analysis: yes-rate by distance bucket (window function over buckets)
select width_bucket(r.distance_mi, 0, 3.2, 4)                         as distance_bucket,
       count(*)                                                       as votes_n,
       round(100.0 * avg((v.value = 1)::int), 1)                      as yes_pct,
       round(100.0 * count(*) / sum(count(*)) over (), 1)             as share_of_votes_pct
from public.votes v
join public.spots s on s.id = v.spot_id
join public.restaurants r on r.id = s.restaurant_id
group by 1 order by 1;
