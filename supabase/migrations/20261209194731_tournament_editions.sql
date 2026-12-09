-- Retain the original tournaments, fixtures, scorecards, jobs and locked XIs.
-- Legacy one-tournament reads continue to see only the current edition.
ALTER TABLE public.tournaments
  ADD COLUMN sim_edition integer NOT NULL DEFAULT 1 CHECK (sim_edition > 0),
  ADD COLUMN sim_archived_at timestamptz,
  ADD CONSTRAINT tournaments_room_edition_key UNIQUE (room_id,sim_edition),
  DROP CONSTRAINT tournaments_room_id_key;
CREATE UNIQUE INDEX tournaments_current_room_uidx ON public.tournaments (room_id) WHERE sim_archived_at IS NULL;

CREATE POLICY tournament_only_current_direct_read ON public.tournaments AS RESTRICTIVE FOR SELECT
  USING (sim_archived_at IS NULL);
CREATE POLICY tournament_fixture_only_current_direct_read ON public.tournament_fixtures AS RESTRICTIVE FOR SELECT
  USING (EXISTS (SELECT 1 FROM public.tournaments t WHERE t.id=tournament_fixtures.tournament_id AND t.sim_archived_at IS NULL));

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
      NOT EXISTS (SELECT 1 FROM public.sim_tournament_settings s WHERE s.tournament_id=OLD.id AND s.mode='automatic' AND s.state='completed')) THEN
   RAISE EXCEPTION 'Only a finished Automatic simulation may be archived once';
  END IF;
  IF OLD.sim_archived_at IS NOT NULL AND NEW IS DISTINCT FROM OLD THEN
   RAISE EXCEPTION 'Archived tournament is immutable';
  END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.generate_tournament_fixtures(p_room uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_room public.rooms%ROWTYPE;
  v_t public.tournaments%ROWTYPE;
  v_team_ids uuid[];
  v_group_ids uuid[];
  v_a uuid[] := ARRAY[]::uuid[];
  v_b uuid[] := ARRAY[]::uuid[];
  v_pool text;
  v_pool_index integer;
  v_pool_count integer;
  v_n integer;
  v_size integer;
  v_half integer;
  v_rotation uuid[];
  v_next uuid[];
  v_round integer;
  v_leg integer;
  v_i integer;
  v_j integer;
  v_match integer := 0;
  v_home uuid;
  v_away uuid;
  v_group text;
  v_round_offset integer := 0;
BEGIN
  SELECT * INTO v_room FROM public.rooms WHERE id = p_room FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF v_room.host_id IS DISTINCT FROM (SELECT auth.uid()) THEN
    RAISE EXCEPTION 'Host only';
  END IF;
  IF v_room.auction_ended IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'End the auction first';
  END IF;
  SELECT * INTO v_t FROM public.tournaments WHERE room_id = p_room AND sim_archived_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Save tournament configuration first'; END IF;
  IF v_t.status <> 'setup' THEN
    RAISE EXCEPTION 'Fixtures cannot be regenerated after tournament setup';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tournament_fixtures f WHERE f.tournament_id = v_t.id) THEN
    RAISE EXCEPTION 'Fixtures already exist; generation was not repeated';
  END IF;
  IF v_t.tournament_format NOT IN ('round_robin','league_playoffs','groups_knockout','head_to_head') THEN
    RAISE EXCEPTION 'This format needs the knockout-bracket generator in a later step';
  END IF;
  IF v_t.tournament_format = 'groups_knockout' AND v_t.pool_mode <> 'two' THEN
    RAISE EXCEPTION 'Group knockouts require two pools';
  END IF;
  IF v_t.tournament_format = 'head_to_head' AND v_t.pool_mode <> 'single' THEN
    RAISE EXCEPTION 'Head-to-head requires a single pool';
  END IF;
  IF v_t.pool_mode = 'two' AND v_t.tournament_format = 'head_to_head' THEN
    RAISE EXCEPTION 'Invalid format for two pools';
  END IF;

  SELECT coalesce(array_agg(t.id ORDER BY md5(t.id::text || v_t.id::text)), ARRAY[]::uuid[])
  INTO v_team_ids FROM public.teams t
  WHERE t.room_id = p_room AND t.retired_at IS NULL AND t.manager_id IS NOT NULL;
  v_n := cardinality(v_team_ids);
  IF v_n < 2 THEN RAISE EXCEPTION 'At least two managed franchises required'; END IF;
  IF v_t.tournament_format = 'head_to_head' AND v_n <> 2 THEN
    RAISE EXCEPTION 'Head-to-head requires exactly two franchises';
  END IF;
  -- Check Playing XI readiness again at generation time.
  IF EXISTS (
    SELECT 1 FROM public.teams t
    LEFT JOIN public.playing_xis x ON x.room_id = p_room AND x.team_id = t.id
    WHERE t.room_id = p_room AND t.retired_at IS NULL AND t.manager_id IS NOT NULL
    AND (x.team_id IS NULL OR cardinality(x.player_ids) <> 11
      OR x.captain_id IS NULL OR x.wicketkeeper_id IS NULL
      OR x.captain_id <> ALL(x.player_ids) OR x.wicketkeeper_id <> ALL(x.player_ids)
      OR (SELECT count(DISTINCT p.id) FROM public.players p
          WHERE p.id = ANY(x.player_ids) AND p.room_id = p_room
            AND p.owner_team = t.id AND p.status = 'sold') <> 11
      OR (SELECT count(*) FROM public.players p
          WHERE p.id = ANY(x.player_ids) AND upper(coalesce(p.nationality,'')) = 'OS') > 4
      OR NOT EXISTS (SELECT 1 FROM public.players p WHERE p.id = x.wicketkeeper_id
          AND p.room_id = p_room AND p.owner_team = t.id
          AND p.status = 'sold' AND p.role = 'Wicketkeeper'))
  ) THEN RAISE EXCEPTION 'Every active franchise needs a valid Playing XI'; END IF;

  IF v_t.pool_mode = 'two' THEN
    IF v_n < 4 THEN RAISE EXCEPTION 'Two pools require four or more franchises'; END IF;
    IF v_t.seeding_mode = 'manual' THEN
      SELECT coalesce(array_agg(id ORDER BY id), ARRAY[]::uuid[]) INTO v_a
      FROM unnest(v_team_ids) AS id WHERE v_t.group_assignments ->> id::text = 'A';
      SELECT coalesce(array_agg(id ORDER BY id), ARRAY[]::uuid[]) INTO v_b
      FROM unnest(v_team_ids) AS id WHERE v_t.group_assignments ->> id::text = 'B';
      IF cardinality(v_a) + cardinality(v_b) <> v_n OR
         abs(cardinality(v_a) - cardinality(v_b)) > 1 THEN
        RAISE EXCEPTION 'Manual group assignments are incomplete or unbalanced';
      END IF;
    ELSE
      FOR v_i IN 1..v_n LOOP
        IF v_i <= (v_n + 1)/2 THEN v_a := array_append(v_a,v_team_ids[v_i]);
        ELSE v_b := array_append(v_b,v_team_ids[v_i]); END IF;
      END LOOP;
    END IF;
  END IF;

  v_pool_count := CASE WHEN v_t.pool_mode = 'two' THEN 2 ELSE 1 END;
  FOR v_pool_index IN 1..v_pool_count LOOP
    IF v_t.pool_mode = 'single' THEN
      v_group_ids := v_team_ids; v_group := NULL;
    ELSIF v_pool_index = 1 THEN
      v_group_ids := v_a; v_group := 'A';
    ELSE
      v_group_ids := v_b; v_group := 'B';
    END IF;
    v_size := cardinality(v_group_ids);
    IF v_size < 2 THEN RAISE EXCEPTION 'Every group needs at least two teams'; END IF;
    -- Circle method: a NULL entry is a bye for odd-sized groups.
    v_rotation := v_group_ids;
    IF v_size % 2 = 1 THEN
      v_rotation := array_append(v_rotation, NULL::uuid);
      v_size := v_size + 1;
    END IF;
    v_half := v_size / 2;
    FOR v_leg IN 1..v_t.round_robin_legs LOOP
      v_rotation := v_group_ids;
      IF cardinality(v_rotation) % 2 = 1 THEN
        v_rotation := array_append(v_rotation, NULL::uuid);
      END IF;
      FOR v_round IN 1..(v_size - 1) LOOP
        FOR v_i IN 1..v_half LOOP
          v_home := v_rotation[v_i];
          v_away := v_rotation[v_size + 1 - v_i];
          IF v_home IS NOT NULL AND v_away IS NOT NULL THEN
            -- Alternate home/away, and reverse for the second leg.
            IF (v_round + v_i + v_leg) % 2 = 0 THEN
              v_home := v_rotation[v_size + 1 - v_i];
              v_away := v_rotation[v_i];
            END IF;
            v_match := v_match + 1;
            INSERT INTO public.tournament_fixtures
              (tournament_id,room_id,match_number,stage,group_name,round_number,leg,home_team_id,away_team_id)
            VALUES
              (v_t.id,p_room,v_match,CASE WHEN v_group IS NULL THEN 'league' ELSE 'group' END,
               v_group,v_round_offset + v_round,v_leg,v_home,v_away);
          END IF;
        END LOOP;
        -- Keep first slot fixed, rotate remaining slots one step.
        v_next := ARRAY[v_rotation[1], v_rotation[v_size]]::uuid[];
        IF v_size > 2 THEN
          FOR v_j IN 2..(v_size - 1) LOOP
            v_next := array_append(v_next,v_rotation[v_j]);
          END LOOP;
        END IF;
        v_rotation := v_next;
      END LOOP;
      v_round_offset := v_round_offset + v_size - 1;
    END LOOP;
    v_round_offset := 0;
  END LOOP;

  UPDATE public.tournaments SET status = 'ready', updated_at = clock_timestamp()
  WHERE id = v_t.id;
  RETURN jsonb_build_object('tournament_id',v_t.id,'fixture_count',v_match,
    'status','ready','note','League/group fixtures generated; playoff participants depend on results');
END;
$function$;

CREATE OR REPLACE FUNCTION public.save_tournament_configuration(p_room uuid, p_pool_mode text, p_tournament_format text, p_round_robin_legs integer DEFAULT 1, p_overs_per_innings integer DEFAULT 20, p_venue_mode text DEFAULT 'random'::text, p_seeding_mode text DEFAULT 'random'::text, p_playoff_teams integer DEFAULT 4, p_tie_rule text DEFAULT 'super_over'::text, p_group_assignments jsonb DEFAULT '{}'::jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_room public.rooms%ROWTYPE;
  v_team_count integer;
  v_valid_xi_count integer;
  v_id uuid;
  v_assigned_count integer;
  v_a_count integer;
  v_b_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sign in required';
  END IF;

  SELECT * INTO v_room FROM public.rooms WHERE id = p_room FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF v_room.host_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Host only';
  END IF;
  IF NOT v_room.auction_ended THEN
    RAISE EXCEPTION 'End the auction before tournament setup';
  END IF;

  SELECT count(*) INTO v_team_count
  FROM public.teams t
  WHERE t.room_id = p_room AND t.retired_at IS NULL;
  IF v_team_count < 2 THEN
    RAISE EXCEPTION 'At least two active franchises are required';
  END IF;

  -- Require an 11-player submission from every active franchise.
  -- Existing Playing XI save function remains responsible for full role/ownership validation.
  SELECT count(*) INTO v_valid_xi_count
  FROM public.teams t
  JOIN public.playing_xis xi ON xi.room_id = t.room_id AND xi.team_id = t.id
  WHERE t.room_id = p_room AND t.retired_at IS NULL
    AND cardinality(xi.player_ids) = 11
    AND xi.captain_id = ANY(xi.player_ids)
    AND xi.wicketkeeper_id = ANY(xi.player_ids)
    AND (SELECT count(DISTINCT x) FROM unnest(xi.player_ids) AS x) = 11;
  IF v_valid_xi_count <> v_team_count THEN
    RAISE EXCEPTION 'Every active franchise must submit a valid Playing XI';
  END IF;
  IF p_pool_mode IS NULL OR p_pool_mode NOT IN ('single', 'two') THEN
    RAISE EXCEPTION 'Invalid pool mode';
  END IF;
  IF p_tournament_format IS NULL OR p_tournament_format NOT IN
    ('league_playoffs','round_robin','knockout','double_elimination','groups_knockout','head_to_head') THEN
    RAISE EXCEPTION 'Invalid tournament format';
  END IF;
  IF p_round_robin_legs IS NULL OR p_round_robin_legs NOT IN (1,2) THEN
    RAISE EXCEPTION 'Round robin legs must be 1 or 2';
  END IF;
  IF p_overs_per_innings IS NULL OR p_overs_per_innings NOT IN (5,10,20,50) THEN
    RAISE EXCEPTION 'Overs must be 5, 10, 20, or 50';
  END IF;
  IF p_venue_mode IS NULL OR p_venue_mode NOT IN ('random','dubai','india','neutral') THEN
    RAISE EXCEPTION 'Invalid venue selection';
  END IF;
  IF p_seeding_mode IS NULL OR p_seeding_mode NOT IN ('random','manual') THEN
    RAISE EXCEPTION 'Invalid seeding selection';
  END IF;
  IF p_playoff_teams IS NULL OR p_playoff_teams NOT IN (2,4) THEN
    RAISE EXCEPTION 'Playoff teams must be 2 or 4';
  END IF;
  IF p_tie_rule IS NULL OR p_tie_rule NOT IN ('super_over','allow_tie') THEN
    RAISE EXCEPTION 'Invalid tie rule';
  END IF;
  IF p_group_assignments IS NULL OR jsonb_typeof(p_group_assignments) <> 'object' THEN
    RAISE EXCEPTION 'Group assignments must be a JSON object';
  END IF;
  IF p_pool_mode = 'two' AND v_team_count < 4 THEN
    RAISE EXCEPTION 'Two pools require at least four franchises';
  END IF;
  IF p_tournament_format = 'head_to_head' AND v_team_count <> 2 THEN
    RAISE EXCEPTION 'Head-to-head format requires exactly two franchises';
  END IF;
  IF p_tournament_format = 'groups_knockout' AND p_pool_mode <> 'two' THEN
    RAISE EXCEPTION 'Group-stage knockouts require two pools';
  END IF;
  IF p_tournament_format IN ('knockout','double_elimination','head_to_head') AND p_pool_mode <> 'single' THEN
    RAISE EXCEPTION 'This knockout format uses a single draw, not pools';
  END IF;
  IF p_tournament_format = 'league_playoffs' AND p_playoff_teams > v_team_count THEN
    RAISE EXCEPTION 'Playoff qualifiers exceed the number of franchises';
  END IF;
  IF p_tournament_format = 'groups_knockout' AND p_playoff_teams > v_team_count THEN
    RAISE EXCEPTION 'Playoff qualifiers exceed the number of franchises';
  END IF;

  -- Manual group assignments: JSON object mapping every active team UUID to "A" or "B".
  -- For random seeding, assignments must be empty and will be generated at fixture creation.
  IF p_seeding_mode = 'random' AND p_group_assignments <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Random seeding requires empty group assignments';
  END IF;
  IF p_seeding_mode = 'manual' AND p_pool_mode = 'two' THEN
    SELECT count(*) INTO v_assigned_count FROM jsonb_each_text(p_group_assignments);
    IF v_assigned_count <> v_team_count OR EXISTS (
      SELECT 1 FROM public.teams t
      WHERE t.room_id = p_room AND t.retired_at IS NULL
        AND COALESCE(p_group_assignments ->> t.id::text, '') NOT IN ('A','B')
    ) OR EXISTS (
      SELECT 1 FROM jsonb_object_keys(p_group_assignments) AS k(team_key)
      WHERE NOT EXISTS (
        SELECT 1 FROM public.teams t
        WHERE t.room_id = p_room AND t.retired_at IS NULL AND t.id::text = k.team_key
      )
    ) THEN
      RAISE EXCEPTION 'Assign every active franchise to Group A or B exactly once';
    END IF;
    SELECT count(*) FILTER (WHERE value = 'A'), count(*) FILTER (WHERE value = 'B')
    INTO v_a_count, v_b_count
    FROM jsonb_each_text(p_group_assignments);
    IF abs(v_a_count-v_b_count) > 1 THEN
      RAISE EXCEPTION 'Group sizes must differ by no more than one franchise';
    END IF;
  ELSIF p_group_assignments <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Group assignments are only supported for manual two-pool setup';
  END IF;

  -- Prevent configuration edits after tournament starts.
  IF EXISTS (SELECT 1 FROM public.tournaments
             WHERE room_id = p_room AND sim_archived_at IS NULL AND status IN ('running','completed')) THEN
    RAISE EXCEPTION 'Tournament configuration is locked';
  END IF;

  INSERT INTO public.tournaments (
    room_id, status, pool_mode, tournament_format, round_robin_legs,
    overs_per_innings, venue_mode, seeding_mode, playoff_teams,
    tie_rule, group_assignments, updated_at
  ) VALUES (
    p_room, 'setup', p_pool_mode, p_tournament_format, p_round_robin_legs,
    p_overs_per_innings, p_venue_mode, p_seeding_mode, p_playoff_teams,
    p_tie_rule, p_group_assignments, clock_timestamp()
  )
  ON CONFLICT (room_id) WHERE sim_archived_at IS NULL DO UPDATE SET
    pool_mode = EXCLUDED.pool_mode,
    tournament_format = EXCLUDED.tournament_format,
    round_robin_legs = EXCLUDED.round_robin_legs,
    overs_per_innings = EXCLUDED.overs_per_innings,
    venue_mode = EXCLUDED.venue_mode,
    seeding_mode = EXCLUDED.seeding_mode,
    playoff_teams = EXCLUDED.playoff_teams,
    tie_rule = EXCLUDED.tie_rule,
    group_assignments = EXCLUDED.group_assignments,
    updated_at = clock_timestamp()
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.sim12b_room(p_room uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r public.rooms%ROWTYPE; t public.tournaments%ROWTYPE; active boolean; own uuid;
BEGIN
 SELECT * INTO r FROM public.rooms WHERE id=p_room;
 IF NOT FOUND OR auth.uid() IS NULL OR (r.host_id IS DISTINCT FROM auth.uid() AND NOT EXISTS(SELECT 1 FROM public.teams a WHERE a.room_id=p_room AND a.manager_id=auth.uid() AND a.retired_at IS NULL)) THEN RAISE EXCEPTION 'Room host or franchise manager only'; END IF;
 SELECT * INTO t FROM public.tournaments WHERE room_id=p_room AND sim_archived_at IS NULL;
 SELECT EXISTS(SELECT 1 FROM public.sim_tournament_settings WHERE tournament_id=t.id) INTO active;
 IF active AND NOT public.sim11b_member(t.id) THEN RAISE EXCEPTION 'Tournament member only'; END IF;
 IF active THEN SELECT team_id INTO own FROM public.sim_tournament_teams WHERE tournament_id=t.id AND manager_id=auth.uid();
 ELSE SELECT id INTO own FROM public.teams WHERE room_id=p_room AND manager_id=auth.uid() AND retired_at IS NULL LIMIT 1; END IF;
 RETURN jsonb_build_object('room_id',r.id,'is_host',r.host_id=auth.uid(),'own_team_id',own,'active',active,'auction_ended',r.auction_ended,'auction_format',r.auction_format,'tournament_id',t.id,'edition',t.sim_edition,'legacy',CASE WHEN t.id IS NULL THEN NULL ELSE jsonb_build_object('status',t.status,'format',t.tournament_format,'pool_mode',t.pool_mode,'legs',t.round_robin_legs,'overs',t.overs_per_innings,'venue_mode',t.venue_mode,'playoffs',t.playoff_teams,'tie_rule',t.tie_rule) END);
END $function$;

CREATE OR REPLACE FUNCTION public.sim_activate(p_room uuid, p_mode text DEFAULT 'manual'::text, p_format text DEFAULT 'round_robin'::text, p_legs integer DEFAULT 1, p_playoffs integer DEFAULT 2, p_venue text DEFAULT 'Chepauk'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r public.rooms%ROWTYPE; t public.tournaments%ROWTYPE; ids uuid[]; rot uuid[]; nxt uuid[]; n int; venue_set text[]:=array['Chepauk','Eden Gardens','Wankhede','Chinnaswamy','Ekana','Arun Jaitley','Hyderabad','Jaipur','Mohali','Ahmedabad','Pune','Dharamshala','Visakhapatnam']::text[]; sz int; leg int; rd int; j int; k int; m int:=0; a uuid; b uuid; tmp uuid; existing int; f record;
BEGIN
 SELECT * INTO r FROM public.rooms WHERE id=p_room FOR UPDATE;
 IF NOT FOUND OR auth.uid() IS NULL OR r.host_id IS DISTINCT FROM auth.uid() THEN RAISE EXCEPTION 'Host only'; END IF;
 IF NOT r.auction_ended OR (r.auction_format IS NOT NULL AND r.auction_format<>'ipl_classic_325') THEN RAISE EXCEPTION 'Completed IPL auction required'; END IF;
 IF p_mode IS NULL OR p_mode NOT IN ('manual','automatic') OR p_venue IS NULL OR (p_venue<>'Rotate India' AND NOT (p_venue=ANY(venue_set))) OR p_format IS NULL OR p_format NOT IN ('round_robin','league_playoffs','head_to_head') OR p_legs IS NULL OR p_legs NOT IN (1,2) OR p_playoffs IS NULL OR p_playoffs NOT IN (2,4) THEN RAISE EXCEPTION 'Unsupported configuration'; END IF;
 SELECT array_agg(id ORDER BY id) INTO ids FROM public.teams WHERE room_id=p_room AND retired_at IS NULL AND manager_id IS NOT NULL;
 n:=coalesce(cardinality(ids),0);
 IF r.auction_format IS NULL AND EXISTS(
   SELECT 1 FROM public.players p JOIN public.teams tm ON tm.id=p.owner_team
   LEFT JOIN public.sim_player_identity_map im ON im.player_name=p.name
   WHERE p.room_id=r.id AND p.status='sold' AND tm.retired_at IS NULL AND im.player_name IS NULL
 ) THEN RAISE EXCEPTION 'This legacy room has players outside the IPL simulator catalog'; END IF;
 IF n<2 OR EXISTS(SELECT 1 FROM public.teams WHERE room_id=p_room AND retired_at IS NULL AND manager_id IS NULL) THEN RAISE EXCEPTION 'At least two franchises, all managed'; END IF;
 IF EXISTS(SELECT 1 FROM unnest(ids) u(id) WHERE (SELECT count(*) FROM public.players p JOIN public.sim_player_identity_map im ON im.player_name=p.name WHERE p.room_id=p_room AND p.owner_team=u.id AND p.status='sold' AND p.nationality IN ('IN','OS'))<11) THEN RAISE EXCEPTION 'Every franchise needs 11 mapped squad players'; END IF;
 SELECT * INTO t FROM public.tournaments WHERE room_id=p_room AND sim_archived_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN
  INSERT INTO public.tournaments(room_id,pool_mode,tournament_format,round_robin_legs,overs_per_innings,venue_mode,playoff_teams,tie_rule) VALUES(p_room,'single',p_format,p_legs,20,'india',p_playoffs,'super_over') RETURNING * INTO t;
 END IF;
 IF EXISTS(SELECT 1 FROM public.sim_tournament_settings WHERE tournament_id=t.id) THEN RAISE EXCEPTION 'Already activated'; END IF;
 IF t.status NOT IN ('setup','ready') OR t.pool_mode<>'single' OR t.overs_per_innings<>20 OR t.tournament_format NOT IN ('round_robin','league_playoffs','head_to_head') OR t.tie_rule<>'super_over' OR t.venue_mode='dubai' OR (t.tournament_format='head_to_head' AND n<>2) OR (t.tournament_format='league_playoffs' AND t.playoff_teams>n) THEN RAISE EXCEPTION 'Existing configuration unsupported in 11B'; END IF;
 -- Existing config takes precedence; no legacy XI prerequisite.
 SELECT count(*) INTO existing FROM public.tournament_fixtures WHERE tournament_id=t.id;
 IF existing>0 THEN
  IF existing<>n*(n-1)/2*t.round_robin_legs OR EXISTS(SELECT 1 FROM public.tournament_fixtures x WHERE x.tournament_id=t.id AND (x.room_id<>p_room OR x.status<>'scheduled' OR x.stage<>'league' OR x.home_team_id IS NULL OR x.away_team_id IS NULL OR NOT(x.home_team_id=ANY(ids)) OR NOT(x.away_team_id=ANY(ids)) OR x.leg>t.round_robin_legs)) OR EXISTS(SELECT 1 FROM public.tournament_fixtures x WHERE x.tournament_id=t.id GROUP BY least(x.home_team_id,x.away_team_id),greatest(x.home_team_id,x.away_team_id),x.leg HAVING count(*)<>1) THEN RAISE EXCEPTION 'Existing fixtures incompatible'; END IF;
 ELSE
  sz:=n+n%2;
  FOR leg IN 1..t.round_robin_legs LOOP
   rot:=ids; IF n%2=1 THEN rot:=array_append(rot,NULL::uuid); END IF;
   FOR rd IN 1..sz-1 LOOP
    FOR j IN 1..sz/2 LOOP
     a:=rot[j]; b:=rot[sz+1-j];
     IF a IS NOT NULL AND b IS NOT NULL THEN
      IF (rd+j+leg)%2=0 THEN tmp:=a;a:=b;b:=tmp; END IF;
      m:=m+1;
      INSERT INTO public.tournament_fixtures(tournament_id,room_id,match_number,stage,round_number,leg,home_team_id,away_team_id) VALUES(t.id,p_room,m,'league',rd+(leg-1)*(sz-1),leg,a,b);
     END IF;
    END LOOP;
    nxt:=ARRAY[rot[1],rot[sz]]; FOR k IN 2..sz-1 LOOP nxt:=array_append(nxt,rot[k]); END LOOP; rot:=nxt;
   END LOOP;
  END LOOP;
 END IF;
 INSERT INTO public.sim_tournament_settings(tournament_id,mode,state,fixed_xi_epoch) VALUES(t.id,p_mode,CASE WHEN p_mode='automatic' THEN 'setup' ELSE 'running' END,CASE WHEN p_mode='automatic' THEN 1 ELSE 0 END);
 INSERT INTO public.sim_tournament_teams(tournament_id,team_id,team_name,manager_id) SELECT t.id,id,name,manager_id FROM public.teams WHERE id=ANY(ids);
 INSERT INTO public.sim_fixture_settings(fixture_id,tournament_id,venue) SELECT id,t.id,CASE WHEN p_venue='Rotate India' THEN venue_set[1+((match_number-1)%cardinality(venue_set))] ELSE p_venue END FROM public.tournament_fixtures WHERE tournament_id=t.id;
 UPDATE public.tournaments SET status='running',updated_at=clock_timestamp() WHERE id=t.id;
 RETURN jsonb_build_object('tournament_id',t.id,'fixtures',greatest(existing,m),'mode',p_mode);
END $function$;

CREATE OR REPLACE FUNCTION public.sim12a_my_tournaments()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 SELECT coalesce(jsonb_agg(jsonb_build_object('tournament_id',s.tournament_id,'title',r.title||CASE WHEN s.mode='automatic' THEN ' · Simulation '||t.sim_edition ELSE '' END,'edition',t.sim_edition,'state',s.state,'mode',s.mode) ORDER BY s.created_at DESC),'[]'::jsonb)
 FROM public.sim_tournament_settings s JOIN public.tournaments t ON t.id=s.tournament_id JOIN public.rooms r ON r.id=t.room_id
 WHERE public.sim11b_member(s.tournament_id);
$function$;

CREATE FUNCTION public.sim_list_editions(p_room uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE response jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT (
    EXISTS (SELECT 1 FROM public.rooms r WHERE r.id=p_room AND r.host_id=auth.uid()) OR
    EXISTS (SELECT 1 FROM public.tournaments t JOIN public.sim_tournament_teams a ON a.tournament_id=t.id WHERE t.room_id=p_room AND a.manager_id=auth.uid())
  ) THEN RAISE EXCEPTION 'Tournament member only'; END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'tournament_id',t.id,'edition',t.sim_edition,
    'mode',s.mode,'state',s.state,'is_current',t.sim_archived_at IS NULL,
    'started_at',s.created_at,
    'completed_at',CASE WHEN s.state='completed' THEN t.updated_at END,
    'champion_team_id',CASE WHEN s.state='completed' THEN
      CASE WHEN t.tournament_format='league_playoffs' THEN
        (SELECT public.sim11d_winner(f.id) FROM public.tournament_fixtures f
         WHERE f.tournament_id=t.id AND f.stage='playoff' ORDER BY f.match_number DESC LIMIT 1)
      ELSE
        (SELECT a.team_id FROM public.sim11d_standings(t.id) a ORDER BY a.rank LIMIT 1)
      END
    END
  ) ORDER BY t.sim_edition DESC),'[]'::jsonb)
  INTO response FROM public.tournaments t
  JOIN public.sim_tournament_settings s ON s.tournament_id=t.id
  WHERE t.room_id=p_room AND public.sim11b_member(t.id);
  RETURN response;
END
$function$;

CREATE FUNCTION public.sim_start_next_edition(p_room uuid,p_expected_tournament uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE last_t public.tournaments%ROWTYPE;
  last_s public.sim_tournament_settings%ROWTYPE;
  new_id uuid;
  stamp timestamptz:=clock_timestamp();
  expected_league integer;
  copied_league integer;
  team_count integer;
  xi_count integer;
BEGIN
  -- Serialize all current-edition selection, activation and restart in this room.
  PERFORM 1 FROM public.rooms r
  WHERE r.id=p_room AND r.host_id=auth.uid() AND r.auction_ended
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Host only'; END IF;

  SELECT * INTO last_t FROM public.tournaments t
  WHERE t.room_id=p_room AND t.sim_archived_at IS NULL FOR UPDATE;
  IF NOT FOUND OR p_expected_tournament IS NULL OR last_t.id<>p_expected_tournament THEN
    RAISE EXCEPTION 'The current simulation changed; refresh before starting another';
  END IF;
  IF last_t.status<>'completed' THEN RAISE EXCEPTION 'Only a completed Automatic simulation can be repeated'; END IF;
  SELECT * INTO last_s FROM public.sim_tournament_settings s WHERE s.tournament_id=last_t.id FOR UPDATE;
  IF NOT FOUND OR last_s.state<>'completed' OR last_s.mode<>'automatic'
     OR last_s.engine_version<>'10F' THEN
    RAISE EXCEPTION 'Only a completed Automatic simulation can be repeated';
  END IF;

  SELECT count(*) INTO team_count FROM public.sim_tournament_teams a WHERE a.tournament_id=last_t.id;
  expected_league := team_count*(team_count-1)/2*last_t.round_robin_legs;
  IF team_count<2 OR (SELECT count(*) FROM public.tournament_fixtures f
    WHERE f.tournament_id=last_t.id AND f.stage='league')<>expected_league
    OR EXISTS (
      SELECT 1 FROM public.tournament_fixtures f
      LEFT JOIN public.sim_match_jobs j ON j.fixture_id=f.id
      LEFT JOIN public.sim_match_results res ON res.fixture_id=f.id
      WHERE f.tournament_id=last_t.id AND
        (f.status<>'completed' OR j.status IS DISTINCT FROM 'completed' OR res.fixture_id IS NULL)
    ) THEN RAISE EXCEPTION 'Previous simulation is missing completed results'; END IF;

  UPDATE public.tournaments SET sim_archived_at=stamp WHERE id=last_t.id;

  INSERT INTO public.tournaments (
    room_id,status,pool_mode,tournament_format,round_robin_legs,overs_per_innings,venue_mode,
    seeding_mode,playoff_teams,tie_rule,group_assignments,player_rating_mode,sim_edition
  ) VALUES (
    p_room,'running',last_t.pool_mode,last_t.tournament_format,last_t.round_robin_legs,last_t.overs_per_innings,last_t.venue_mode,
    last_t.seeding_mode,last_t.playoff_teams,last_t.tie_rule,last_t.group_assignments,last_t.player_rating_mode,last_t.sim_edition+1
  ) RETURNING id INTO new_id;

  -- Running/epoch 1 already points to fresh fixtures only. No worker can see this
  -- state before commit, and the saved public-XI import does not run in this state.
  INSERT INTO public.sim_tournament_settings (tournament_id,engine_version,mode,state,fixed_xi_epoch)
  VALUES (new_id,last_s.engine_version,'automatic','running',1);
  INSERT INTO public.sim_tournament_teams (tournament_id,team_id,team_name,manager_id)
  SELECT new_id,a.team_id,a.team_name,a.manager_id FROM public.sim_tournament_teams a WHERE a.tournament_id=last_t.id;

  INSERT INTO public.sim_fixed_xis (tournament_id,team_id,epoch,player_ids,captain_id,wicketkeeper_id,locked_at)
  SELECT new_id,x.team_id,1,x.player_ids,x.captain_id,x.wicketkeeper_id,stamp
  FROM public.sim_fixed_xis x WHERE x.tournament_id=last_t.id AND x.epoch=last_s.fixed_xi_epoch AND x.locked_at IS NOT NULL;
  GET DIAGNOSTICS xi_count=ROW_COUNT;
  IF xi_count<>team_count THEN RAISE EXCEPTION 'Previous simulation has missing locked XIs'; END IF;

  INSERT INTO public.tournament_fixtures (tournament_id,room_id,match_number,stage,group_name,round_number,leg,home_team_id,away_team_id)
  SELECT new_id,p_room,f.match_number,f.stage,f.group_name,f.round_number,f.leg,f.home_team_id,f.away_team_id
  FROM public.tournament_fixtures f WHERE f.tournament_id=last_t.id AND f.stage='league'
  ORDER BY f.match_number;

  INSERT INTO public.sim_fixture_settings (fixture_id,tournament_id,venue,era)
  SELECT n.id,new_id,v.venue,v.era FROM public.tournament_fixtures n
  JOIN public.tournament_fixtures f ON f.tournament_id=last_t.id AND f.match_number=n.match_number
  JOIN public.sim_fixture_settings v ON v.fixture_id=f.id AND v.tournament_id=last_t.id
  WHERE n.tournament_id=new_id;
  GET DIAGNOSTICS copied_league=ROW_COUNT;
  IF copied_league<>expected_league THEN RAISE EXCEPTION 'Previous simulation is missing league venues'; END IF;

  -- No playoff pairs or match jobs are copied. The existing worker uses fresh
  -- seeds and regenerates playoffs from this edition's own standings.
  RETURN jsonb_build_object('tournament_id',new_id,'previous_tournament_id',last_t.id,
    'edition',last_t.sim_edition+1,'state','running');
END
$function$;

REVOKE ALL ON FUNCTION public.sim_list_editions(uuid), public.sim_start_next_edition(uuid,uuid)
FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.sim_list_editions(uuid), public.sim_start_next_edition(uuid,uuid) TO authenticated;
