-- =====================================================================
-- Nearby: group decision schema (Supabase / PostgreSQL 15+)
-- Run this whole file once in Supabase -> SQL Editor.
-- Normalized to 3NF: every non-key column depends on its table's key only.
-- =====================================================================

-- ---------- Reference data (read-only for clients) ----------
create table public.categories (
  id    smallint generated always as identity primary key,
  slug  text not null unique,
  label text not null
);

create table public.cuisines (
  id   smallint generated always as identity primary key,
  name text not null unique
);

create table public.neighborhoods (
  id   smallint generated always as identity primary key,
  name text not null unique
);

create table public.restaurants (
  id              integer primary key,
  name            text not null unique,
  neighborhood_id smallint not null references public.neighborhoods(id),
  distance_mi     numeric(4,1) not null check (distance_mi >= 0),  -- static, from the prototype's reference point
  price_tier      smallint not null check (price_tier between 1 and 4)
);

-- A "spot" is one dish at one restaurant (what the prototype swipes on)
create table public.spots (
  id            integer primary key,
  restaurant_id integer  not null references public.restaurants(id),
  dish          text     not null,
  cuisine_id    smallint not null references public.cuisines(id),
  category_id   smallint not null references public.categories(id),
  image_url     text
);

-- ---------- Users and groups ----------
create table public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 40),
  created_at   timestamptz not null default now()
);

create table public.groups (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 1 and 60),
  invite_code text not null unique
              default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)),
  created_by  uuid not null references public.profiles(id),
  created_at  timestamptz not null default now()
);

create table public.group_members (
  group_id  uuid not null references public.groups(id) on delete cascade,
  user_id   uuid not null references public.profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);

-- ---------- Voting ----------
create table public.vote_sessions (
  id         uuid primary key default gen_random_uuid(),
  group_id   uuid not null references public.groups(id) on delete cascade,
  created_by uuid not null references public.profiles(id),
  status     text not null default 'open' check (status in ('open', 'closed')),
  created_at timestamptz not null default now(),
  closed_at  timestamptz
);

create table public.session_options (
  session_id uuid    not null references public.vote_sessions(id) on delete cascade,
  spot_id    integer not null references public.spots(id),
  primary key (session_id, spot_id)
);

create table public.votes (
  session_id uuid     not null,
  user_id    uuid     not null references public.profiles(id) on delete cascade,
  spot_id    integer  not null,
  value      smallint not null check (value in (-1, 1)),   -- 1 = swipe right, -1 = swipe left
  voted_at   timestamptz not null default now(),
  primary key (session_id, user_id, spot_id),
  foreign key (session_id, spot_id) references public.session_options(session_id, spot_id) on delete cascade
);

-- ---------- Indexes (FK columns + the scoreboard access path) ----------
create index restaurants_neighborhood_idx on public.restaurants (neighborhood_id);
create index spots_restaurant_idx         on public.spots (restaurant_id);
create index spots_cuisine_idx            on public.spots (cuisine_id);
create index spots_category_idx            on public.spots (category_id);
create index group_members_user_idx       on public.group_members (user_id);
create index vote_sessions_group_idx      on public.vote_sessions (group_id, created_at desc);
create index session_options_spot_idx     on public.session_options (spot_id);
-- Scoreboard aggregates votes per (session, spot); INCLUDE makes it index-only
create index groups_created_by_idx        on public.groups (created_by);
create index vote_sessions_created_by_idx on public.vote_sessions (created_by);
create index votes_user_idx               on public.votes (user_id);
create index votes_session_spot_idx       on public.votes (session_id, spot_id) include (value);

-- ---------- Helper functions: private schema (not exposed through the API) ----------
create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated;

create function private.is_group_member(gid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.group_members where group_id = gid and user_id = auth.uid()
  );
$$;

create function private.session_group(sid uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select group_id from public.vote_sessions where id = sid;
$$;

create function private.session_is_open(sid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select status = 'open' from public.vote_sessions where id = sid), false);
$$;

-- ---------- RPCs (the only way to create groups / join / start sessions) ----------
create function public.create_group(p_name text) returns public.groups
language plpgsql security definer set search_path = public as $$
declare g public.groups;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  for attempt in 1..5 loop                       -- retry on the (rare) invite-code collision
    begin
      insert into public.groups (name, created_by) values (p_name, auth.uid()) returning * into g;
      exit;
    exception when unique_violation then
      if attempt = 5 then raise; end if;
    end;
  end loop;
  insert into public.group_members (group_id, user_id) values (g.id, auth.uid());
  return g;
end $$;

create function public.join_group(p_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare gid uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select id into gid from public.groups where invite_code = upper(trim(p_code));
  if gid is null then raise exception 'no group with that code'; end if;
  insert into public.group_members (group_id, user_id) values (gid, auth.uid())
    on conflict do nothing;
  return gid;
end $$;

create function public.start_session(p_group uuid, p_n integer default 6) returns uuid
language plpgsql security definer set search_path = public as $$
declare sid uuid;
begin
  if not private.is_group_member(p_group) then raise exception 'not a member of that group'; end if;
  insert into public.vote_sessions (group_id, created_by) values (p_group, auth.uid()) returning id into sid;
  insert into public.session_options (session_id, spot_id)
    select sid, id from public.spots order by random() limit greatest(1, least(p_n, 12));
  return sid;
end $$;

create function public.close_session(p_session uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.vote_sessions
     set status = 'closed', closed_at = now()
   where id = p_session and created_by = auth.uid() and status = 'open';
  if not found then raise exception 'only the session creator can close an open session'; end if;
end $$;

-- ---------- Scoreboard: consensus scoring with window functions ----------
create view public.session_scoreboard with (security_invoker = true) as
with member_ct as (
  select vs.id as session_id, count(gm.user_id) as members
  from public.vote_sessions vs
  join public.group_members gm on gm.group_id = vs.group_id
  group by vs.id
), agg as (
  select so.session_id, so.spot_id,
         count(v.user_id) filter (where v.value =  1) as yes_votes,
         count(v.user_id) filter (where v.value = -1) as no_votes
  from public.session_options so
  left join public.votes v
         on v.session_id = so.session_id and v.spot_id = so.spot_id
  group by so.session_id, so.spot_id
)
select a.session_id,
       a.spot_id,
       s.dish,
       r.name          as restaurant,
       cu.name         as cuisine,
       r.distance_mi,
       r.price_tier,
       s.image_url,
       a.yes_votes,
       a.no_votes,
       a.yes_votes - a.no_votes                                    as net_score,
       m.members,
       round(a.yes_votes::numeric / nullif(m.members, 0), 2)       as agreement,
       rank() over w                                               as position,
       (a.yes_votes - a.no_votes)
         - avg(a.yes_votes - a.no_votes) over (partition by a.session_id) as vs_session_avg
from agg a
join member_ct m        on m.session_id = a.session_id
join public.spots s     on s.id = a.spot_id
join public.restaurants r on r.id = s.restaurant_id
join public.cuisines cu on cu.id = s.cuisine_id
window w as (partition by a.session_id
             order by (a.yes_votes - a.no_votes) desc, a.yes_votes desc);

-- ---------- Row Level Security ----------
alter table public.categories      enable row level security;
alter table public.cuisines        enable row level security;
alter table public.neighborhoods   enable row level security;
alter table public.restaurants     enable row level security;
alter table public.spots           enable row level security;
alter table public.profiles        enable row level security;
alter table public.groups          enable row level security;
alter table public.group_members   enable row level security;
alter table public.vote_sessions   enable row level security;
alter table public.session_options enable row level security;
alter table public.votes           enable row level security;

-- reference data: readable by signed-in users, writable by nobody via the API
create policy ref_read on public.categories    for select to authenticated using (true);
create policy ref_read on public.cuisines      for select to authenticated using (true);
create policy ref_read on public.neighborhoods for select to authenticated using (true);
create policy ref_read on public.restaurants   for select to authenticated using (true);
create policy ref_read on public.spots         for select to authenticated using (true);

-- profiles: anyone signed in can read display names; you manage only your own
create policy profiles_read   on public.profiles for select to authenticated using (true);
create policy profiles_insert on public.profiles for insert to authenticated with check (id = (select auth.uid()));
create policy profiles_update on public.profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

-- groups and membership: visible to members; changes only through the RPCs above
create policy groups_read on public.groups for select to authenticated
  using (private.is_group_member(id));
create policy members_read on public.group_members for select to authenticated
  using (private.is_group_member(group_id));

create policy sessions_read on public.vote_sessions for select to authenticated
  using (private.is_group_member(group_id));
create policy options_read on public.session_options for select to authenticated
  using (private.is_group_member(private.session_group(session_id)));

-- votes: members see all votes in their sessions; you write only your own, only while open
create policy votes_read on public.votes for select to authenticated
  using (private.is_group_member(private.session_group(session_id)));
create policy votes_insert on public.votes for insert to authenticated
  with check (user_id = (select auth.uid())
              and private.is_group_member(private.session_group(session_id))
              and private.session_is_open(session_id));
create policy votes_update on public.votes for update to authenticated
  using      (user_id = (select auth.uid()) and private.session_is_open(session_id))
  with check (user_id = (select auth.uid()) and private.session_is_open(session_id));

-- ---------- Grants (explicit, so this works regardless of project defaults) ----------
grant usage on schema public to authenticated;
grant select on public.categories, public.cuisines, public.neighborhoods,
                public.restaurants, public.spots, public.groups, public.group_members,
                public.vote_sessions, public.session_options, public.session_scoreboard to authenticated;
grant select, insert, update on public.profiles to authenticated;
grant select, insert, update on public.votes    to authenticated;
grant execute on function public.create_group(text), public.join_group(text),
                          public.start_session(uuid, integer), public.close_session(uuid) to authenticated;
revoke execute on function public.create_group(text), public.join_group(text),
                           public.start_session(uuid, integer), public.close_session(uuid) from anon, public;
-- helpers are called by RLS policies as the signed-in user; keep them off the anonymous API role
grant execute on function private.is_group_member(uuid), private.session_group(uuid),
                          private.session_is_open(uuid) to authenticated;

-- ---------- Realtime: push new votes to subscribed clients ----------
alter publication supabase_realtime add table public.votes;
