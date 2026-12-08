-- Shell Shop: spend cap + refunds (replaces the first surf_shop_begin). Applied via Supabase MCP.
drop function if exists public.surf_shop_begin(uuid,text,text,int,int,text,text,boolean);
create or replace function public.surf_shop_begin(p_token uuid, p_sku text, p_kind text, p_shells int, p_cents int, p_currency text, p_email text, p_live boolean, p_cap int)
returns json language plpgsql security definer set search_path to '' as $$
declare pid uuid:=surf.who(p_token); nm text; spent int; rid uuid;
begin
  if pid is null then raise exception 'not_signed_in' using errcode='28000'; end if;
  select display_name into nm from surf.players where id=pid for update;
  select coalesce(sum(amount_cents),0) into spent from surf.purchases
    where player_id=pid and status='paid' and paid_at > now() - interval '30 days';
  if spent + p_cents > p_cap then raise exception 'cap' using errcode='54000'; end if;
  if (select count(*) from surf.purchases where player_id=pid and status='pending' and created_at > now() - interval '10 minutes') >= 5 then
    raise exception 'too_many' using errcode='54000'; end if;
  insert into surf.purchases(player_id,sku,kind,shells,amount_cents,currency,parent_email,live)
    values(pid,p_sku,p_kind,p_shells,p_cents,p_currency,left(p_email,200),p_live) returning id into rid;
  return json_build_object('id',rid,'name',nm,'spent30',spent);
end $$;
create or replace function public.surf_shop_refund(p_payment text)
returns void language sql security definer set search_path to '' as $$
  update surf.purchases set status='refunded' where stripe_payment=p_payment and status='paid';
$$;
revoke all on function public.surf_shop_begin(uuid,text,text,int,int,text,text,boolean,int) from public, anon, authenticated;
revoke all on function public.surf_shop_refund(text) from public, anon, authenticated;
grant execute on function public.surf_shop_begin(uuid,text,text,int,int,text,text,boolean,int) to service_role;
grant execute on function public.surf_shop_refund(text) to service_role;
