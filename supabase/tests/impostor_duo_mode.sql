-- Rollback-only synthetic rooms. Run after duo migration.
BEGIN;
DO $test$
DECLARE
  u uuid[]:=ARRAY(SELECT gen_random_uuid() FROM generate_series(1,6));
  p uuid[]:=ARRAY[]::uuid[];
  res jsonb; r uuid; d uuid; code text; i integer; k integer;
  imps uuid[]; innocents uuid[]; me uuid; nm text; secret text; phase text; first_suspect uuid; second_suspect uuid;
  score_sum integer; before_count bigint;
BEGIN
  FOR i IN 1..6 LOOP
    INSERT INTO auth.users(id,aud,role,email,created_at,updated_at,raw_app_meta_data,raw_user_meta_data)
    VALUES(u[i],'authenticated','authenticated','cc-duo-test-'||u[i]::text||'@example.invalid',now(),now(),'{}','{}');
  END LOOP;
  PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
  BEGIN
    PERFORM public.impostor_create_room_v3('Duo Test 1',5,4,'expert',1,30,60,30,30,true,true,2);
    RAISE EXCEPTION 'Duo with five max accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Two impostors require at least six players' THEN RAISE; END IF; END;
  res:=public.impostor_create_room_v3('Duo Test 1',6,4,'expert',1,30,60,30,30,true,true,2);
  r:=(res->>'room_id')::uuid; code:=res->>'room_code'; p:=array_append(p,(res->>'player_id')::uuid);
  FOR i IN 2..6 LOOP
    PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
    res:=public.impostor_join_room(code,'Duo Test '||i);
    p:=array_append(p,(res->>'player_id')::uuid);
    IF i=5 THEN
      PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
      BEGIN
        PERFORM public.impostor_start_game(r);
        RAISE EXCEPTION 'Duo with five actual accepted';
      EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'At least six players are required for two impostors' THEN RAISE; END IF; END;
    END IF;
  END LOOP;
  PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
  res:=public.impostor_get_lobby(r);
  IF res->>'impostor_slots'<>'2' OR res->>'player_count'<>'6' THEN RAISE EXCEPTION 'Lobby incorrect'; END IF;
  res:=public.impostor_start_game(r); d:=(res->>'round_id')::uuid;
  FOR k IN 1..3 LOOP
    SELECT array_agg(player_id ORDER BY impostor_slot) INTO imps FROM public.impostor_roles WHERE round_id=d AND role='impostor';
    SELECT array_agg(player_id ORDER BY player_id) INTO innocents FROM public.impostor_roles WHERE round_id=d AND role='innocent';
    IF cardinality(imps)<>2 OR cardinality(innocents)<>4 THEN RAISE EXCEPTION 'Role counts invalid'; END IF;
    IF (SELECT count(distinct impostor_slot) FROM public.impostor_roles WHERE round_id=d AND role='impostor')<>2 THEN RAISE EXCEPTION 'Slots not unique'; END IF;
    SELECT pp.name INTO secret FROM public.impostor_rounds q JOIN public.impostor_player_pool pp ON pp.id=q.secret_player_id WHERE q.id=d;
    FOR i IN 1..6 LOOP
      PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
      res:=public.impostor_get_my_role(r);
      IF res ? 'role' OR res ? 'can_guess' OR res ? 'secret_cricketer' OR res ? 'impostors' THEN RAISE EXCEPTION 'Blind roles leaked'; END IF;
      IF (p[i]=ANY(imps) AND res->>'assigned_cricketer'=secret) OR (p[i]=ANY(innocents) AND res->>'assigned_cricketer'<>secret) THEN RAISE EXCEPTION 'Assignment wrong'; END IF;
      PERFORM public.impostor_acknowledge_role(r,d);
    END LOOP;
    -- Play each clue and advance with ordinary RPCs.
    FOR i IN 1..6 LOOP
      SELECT x.user_id INTO me FROM public.impostor_roles a JOIN public.impostor_players x ON x.id=a.player_id WHERE a.round_id=d AND a.turn_order=i;
      PERFORM set_config('request.jwt.claim.sub',me::text,true);
      PERFORM public.impostor_submit_clue(r,d,i,'A longer valid clue for test',false);
    END LOOP;
    PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
    PERFORM public.impostor_end_discussion(r,d);
    IF (SELECT q.phase FROM public.impostor_rounds q WHERE id=d)<>'voting' THEN RAISE EXCEPTION 'Voting phase failed'; END IF;
    BEGIN
      PERFORM public.impostor_submit_vote(r,d,p[2]);
      RAISE EXCEPTION 'Old one-pick RPC accepted duo';
    EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Select two different suspects in the updated game' THEN RAISE; END IF; END;
    FOR i IN 1..6 LOOP
      PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
      IF k=2 THEN
        SELECT a INTO first_suspect FROM unnest(innocents) a WHERE a<>p[i] LIMIT 1;
        SELECT a INTO second_suspect FROM unnest(innocents) a WHERE a<>p[i] AND a<>first_suspect LIMIT 1;
      ELSIF p[i]=ANY(imps) THEN
        first_suspect:=innocents[1]; second_suspect:=innocents[2];
      ELSE
        first_suspect:=imps[1]; second_suspect:=imps[2];
      END IF;
      BEGIN
        PERFORM public.impostor_submit_vote_v2(r,d,first_suspect,first_suspect);
        RAISE EXCEPTION 'Duplicate suspect accepted';
      EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Select two different players other than yourself' THEN RAISE; END IF; END;
      PERFORM public.impostor_submit_vote_v2(r,d,first_suspect,second_suspect);
    END LOOP;
    SELECT q.phase INTO phase FROM public.impostor_rounds q WHERE id=d;
    IF k=2 THEN
      IF phase<>'results' OR NOT (SELECT impostor_won FROM public.impostor_rounds WHERE id=d) THEN RAISE EXCEPTION 'Escape failed'; END IF;
    ELSE
      IF phase<>'final_guess' THEN RAISE EXCEPTION 'Both caught did not enter final guess'; END IF;
      SELECT user_id INTO me FROM public.impostor_players WHERE id=imps[1]; PERFORM set_config('request.jwt.claim.sub',me::text,true);
      PERFORM public.impostor_submit_final_guess(r,d,'Definitely not the secret');
      IF (SELECT q.phase FROM public.impostor_rounds q WHERE id=d)<>'final_guess' THEN RAISE EXCEPTION 'First wrong guess ended early'; END IF;
      res:=public.impostor_get_my_role(r);
      IF res->>'can_guess'<>'false' OR res->>'guess_submitted'<>'true' THEN RAISE EXCEPTION 'Own submission status failed'; END IF;
      BEGIN
        PERFORM public.impostor_submit_final_guess(r,d,secret);
        RAISE EXCEPTION 'Duplicate guess accepted';
      EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'Final guess already submitted' THEN RAISE; END IF; END;
      IF k=1 THEN
        SELECT user_id INTO me FROM public.impostor_players WHERE id=imps[2]; PERFORM set_config('request.jwt.claim.sub',me::text,true);
        PERFORM public.impostor_submit_final_guess(r,d,secret);
        IF NOT (SELECT impostor_won FROM public.impostor_rounds WHERE id=d) THEN RAISE EXCEPTION 'Second guess should win'; END IF;
      ELSE
        UPDATE public.impostor_rounds SET phase_ends_at=clock_timestamp()-interval '1 second' WHERE id=d;
        PERFORM public.impostor_process_guess_timeout(r,d);
        IF (SELECT impostor_won FROM public.impostor_rounds WHERE id=d) IS DISTINCT FROM false THEN RAISE EXCEPTION 'Timeout should lose'; END IF;
      END IF;
    END IF;
    PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
    res:=public.impostor_get_round_results(r,d);
    IF jsonb_array_length(res->'impostors')<>2 OR jsonb_array_length(res->'round_points')<>6 THEN RAISE EXCEPTION 'Results invalid'; END IF;
    IF k=1 AND EXISTS(SELECT 1 FROM jsonb_array_elements(res->'round_points') a WHERE (a->>'points_earned')::int<>2) THEN RAISE EXCEPTION 'Correct guess and correct-vote points incorrect'; END IF;
    IF k=3 AND EXISTS(SELECT 1 FROM jsonb_array_elements(res->'round_points') a WHERE (a->>'points_earned')::int<>CASE WHEN a->>'role'='innocent' THEN 4 ELSE 0 END) THEN RAISE EXCEPTION 'Innocent winner points invalid'; END IF;
    res:=public.impostor_next_round(r,d); d:=(res->>'round_id')::uuid;
  END LOOP;
  -- Room of six losing one player restarts with one impostor, not an unplayable room.
  PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
  PERFORM public.impostor_vote_kick(r,d,p[6]);
  PERFORM set_config('request.jwt.claim.sub',u[2]::text,true);
  PERFORM public.impostor_vote_kick(r,d,p[6]);
  PERFORM set_config('request.jwt.claim.sub',u[3]::text,true);
  res:=public.impostor_vote_kick(r,d,p[6]); d:=(res->>'round_id')::uuid;
  IF res->>'kicked'<>'true' OR (SELECT impostor_slots FROM public.impostor_rooms WHERE id=r)<>1 OR (SELECT count(*) FROM public.impostor_roles WHERE round_id=d AND role='impostor')<>1 THEN RAISE EXCEPTION 'Duo vote kick fallback failed'; END IF;
  -- Six-player classic is still exactly one impostor.
  PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
  res:=public.impostor_create_room_v3('Classic Test 1',6,1,'expert',1,30,60,30,30,true,false,1);
  r:=(res->>'room_id')::uuid; code:=res->>'room_code';
  FOR i IN 2..6 LOOP
    PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
    PERFORM public.impostor_join_room(code,'Classic Test '||i);
  END LOOP;
  PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
  res:=public.impostor_start_game(r); d:=(res->>'round_id')::uuid;
  IF (SELECT count(*) FROM public.impostor_roles WHERE round_id=d AND role='impostor')<>1 THEN RAISE EXCEPTION 'Classic role regression'; END IF;
END;
$test$;
ROLLBACK;
