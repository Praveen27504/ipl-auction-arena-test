-- Permit cross-role trades only from each team's surplus. Retain existing trade window, approvals, nationality caps and price history.
CREATE OR REPLACE FUNCTION public.cc_validate_squad_swap(p_room uuid, p_from uuid, p_to uuid, p_offer uuid, p_request uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare a public.players%rowtype; b public.players%rowtype; os_cap integer; n_a integer; n_b integer; requirements jsonb; min_a integer; min_b integer;
begin
 select * into a from public.players where id=p_offer and room_id=p_room and status='sold' and owner_team=p_from;
 if not found then raise exception 'The offered player is no longer in that squad'; end if;
 select * into b from public.players where id=p_request and room_id=p_room and status='sold' and owner_team=p_to;
 if not found then raise exception 'The requested player is no longer in that squad'; end if;
 if a.role not in ('Batter','Bowler','All-rounder','Wicketkeeper') or b.role not in ('Batter','Bowler','All-rounder','Wicketkeeper') then
  raise exception 'Both players must have a confirmed auction role';
 end if;
 -- A one-for-one swap cannot change squad sizes. Only outgoing roles can decrease.
 -- Same-role swaps retain their existing behavior, even for an incomplete old squad.
 if a.role<>b.role then
  select squad_minimums into strict requirements from public.rooms where id=p_room;
  min_a:=greatest(0,coalesce((requirements->>a.role)::integer,0));
  min_b:=greatest(0,coalesce((requirements->>b.role)::integer,0));
  select count(*) into n_a from public.players where room_id=p_room and owner_team=p_from and status='sold' and role=a.role and id<>p_offer;
  select count(*) into n_b from public.players where room_id=p_room and owner_team=p_to and status='sold' and role=b.role and id<>p_request;
  if n_a<min_a then raise exception 'Offering % would leave your franchise with % % (minimum %)',a.name,n_a,a.role,min_a; end if;
  if n_b<min_b then raise exception 'Requesting % would leave the other franchise with % % (minimum %)',b.name,n_b,b.role,min_b; end if;
 end if;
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
$function$;

CREATE OR REPLACE FUNCTION public.cc_respond_squad_trade(p_room uuid, p_trade uuid, p_action text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 update public.cc_squad_trade_offers set status=new_status,resolved_at=clock_timestamp() where id=o.id;
 if new_status='accepted' then perform public.auction_chat_bump(p_room); end if;
 return jsonb_build_object('status',new_status);
end;
$function$;

CREATE OR REPLACE FUNCTION public.cc_list_squad_trade_history(p_room uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare history jsonb;
begin
 if not auction_chat_private.is_member(p_room) then raise exception 'Room participant only'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',o.id,'sender_team',o.sender_team,'recipient_team',o.recipient_team,
  'sender_team_name',a.name,'recipient_team_name',b.name,
  'offer_player',o.offer_player,'request_player',o.request_player,
  'offer_player_name',x.name,'request_player_name',y.name,
  'offer_role',x.role,'request_role',y.role,'resolved_at',o.resolved_at
 ) order by o.resolved_at asc,o.id asc),'[]'::jsonb) into history
 from public.cc_squad_trade_offers o
 join public.teams a on a.id=o.sender_team and a.room_id=o.room_id
 join public.teams b on b.id=o.recipient_team and b.room_id=o.room_id
 join public.players x on x.id=o.offer_player and x.room_id=o.room_id
 join public.players y on y.id=o.request_player and y.room_id=o.room_id
 where o.room_id=p_room and o.status='accepted';
 return history;
end;
$function$;
REVOKE ALL ON FUNCTION public.cc_list_squad_trade_history(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cc_list_squad_trade_history(uuid) TO authenticated;
CREATE INDEX IF NOT EXISTS cc_squad_trade_accepted_history_idx ON public.cc_squad_trade_offers(room_id,resolved_at,id) WHERE status='accepted';
