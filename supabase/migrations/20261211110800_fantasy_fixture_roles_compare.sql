begin;
alter table cc_fantasy.leagues add column fixture_id text references cc_fantasy.matches(id);
alter table cc_fantasy.roster add column role text;
update cc_fantasy.roster
set role=case
 when keeper then 'Keeper'
 when player=any(array['Washington Sundar','Ravindra Jadeja','Nitish Kumar Reddy','Axar Patel','Shahbaz Ahmed','Naman Dhir','Shivam Dube','Kamindu Mendis','Janith Liyanage','Sonal Dinusha','Dasun Shanaka','Wanindu Hasaranga','Dunith Wellalage','Chamindu Wickramasinghe']) then 'All-rounder'
 when player=any(array['Kuldeep Yadav','Jasprit Bumrah','Arshdeep Singh','Gurnoor Brar','Mohammed Siraj','Varun Chakaravarthy','Prince Yadav','Maheesh Theekshana','Dushmantha Chameera','Asitha Fernando','Dilshan Madushanka','Eshan Malinga','Vijayakanth Viyaskanth','Tharindu Rathnayake','Binura Fernando','Nuwan Thushara']) then 'Bowler'
 else 'Batsman' end
where match_id in (select id from cc_fantasy.matches where series_id='ind-sl-dec26');
alter table cc_fantasy.roster alter column role set not null;
alter table cc_fantasy.roster add constraint fantasy_role_valid check (role in ('Batsman','Bowler','Keeper','All-rounder') and keeper=(role='Keeper'));
create function public.cc_fantasy_fixtures() returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'label',m.label,'format',m.format,'venue',m.venue,'series',s.title,'starts_at',m.starts_at,'locked',m.state<>'scheduled' or m.starts_at<=now()) order by m.starts_at,m.id),'[]'::jsonb)
 from cc_fantasy.matches m join cc_fantasy.series s on s.id=m.series_id
$$;
create function public.cc_fantasy_create_match(p_fixture text,p_title text,p_nick text) returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); rid uuid; sid text; begin
 if p_title is null or char_length(btrim(p_title)) not between 2 and 48 or p_nick is null or char_length(btrim(p_nick)) not between 2 and 24 then raise exception 'Enter a league name and nickname';end if;
 select series_id into sid from cc_fantasy.matches where id=p_fixture;
 if not found then raise exception 'Fixture not found';end if;
 perform pg_advisory_xact_lock(hashtextextended(u::text,20261211));
 if (select count(*) from cc_fantasy.leagues where host=u)>=10 then raise exception 'League limit reached';end if;
 insert into cc_fantasy.leagues(host,title,series_id,fixture_id) values(u,btrim(p_title),sid,p_fixture) returning id into rid;
 insert into cc_fantasy.members values(rid,u,btrim(p_nick));
 return rid;
end $$;
create function public.cc_fantasy_compare(p_league uuid,p_match text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); m cc_fantasy.matches%rowtype; begin
 select f.* into m from cc_fantasy.matches f join cc_fantasy.leagues l on l.series_id=f.series_id
 join cc_fantasy.members lm on lm.league_id=l.id and lm.user_id=u
 where l.id=p_league and f.id=p_match and (l.fixture_id is null or l.fixture_id=f.id);
 if not found then raise exception 'Match not available in this league';end if;
 if m.state='scheduled' and now()<m.starts_at then return jsonb_build_object('locked',false,'entries','[]'::jsonb);end if;
 return jsonb_build_object('locked',true,'entries',coalesce((
 select jsonb_agg(jsonb_build_object('name',mb.nickname,'you',mb.user_id=u,'captain',e.captain,'vice',e.vice,'players',(
   select jsonb_agg(jsonb_build_object('name',r.player,'role',r.role,'side',r.side,'points',s.points,
      'adjusted',s.points*case when r.player=e.captain then 2 when r.player=e.vice then 1.5 else 1 end) order by p.ord)
    from unnest(e.players) with ordinality p(player,ord) join cc_fantasy.roster r on r.match_id=e.match_id and r.player=p.player
    left join cc_fantasy.scores s on s.match_id=r.match_id and s.player=r.player)) order by lower(mb.nickname))
 from cc_fantasy.members mb join cc_fantasy.entries e using(league_id,user_id) where mb.league_id=p_league and e.match_id=p_match),'[]'::jsonb));
end $$;
revoke all on function public.cc_fantasy_create_match(text,text,text),public.cc_fantasy_compare(uuid,text),public.cc_fantasy_fixtures() from public,anon,authenticated,service_role;
grant execute on function public.cc_fantasy_fixtures() to anon,authenticated;
grant execute on function public.cc_fantasy_create_match(text,text,text),public.cc_fantasy_compare(uuid,text) to authenticated;


create or replace function public.cc_fantasy_save(p_league uuid,p_match text,p_players text[],p_captain text,p_vice text) returns boolean language plpgsql security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); m cc_fantasy.matches%rowtype; begin
 select f.* into m from cc_fantasy.matches f join cc_fantasy.leagues l on l.series_id=f.series_id
 join cc_fantasy.members lm on lm.league_id=l.id and lm.user_id=u
 where l.id=p_league and f.id=p_match and (l.fixture_id is null or l.fixture_id=f.id) for share of f;
 if not found then raise exception 'Match not available in this league';end if;
 if m.state<>'scheduled' or clock_timestamp()>=m.starts_at then raise exception 'Picks are locked';end if;
 if cardinality(p_players) is distinct from 11 or array_ndims(p_players) is distinct from 1
   or (select count(distinct x) from unnest(p_players) x)<>11 then raise exception 'Pick 11 different players';end if;
 if p_captain is null or p_vice is null or p_captain=p_vice or not(p_captain=any(p_players) and p_vice=any(p_players)) then raise exception 'Choose a different captain and vice-captain from your XI';end if;
 if (select count(*) from cc_fantasy.roster where match_id=p_match and player=any(p_players))<>11 then raise exception 'Pick players from the match squad';end if;
 if exists(select 1 from cc_fantasy.roster where match_id=p_match and player=any(p_players) group by side having count(*)>10) then raise exception 'Pick at most 10 from one country';end if;
 if (select count(distinct role) from cc_fantasy.roster where match_id=p_match and player=any(p_players))<>4 then raise exception 'Pick at least one batsman, bowler, keeper and all-rounder';end if;
 insert into cc_fantasy.entries values(p_league,u,p_match,p_players,p_captain,p_vice)
 on conflict(league_id,user_id,match_id) do update set players=excluded.players,captain=excluded.captain,vice=excluded.vice;
 return true;
end $$;

create or replace function public.cc_fantasy_view(p_league uuid,p_match text default null) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); l cc_fantasy.leagues%rowtype; mid text; begin
 select x.* into l from cc_fantasy.leagues x join cc_fantasy.members m on m.league_id=x.id where x.id=p_league and m.user_id=u;
 if not found then raise exception 'Join the league first';end if;
 select id into mid from cc_fantasy.matches where series_id=l.series_id and (l.fixture_id is null or id=l.fixture_id) and id=coalesce(p_match,
 (select id from cc_fantasy.matches where series_id=l.series_id and (l.fixture_id is null or id=l.fixture_id) order by case when state='live' then 0 when starts_at>now() then 1 else 2 end, case when starts_at>now() then starts_at end, starts_at desc limit 1));
 if mid is null then raise exception 'Match not found';end if;
 return jsonb_build_object(
   'id',l.id,'title',l.title,'fixture_id',l.fixture_id,'invite',case when l.host=u then l.invite end,'selected_match',mid,
   'matches',(select jsonb_agg(jsonb_build_object('id',f.id,'label',f.label,'format',f.format,'venue',f.venue,'starts_at',f.starts_at,'state',f.state,'locked',f.state<>'scheduled' or f.starts_at<=now(),'score_at',f.score_at) order by f.starts_at) from cc_fantasy.matches f where f.series_id=l.series_id and (l.fixture_id is null or f.id=l.fixture_id)),
   'roster',(select coalesce(jsonb_agg(jsonb_build_object('player',r.player,'side',r.side,'keeper',r.keeper,'role',r.role,'points',s.points) order by r.side,r.player),'[]') from cc_fantasy.roster r left join cc_fantasy.scores s using(match_id,player) where r.match_id=mid),
   'entry',(select jsonb_build_object('players',e.players,'captain',e.captain,'vice',e.vice) from cc_fantasy.entries e where e.league_id=l.id and e.user_id=u and e.match_id=mid),
   'board',(select jsonb_agg(jsonb_build_object('name',nickname,'you',you,'match_points',match_points,'series_points',series_points) order by series_points desc,lower(nickname))
        from (select m.nickname,m.user_id=u as you,coalesce(sum(p.total) filter(where p.match_id=mid),0) match_points,coalesce(sum(p.total),0) series_points
         from cc_fantasy.members m left join lateral(
          select e.match_id,coalesce(sum(s.points*(case when s.player=e.captain then 2 when s.player=e.vice then 1.5 else 1 end)),0) total
          from cc_fantasy.entries e join cc_fantasy.matches f on f.id=e.match_id and f.state in('live','final')
          left join cc_fantasy.scores s on s.match_id=e.match_id and s.player=any(e.players)
          where e.league_id=l.id and e.user_id=m.user_id group by e.match_id) p on true
         where m.league_id=l.id group by m.nickname,m.user_id) grades));
end $$;

notify pgrst,'reload schema';
commit;
