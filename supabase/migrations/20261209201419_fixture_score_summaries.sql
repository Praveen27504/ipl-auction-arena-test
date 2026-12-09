CREATE OR REPLACE FUNCTION public.sim_get_tournament(p_tournament uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE s public.sim_tournament_settings%ROWTYPE; t public.tournaments%ROWTYPE; standing jsonb; fixtures jsonb; stats jsonb; champ uuid;
BEGIN
 IF NOT public.sim11b_member(p_tournament) THEN RAISE EXCEPTION 'Tournament member only'; END IF;
 SELECT * INTO STRICT s FROM public.sim_tournament_settings WHERE tournament_id=p_tournament;
 SELECT * INTO STRICT t FROM public.tournaments WHERE id=p_tournament;
 SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY rank),'[]') INTO standing FROM public.sim11d_standings(p_tournament) a;
 WITH f AS (
  SELECT x.*,fs.venue,j.status AS job_status,j.attempts,
   public.sim11d_winner(x.id) AS winner_team_id,
   CASE WHEN x.stage='playoff' THEN row_number() OVER(PARTITION BY x.stage ORDER BY x.match_number) END AS playoff_index,
   scores.innings_scores,
   CASE WHEN jsonb_typeof(r.result->'super_overs')='array' THEN jsonb_array_length(r.result->'super_overs')>0 ELSE false END AS decided_by_super_over
  FROM public.tournament_fixtures x
  JOIN public.sim_fixture_settings fs ON fs.fixture_id=x.id
  LEFT JOIN public.sim_match_jobs j ON j.fixture_id=x.id
  LEFT JOIN public.sim_match_results r ON r.fixture_id=x.id AND x.status='completed' AND j.status='completed'
  LEFT JOIN LATERAL (
    SELECT jsonb_agg(jsonb_build_object(
      'team_id',a.team_id,'runs',i.innings->'total','wickets',i.innings->'wickets','balls',i.innings->'balls'
    ) ORDER BY i.ord) AS innings_scores
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(r.result->'innings')='array' THEN r.result->'innings' ELSE '[]'::jsonb END)
      WITH ORDINALITY AS i(innings,ord)
    JOIN public.sim_tournament_teams a ON a.tournament_id=x.tournament_id
      AND a.team_id IN (x.home_team_id,x.away_team_id)
      AND a.team_id::text=CASE i.innings->>'team' WHEN '0' THEN r.result->'team_keys'->>0 WHEN '1' THEN r.result->'team_keys'->>1 END
  ) scores ON true
  WHERE x.tournament_id=p_tournament
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('fixture_id',id,'match_number',match_number,'stage',stage,'label',CASE WHEN stage='league' THEN 'Match '||match_number WHEN t.playoff_teams=2 THEN 'Grand Final' ELSE CASE playoff_index WHEN 1 THEN 'Qualifier 1' WHEN 2 THEN 'Eliminator' WHEN 3 THEN 'Qualifier 2' WHEN 4 THEN 'Grand Final' END END,'home_team_id',home_team_id,'away_team_id',away_team_id,'venue',venue,'status',coalesce(job_status,status),'attempts',coalesce(attempts,0),'winner_team_id',winner_team_id,'scores',coalesce(innings_scores,'[]'::jsonb),'decided_by_super_over',decided_by_super_over) ORDER BY match_number),'[]') INTO fixtures FROM f;
 stats:=public.sim11d_stats(p_tournament);
 IF s.state='completed' THEN
  IF t.tournament_format='league_playoffs' THEN SELECT public.sim11d_winner(id) INTO champ FROM public.tournament_fixtures WHERE tournament_id=p_tournament AND stage='playoff' ORDER BY match_number DESC LIMIT 1;
  ELSE champ:=(standing->0->>'team_id')::uuid; END IF;
 END IF;
 RETURN jsonb_build_object('tournament_id',p_tournament,'mode',s.mode,'state',s.state,'format',t.tournament_format,'playoff_teams',t.playoff_teams,'standings',standing,'fixtures',fixtures,'statistics',stats,'champion_team_id',champ);
END $function$
;
