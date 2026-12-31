-- Run only in an isolated test database after applying the clue-length migration.
-- All generated fixture rows and changes are rolled back.
BEGIN;
DO $test$
DECLARE
  u uuid[] := ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
  p uuid[] := ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
  v_room_id uuid := gen_random_uuid();
  v_code text := upper(substr(replace(gen_random_uuid()::text,'-',''),1,6));
  v_round_id uuid;
  v_active_user uuid;
  v_active_player uuid;
  v_other uuid;
  v_result jsonb;
  v_clue text;
  v_duration interval;
  i integer;
BEGIN
  FOR i IN 1..3 LOOP
    INSERT INTO auth.users(id,aud,role,email,created_at,updated_at,raw_app_meta_data,raw_user_meta_data)
    VALUES(u[i],'authenticated','authenticated','cc-clue-test-'||u[i]::text||'@example.invalid',now(),now(),'{}','{}');
  END LOOP;
  INSERT INTO public.impostor_rooms(id,code,host_id,status,max_players,total_rounds,current_round,difficulty,clues_per_player,clue_seconds,decoy_mode,blind_impostor)
    VALUES(v_room_id,v_code,u[1],'playing',3,4,0,'normal',2,30,false,true);
  FOR i IN 1..3 LOOP
    INSERT INTO public.impostor_players(id,room_id,user_id,display_name) VALUES(p[i],v_room_id,u[i],'Synthetic clue tester '||i);
  END LOOP;
  v_round_id:=public.impostor_create_round_internal(v_room_id);
  FOR i IN 1..3 LOOP
    PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
    v_result:=public.impostor_acknowledge_role(v_room_id,v_round_id);
  END LOOP;
  IF v_result->>'phase' <> 'clues' THEN RAISE EXCEPTION 'Ready phase failed'; END IF;

  SELECT pp.id,pp.user_id INTO v_active_player,v_active_user
    FROM public.impostor_roles a JOIN public.impostor_players pp ON pp.id=a.player_id
    WHERE a.round_id=v_round_id AND a.turn_order=1;
  SELECT pp.user_id INTO v_other FROM public.impostor_players pp
    WHERE pp.room_id=v_room_id AND pp.id<>v_active_player LIMIT 1;
  PERFORM set_config('request.jwt.claim.sub',v_other::text,true);
  BEGIN
    PERFORM public.impostor_submit_clue(v_room_id,v_round_id,1,'not my turn',false);
    RAISE EXCEPTION 'Wrong player was allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'It is not your turn' THEN RAISE; END IF; END;

  PERFORM set_config('request.jwt.claim.sub',v_active_user::text,true);
  BEGIN
    PERFORM public.impostor_submit_clue(v_room_id,v_round_id,1,'   ',false);
    RAISE EXCEPTION 'Blank clue was allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Enter a valid clue' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.impostor_submit_clue(v_room_id,v_round_id,1,repeat('x',81),false);
    RAISE EXCEPTION '81 characters were allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Enter a valid clue' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.impostor_submit_clue(v_room_id,v_round_id,1,'[TIME EXPIRED]',false);
    RAISE EXCEPTION 'Reserved clue was allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Reserved clue text' THEN RAISE; END IF; END;

  v_result:=public.impostor_submit_clue(v_room_id,v_round_id,1,'  A player who bats and bowls well   ',false);
  IF (v_result->>'current_turn')::int <> 2 THEN RAISE EXCEPTION 'Clue turn did not advance %',v_result; END IF;
  SELECT c.clue INTO v_clue FROM public.impostor_clues c WHERE c.round_id=v_round_id AND c.player_id=v_active_player;
  IF v_clue<>'A player who bats and bowls well' THEN RAISE EXCEPTION 'Long clue was not normalized/saved %',v_clue; END IF;
  SELECT phase_ends_at-phase_started_at INTO v_duration FROM public.impostor_rounds WHERE id=v_round_id;
  IF v_duration<>interval '30 seconds' THEN RAISE EXCEPTION 'Clue timer changed %',v_duration; END IF;
  BEGIN
    PERFORM public.impostor_submit_clue(v_room_id,v_round_id,1,'stale',false);
    RAISE EXCEPTION 'Stale turn accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'This turn is no longer active' THEN RAISE; END IF; END;

  SELECT pp.id,pp.user_id INTO v_active_player,v_active_user
    FROM public.impostor_roles a JOIN public.impostor_players pp ON pp.id=a.player_id
    WHERE a.round_id=v_round_id AND a.turn_order=2;
  PERFORM set_config('request.jwt.claim.sub',v_active_user::text,true);
  v_clue:=repeat('a ',39)||'bc'; -- exactly 80 characters and 40 words
  v_result:=public.impostor_submit_clue(v_room_id,v_round_id,2,v_clue,false);
  IF NOT EXISTS(SELECT 1 FROM public.impostor_clues c WHERE c.round_id=v_round_id AND c.player_id=v_active_player AND c.clue=v_clue) THEN
    RAISE EXCEPTION '80-character multiword clue failed';
  END IF;

  SELECT pp.id,pp.user_id INTO v_active_player,v_active_user
    FROM public.impostor_roles a JOIN public.impostor_players pp ON pp.id=a.player_id
    WHERE a.round_id=v_round_id AND a.turn_order=3;
  PERFORM set_config('request.jwt.claim.sub',v_active_user::text,true);
  v_result:=public.impostor_submit_clue(v_room_id,v_round_id,3,'',true);
  IF NOT EXISTS(SELECT 1 FROM public.impostor_clues c WHERE c.round_id=v_round_id AND c.player_id=v_active_player AND c.clue='[PASSED]') THEN
    RAISE EXCEPTION 'Pass did not work';
  END IF;

  SELECT pp.id,pp.user_id INTO v_active_player,v_active_user
    FROM public.impostor_roles a JOIN public.impostor_players pp ON pp.id=a.player_id
    WHERE a.round_id=v_round_id AND a.turn_order=1;
  PERFORM set_config('request.jwt.claim.sub',v_active_user::text,true);
  UPDATE public.impostor_rounds SET phase_ends_at=clock_timestamp()-interval '1 second' WHERE id=v_round_id;
  BEGIN
    PERFORM public.impostor_submit_clue(v_room_id,v_round_id,4,'late clue',false);
    RAISE EXCEPTION 'Expired time accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Your time has expired' THEN RAISE; END IF; END;
  v_result:=public.impostor_process_clue_timeout(v_room_id,v_round_id,4);
  IF NOT EXISTS(SELECT 1 FROM public.impostor_clues c WHERE c.round_id=v_round_id AND c.player_id=v_active_player AND c.clue_number=2 AND c.clue='[TIME EXPIRED]') THEN
    RAISE EXCEPTION 'Timeout did not work';
  END IF;
END;
$test$;
ROLLBACK;
