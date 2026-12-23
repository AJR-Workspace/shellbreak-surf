-- The game's owner: the one developer account that may put updates live from the admin panel.
alter table surf.players add column if not exists is_owner boolean not null default false;
update surf.players set is_owner=true where uname='gman' and is_dev;

-- true only for a signed-in owner; used by the admin panel to show the slide, and by the game-updates function before it does anything
create or replace function public.surf_dev_owner(p_token uuid) returns boolean language plpgsql security definer set search_path to '' as $function$
declare pid uuid:=surf.dev_who(p_token);
begin
  return exists(select 1 from surf.players where id=pid and is_owner and is_dev);
end $function$;
grant execute on function public.surf_dev_owner(uuid) to anon, authenticated;
