-- Run only against an isolated migration test database. Synthetic fixture and all changes are rolled back.
BEGIN;
DO $test$
DECLARE
  u uuid[]:=ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
  p uuid[]:=ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
  v_room_id uuid:=gen_random_uuid(); code text:=upper(substr(replace(gen_random_uuid()::text,'-',''),1,6));
  old_round uuid; second_round uuid; third_round uuid; old_secret uuid; new_secret uuid;
  v jsonb; i integer;
BEGIN
  FOR i IN 1..6 LOOP
    INSERT INTO auth.users(id,aud,role,email,created_at,updated_at,raw_app_meta_data,raw_user_meta_data)
    VALUES(u[i],'authenticated','authenticated','cc-kick-test-'||u[i]::text||'@example.invalid',now(),now(),'{}','{}');
  END LOOP;
  INSERT INTO public.impostor_rooms(id,code,host_id,status,max_players,total_rounds,current_round,difficulty,decoy_mode,blind_impostor)
    VALUES(v_room_id,code,u[1],'playing',5,4,0,'normal',false,true);
  FOR i IN 1..5 LOOP
    INSERT INTO public.impostor_players(id,room_id,user_id,display_name,joined_at,score)
      VALUES(p[i],v_room_id,u[i],'Synthetic '||i,clock_timestamp()+make_interval(secs=>i),i*3);
  END LOOP;
  old_round:=public.impostor_create_round_internal(v_room_id);
  SELECT secret_player_id INTO old_secret FROM public.impostor_rounds WHERE id=old_round;

  PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
  v:=public.impostor_get_kick_status(v_room_id,old_round);
  IF (v->>'required_votes')::int<>3 OR (v->>'total_players')::int<>5 THEN RAISE EXCEPTION 'Wrong odd threshold %',v; END IF;
  IF NOT has_function_privilege('authenticated','public.impostor_vote_kick(uuid,uuid,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.impostor_vote_kick(uuid,uuid,uuid)','EXECUTE')
     OR has_schema_privilege('authenticated','impostor_private','USAGE') THEN RAISE EXCEPTION 'Bad entitlement'; END IF;

  BEGIN
    PERFORM public.impostor_vote_kick(v_room_id,old_round,p[2]); RAISE EXCEPTION 'self vote accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Choose another player' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.impostor_vote_kick(v_room_id,old_round,gen_random_uuid()); RAISE EXCEPTION 'invalid target accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Player is not in this round' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.impostor_remove_active_player(v_room_id,p[1],old_round); RAISE EXCEPTION 'nonhost kick accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Only the host can remove players' THEN RAISE; END IF; END;

  v:=public.impostor_vote_kick(v_room_id,old_round,p[1]);
  IF (v->>'votes')::int<>1 OR (v->>'kicked')::bool THEN RAISE EXCEPTION 'First vote wrong %',v; END IF;
  v:=public.impostor_vote_kick(v_room_id,old_round,p[1]);
  IF (v->>'votes')::int<>1 THEN RAISE EXCEPTION 'Duplicate counted %',v; END IF;
  v:=public.impostor_vote_kick(v_room_id,old_round,p[3]);
  IF (v->>'votes')::int<>1 THEN RAISE EXCEPTION 'Change vote wrong %',v; END IF;
  v:=public.impostor_vote_kick(v_room_id,old_round,p[1]);
  v:=public.impostor_get_kick_status(v_room_id,old_round);
  IF v->>'my_target_id'<>p[1]::text THEN RAISE EXCEPTION 'Own target missing %',v; END IF;

  PERFORM set_config('request.jwt.claim.sub',u[6]::text,true);
  BEGIN
    PERFORM public.impostor_vote_kick(v_room_id,old_round,p[1]); RAISE EXCEPTION 'outsider vote accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'You are not a room member' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.impostor_get_kick_status(v_room_id,old_round); RAISE EXCEPTION 'outsider status read accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'You are not a room member' THEN RAISE; END IF; END;

  PERFORM set_config('request.jwt.claim.sub',u[3]::text,true);
  v:=public.impostor_vote_kick(v_room_id,old_round,p[1]);
  IF (v->>'votes')::int<>2 OR (v->>'kicked')::bool THEN RAISE EXCEPTION 'Early kick %',v; END IF;
  PERFORM set_config('request.jwt.claim.sub',u[4]::text,true);
  v:=public.impostor_vote_kick(v_room_id,old_round,p[1]);
  IF NOT (v->>'kicked')::bool OR (v->>'votes')::int<>3 THEN RAISE EXCEPTION 'Threshold not kicked %',v; END IF;
  second_round:=(v->>'round_id')::uuid;
  IF second_round=old_round OR EXISTS(SELECT 1 FROM public.impostor_players t WHERE t.id=p[1]) THEN RAISE EXCEPTION 'Removal/restart failed'; END IF;
  IF (SELECT host_id FROM public.impostor_rooms WHERE id=v_room_id)<>u[2] THEN RAISE EXCEPTION 'Host transfer failed'; END IF;
  IF (SELECT current_round FROM public.impostor_rooms WHERE id=v_room_id)<>1 THEN RAISE EXCEPTION 'Round number changed'; END IF;
  IF EXISTS(SELECT 1 FROM public.impostor_players t WHERE t.room_id=v_room_id AND t.id=p[2] AND score<>6) THEN RAISE EXCEPTION 'Score changed'; END IF;
  IF EXISTS(SELECT 1 FROM impostor_private.kick_votes WHERE round_id=old_round) THEN RAISE EXCEPTION 'Stale votes survived'; END IF;
  SELECT secret_player_id INTO new_secret FROM public.impostor_rounds WHERE id=second_round;
  IF new_secret=old_secret THEN RAISE EXCEPTION 'Secret was reused'; END IF;
  IF (SELECT count(*) FROM public.impostor_roles WHERE round_id=second_round AND role_seen)<>0 THEN RAISE EXCEPTION 'Readiness not reset'; END IF;

  PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
  IF public.impostor_room_available(v_room_id) THEN RAISE EXCEPTION 'Kicked player still member'; END IF;
  BEGIN
    PERFORM public.impostor_join_room(code,'Synthetic 1'); RAISE EXCEPTION 'Kicked player rejoined';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Game has already started or finished' THEN RAISE; END IF; END;

  PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
  v:=public.impostor_get_kick_status(v_room_id,second_round);
  IF (v->>'required_votes')::int<>2 OR (v->>'total_players')::int<>4 OR v->>'my_target_id' IS NOT NULL THEN RAISE EXCEPTION 'Wrong even threshold/reset %',v; END IF;
  BEGIN
    PERFORM public.impostor_vote_kick(v_room_id,old_round,p[5]); RAISE EXCEPTION 'stale vote accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Round changed; refresh and retry' THEN RAISE; END IF; END;
  PERFORM public.impostor_vote_kick(v_room_id,second_round,p[5]);
  PERFORM set_config('request.jwt.claim.sub',u[3]::text,true);
  v:=public.impostor_vote_kick(v_room_id,second_round,p[5]);
  IF NOT (v->>'kicked')::bool OR (v->>'votes')::int<>2 THEN RAISE EXCEPTION 'Even threshold failed'; END IF;
  third_round:=(v->>'round_id')::uuid;
  v:=public.impostor_get_kick_status(v_room_id,third_round);
  IF (v->>'available')::boolean OR (v->>'total_players')::int<>3 THEN RAISE EXCEPTION 'Minimum players failed'; END IF;
  BEGIN
    PERFORM public.impostor_vote_kick(v_room_id,third_round,p[4]); RAISE EXCEPTION 'kick below minimum accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'At least three players must remain' THEN RAISE; END IF; END;
  FOR i IN 2..4 LOOP
    PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
    v:=public.impostor_acknowledge_role(v_room_id,third_round);
  END LOOP;
  IF v->>'phase'<>'clues' THEN RAISE EXCEPTION 'Failed to continue normal gameplay %',v; END IF;
  BEGIN
    PERFORM public.impostor_vote_kick(v_room_id,third_round,p[3]); RAISE EXCEPTION 'vote outside ready phase accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Vote kick is available only on the ready screen' THEN RAISE; END IF; END;
END;
$test$;
ROLLBACK;
