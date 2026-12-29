-- Vote to remove a disconnected player during the role-ready phase.
-- All public RPCs authenticate and lock the room before accessing private vote data.
-- The removal helper is shared with the existing host-only kick RPC.
CREATE SCHEMA IF NOT EXISTS impostor_private;
REVOKE ALL ON SCHEMA impostor_private FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS impostor_private.kick_votes (
  room_id uuid NOT NULL,
  round_id uuid NOT NULL,
  voter_id uuid NOT NULL,
  target_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (round_id, voter_id),
  FOREIGN KEY (room_id, round_id) REFERENCES public.impostor_rounds(room_id, id) ON DELETE CASCADE,
  FOREIGN KEY (room_id, voter_id) REFERENCES public.impostor_players(room_id, id) ON DELETE CASCADE,
  FOREIGN KEY (room_id, target_id) REFERENCES public.impostor_players(room_id, id) ON DELETE CASCADE,
  CHECK (voter_id <> target_id)
);
ALTER TABLE impostor_private.kick_votes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE impostor_private.kick_votes FROM PUBLIC, anon, authenticated;
CREATE INDEX IF NOT EXISTS kick_votes_round_target_idx ON impostor_private.kick_votes(round_id,target_id);
CREATE INDEX IF NOT EXISTS kick_votes_room_voter_idx ON impostor_private.kick_votes(room_id,voter_id);
CREATE INDEX IF NOT EXISTS kick_votes_room_target_idx ON impostor_private.kick_votes(room_id,target_id);

CREATE OR REPLACE FUNCTION impostor_private.remove_active_player(p_room_id uuid,p_player_id uuid,p_round_id uuid,p_allow_host boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path TO '' AS $fn$
DECLARE
  r public.impostor_rooms%ROWTYPE;
  q public.impostor_rounds%ROWTYPE;
  target public.impostor_players%ROWTYPE;
  new_round uuid;
  new_secret uuid;
  new_decoy uuid;
  new_host uuid;
  attempt integer;
BEGIN
  SELECT * INTO r FROM public.impostor_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF r.status IS DISTINCT FROM 'playing' THEN RAISE EXCEPTION 'Championship is not active'; END IF;
  SELECT * INTO q FROM public.impostor_rounds
    WHERE id=p_round_id AND room_id=p_room_id AND round_number=r.current_round FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Round changed; refresh and retry'; END IF;
  IF q.phase='results' OR q.settled_at IS NOT NULL THEN RAISE EXCEPTION 'Round already completed; wait for the next round'; END IF;
  SELECT * INTO target FROM public.impostor_players WHERE id=p_player_id AND room_id=p_room_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player not found'; END IF;
  IF (SELECT count(*) FROM public.impostor_players WHERE room_id=p_room_id)<=3 THEN RAISE EXCEPTION 'At least three players must remain'; END IF;
  IF target.user_id=r.host_id THEN
    IF NOT p_allow_host THEN RAISE EXCEPTION 'Cannot remove the host'; END IF;
    SELECT user_id INTO new_host FROM public.impostor_players
      WHERE room_id=p_room_id AND id<>p_player_id ORDER BY joined_at,id LIMIT 1;
    IF new_host IS NULL THEN RAISE EXCEPTION 'No replacement host'; END IF;
    UPDATE public.impostor_rooms SET host_id=new_host WHERE id=p_room_id;
  END IF;

  -- Same cleanup and same-round restart as the established host kick.
  -- The entire operation rolls back if a fresh assignment cannot be created.
  UPDATE public.impostor_players p SET impostor_count=greatest(0,p.impostor_count-1)
  WHERE p.room_id=p_room_id AND EXISTS(SELECT 1 FROM public.impostor_roles a
    WHERE a.round_id=q.id AND a.player_id=p.id AND a.role='impostor');
  DELETE FROM public.impostor_votes WHERE round_id IN (SELECT id FROM public.impostor_rounds WHERE room_id=p_room_id)
    AND (round_id=q.id OR voter_id=p_player_id OR suspect_id=p_player_id);
  DELETE FROM public.impostor_messages WHERE room_id=p_room_id AND (round_id=q.id OR player_id=p_player_id);
  DELETE FROM public.impostor_clues WHERE room_id=p_room_id AND (round_id=q.id OR player_id=p_player_id);
  DELETE FROM public.impostor_roles WHERE room_id=p_room_id AND (round_id=q.id OR player_id=p_player_id);
  DELETE FROM public.impostor_rounds WHERE id=q.id;
  DELETE FROM public.impostor_players WHERE id=p_player_id AND room_id=p_room_id;
  UPDATE public.impostor_rooms SET current_round=r.current_round-1 WHERE id=p_room_id;

  -- Retry in a subtransaction so a repeated random secret cannot leave partial roles.
  FOR attempt IN 1..8 LOOP
    BEGIN
      new_round:=public.impostor_create_round_internal(p_room_id);
      SELECT secret_player_id,decoy_player_id INTO new_secret,new_decoy FROM public.impostor_rounds WHERE id=new_round;
      IF new_secret=q.secret_player_id OR new_secret=q.decoy_player_id
         OR (new_decoy IS NOT NULL AND (new_decoy=q.secret_player_id OR new_decoy=q.decoy_player_id)) THEN
        RAISE EXCEPTION USING ERRCODE='VK001', MESSAGE='Fresh assignment required';
      END IF;
      EXIT;
    EXCEPTION WHEN SQLSTATE 'VK001' THEN
      new_round:=NULL;
    END;
  END LOOP;
  IF new_round IS NULL THEN RAISE EXCEPTION 'Fresh cricketer required; retry removal'; END IF;
  PERFORM public.impostor_touch_sync_internal(p_room_id);
  RETURN jsonb_build_object('success',true,'round_id',new_round,'round_restarted',true);
END;
$fn$;
REVOKE ALL ON FUNCTION impostor_private.remove_active_player(uuid,uuid,uuid,boolean) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.impostor_remove_active_player(p_room_id uuid,p_player_id uuid,p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
DECLARE r public.impostor_rooms%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Please sign in first'; END IF;
  SELECT * INTO r FROM public.impostor_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF r.host_id IS DISTINCT FROM auth.uid() THEN RAISE EXCEPTION 'Only the host can remove players'; END IF;
  RETURN impostor_private.remove_active_player(p_room_id,p_player_id,p_round_id,false);
END;
$fn$;
REVOKE ALL ON FUNCTION public.impostor_remove_active_player(uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.impostor_remove_active_player(uuid,uuid,uuid) TO authenticated;

-- Read only the current room's aggregate votes and the viewer's own selection.
CREATE OR REPLACE FUNCTION public.impostor_get_kick_status(p_room_id uuid,p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
DECLARE
  u uuid:=auth.uid();
  r public.impostor_rooms%ROWTYPE;
  q public.impostor_rounds%ROWTYPE;
  me uuid;
  total integer;
  threshold integer;
  own_target uuid;
  candidates jsonb;
BEGIN
  IF u IS NULL THEN RAISE EXCEPTION 'Please sign in first'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.impostor_players WHERE room_id=p_room_id AND user_id=u) THEN
    RAISE EXCEPTION 'You are not a room member';
  END IF;
  SELECT * INTO r FROM public.impostor_rooms WHERE id=p_room_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  SELECT id INTO me FROM public.impostor_players WHERE room_id=p_room_id AND user_id=u;
  IF NOT FOUND THEN RAISE EXCEPTION 'You are not a room member'; END IF;
  SELECT * INTO q FROM public.impostor_rounds
    WHERE id=p_round_id AND room_id=p_room_id AND round_number=r.current_round;
  IF NOT FOUND OR q.phase<>'roles' OR r.status<>'playing' THEN RETURN NULL; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.impostor_roles WHERE room_id=p_room_id AND round_id=p_round_id AND player_id=me) THEN
    RAISE EXCEPTION 'You are not a participant in this round';
  END IF;
  SELECT count(*) INTO total FROM public.impostor_roles WHERE room_id=p_room_id AND round_id=p_round_id;
  threshold:=(total+1)/2;
  SELECT target_id INTO own_target FROM impostor_private.kick_votes WHERE room_id=p_room_id AND round_id=p_round_id AND voter_id=me;
  SELECT coalesce(jsonb_agg(jsonb_build_object('player_id',p.id,'display_name',p.display_name,
        'is_host',p.user_id=r.host_id,'role_seen',a.role_seen,'is_me',p.id=me,
        'votes',(SELECT count(*) FROM impostor_private.kick_votes v JOIN public.impostor_roles voter
                  ON voter.room_id=v.room_id AND voter.round_id=v.round_id AND voter.player_id=v.voter_id
                  WHERE v.round_id=p_round_id AND v.room_id=p_room_id AND v.target_id=p.id))
        ORDER BY a.turn_order),'[]'::jsonb)
    INTO candidates FROM public.impostor_players p JOIN public.impostor_roles a
      ON a.room_id=p.room_id AND a.player_id=p.id AND a.round_id=p_round_id
    WHERE p.room_id=p_room_id;
  RETURN jsonb_build_object('total_players',total,'required_votes',threshold,
    'available',total>3,'my_target_id',own_target,'candidates',candidates);
END;
$fn$;
REVOKE ALL ON FUNCTION public.impostor_get_kick_status(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.impostor_get_kick_status(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.impostor_vote_kick(p_room_id uuid,p_round_id uuid,p_target_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
DECLARE
  u uuid:=auth.uid();
  r public.impostor_rooms%ROWTYPE;
  q public.impostor_rounds%ROWTYPE;
  me uuid;
  total integer;
  threshold integer;
  votes integer;
  target_name text;
  result jsonb;
BEGIN
  IF u IS NULL THEN RAISE EXCEPTION 'Please sign in first'; END IF;
  -- Avoid locking unrelated rooms on a guessed ID; revalidate membership after lock.
  IF NOT EXISTS(SELECT 1 FROM public.impostor_players WHERE room_id=p_room_id AND user_id=u) THEN
    RAISE EXCEPTION 'You are not a room member';
  END IF;
  SELECT * INTO r FROM public.impostor_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF r.status<>'playing' THEN RAISE EXCEPTION 'Championship is not active'; END IF;
  SELECT * INTO q FROM public.impostor_rounds
    WHERE id=p_round_id AND room_id=p_room_id AND round_number=r.current_round FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Round changed; refresh and retry'; END IF;
  IF q.phase<>'roles' OR q.settled_at IS NOT NULL THEN RAISE EXCEPTION 'Vote kick is available only on the ready screen'; END IF;
  SELECT p.id INTO me FROM public.impostor_players p JOIN public.impostor_roles a
    ON a.room_id=p.room_id AND a.player_id=p.id AND a.round_id=p_round_id
    WHERE p.room_id=p_room_id AND p.user_id=u;
  IF NOT FOUND THEN RAISE EXCEPTION 'You are not a participant in this round'; END IF;
  IF p_target_id IS NULL OR p_target_id=me THEN RAISE EXCEPTION 'Choose another player'; END IF;
  SELECT p.display_name INTO target_name FROM public.impostor_players p JOIN public.impostor_roles a
    ON a.room_id=p.room_id AND a.player_id=p.id AND a.round_id=p_round_id
    WHERE p.room_id=p_room_id AND p.id=p_target_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player is not in this round'; END IF;
  SELECT count(*) INTO total FROM public.impostor_roles WHERE room_id=p_room_id AND round_id=p_round_id;
  IF total<=3 THEN RAISE EXCEPTION 'At least three players must remain'; END IF;
  threshold:=(total+1)/2;
  INSERT INTO impostor_private.kick_votes(room_id,round_id,voter_id,target_id)
    VALUES(p_room_id,p_round_id,me,p_target_id)
    ON CONFLICT (round_id,voter_id) DO UPDATE SET target_id=excluded.target_id,created_at=clock_timestamp();
  SELECT count(*) INTO votes FROM impostor_private.kick_votes v JOIN public.impostor_roles a
    ON a.room_id=v.room_id AND a.round_id=v.round_id AND a.player_id=v.voter_id
    WHERE v.room_id=p_room_id AND v.round_id=p_round_id AND v.target_id=p_target_id;
  IF votes>=threshold THEN
    result:=impostor_private.remove_active_player(p_room_id,p_target_id,p_round_id,true);
    RETURN result || jsonb_build_object('kicked',true,'target_name',target_name,'votes',votes,'required_votes',threshold);
  END IF;
  PERFORM public.impostor_touch_sync_internal(p_room_id);
  RETURN jsonb_build_object('success',true,'kicked',false,'target_name',target_name,
    'votes',votes,'required_votes',threshold);
END;
$fn$;
REVOKE ALL ON FUNCTION public.impostor_vote_kick(uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.impostor_vote_kick(uuid,uuid,uuid) TO authenticated;
