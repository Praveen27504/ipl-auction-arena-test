-- Rollback-only synthetic trade test. No existing auction data is modified.
BEGIN;
DO $test$
DECLARE
 u uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,5));
 r uuid:=gen_random_uuid(); ta uuid:=gen_random_uuid(); tb uuid:=gen_random_uuid(); tc uuid:=gen_random_uuid();
 a_bowl uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,9));
 a_bat uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,2));
 b_bowl uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,6));
 b_bat uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,5));
 c_bowl uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,6));
 c_bat uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,2));
 o uuid; stale uuid; rejected uuid; res jsonb; i int; revision_before bigint;
BEGIN
 FOR i IN 1..5 LOOP
  INSERT INTO auth.users(id,aud,role,email,created_at,updated_at,raw_app_meta_data,raw_user_meta_data)
  VALUES(u[i],'authenticated','authenticated','cc-trade-test-'||u[i]::text||'@example.invalid',now(),now(),'{}','{}');
 END LOOP;
 INSERT INTO public.rooms(id,code,title,host_id,phase,purse,increment,auction_ended,squad_minimums,auction_format,overseas_max)
 VALUES(r,upper(substr(replace(r::text,'-',''),1,6)),'Synthetic Trade Test',u[4],'auction',120,.25,true,'{"Batter":2,"Bowler":6,"All-rounder":0,"Wicketkeeper":0}'::jsonb,'ipl_classic_325',1);
 INSERT INTO public.teams(id,room_id,name,manager_id,balance) VALUES(ta,r,'Team A',u[1],25),(tb,r,'Team B',u[2],30),(tc,r,'Team C',u[3],40);
 INSERT INTO public.players(id,room_id,name,role,base,status,owner_team,sold_price,nationality)
 SELECT id,r,'A bowler '||ord,'Bowler',.5,'sold',ta,1,'IN' FROM unnest(a_bowl) WITH ORDINALITY t(id,ord)
 UNION ALL SELECT id,r,'A batter '||ord,'Batter',.5,'sold',ta,2,'IN' FROM unnest(a_bat) WITH ORDINALITY t(id,ord)
 UNION ALL SELECT id,r,'B bowler '||ord,'Bowler',.5,'sold',tb,3,'IN' FROM unnest(b_bowl) WITH ORDINALITY t(id,ord)
 UNION ALL SELECT id,r,'B batter '||ord,'Batter',.5,'sold',tb,4,'IN' FROM unnest(b_bat) WITH ORDINALITY t(id,ord)
 UNION ALL SELECT id,r,'C bowler '||ord,'Bowler',.5,'sold',tc,1,CASE WHEN ord=1 THEN 'OS' ELSE 'IN' END FROM unnest(c_bowl) WITH ORDINALITY t(id,ord)
 UNION ALL SELECT id,r,'C batter '||ord,'Batter',.5,'sold',tc,1,'IN' FROM unnest(c_bat) WITH ORDINALITY t(id,ord);
 SELECT coalesce((SELECT revision FROM public.auction_chat_sync WHERE room_id=r),0) INTO revision_before;
 PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
 -- A can trade surplus bowlers, but C must retain its minimum of two bats.
 BEGIN
  PERFORM public.cc_propose_squad_trade(r,tc,a_bowl[1],c_bat[1]);
  RAISE EXCEPTION 'Recipient quota allowed to fall below minimum';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'Requesting %minimum 2%' THEN RAISE; END IF; END;
 -- Unaccepted trades must not appear in room-wide history.
 o:=public.cc_propose_squad_trade(r,tb,a_bowl[1],b_bat[1]);
 PERFORM set_config('request.jwt.claim.sub',u[3]::text,true);
 res:=public.cc_list_squad_trade_history(r);
 IF res<>'[]'::jsonb THEN RAISE EXCEPTION 'Pending trade leaked'; END IF;
 BEGIN
  PERFORM public.cc_respond_squad_trade(r,o,'accept');
  RAISE EXCEPTION 'Third manager accepted offer';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Only the receiving manager can respond' THEN RAISE; END IF; END;
 PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
 res:=public.cc_respond_squad_trade(r,o,'accept');
 IF res->>'status'<>'accepted' THEN RAISE EXCEPTION 'Valid cross-role swap failed'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.players WHERE id=a_bowl[1] AND owner_team=tb AND sold_price=1) OR NOT EXISTS(SELECT 1 FROM public.players WHERE id=b_bat[1] AND owner_team=ta AND sold_price=4) THEN RAISE EXCEPTION 'Ownership or price incorrect'; END IF;
 IF (SELECT balance FROM public.teams WHERE id=ta)<>25 OR (SELECT balance FROM public.teams WHERE id=tb)<>30 THEN RAISE EXCEPTION 'Purses changed'; END IF;
 PERFORM set_config('request.jwt.claim.sub',u[3]::text,true);
 res:=public.cc_list_squad_trade_history(r);
 IF jsonb_array_length(res)<>1 OR res->0->>'id'<>o::text OR res->0->>'offer_player_name'<>'A bowler 1' OR res->0->>'offer_role'<>'Bowler' OR res->0->>'request_role'<>'Batter' OR res->0 ? 'sender_manager' OR res->0 ? 'recipient_manager' THEN RAISE EXCEPTION 'Room-wide history invalid %',res; END IF;
 IF (SELECT revision FROM public.auction_chat_sync WHERE room_id=r)<=revision_before THEN RAISE EXCEPTION 'Room update signal missing'; END IF;
 PERFORM set_config('request.jwt.claim.sub',u[4]::text,true);
 IF jsonb_array_length(public.cc_list_squad_trade_history(r))<>1 THEN RAISE EXCEPTION 'Host cannot see history'; END IF;
 PERFORM set_config('request.jwt.claim.sub',u[5]::text,true);
 BEGIN
  PERFORM public.cc_list_squad_trade_history(r);
  RAISE EXCEPTION 'Outsider read history';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Room participant only' THEN RAISE; END IF; END;

 -- Trade a second and third surplus bowler; simultaneous fourth offer becomes invalid at accept time.
 PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
 o:=public.cc_propose_squad_trade(r,tb,a_bowl[2],b_bat[2]);
 PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
 PERFORM public.cc_respond_squad_trade(r,o,'accept');
 PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
 o:=public.cc_propose_squad_trade(r,tb,a_bowl[3],b_bat[3]);
 stale:=public.cc_propose_squad_trade(r,tb,a_bowl[4],b_bat[4]);
 PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
 PERFORM public.cc_respond_squad_trade(r,o,'accept');
 BEGIN
  PERFORM public.cc_respond_squad_trade(r,stale,'accept');
  RAISE EXCEPTION 'Fourth surplus trade was accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'Offering %minimum 6%' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.players WHERE room_id=r AND owner_team=ta AND role='Bowler')<>6 THEN RAISE EXCEPTION 'Minimum not preserved'; END IF;
 PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
 BEGIN
  PERFORM public.cc_propose_squad_trade(r,tb,a_bowl[4],b_bat[4]);
  RAISE EXCEPTION 'New invalid cross-role trade accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'Offering %minimum 6%' THEN RAISE; END IF; END;

 -- Same-role trade at exact minimum remains legal; declined offers don't enter history.
 o:=public.cc_propose_squad_trade(r,tb,a_bowl[4],b_bowl[1]);
 PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
 PERFORM public.cc_respond_squad_trade(r,o,'decline');
 IF jsonb_array_length(public.cc_list_squad_trade_history(r))<>3 THEN RAISE EXCEPTION 'Declined offer leaked or accepted history missing'; END IF;
 PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
 o:=public.cc_propose_squad_trade(r,tb,a_bowl[4],b_bowl[1]);
 PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
 PERFORM public.cc_respond_squad_trade(r,o,'accept');
 IF jsonb_array_length(public.cc_list_squad_trade_history(r))<>4 THEN RAISE EXCEPTION 'Same-role regression'; END IF;

 -- Overseas cap still enforced.
 UPDATE public.players SET nationality='OS' WHERE id=a_bowl[5];
 PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
 BEGIN
  PERFORM public.cc_propose_squad_trade(r,tc,a_bowl[6],c_bowl[1]);
  RAISE EXCEPTION 'Overseas cap was bypassed';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'This trade would put a franchise over the overseas limit' THEN RAISE; END IF; END;
 -- Trading window still closes when auction is not ended.
 UPDATE public.rooms SET auction_ended=false WHERE id=r;
 BEGIN
  PERFORM public.cc_propose_squad_trade(r,tb,a_bowl[6],b_bowl[2]);
  RAISE EXCEPTION 'Closed trade window was bypassed';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Trading is only open after the auction and before fixtures are generated' THEN RAISE; END IF; END;
END;
$test$;
ROLLBACK;
