BEGIN;
-- Run only against isolated/rollback-only TEST; never actual user rooms.
DO $test$
DECLARE
 u uuid[]:=ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
 v_mode text; v_decoy boolean; v jsonb; v_room uuid; v_round uuid; v_secret uuid; v_other uuid; s text; i integer; j integer;
BEGIN
 IF has_table_privilege('authenticated','public.impostor_decoy_pairs','SELECT') OR has_table_privilege('anon','public.impostor_decoy_pairs','SELECT') THEN RAISE EXCEPTION 'Decoy table exposed'; END IF;
 FOR i IN 1..3 LOOP
  INSERT INTO auth.users(id,aud,role,email,created_at,updated_at,raw_app_meta_data,raw_user_meta_data)
  VALUES(u[i],'authenticated','authenticated','cc-balanced-test-'||u[i]::text||'@example.invalid',now(),now(),'{}','{}');
 END LOOP;
 FOREACH v_mode IN ARRAY ARRAY['normal','hard','expert'] LOOP
  FOREACH v_decoy IN ARRAY ARRAY[true,false] LOOP
   PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
   v:=public.impostor_create_room_v2('Decoy synthetic 1',3,8,v_mode,2,30,60,30,30,v_decoy,v_decoy);
   v_room:=(v->>'room_id')::uuid; s:=v->>'room_code';
   FOR i IN 2..3 LOOP
    PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
    PERFORM public.impostor_join_room(s,'Decoy synthetic '||i);
   END LOOP;
   PERFORM set_config('request.jwt.claim.sub',u[1]::text,true);
   v:=public.impostor_start_game(v_room);
   v_round:=(v->>'round_id')::uuid;
   FOR j IN 1..8 LOOP
    IF j>1 THEN v_round:=public.impostor_create_round_internal(v_room); END IF;
    SELECT secret_player_id,decoy_player_id INTO v_secret,v_other FROM public.impostor_rounds WHERE id=v_round;
    IF NOT EXISTS(SELECT 1 FROM public.impostor_player_pool WHERE id=v_secret AND difficulty=v_mode AND active) THEN RAISE EXCEPTION 'Wrong secret'; END IF;
    IF v_decoy THEN
     IF v_other IS NULL OR v_other=v_secret OR NOT EXISTS(SELECT 1 FROM public.impostor_decoy_pairs p JOIN public.impostor_player_pool d ON d.id=p.decoy_id AND d.active WHERE p.secret_id=v_secret AND p.decoy_id=v_other AND (v_mode='normal' OR p.balanced)) THEN RAISE EXCEPTION 'Unbalanced assignment'; END IF;
    ELSIF v_other IS NOT NULL THEN RAISE EXCEPTION 'Classic decoy assigned'; END IF;
    IF (SELECT count(*) FROM public.impostor_roles WHERE round_id=v_round AND role='impostor')<>1 OR (SELECT count(*) FROM public.impostor_roles WHERE round_id=v_round AND role='innocent')<>2 THEN RAISE EXCEPTION 'Invalid role counts'; END IF;
    FOR i IN 1..3 LOOP
     PERFORM set_config('request.jwt.claim.sub',u[i]::text,true);
     v:=public.impostor_get_my_role(v_room);
     IF v_decoy AND (v->>'assigned_cricketer' IS NULL OR v ? 'role') THEN RAISE EXCEPTION 'Blind role response changed'; END IF;
    END LOOP;
    UPDATE public.impostor_rounds SET phase='results',settled_at=clock_timestamp() WHERE id=v_round;
   END LOOP;
   IF (SELECT count(DISTINCT secret_player_id) FROM public.impostor_rounds WHERE room_id=v_room)<>8 THEN RAISE EXCEPTION 'Repeated secret'; END IF;
  END LOOP;
 END LOOP;
END;
$test$;

ROLLBACK;
