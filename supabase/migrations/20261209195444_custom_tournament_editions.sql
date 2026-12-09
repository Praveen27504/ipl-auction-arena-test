-- Let the host configure the next edition, never alter finished fixtures.
CREATE OR REPLACE FUNCTION public.sim11b_config_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 IF EXISTS(SELECT 1 FROM public.sim_tournament_settings WHERE tournament_id=OLD.id) THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'Simulation tournament protected'; END IF;
  IF (to_jsonb(NEW)-'status'-'updated_at'-'sim_archived_at') IS DISTINCT FROM
     (to_jsonb(OLD)-'status'-'updated_at'-'sim_archived_at') OR NEW.status NOT IN ('running','completed') THEN
   RAISE EXCEPTION 'Simulation configuration frozen';
  END IF;
  IF NEW.sim_archived_at IS DISTINCT FROM OLD.sim_archived_at AND
     (OLD.sim_archived_at IS NOT NULL OR NEW.sim_archived_at IS NULL OR OLD.status<>'completed' OR NEW.status<>'completed' OR
      NOT EXISTS (SELECT 1 FROM public.sim_tournament_settings s WHERE s.tournament_id=OLD.id AND s.state='completed')) THEN
   RAISE EXCEPTION 'Only a finished simulator edition may be archived once';
  END IF;
  IF OLD.sim_archived_at IS NOT NULL AND NEW IS DISTINCT FROM OLD THEN
   RAISE EXCEPTION 'Archived tournament is immutable';
  END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $function$;

CREATE FUNCTION public.sim_start_custom_edition(
  p_room uuid,p_expected_tournament uuid,p_mode text,p_format text,
  p_legs integer,p_playoffs integer,p_venue text,p_xi_source text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE previous public.tournaments%ROWTYPE;
  prior public.sim_tournament_settings%ROWTYPE;
  next_id uuid;
  chosen_venue text:=p_venue;
  result jsonb;
BEGIN
  PERFORM 1 FROM public.rooms r
   WHERE r.id=p_room AND r.host_id=auth.uid() AND r.auction_ended FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Host only'; END IF;

  SELECT * INTO previous FROM public.tournaments t
   WHERE t.room_id=p_room AND t.sim_archived_at IS NULL FOR UPDATE;
  IF NOT FOUND OR p_expected_tournament IS NULL OR previous.id<>p_expected_tournament THEN
    RAISE EXCEPTION 'The current simulation changed; refresh before setting up another';
  END IF;
  SELECT * INTO prior FROM public.sim_tournament_settings s WHERE s.tournament_id=previous.id FOR UPDATE;
  IF NOT FOUND OR previous.status<>'completed' OR prior.state<>'completed' OR prior.engine_version<>'10F' THEN
    RAISE EXCEPTION 'Complete the current simulation before setting up another';
  END IF;
  IF p_xi_source IS NULL OR p_xi_source NOT IN ('previous','squads','empty') OR
     p_mode IS NULL OR p_mode NOT IN ('automatic','manual') OR
     p_format IS NULL OR p_format NOT IN ('round_robin','league_playoffs','head_to_head') OR
     p_legs IS NULL OR p_legs NOT IN (1,2) OR
     p_playoffs IS NULL OR p_playoffs NOT IN (2,4) OR
     p_venue IS NULL THEN
    RAISE EXCEPTION 'Unsupported tournament settings';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.tournament_fixtures f WHERE f.tournament_id=previous.id AND f.stage='league')
    OR EXISTS (
      SELECT 1 FROM public.tournament_fixtures f
      LEFT JOIN public.sim_match_jobs j ON j.fixture_id=f.id
      LEFT JOIN public.sim_match_results x ON x.fixture_id=f.id
      WHERE f.tournament_id=previous.id AND
        (f.status<>'completed' OR j.status IS DISTINCT FROM 'completed' OR x.fixture_id IS NULL)
    ) THEN RAISE EXCEPTION 'Previous simulation is missing completed results'; END IF;

  IF p_venue='same' THEN
    -- The simulator supports one venue or the standard Indian rotation.
    SELECT CASE WHEN count(DISTINCT v.venue)>1 THEN 'Rotate India' ELSE min(v.venue) END
      INTO chosen_venue
      FROM public.tournament_fixtures f JOIN public.sim_fixture_settings v ON v.fixture_id=f.id
      WHERE f.tournament_id=previous.id AND f.stage='league';
    IF chosen_venue IS NULL THEN RAISE EXCEPTION 'Pick a venue plan for the next simulation'; END IF;
  END IF;

  UPDATE public.tournaments SET sim_archived_at=clock_timestamp() WHERE id=previous.id;
  INSERT INTO public.tournaments (
    room_id,status,pool_mode,tournament_format,round_robin_legs,overs_per_innings,venue_mode,
    playoff_teams,tie_rule,sim_edition
  ) VALUES (p_room,'setup','single',p_format,p_legs,20,'india',p_playoffs,'super_over',previous.sim_edition+1)
    RETURNING id INTO next_id;

  -- Reuse the normal fixture/venue validation and generate fresh fixtures.
  -- If any validation fails, the archive and new edition both roll back.
  result:=public.sim_activate(p_room,p_mode,p_format,p_legs,p_playoffs,chosen_venue);
  IF (result->>'tournament_id')::uuid IS DISTINCT FROM next_id THEN
    RAISE EXCEPTION 'Unexpected simulation edition';
  END IF;
  IF p_mode='automatic' AND p_xi_source='empty' THEN
    DELETE FROM public.sim_fixed_xis x
      WHERE x.tournament_id=next_id AND x.epoch=1 AND x.locked_at IS NULL;
  ELSIF p_mode='automatic' AND p_xi_source='previous' AND prior.mode='automatic' THEN
    INSERT INTO public.sim_fixed_xis (tournament_id,team_id,epoch,player_ids,captain_id,wicketkeeper_id)
      SELECT next_id,x.team_id,1,x.player_ids,x.captain_id,x.wicketkeeper_id
        FROM public.sim_fixed_xis x
        JOIN public.sim_tournament_teams a ON a.tournament_id=next_id AND a.team_id=x.team_id
        WHERE x.tournament_id=previous.id AND x.epoch=prior.fixed_xi_epoch AND x.locked_at IS NOT NULL
      ON CONFLICT (tournament_id,team_id,epoch) DO UPDATE
      SET player_ids=EXCLUDED.player_ids,captain_id=EXCLUDED.captain_id,
        wicketkeeper_id=EXCLUDED.wicketkeeper_id,updated_at=clock_timestamp()
      WHERE public.sim_fixed_xis.locked_at IS NULL;
  END IF;

  RETURN result||jsonb_build_object('edition',previous.sim_edition+1,
    'previous_tournament_id',previous.id,'state',CASE WHEN p_mode='automatic' THEN 'setup' ELSE 'running' END);
END
$function$;
REVOKE ALL ON FUNCTION public.sim_start_custom_edition(uuid,uuid,text,text,integer,integer,text,text)
FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.sim_start_custom_edition(uuid,uuid,text,text,integer,integer,text,text) TO authenticated;
