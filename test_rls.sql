-- Local functional test of RLS + RPCs (run against a scratch DB with Supabase's auth stubs).
\set ON_ERROR_STOP on
\set A '''aaaaaaaa-0000-0000-0000-000000000001'''
\set B '''bbbbbbbb-0000-0000-0000-000000000002'''
\set C '''cccccccc-0000-0000-0000-000000000003'''
\set D '''dddddddd-0000-0000-0000-000000000004'''

insert into auth.users (id) values (:A::uuid), (:B::uuid), (:C::uuid), (:D::uuid);
set role authenticated;

-- A signs up, makes a group
select set_config('request.jwt.claim.sub', :A, false);
insert into profiles (id, display_name) values (:A::uuid, 'Ava');
create temp table ctx (k text primary key, v text);
grant all on ctx to authenticated;
insert into ctx select 'code', invite_code from create_group('Test crew');
insert into ctx select 'gid', id::text from groups limit 1;

-- B and C join by code
select set_config('request.jwt.claim.sub', :B, false);
insert into profiles (id, display_name) values (:B::uuid, 'Ben');
select join_group((select v from ctx where k='code')) is not null as b_joined;
select set_config('request.jwt.claim.sub', :C, false);
insert into profiles (id, display_name) values (:C::uuid, 'Cam');
select join_group(lower((select v from ctx where k='code'))) is not null as c_joined_lowercase_code;

-- D is a stranger
select set_config('request.jwt.claim.sub', :D, false);
insert into profiles (id, display_name) values (:D::uuid, 'Dee');
select count(*) = 0 as stranger_sees_no_groups from groups;

-- A starts a 5-option session
select set_config('request.jwt.claim.sub', :A, false);
insert into ctx select 'sid', start_session((select v from ctx where k='gid')::uuid, 5)::text;
select count(*) = 5 as five_options from session_options where session_id = (select v from ctx where k='sid')::uuid;

-- votes: pick the 5 options in a stable order
create temp table opts as select spot_id, row_number() over (order by spot_id) rn from session_options where session_id = (select v from ctx where k='sid')::uuid;
grant all on opts to authenticated;

-- A: yes on 1,2,3  no on 4
insert into votes (session_id, user_id, spot_id, value)
select (select v from ctx where k='sid')::uuid, :A::uuid, spot_id, case when rn <= 3 then 1 when rn = 4 then -1 end from opts where rn <= 4;
-- B: yes on 1,2  no on 3
select set_config('request.jwt.claim.sub', :B, false);
insert into votes (session_id, user_id, spot_id, value)
select (select v from ctx where k='sid')::uuid, :B::uuid, spot_id, case when rn <= 2 then 1 else -1 end from opts where rn <= 3;
-- C: yes on 1, yes on 5
select set_config('request.jwt.claim.sub', :C, false);
insert into votes (session_id, user_id, spot_id, value)
select (select v from ctx where k='sid')::uuid, :C::uuid, spot_id, 1 from opts where rn in (1,5);
-- C changes mind on 5 (upsert path)
insert into votes (session_id, user_id, spot_id, value)
select (select v from ctx where k='sid')::uuid, :C::uuid, spot_id, -1 from opts where rn = 5
on conflict (session_id, user_id, spot_id) do update set value = excluded.value;

-- scoreboard
\echo '--- scoreboard (member view) ---'
select position, dish, yes_votes yes, no_votes "no", net_score net, members, agreement, round(vs_session_avg,2) vs_avg
from session_scoreboard where session_id = (select v from ctx where k='sid')::uuid order by position, dish;

-- negative tests
do $$
declare sid uuid := (select v from ctx where k='sid')::uuid; spot int := (select spot_id from opts where rn=1);
        ok boolean;
begin
  -- stranger cannot see votes or the scoreboard
  perform set_config('request.jwt.claim.sub', 'dddddddd-0000-0000-0000-000000000004', false);
  assert (select count(*) from votes) = 0, 'stranger can read votes';
  assert (select count(*) from session_scoreboard) = 0, 'stranger can read scoreboard';
  -- stranger cannot vote
  begin insert into votes values (sid, 'dddddddd-0000-0000-0000-000000000004', spot, 1); ok := false;
  exception when others then ok := true; end;
  assert ok, 'stranger vote was allowed';
  -- member cannot vote as someone else
  perform set_config('request.jwt.claim.sub', 'cccccccc-0000-0000-0000-000000000003', false);
  begin insert into votes values (sid, 'aaaaaaaa-0000-0000-0000-000000000001', (select spot_id from opts where rn=5), 1); ok := false;
  exception when others then ok := true; end;
  assert ok, 'spoofed vote was allowed';
  -- cannot vote on a spot that is not an option in the session
  begin insert into votes values (sid, 'cccccccc-0000-0000-0000-000000000003', (select id from spots where id not in (select spot_id from opts) limit 1), 1); ok := false;
  exception when others then ok := true; end;
  assert ok, 'vote on non-option was allowed';
  -- non-creator cannot close; creator can
  begin perform close_session(sid); ok := false; exception when others then ok := true; end;
  assert ok, 'non-creator closed session';
  perform set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-0000-0000-000000000001', false);
  perform close_session(sid);
  -- no new votes once closed, and existing votes cannot be changed
  perform set_config('request.jwt.claim.sub', 'bbbbbbbb-0000-0000-0000-000000000002', false);
  begin insert into votes values (sid, 'bbbbbbbb-0000-0000-0000-000000000002', (select spot_id from opts where rn=5), 1); ok := false;
  exception when others then ok := true; end;
  assert ok, 'vote on closed session was allowed';
  update votes set value = -1 where session_id = sid and user_id = 'bbbbbbbb-0000-0000-0000-000000000002';
  assert (select count(*) from votes where session_id = sid and user_id = 'bbbbbbbb-0000-0000-0000-000000000002' and value = -1) = 1, 'closed-session update changed rows (expected only the original -1)';
  -- direct writes to groups / members are blocked
  begin insert into groups (name, created_by) values ('x', 'bbbbbbbb-0000-0000-0000-000000000002'); ok := false;
  exception when others then ok := true; end;
  assert ok, 'direct group insert allowed';
  -- anon role has no access
  reset role; set role anon;
  begin perform count(*) from spots; ok := false; exception when others then ok := true; end;
  assert ok, 'anon could read spots';
  raise notice 'ALL NEGATIVE TESTS PASSED';
end $$;
