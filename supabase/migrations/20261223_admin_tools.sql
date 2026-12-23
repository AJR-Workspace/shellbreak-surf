-- Admin panel: on/off switches, announcements and player lookup (rename / block).
-- Every surf_dev_* function here checks is_dev on the server. surf_live is the only public one, and it only reads.

create table surf.switches(
  key text primary key check (key in ('shop','holiday','locals','sharks','chat','story')),
  is_on boolean not null default true,
  by_player uuid references surf.players(id),
  at timestamptz not null default now());
alter table surf.switches enable row level security;

create table surf.announcements(
  id bigint generated always as identity primary key,
  body text not null check (char_length(body) between 3 and 140),
  by_player uuid not null references surf.players(id),
  created_at timestamptz not null default now(),
  ends_at timestamptz,
  ended_at timestamptz);
alter table surf.announcements enable row level security;

-- a record of who renamed or blocked whom
create table surf.dev_actions(
  id bigint generated always as identity primary key,
  by_player uuid not null references surf.players(id),
  to_player uuid not null references surf.players(id),
  kind text not null, detail text,
  at timestamptz not null default now());
alter table surf.dev_actions enable row level security;

alter table surf.players add column blocked_at timestamptz, add column prev_uname text, add column name_lock_until timestamptz;
create index players_prev_uname on surf.players(prev_uname) where prev_uname is not null;

create function surf.is_off(p_key text) returns boolean language sql stable set search_path to '' as
$function$ select exists(select 1 from surf.switches where key=p_key and not is_on) $function$;

create function surf.dev_who(p_token uuid) returns uuid language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.who(p_token);
begin
  if not exists(select 1 from surf.players where id=pid and is_dev) then raise exception 'not_dev' using errcode='42501'; end if;
  return pid;
end $function$;

-- what every player's game asks for: which things are switched off, and the current announcement
create function public.surf_live() returns json language sql stable security definer set search_path to '' as $function$
  select json_build_object(
    'off',(select coalesce(json_agg(key order by key),'[]'::json) from surf.switches where not is_on),
    'ann',(select json_build_object('id',a.id,'body',a.body) from
      (select * from surf.announcements order by id desc limit 1) a where a.ended_at is null and (a.ends_at is null or a.ends_at>now()))) $function$;

-- ---------- switches and announcements ----------
create function public.surf_dev_live(p_token uuid) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token);
begin
  return json_build_object('live',public.surf_live(),
    'switches',(select coalesce(json_agg(json_build_object('key',s.key,'on',s.is_on,'by',p.display_name,'at',s.at)),'[]'::json) from surf.switches s left join surf.players p on p.id=s.by_player),
    'anns',(select coalesce(json_agg(json_build_object('id',q.id,'body',q.body,'by',q.display_name,'at',q.created_at,'ends',q.ends_at,'ended',q.ended_at) order by q.id desc),'[]'::json)
      from (select a.*,p.display_name from surf.announcements a join surf.players p on p.id=a.by_player order by a.id desc limit 10) q));
end $function$;

create function public.surf_dev_switch(p_token uuid, p_key text, p_on boolean) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token);
begin
  if p_on is null or p_key is null or p_key not in ('shop','holiday','locals','sharks','chat','story') then raise exception 'bad_switch' using errcode='22023'; end if;
  insert into surf.switches(key,is_on,by_player,at) values(p_key,p_on,pid,now())
    on conflict(key) do update set is_on=excluded.is_on,by_player=excluded.by_player,at=now();
  return public.surf_dev_live(p_token);
end $function$;

create function public.surf_dev_announce(p_token uuid, p_body text, p_days integer) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token); t text:=btrim(regexp_replace(coalesce(p_body,''),'\s+',' ','g'));
begin
  if char_length(t)<3 or char_length(t)>140 then raise exception 'bad_text' using errcode='22023'; end if;
  if p_days is not null and (p_days<1 or p_days>90) then raise exception 'bad_days' using errcode='22023'; end if;
  if (select count(*) from surf.announcements where created_at>now()-interval '24 hours')>=20 then raise exception 'too_many' using errcode='54000'; end if;
  update surf.announcements set ended_at=now() where ended_at is null and (ends_at is null or ends_at>now());
  insert into surf.announcements(body,by_player,ends_at) values(t,pid,now()+make_interval(days=>p_days));
  return public.surf_dev_live(p_token);
end $function$;

create function public.surf_dev_announce_end(p_token uuid) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token);
begin
  update surf.announcements set ended_at=now() where ended_at is null and (ends_at is null or ends_at>now());
  return public.surf_dev_live(p_token);
end $function$;

-- ---------- player lookup ----------
-- no search = every account, 100 at a time in the chosen order (our own test accounts only show in a search)
create function public.surf_dev_players(p_token uuid, p_q text, p_sort text default 'seen', p_from integer default 0) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token); q text:=lower(btrim(coalesce(p_q,''))); fr int:=greatest(0,coalesce(p_from,0));
begin
  return (with t as (select b.player_id, rank() over(order by sum(b.score) desc) r from surf.best b join surf.players bp on bp.id=b.player_id
        where b.spot !~ '^zz' and b.score>0 and bp.blocked_at is null group by b.player_id),
      m as (select p.id,p.uname,p.display_name,p.is_dev,p.created_at,p.last_seen,p.blocked_at,p.prev_uname,t.r,
          case when jsonb_typeof(p.save->'shells')='number' then floor((p.save->>'shells')::numeric) else 0 end shells,
          case when jsonb_typeof(p.save->'waves')='number' then floor((p.save->>'waves')::numeric) else 0 end waves,
          case when jsonb_typeof(p.save->'career'->'cp')='number' then (p.save->'career'->>'cp')::numeric else 0 end cp
        from surf.players p left join t on t.player_id=p.id
        where case when q='' then p.uname not like 'zz\_selftest%' else position(q in p.uname)>0 or position(q in coalesce(p.prev_uname,''))>0 end),
      o as (select m.*,row_number() over(order by (m.uname=q) desc, case when p_sort='shells' then m.shells when p_sort='rank' then m.cp end desc nulls last,
          case when p_sort='name' then m.uname end, case when p_sort='joined' then m.created_at end desc nulls last, m.last_seen desc nulls last, m.id) n from m)
    select json_build_object('total',(select count(*) from m),'rows',coalesce(json_agg(json_build_object('id',o.id,'name',o.display_name,'dev',o.is_dev,'joined',o.created_at,'seen',o.last_seen,
        'shells',o.shells,'waves',o.waves,'cp',o.cp,'world',o.r,'blocked',o.blocked_at,'was',o.prev_uname) order by o.n),'[]'::json))
    from o where o.n>fr and o.n<=fr+100);
end $function$;

create function public.surf_dev_rename(p_token uuid, p_player uuid, p_name text) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token); u text:=btrim(coalesce(p_name,'')); p surf.players;
begin
  select * into p from surf.players where id=p_player for update;
  if p.id is null then raise exception 'no_player' using errcode='P0002'; end if;
  if p.is_dev then raise exception 'is_dev' using errcode='42501'; end if;
  if u !~ '^[A-Za-z0-9_ ]{3,16}$' then raise exception 'bad_username' using errcode='22023'; end if;
  if u=p.username then raise exception 'same_name' using errcode='22023'; end if;
  if exists(select 1 from surf.players where (uname=lower(u) or prev_uname=lower(u)) and id<>p.id) then raise exception 'name_taken' using errcode='23505'; end if;
  -- the old name still works for signing in, and nobody else can take it
  update surf.players set username=u,display_name=u,prev_uname=case when p.uname=lower(u) then prev_uname else p.uname end,last_rename=now(),name_lock_until=now()+interval '30 days' where id=p.id;
  insert into surf.dev_actions(by_player,to_player,kind,detail) values(pid,p.id,'rename',p.display_name||' -> '||u);
  return json_build_object('name',u);
end $function$;

create function public.surf_dev_block(p_token uuid, p_player uuid, p_on boolean) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token); p surf.players;
begin
  select * into p from surf.players where id=p_player for update;
  if p.id is null then raise exception 'no_player' using errcode='P0002'; end if;
  if p.is_dev then raise exception 'is_dev' using errcode='42501'; end if;
  update surf.players set blocked_at=case when coalesce(p_on,false) then now() end where id=p.id;
  insert into surf.dev_actions(by_player,to_player,kind) values(pid,p.id,case when coalesce(p_on,false) then 'block' else 'unblock' end);
  return json_build_object('blocked',coalesce(p_on,false));
end $function$;

-- ---------- existing functions: respect blocks, name locks and the shop switch ----------
create or replace function surf.who(p_token uuid) returns uuid language plpgsql security definer set search_path to '' as $function$
declare pid uuid;
begin
  update surf.sessions set last_seen=now() where token=p_token and not ended and last_seen>now()-interval '180 days' returning player_id into pid;
  if pid is null then raise exception 'not_signed_in' using errcode='28000'; end if;
  if exists(select 1 from surf.players where id=pid and blocked_at is not null) then raise exception 'blocked' using errcode='42501'; end if;
  update surf.players set last_seen=now() where id=pid and last_seen<now()-interval '5 minutes';
  return pid;
end $function$;

create or replace function public.surf_login(p_username text, p_password text) returns json language plpgsql security definer set search_path to '' as $function$
declare u text:=lower(btrim(coalesce(p_username,''))); p surf.players; tok uuid;
begin
  if (select count(*) from surf.login_fails where uname=u and at>now()-interval '10 minutes')>=8 then raise exception 'too_many_tries' using errcode='54000'; end if;
  select * into p from surf.players where uname=u;
  if p.id is null then select * into p from surf.players where prev_uname=u order by last_rename desc nulls last limit 1; end if;
  if p.id is null or p.pass_hash<>extensions.crypt(coalesce(p_password,''),p.pass_hash) then
    insert into surf.login_fails(uname) values(u); raise exception 'wrong_login' using errcode='28P01'; end if;
  if p.blocked_at is not null then raise exception 'blocked' using errcode='42501'; end if;
  insert into surf.sessions(player_id) values(p.id) returning token into tok;
  return json_build_object('token',tok,'name',p.display_name,'save',p.save);
end $function$;

create or replace function public.surf_signup(p_username text, p_password text) returns json language plpgsql security definer set search_path to '' as $function$
declare u text:=btrim(coalesce(p_username,'')); pid uuid; tok uuid;
begin
  if u !~ '^[A-Za-z0-9_ ]{3,16}$' then raise exception 'bad_username' using errcode='22023'; end if;
  if length(coalesce(p_password,''))<6 or length(p_password)>72 then raise exception 'bad_password' using errcode='22023'; end if;
  if exists(select 1 from surf.players where uname=lower(u) or prev_uname=lower(u)) then raise exception 'name_taken' using errcode='23505'; end if;
  insert into surf.players(username,display_name,pass_hash) values(u,u,extensions.crypt(p_password,extensions.gen_salt('bf',8))) returning id into pid;
  insert into surf.sessions(player_id) values(pid) returning token into tok;
  return json_build_object('token',tok,'name',u,'save',null);
end $function$;

create or replace function public.surf_rename(p_token uuid, p_name text, p_pay boolean default false) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.who(p_token); u text:=btrim(coalesce(p_name,'')); p surf.players; sh int; paid boolean:=false;
begin
  if pid is null then raise exception 'not_signed_in' using errcode='28000'; end if;
  if u !~ '^[A-Za-z0-9_ ]{3,16}$' then raise exception 'bad_username' using errcode='22023'; end if;
  select * into p from surf.players where id=pid for update;
  if u=p.username then raise exception 'same_name' using errcode='22023'; end if;
  if p.name_lock_until>now() then raise exception 'name_locked' using errcode='42501'; end if;
  if exists(select 1 from surf.players where (uname=lower(u) or prev_uname=lower(u)) and id<>pid) then raise exception 'name_taken' using errcode='23505'; end if;
  if p.last_rename is not null and p.last_rename+interval '5 days'>now() then
    if not coalesce(p_pay,false) then raise exception 'rename_wait' using errcode='22023'; end if;
    sh:=coalesce((p.save->>'shells')::int,0);
    if sh<1000 then raise exception 'not_enough_shells' using errcode='22023'; end if;
    p.save:=jsonb_set(p.save,'{shells}',to_jsonb(sh-1000));paid:=true;
  end if;
  if p.save is not null then p.save:=jsonb_set(p.save,'{name}',to_jsonb(u)); end if;
  update surf.players set username=u,display_name=u,last_rename=now(),save=p.save,save_updated=case when p.save is null then save_updated else now() end where id=pid;
  return json_build_object('name',u,'paid',paid,'shells',(p.save->>'shells')::int,'next_free',now()+interval '5 days');
end $function$;

-- also tells the game the name a developer gave this player ('nm', only while that name is locked)
create or replace function public.surf_claim(p_token uuid) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.who(p_token); g int; d boolean; f text; b boolean; nm text;
begin
  if pid is null then return null; end if;
  select shell_grant,is_dev,grant_from,case when name_lock_until>now() then display_name end into g,d,f,nm from surf.players where id=pid for update;
  update surf.players set shell_grant=0, grant_from=null where id=pid;
  select pid in (select id from surf.players where uname not like 'zz\_selftest%' order by created_at, id limit 50) into b;
  return json_build_object('grant',coalesce(g,0),'dev',coalesce(d,false),'from',f,'b50',b,'nm',nm);
end $function$;

create or replace function public.surf_shop_begin(p_token uuid, p_sku text, p_kind text, p_shells integer, p_cents integer, p_currency text, p_email text, p_live boolean, p_cap integer) returns json language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.who(p_token); nm text; spent int; rid uuid;
begin
  if pid is null then raise exception 'not_signed_in' using errcode='28000'; end if;
  if surf.is_off('shop') then raise exception 'shop_closed' using errcode='42501'; end if;
  select display_name into nm from surf.players where id=pid for update;
  select coalesce(sum(amount_cents),0) into spent from surf.purchases
    where player_id=pid and status='paid' and paid_at > now() - interval '30 days';
  if spent + p_cents > p_cap then raise exception 'cap' using errcode='54000'; end if;
  if (select count(*) from surf.purchases where player_id=pid and status='pending' and created_at > now() - interval '10 minutes') >= 5 then
    raise exception 'too_many' using errcode='54000'; end if;
  insert into surf.purchases(player_id,sku,kind,shells,amount_cents,currency,parent_email,live)
    values(pid,p_sku,p_kind,p_shells,p_cents,p_currency,left(p_email,200),p_live) returning id into rid;
  return json_build_object('id',rid,'name',nm,'spent30',spent);
end $function$;

-- blocked players don't show on the boards (their scores are kept, so unblocking brings them back)
create or replace function public.surf_leaderboard(p_spot text, p_limit integer default 10) returns table(rank bigint, name text, score integer, barrel numeric) language sql stable security definer set search_path to '' as $function$
  select rank() over(order by b.score desc), p.display_name, b.score, b.barrel
  from surf.best b join surf.players p on p.id=b.player_id
  where b.spot=p_spot and p.blocked_at is null order by b.score desc limit least(greatest(coalesce(p_limit,10),1),50) $function$;

create or replace function public.surf_overall(p_limit integer default 20) returns table(rank bigint, name text, total bigint, spots bigint, barrel numeric) language sql stable security definer set search_path to '' as $function$
  with t as (select b.player_id, sum(b.score)::bigint tot, count(*)::bigint n, max(b.barrel) br
             from surf.best b where b.spot !~ '^zz' and b.score>0 group by b.player_id)
  select rank() over(order by t.tot desc), p.display_name, t.tot, t.n, t.br
  from t join surf.players p on p.id=t.player_id where p.blocked_at is null
  order by t.tot desc limit least(greatest(coalesce(p_limit,20),1),50) $function$;

create or replace function public.surf_daily_top(p_limit integer default 20) returns table(name text, score integer, barrel numeric) language sql stable security definer set search_path to '' as $function$
  select p.display_name, d.score, d.barrel from surf.daily d join surf.players p on p.id=d.player_id
  where d.day=public.surf_day() and d.score>0 and p.blocked_at is null order by d.score desc, d.updated_at asc limit least(greatest(coalesce(p_limit,20),1),50) $function$;

create or replace function public.surf_survival_top(p_limit integer default 20) returns table(name text, waves integer, ft integer, score integer) language sql stable security definer set search_path to '' as $function$
  select p.display_name, s.waves, s.ft, s.score from surf.survival s join surf.players p on p.id=s.player_id
  where p.blocked_at is null order by s.waves desc, s.score desc, s.updated_at asc limit least(greatest(coalesce(p_limit,20),1),50) $function$;

create or replace function public.surf_weekly_top(p_limit integer default 20) returns table(name text, score integer, barrel numeric, spot text, week text) language sql stable security definer set search_path to '' as $function$
  select p.display_name, w.score, w.barrel, w.spot, w.week from surf.weekly w join surf.players p on p.id=w.player_id
  where w.week=public.surf_week() and p.blocked_at is null order by w.score desc, w.updated_at asc limit least(greatest(coalesce(p_limit,20),1),50) $function$;
