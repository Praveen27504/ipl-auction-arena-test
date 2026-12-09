-- Existing fixtures retain venue and format.
alter table public.sim_fixture_settings drop constraint sim_fixture_settings_venue_check;
alter table public.sim_fixture_settings add constraint sim_fixture_settings_venue_check check (venue=any(array['Chepauk','Wankhede','Ekana','Eden Gardens','Chinnaswamy','Arun Jaitley','Hyderabad','Jaipur','Mohali','Ahmedabad','Pune','Dharamshala','Visakhapatnam']::text[])) not valid;
alter table public.sim_fixture_settings validate constraint sim_fixture_settings_venue_check;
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
 SELECT * INTO t FROM public.tournaments WHERE room_id=p_room FOR UPDATE;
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
CREATE OR REPLACE FUNCTION public.sim11d_add_playoff(p_tournament uuid, p_round integer, p_home uuid, p_away uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE fid uuid; r uuid; m int; v text; e text;
BEGIN
 IF p_home IS NULL OR p_away IS NULL OR p_home=p_away OR (SELECT count(*) FROM public.sim_tournament_teams WHERE tournament_id=p_tournament AND team_id IN(p_home,p_away))<>2 THEN RAISE EXCEPTION 'Invalid playoff teams'; END IF;
 SELECT room_id INTO STRICT r FROM public.tournaments WHERE id=p_tournament;
 SELECT fs.venue,fs.era INTO STRICT v,e FROM public.sim_fixture_settings fs JOIN public.tournament_fixtures f ON f.id=fs.fixture_id WHERE fs.tournament_id=p_tournament AND f.stage='league' ORDER BY f.match_number LIMIT 1;
 IF (SELECT count(DISTINCT fs.venue) FROM public.sim_fixture_settings fs JOIN public.tournament_fixtures f ON f.id=fs.fixture_id WHERE fs.tournament_id=p_tournament AND f.stage='league')>1 THEN
   v:=CASE WHEN (SELECT playoff_teams FROM public.tournaments WHERE id=p_tournament)=2 OR p_round>=3 THEN 'Ahmedabad'
     WHEN p_round=2 THEN 'Chinnaswamy'
     WHEN EXISTS(SELECT 1 FROM public.tournament_fixtures WHERE tournament_id=p_tournament AND stage='playoff') THEN 'Ekana'
     ELSE 'Wankhede' END;
 END IF;
 SELECT coalesce(max(match_number),0)+1 INTO m FROM public.tournament_fixtures WHERE tournament_id=p_tournament;
 INSERT INTO public.tournament_fixtures(tournament_id,room_id,match_number,stage,round_number,leg,home_team_id,away_team_id) VALUES(p_tournament,r,m,'playoff',p_round,1,p_home,p_away) RETURNING id INTO fid;
 INSERT INTO public.sim_fixture_settings(fixture_id,tournament_id,venue,era) VALUES(fid,p_tournament,v,e);
 RETURN fid;
END $function$;
CREATE OR REPLACE FUNCTION public.sim_claim_match()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j public.sim_match_jobs%ROWTYPE;
BEGIN
 -- Exhausted expired jobs become failed; never silently rerun beyond three attempts.
 UPDATE public.sim_match_jobs SET status='failed',claim_token=NULL,lease_until=NULL,updated_at=clock_timestamp() WHERE status='running' AND lease_until<=clock_timestamp() AND attempts>=3;
 SELECT q.* INTO j FROM public.sim_match_jobs q JOIN public.sim_fixture_settings f ON f.fixture_id=q.fixture_id JOIN public.sim_tournament_settings s ON s.tournament_id=f.tournament_id WHERE s.state='running' AND q.engine_version='10F' AND q.request->>'execution_policy'='local-v1' AND f.venue IN ('Chepauk','Wankhede','Ekana') AND q.attempts<3 AND (q.status='queued' OR (q.status='running' AND q.lease_until<=clock_timestamp())) ORDER BY q.created_at,q.fixture_id LIMIT 1 FOR UPDATE OF q SKIP LOCKED;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.sim_match_jobs SET status='running',attempts=attempts+1,claim_token=gen_random_uuid(),lease_until=clock_timestamp()+interval '5 minutes',updated_at=clock_timestamp() WHERE fixture_id=j.fixture_id RETURNING * INTO j;
 RETURN jsonb_build_object('fixture_id',j.fixture_id,'claim_token',j.claim_token,'request',j.request,'attempts',j.attempts,'lease_until',j.lease_until,'engine_version',j.engine_version);
END $function$;
CREATE OR REPLACE FUNCTION public.sim_claim_match_stadiums()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE j public.sim_match_jobs%ROWTYPE;
BEGIN
 -- Exhausted expired jobs become failed; never silently rerun beyond three attempts.
 UPDATE public.sim_match_jobs SET status='failed',claim_token=NULL,lease_until=NULL,updated_at=clock_timestamp() WHERE status='running' AND lease_until<=clock_timestamp() AND attempts>=3;
 SELECT q.* INTO j FROM public.sim_match_jobs q JOIN public.sim_fixture_settings f ON f.fixture_id=q.fixture_id JOIN public.sim_tournament_settings s ON s.tournament_id=f.tournament_id WHERE s.state='running' AND q.engine_version='10F' AND q.request->>'execution_policy'='local-v1' AND q.attempts<3 AND (q.status='queued' OR (q.status='running' AND q.lease_until<=clock_timestamp())) ORDER BY q.created_at,q.fixture_id LIMIT 1 FOR UPDATE OF q SKIP LOCKED;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.sim_match_jobs SET status='running',attempts=attempts+1,claim_token=gen_random_uuid(),lease_until=clock_timestamp()+interval '5 minutes',updated_at=clock_timestamp() WHERE fixture_id=j.fixture_id RETURNING * INTO j;
 RETURN jsonb_build_object('fixture_id',j.fixture_id,'claim_token',j.claim_token,'request',j.request,'attempts',j.attempts,'lease_until',j.lease_until,'engine_version',j.engine_version);
END $function$;
revoke all on function public.sim_claim_match(), public.sim_claim_match_stadiums() from public, anon, authenticated;
grant execute on function public.sim_claim_match(),public.sim_claim_match_stadiums() to service_role;
