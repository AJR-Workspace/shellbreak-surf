-- The Playing slide: a developer asks a player who is surfing alone if they can join. Adds one table and five functions, changes nothing that exists.
create table surf.join_asks(
  id uuid primary key default gen_random_uuid(),
  by_player uuid not null references surf.players(id) on delete cascade,
  to_player uuid not null references surf.players(id) on delete cascade,
  at timestamptz not null default now(),
  room text, said_no boolean not null default false);
create index join_asks_by on surf.join_asks(by_player);
create index join_asks_to on surf.join_asks(to_player);
alter table surf.join_asks enable row level security;

-- developer: ask a player by name
create function public.surf_dev_join(p_token uuid,p_name text) returns uuid language plpgsql security definer set search_path to '' as $$
declare pid uuid:=surf.dev_who(p_token); t uuid; r uuid;
begin
  select id into t from surf.players where uname=lower(trim(p_name)) and blocked_at is null and id<>pid;
  if t is null then raise exception 'no_player' using errcode='P0002'; end if;
  delete from surf.join_asks where at<now()-interval '1 day' or by_player=pid;
  insert into surf.join_asks(by_player,to_player) values(pid,t) returning id into r;
  return r;
end $$;

-- player: is this ask real, and is it for me?
create function public.surf_join_ask(p_token uuid,p_id uuid) returns json language plpgsql security definer set search_path to '' as $$
declare pid uuid:=surf.who(p_token);
begin
  return (select json_build_object('by',p.display_name) from surf.join_asks a join surf.players p on p.id=a.by_player
    where a.id=p_id and a.to_player=pid and p.is_dev and a.room is null and not a.said_no and a.at>now()-interval '45 seconds');
end $$;

-- player: yes (with the room that was opened) or no (null). Only the first answer counts
create function public.surf_join_answer(p_token uuid,p_id uuid,p_room text) returns void language plpgsql security definer set search_path to '' as $$
declare pid uuid:=surf.who(p_token);
begin
  if p_room is not null and p_room !~ '^[A-Z]{4}$' then raise exception 'bad_room' using errcode='22023'; end if;
  update surf.join_asks set room=p_room,said_no=(p_room is null) where id=p_id and to_player=pid and room is null and not said_no and at>now()-interval '90 seconds';
end $$;

-- developer: has my ask been answered?
create function public.surf_dev_join_state(p_token uuid,p_id uuid) returns json language plpgsql security definer set search_path to '' as $$
declare pid uuid:=surf.dev_who(p_token);
begin
  return (select json_build_object('room',a.room,'no',a.said_no) from surf.join_asks a where a.id=p_id and a.by_player=pid);
end $$;

-- developer: how many people are playing without an account (a number only)
create function public.surf_dev_playing(p_token uuid) returns json language plpgsql security definer set search_path to '' as $$
declare pid uuid:=surf.dev_who(p_token);
begin
  return json_build_object('guests',(select count(distinct v.visitor) from surf.visits v
    where v.last_at>now()-interval '2 minutes' and v.secs>=10 and not v.signed_in
      and not exists(select 1 from surf.visits x where x.visitor=v.visitor and x.is_dev)));
end $$;
