-- Room-scoped Hall of Fame across every edition the viewer may inspect.
-- Completed regulation innings supply the ordinary records; Super Over finishes
-- are a separate category, with no mixed run/wicket or artificial margin.
CREATE FUNCTION public.sim_hall_of_fame(p_room uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE response jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT (
    EXISTS (SELECT 1 FROM public.rooms r WHERE r.id=p_room AND r.host_id=auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.tournaments t JOIN public.sim_tournament_teams a ON a.tournament_id=t.id
      WHERE t.room_id=p_room AND a.manager_id=auth.uid()
    )
  ) THEN RAISE EXCEPTION 'Tournament member only'; END IF;

  WITH allowed AS MATERIALIZED (
    SELECT t.id,t.sim_edition,t.tournament_format,t.playoff_teams,s.state
    FROM public.tournaments t JOIN public.sim_tournament_settings s ON s.tournament_id=t.id
    WHERE t.room_id=p_room AND public.sim11b_member(t.id)
  ), fixture_slots AS (
    SELECT f.id,f.tournament_id,f.match_number,f.stage,f.status,f.home_team_id,f.away_team_id,
      e.sim_edition AS edition,e.playoff_teams,v.venue,
      row_number() OVER (PARTITION BY f.tournament_id,f.stage ORDER BY f.match_number) AS stage_number
    FROM allowed e JOIN public.tournament_fixtures f ON f.tournament_id=e.id AND f.room_id=p_room
    JOIN public.sim_fixture_settings v ON v.fixture_id=f.id AND v.tournament_id=e.id
  ), matches AS MATERIALIZED (
    SELECT f.id AS fixture_id,f.tournament_id,f.match_number,f.stage,f.edition,f.venue,
      CASE WHEN f.stage<>'playoff' THEN 'Match '||f.match_number
        WHEN f.playoff_teams=2 THEN 'Grand Final'
        ELSE CASE f.stage_number WHEN 1 THEN 'Qualifier 1' WHEN 2 THEN 'Eliminator'
          WHEN 3 THEN 'Qualifier 2' WHEN 4 THEN 'Grand Final' ELSE 'Match '||f.match_number END
      END AS label,
      f.home_team_id,f.away_team_id,
      (r.result->'team_keys'->>((r.result->>'winner')::int))::uuid AS winner_team_id,
      r.result->'innings' AS regulation,
      coalesce((r.result->>'regulation_tie')::boolean,false) AS regulation_tie,
      jsonb_array_length(coalesce(r.result->'super_overs','[]'::jsonb)) AS super_overs,
      (r.result->'team_keys'->>((r.result#>>'{innings,0,team}')::int))::uuid AS first_team,
      (r.result->'team_keys'->>((r.result#>>'{innings,1,team}')::int))::uuid AS second_team
    FROM fixture_slots f JOIN public.sim_match_jobs j ON j.fixture_id=f.id AND j.status='completed'
    JOIN public.sim_match_results r ON r.fixture_id=f.id
    WHERE f.status='completed'
  ), innings AS MATERIALIZED (
    SELECT m.fixture_id,m.tournament_id,m.match_number,m.edition,m.venue,m.label,
      a.team_id,a.team_name,o.team_id AS opponent_id,o.team_name AS opponent_name,
      m.winner_team_id,m.regulation_tie,m.super_overs,i.data,i.ord,
      (i.data->>'total')::int AS runs,(i.data->>'wickets')::int AS wickets,
      (i.data->>'balls')::int AS balls,
      jsonb_build_object('fixture_id',m.fixture_id,'tournament_id',m.tournament_id,
        'edition',m.edition,'venue',m.venue,'label',m.label,'match_number',m.match_number,
        'team_name',a.team_name,'opponent_name',o.team_name) AS context,
      jsonb_build_object('fixture_id',m.fixture_id,'tournament_id',m.tournament_id,
        'edition',m.edition,'venue',m.venue,'label',m.label,'match_number',m.match_number,
        'team_name',o.team_name,'opponent_name',a.team_name) AS field_context
    FROM matches m CROSS JOIN LATERAL jsonb_array_elements(m.regulation) WITH ORDINALITY i(data,ord)
    JOIN public.sim_tournament_teams a ON a.tournament_id=m.tournament_id AND a.team_id=CASE WHEN i.ord=1 THEN m.first_team ELSE m.second_team END
    JOIN public.sim_tournament_teams o ON o.tournament_id=m.tournament_id AND o.team_id=CASE WHEN i.ord=1 THEN m.second_team ELSE m.first_team END
  ), chase_pairs AS (
    SELECT i.*,def.runs AS defending_runs FROM innings i JOIN innings def ON def.fixture_id=i.fixture_id AND def.ord=1
    WHERE i.ord=2 AND NOT i.regulation_tie AND i.winner_team_id=i.team_id AND i.runs>def.runs
  ), candidates AS (
    SELECT 'highest_team_total' AS category, i.runs AS major,0 AS minor,i.edition,i.match_number,
      i.context||jsonb_build_object('runs',i.runs,'wickets',i.wickets,'balls',i.balls) AS data
    FROM innings i WHERE i.runs IS NOT NULL
    UNION ALL
    SELECT 'largest_chase',i.defending_runs+1,0,i.edition,i.match_number,
      i.context||jsonb_build_object('target',i.defending_runs+1,'runs',i.runs,'wickets',i.wickets,'balls',i.balls)
    FROM chase_pairs i
    UNION ALL
    SELECT 'highest_innings',(b.data->>'runs')::int,0,i.edition,i.match_number,
      i.context||jsonb_build_object('player',b.data->>'name','runs',(b.data->>'runs')::int,
        'balls',(b.data->>'balls')::int,'not_out',NOT coalesce((b.data->>'out')::boolean,false))
    FROM innings i CROSS JOIN LATERAL jsonb_array_elements(coalesce(i.data->'batting','[]'::jsonb)) b(data)
    WHERE (b.data->>'appeared')::boolean IS TRUE AND (b.data->>'runs')::int>0
    UNION ALL
    SELECT 'best_bowling',(b.data->>'wickets')::int,-(b.data->>'runs')::int,i.edition,i.match_number,
      i.field_context||jsonb_build_object('player',b.data->>'name','wickets',(b.data->>'wickets')::int,
        'runs',(b.data->>'runs')::int,'balls',(b.data->>'balls')::int,'maidens',(b.data->>'maidens')::int)
    FROM innings i CROSS JOIN LATERAL jsonb_array_elements(coalesce(i.data->'bowling','[]'::jsonb)) b(data)
    WHERE (b.data->>'wickets')::int>0 AND (b.data->>'runs') IS NOT NULL
    UNION ALL
    SELECT 'closest_runs',-(def.runs-i.runs),0,i.edition,i.match_number,
      def.context||jsonb_build_object('margin',def.runs-i.runs,'runs',def.runs,'opponent_runs',i.runs)
    FROM innings i JOIN innings def ON def.fixture_id=i.fixture_id AND def.ord=1
    WHERE i.ord=2 AND NOT i.regulation_tie AND def.winner_team_id=def.team_id AND def.runs>i.runs
    UNION ALL
    SELECT 'closest_wickets',-(10-i.wickets),0,i.edition,i.match_number,
      i.context||jsonb_build_object('margin',10-i.wickets,'runs',i.runs,'wickets',i.wickets)
    FROM chase_pairs i WHERE i.wickets BETWEEN 0 AND 9
    UNION ALL
    SELECT 'super_over_finishes',0,0,i.edition,i.match_number,
      i.context||jsonb_build_object('runs',i.runs,'super_overs',i.super_overs)
    FROM innings i WHERE i.regulation_tie AND i.winner_team_id=i.team_id AND i.super_overs>0
  ), ranked AS (
    SELECT *,dense_rank() OVER (PARTITION BY category ORDER BY major DESC,minor DESC) AS placement
    FROM candidates
  ), record_groups AS (
    SELECT category,jsonb_agg(data ORDER BY edition DESC,match_number,data->>'team_name',data->>'player') AS rows
    FROM ranked WHERE placement=1 GROUP BY category
  ), season_winners AS (
    SELECT e.id,e.sim_edition,
      CASE WHEN e.tournament_format='league_playoffs' THEN
        (SELECT m.winner_team_id FROM matches m WHERE m.tournament_id=e.id AND m.stage='playoff' ORDER BY m.match_number DESC LIMIT 1)
      ELSE (SELECT a.team_id FROM public.sim11d_standings(e.id) a ORDER BY a.rank LIMIT 1) END AS team_id
    FROM allowed e WHERE e.state='completed'
  ), latest_team_names AS (
    SELECT DISTINCT ON (a.team_id) a.team_id,a.team_name
    FROM allowed e JOIN public.sim_tournament_teams a ON a.tournament_id=e.id
    ORDER BY a.team_id,e.sim_edition DESC
  ), titles AS (
    SELECT n.team_id,n.team_name,count(*) AS titles,
      array_agg(w.sim_edition ORDER BY w.sim_edition) AS editions
    FROM season_winners w JOIN latest_team_names n ON n.team_id=w.team_id
    GROUP BY n.team_id,n.team_name
  ), pair_results AS (
    SELECT least(m.home_team_id,m.away_team_id) AS team_id,
      greatest(m.home_team_id,m.away_team_id) AS opponent_id,m.winner_team_id
    FROM matches m
  ), rivalries AS (
    SELECT a.team_id,a.team_name,b.team_id AS opponent_id,b.team_name AS opponent_name,count(*) AS played,
      count(*) FILTER (WHERE r.winner_team_id=a.team_id) AS team_wins,
      count(*) FILTER (WHERE r.winner_team_id=b.team_id) AS opponent_wins
    FROM pair_results r JOIN latest_team_names a ON a.team_id=r.team_id
    JOIN latest_team_names b ON b.team_id=r.opponent_id
    GROUP BY a.team_id,a.team_name,b.team_id,b.team_name
  )
  SELECT jsonb_build_object(
    'matches',(SELECT count(*) FROM matches),
    'editions',(SELECT count(DISTINCT m.tournament_id) FROM matches m),
    'completed_editions',(SELECT count(*) FROM allowed WHERE state='completed'),
    'records',jsonb_build_object('highest_team_total','[]'::jsonb,'largest_chase','[]'::jsonb,
      'highest_innings','[]'::jsonb,'best_bowling','[]'::jsonb,'closest_runs','[]'::jsonb,
      'closest_wickets','[]'::jsonb,'super_over_finishes','[]'::jsonb)
      || coalesce((SELECT jsonb_object_agg(category,rows) FROM record_groups),'{}'::jsonb),
    'titles',coalesce((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.titles DESC,t.team_name,t.team_id) FROM titles t),'[]'::jsonb),
    'rivalries',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.played DESC,r.team_name,r.opponent_name,r.team_id,r.opponent_id) FROM rivalries r),'[]'::jsonb)
  ) INTO response;
  RETURN response;
END
$function$;

REVOKE ALL ON FUNCTION public.sim_hall_of_fame(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.sim_hall_of_fame(uuid) TO authenticated;
