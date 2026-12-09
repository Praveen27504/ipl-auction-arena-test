create table public.cc_squad_trade_offers (
 id uuid primary key default gen_random_uuid(),
 room_id uuid not null references public.rooms(id) on delete cascade,
 sender_team uuid not null references public.teams(id) on delete cascade,
 recipient_team uuid not null references public.teams(id) on delete cascade,
 offer_player uuid not null references public.players(id) on delete cascade,
 request_player uuid not null references public.players(id) on delete cascade,
 sender_manager uuid not null,
 recipient_manager uuid not null,
 status text not null default 'pending' check (status in ('pending','accepted','declined','withdrawn','superseded')),
 created_at timestamptz not null default now(),
 resolved_at timestamptz,
 check (sender_team <> recipient_team and offer_player <> request_player and sender_manager <> recipient_manager)
);
alter table public.cc_squad_trade_offers enable row level security;
revoke all on table public.cc_squad_trade_offers from public, anon, authenticated;
create index cc_trade_sender_idx on public.cc_squad_trade_offers(room_id,sender_manager,created_at desc);
create index cc_trade_recipient_idx on public.cc_squad_trade_offers(room_id,recipient_manager,created_at desc);
create index cc_trade_pending_room_idx on public.cc_squad_trade_offers(room_id) where status='pending';

create function public.cc_squad_trades_open(p_room uuid)
returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from public.rooms where id=p_room and auction_ended and current_player is null)
    and not exists(select 1 from public.tournament_fixtures where room_id=p_room)
    and not exists(select 1 from public.tournaments t
      where t.room_id=p_room and (t.status<>'setup' or exists(
       select 1 from public.sim_tournament_settings s where s.tournament_id=t.id)));
$$;

create function public.cc_validate_squad_swap(p_room uuid,p_from uuid,p_to uuid,p_offer uuid,p_request uuid)
returns void language plpgsql set search_path='' as $$
declare a public.players%rowtype; b public.players%rowtype; os_cap integer; n_a integer; n_b integer;
begin
 select * into a from public.players where id=p_offer and room_id=p_room and status='sold' and owner_team=p_from;
 if not found then raise exception 'The offered player is no longer in that squad'; end if;
 select * into b from public.players where id=p_request and room_id=p_room and status='sold' and owner_team=p_to;
 if not found then raise exception 'The requested player is no longer in that squad'; end if;
 if a.role<>b.role then raise exception 'Choose players with the same auction role'; end if;
 if a.nationality is null or a.nationality not in ('IN','OS') or b.nationality is null or b.nationality not in ('IN','OS') then raise exception 'Both players must have a confirmed auction classification'; end if;
 select case when auction_format='test_auction_135' then squad_max else overseas_max end into strict os_cap from public.rooms where id=p_room;
 if a.nationality<>b.nationality then
  select count(*) into n_a from public.players where room_id=p_room and owner_team=p_from and status='sold' and nationality='OS' and id<>p_offer;
  select count(*) into n_b from public.players where room_id=p_room and owner_team=p_to and status='sold' and nationality='OS' and id<>p_request;
  if n_a+(b.nationality='OS')::int>os_cap or n_b+(a.nationality='OS')::int>os_cap then
   raise exception 'This trade would put a franchise over the overseas limit';
  end if;
 end if;
end;
$$;

create function public.cc_list_squad_trades(p_room uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u uuid:=auth.uid(); my_id uuid; offers jsonb;
begin
 if u is null then raise exception 'Sign in first'; end if;
 select t.id into my_id from public.teams t where t.room_id=p_room and t.manager_id=u and t.retired_at is null;
 if not found then raise exception 'Only a franchise manager can view its trade offers'; end if;
 select coalesce(jsonb_agg(to_jsonb(q) order by (q.status='pending') desc,q.created_at desc),'[]'::jsonb) into offers
 from (
  select o.id,o.sender_team,o.recipient_team,o.offer_player,o.request_player,o.status,o.created_at,o.resolved_at,
   a.name as sender_name,b.name as recipient_name,x.name as offer_name,y.name as request_name,
   (o.recipient_team=my_id) as incoming
  from public.cc_squad_trade_offers o
   join public.teams a on a.id=o.sender_team join public.teams b on b.id=o.recipient_team
   join public.players x on x.id=o.offer_player join public.players y on y.id=o.request_player
  where o.room_id=p_room and ((o.sender_team=my_id and o.sender_manager=u) or (o.recipient_team=my_id and o.recipient_manager=u))
  order by (o.status='pending') desc,o.created_at desc limit 60
 ) q;
 return jsonb_build_object('open',public.cc_squad_trades_open(p_room),'offers',offers);
end;
$$;

create function public.cc_propose_squad_trade(p_room uuid,p_to uuid,p_offer uuid,p_request uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); a public.teams%rowtype; b public.teams%rowtype; trade_id uuid;
begin
 if u is null then raise exception 'Sign in first'; end if;
 perform 1 from public.rooms where id=p_room for update;
 if not found then raise exception 'Auction room not found'; end if;
 select * into a from public.teams where room_id=p_room and manager_id=u and retired_at is null for update;
 if not found then raise exception 'Only a franchise manager can propose a trade'; end if;
 if not public.cc_squad_trades_open(p_room) then raise exception 'Trading is only open after the auction and before fixtures are generated'; end if;
 select * into b from public.teams where id=p_to and room_id=p_room and retired_at is null and manager_id is not null for update;
 if not found or b.manager_id=u then raise exception 'Choose another managed franchise in this room'; end if;
 perform public.cc_validate_squad_swap(p_room,a.id,b.id,p_offer,p_request);
 if (select count(*) from public.cc_squad_trade_offers where room_id=p_room and sender_team=a.id and status='pending')>=10 then raise exception 'Withdraw an existing offer before sending another'; end if;
 if exists(select 1 from public.cc_squad_trade_offers where room_id=p_room and sender_team=a.id and recipient_team=b.id and offer_player=p_offer and request_player=p_request and status='pending') then raise exception 'You already sent that offer'; end if;
 insert into public.cc_squad_trade_offers(room_id,sender_team,recipient_team,offer_player,request_player,sender_manager,recipient_manager)
 values(p_room,a.id,b.id,p_offer,p_request,u,b.manager_id) returning id into trade_id;
 return trade_id;
end;
$$;

create function public.cc_respond_squad_trade(p_room uuid,p_trade uuid,p_action text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); o public.cc_squad_trade_offers%rowtype; a public.teams%rowtype; b public.teams%rowtype; new_status text; count_changed integer;
begin
 if u is null then raise exception 'Sign in first'; end if;
 if p_action is null or p_action not in ('accept','decline','withdraw') then raise exception 'Invalid trade action'; end if;
 perform 1 from public.rooms where id=p_room for update;
 if not found then raise exception 'Auction room not found'; end if;
 select * into o from public.cc_squad_trade_offers where id=p_trade and room_id=p_room for update;
 if not found then raise exception 'Offer not found'; end if;
 if p_action='withdraw' then
  if o.sender_manager is distinct from u or not exists(select 1 from public.teams where id=o.sender_team and manager_id=u and retired_at is null) then raise exception 'Only the proposing manager can withdraw this offer'; end if;
 else
  if o.recipient_manager is distinct from u or not exists(select 1 from public.teams where id=o.recipient_team and manager_id=u and retired_at is null) then raise exception 'Only the receiving manager can respond'; end if;
 end if;
 if o.status<>'pending' then raise exception 'This offer is no longer pending'; end if;
 new_status:=case p_action when 'accept' then 'accepted' when 'decline' then 'declined' else 'withdrawn' end;
 if p_action='accept' then
  if not public.cc_squad_trades_open(p_room) then raise exception 'Trading is only open after the auction and before fixtures are generated'; end if;
  select * into a from public.teams where id=o.sender_team and room_id=p_room and retired_at is null for update;
  select * into b from public.teams where id=o.recipient_team and room_id=p_room and retired_at is null for update;
  if a.manager_id is distinct from o.sender_manager or b.manager_id is distinct from o.recipient_manager then raise exception 'A franchise manager has changed; create a new offer'; end if;
  perform public.cc_validate_squad_swap(p_room,o.sender_team,o.recipient_team,o.offer_player,o.request_player);
  update public.players set owner_team=case when id=o.offer_player then o.recipient_team else o.sender_team end
   where room_id=p_room and status='sold' and ((id=o.offer_player and owner_team=o.sender_team) or (id=o.request_player and owner_team=o.recipient_team));
  get diagnostics count_changed=row_count;
  if count_changed<>2 then raise exception 'Squads changed before the trade could finish'; end if;
  -- Preserve unaffected XIs and never edit auction bid/sale history or purses.
  delete from public.playing_xis x where x.room_id=p_room and
   ((x.team_id=o.sender_team and o.offer_player=any(x.player_ids)) or (x.team_id=o.recipient_team and o.request_player=any(x.player_ids)));
  update public.cc_squad_trade_offers set status='superseded',resolved_at=now()
   where room_id=p_room and id<>o.id and status='pending'
    and (offer_player in (o.offer_player,o.request_player) or request_player in (o.offer_player,o.request_player));
 end if;
 update public.cc_squad_trade_offers set status=new_status,resolved_at=now() where id=o.id;
 return jsonb_build_object('status',new_status);
end;
$$;

revoke all on function public.cc_squad_trades_open(uuid), public.cc_validate_squad_swap(uuid,uuid,uuid,uuid,uuid), public.cc_list_squad_trades(uuid), public.cc_propose_squad_trade(uuid,uuid,uuid,uuid), public.cc_respond_squad_trade(uuid,uuid,text) from public, anon, authenticated;
grant execute on function public.cc_list_squad_trades(uuid),public.cc_propose_squad_trade(uuid,uuid,uuid,uuid),public.cc_respond_squad_trade(uuid,uuid,text) to authenticated;
