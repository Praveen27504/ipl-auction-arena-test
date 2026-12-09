-- CricChaos TEST, deterministic fantasy points from completed regulation scorecards.
-- Role and display metadata are from the room roster, which freezes on simulation
-- activation. Match appearances and identity UUIDs are immutable job snapshots.
CREATE FUNCTION public.sim_fantasy_points(p_tournament uuid, p_fixture uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE response jsonb;
BEGIN
  IF NOT public.sim11b_member(p_tournament) THEN
    RAISE EXCEPTION 'Tournament member only';
  END IF;
  IF p_fixture IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.tournament_fixtures f
    JOIN public.sim_match_jobs j ON j.fixture_id=f.id AND j.status='completed'
    JOIN public.sim_match_results r ON r.fixture_id=f.id
    WHERE f.id=p_fixture AND f.tournament_id=p_tournament AND f.status='completed'
  ) THEN
    RAISE EXCEPTION 'Completed fixture not found in tournament';
  END IF;

  WITH matches AS (
    SELECT f.id, f.room_id, j.request, r.result
    FROM public.tournament_fixtures f
    JOIN public.sim_match_jobs j ON j.fixture_id=f.id AND j.status='completed'
    JOIN public.sim_match_results r ON r.fixture_id=f.id
    WHERE f.tournament_id=p_tournament AND f.status='completed'
      AND (p_fixture IS NULL OR f.id=p_fixture)
  ), appearances AS (
    SELECT m.id AS fixture_id, (u.player_id)::uuid AS player_id,
      t.team_id, t.team_name, coalesce(p.name,n.engine_name) AS name,
      p.role, p.nationality, n.engine_name
    FROM matches m
    CROSS JOIN LATERAL jsonb_array_elements(m.request->'teams') WITH ORDINALITY a(data,side_num)
    CROSS JOIN LATERAL jsonb_array_elements_text(a.data->'player_ids') WITH ORDINALITY u(player_id,position)
    JOIN LATERAL jsonb_array_elements_text(m.result->'teams'->((a.side_num-1)::int)) WITH ORDINALITY n(engine_name,position)
      ON n.position=u.position
    JOIN public.sim_tournament_teams t ON t.tournament_id=p_tournament AND t.team_id=(a.data->>'team_key')::uuid
    LEFT JOIN public.players p ON p.id=u.player_id::uuid AND p.room_id=m.room_id AND p.owner_team=t.team_id
  ), innings AS (
    SELECT m.id AS fixture_id, i.data,
      (m.result->'team_keys'->>((i.data->>'team')::int))::uuid AS batting_team,
      (m.result->'team_keys'->>(1-(i.data->>'team')::int))::uuid AS bowling_team
    FROM matches m CROSS JOIN LATERAL jsonb_array_elements(m.result->'innings') i(data)
  ), bat_rows AS (
    SELECT i.fixture_id, i.batting_team AS team_id, b.data->>'name' AS name,
      coalesce((b.data->>'runs')::int,0) AS runs, coalesce((b.data->>'fours')::int,0) AS fours,
      coalesce((b.data->>'sixes')::int,0) AS sixes, coalesce((b.data->>'out')::boolean,false) AS dismissed
    FROM innings i CROSS JOIN LATERAL jsonb_array_elements(coalesce(i.data->'batting','[]'::jsonb)) b(data)
    WHERE (b.data->>'appeared')::boolean IS TRUE
  ), bowl_rows AS (
    SELECT i.fixture_id, i.bowling_team AS team_id, b.data->>'name' AS name,
      coalesce((b.data->>'wickets')::int,0) AS wickets, coalesce((b.data->>'maidens')::int,0) AS maidens
    FROM innings i CROSS JOIN LATERAL jsonb_array_elements(coalesce(i.data->'bowling','[]'::jsonb)) b(data)
  ), field_rows AS (
    SELECT i.fixture_id, i.bowling_team AS team_id, e.name,
      coalesce((e.data->>'catches')::int,0) AS catches, coalesce((e.data->>'stumpings')::int,0) AS stumpings,
      coalesce((e.data->>'run_outs')::int,0) AS run_outs
    FROM innings i CROSS JOIN LATERAL jsonb_each(coalesce(i.data->'fielding','{}'::jsonb)) e(name,data)
  ), bat_points AS (
    SELECT b.fixture_id,b.team_id,b.name,
      sum(b.runs+b.fours+2*b.sixes
        + CASE WHEN b.runs>=100 THEN 16 WHEN b.runs>=50 THEN 8 WHEN b.runs>=30 THEN 4 ELSE 0 END
        - CASE WHEN b.runs=0 AND b.dismissed AND a.role IS NOT NULL AND a.role<>'Bowler' THEN 2 ELSE 0 END) AS points
    FROM bat_rows b JOIN appearances a
      ON a.fixture_id=b.fixture_id AND a.team_id=b.team_id AND a.engine_name=b.name
    GROUP BY b.fixture_id,b.team_id,b.name
  ), bowl_points AS (
    SELECT fixture_id,team_id,name,
      sum(25*wickets+8*maidens+
        CASE WHEN wickets>=5 THEN 12 WHEN wickets=4 THEN 8 WHEN wickets=3 THEN 4 ELSE 0 END) AS points
    FROM bowl_rows GROUP BY fixture_id,team_id,name
  ), field_points AS (
    SELECT fixture_id,team_id,name,sum(8*catches+12*stumpings+6*run_outs) AS points
    FROM field_rows GROUP BY fixture_id,team_id,name
  ), totals AS (
    SELECT a.player_id,a.team_id,a.team_name,a.name,a.role,a.nationality,
      count(DISTINCT a.fixture_id) AS played,
      coalesce(sum(b.points),0)::bigint AS batting,
      coalesce(sum(w.points),0)::bigint AS bowling,
      coalesce(sum(e.points),0)::bigint AS fielding
    FROM appearances a
    LEFT JOIN bat_points b ON b.fixture_id=a.fixture_id AND b.team_id=a.team_id AND b.name=a.engine_name
    LEFT JOIN bowl_points w ON w.fixture_id=a.fixture_id AND w.team_id=a.team_id AND w.name=a.engine_name
    LEFT JOIN field_points e ON e.fixture_id=a.fixture_id AND e.team_id=a.team_id AND e.name=a.engine_name
    GROUP BY a.player_id,a.team_id,a.team_name,a.name,a.role,a.nationality
  ), leaderboard AS (
    SELECT totals.*,batting+bowling+fielding AS points FROM totals
  )
  SELECT jsonb_build_object(
    'matches',(SELECT count(*) FROM matches),
    'players',coalesce((SELECT jsonb_agg(to_jsonb(l) ORDER BY l.points DESC, lower(l.name), l.team_id, l.player_id)
      FROM leaderboard l),'[]'::jsonb),
    'fixture_id',p_fixture
  ) INTO response;

  RETURN response;
END
$function$;

REVOKE ALL ON FUNCTION public.sim_fantasy_points(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.sim_fantasy_points(uuid,uuid) TO authenticated;
