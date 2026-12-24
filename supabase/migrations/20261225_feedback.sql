-- Anonymous answers to "How's the game so far?". Many players are children, so nothing here says who answered:
-- no account, no visit id, no address. Contact details typed by mistake are blanked before saving.
create table surf.feedback(
  id bigint generated always as identity primary key,
  mood text not null check (mood in ('love','ok','bad')),
  tags text[] not null default '{}',
  body text check (char_length(body)<=200),
  device text not null default 'computer',
  waves integer not null default 0,
  is_dev boolean not null default false,
  at timestamptz not null default now()
);
create index feedback_at on surf.feedback(at desc);
alter table surf.feedback enable row level security;

create function public.surf_feedback(p_info jsonb)
returns void language plpgsql security definer set search_path to '' as $f$
declare i jsonb:=coalesce(p_info,'{}'::jsonb); t text; g text[];
begin
  if jsonb_typeof(i)<>'object' or length(i::text)>3000 or coalesce(i->>'mood','') not in ('love','ok','bad') then raise exception 'bad_feedback' using errcode='22023'; end if;
  if (select count(*) from surf.feedback where at>now()-interval '24 hours')>=1000 then raise exception 'too_many' using errcode='54000'; end if;
  if jsonb_typeof(i->'tags')='array' then
    select array_agg(distinct x) into g from jsonb_array_elements_text(i->'tags') x where x in ('hard','confusing','slow','controls','bored','broken');
  end if;
  t:=left(btrim(regexp_replace(coalesce(i->>'text',''),'[[:cntrl:]]+',' ','g')),200);
  t:=regexp_replace(t,'[^[:space:]]+@[^[:space:]]+','***','g');              -- email addresses
  t:=regexp_replace(t,'@[[:alnum:]_.]+','***','g');                           -- @usernames
  t:=regexp_replace(t,'(https?://|www\.)[^[:space:]]+','***','gi');          -- links
  t:=regexp_replace(t,'\+?[0-9][0-9 ()-]{6,}[0-9]','***','g');               -- phone numbers
  insert into surf.feedback(mood,tags,body,device,waves,is_dev)
  values(i->>'mood',coalesce(g,'{}'),nullif(left(t,200),''),case when i->>'device' in ('phone','tablet','computer') then i->>'device' else 'computer' end,
    case when i->>'waves' ~ '^[0-9]{1,5}$' then (i->>'waves')::int else 0 end,coalesce(i->>'dev','')='true');
end $f$;

create function public.surf_dev_feedback(p_token uuid)
returns json language plpgsql security definer set search_path to '' as $f$
declare pid uuid:=surf.who(p_token);
begin
  if not exists(select 1 from surf.players where id=pid and is_dev) then raise exception 'not_dev' using errcode='42501'; end if;
  return json_build_object(
    'total',(select count(*) from surf.feedback where not is_dev),
    'moods',(select coalesce(json_object_agg(mood,n),'{}'::json) from (select mood,count(*) n from surf.feedback where not is_dev group by 1) q),
    'tags',(select coalesce(json_object_agg(k,n),'{}'::json) from (select k,count(*) n from surf.feedback f,unnest(f.tags) k where not is_dev group by 1) q),
    'rows',(select coalesce(json_agg(json_build_object('mood',r.mood,'tags',r.tags,'text',r.body,'device',r.device,'at',r.at,'dev',r.is_dev) order by r.id desc),'[]'::json) from (select * from surf.feedback order by id desc limit 100) r));
end $f$;
