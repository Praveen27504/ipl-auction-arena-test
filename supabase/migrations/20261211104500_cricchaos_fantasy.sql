begin;
create schema cc_fantasy;
revoke all on schema cc_fantasy from public, anon, authenticated, service_role;
create table cc_fantasy.series(id text primary key,title text not null);
create table cc_fantasy.matches(id text primary key,series_id text not null references cc_fantasy.series,format text not null check(format in ('ODI','T20I')),label text not null,venue text not null,starts_at timestamptz not null,
 state text not null default 'scheduled' check(state in ('scheduled','live','final','void')),score_at timestamptz);
create table cc_fantasy.roster(match_id text references cc_fantasy.matches,player text,side text not null check(side in ('IND','SL')),keeper boolean not null default false,primary key(match_id,player));
create table cc_fantasy.leagues(id uuid primary key default gen_random_uuid(),host uuid not null,title text not null,series_id text not null references cc_fantasy.series,invite uuid not null unique default gen_random_uuid());
create table cc_fantasy.members(league_id uuid references cc_fantasy.leagues,user_id uuid,nickname text not null,primary key(league_id,user_id));
create unique index fantasy_member_nickname on cc_fantasy.members(league_id,lower(nickname));
create table cc_fantasy.entries(league_id uuid,user_id uuid,match_id text references cc_fantasy.matches,players text[] not null, captain text not null,vice text not null,
 foreign key(league_id,user_id) references cc_fantasy.members,primary key(league_id,user_id,match_id));
create table cc_fantasy.scores(match_id text,player text,
 runs integer not null check(runs between 0 and 500),fours integer not null check(fours between 0 and 100),sixes integer not null check(sixes between 0 and 100),
 wickets integer not null check(wickets between 0 and 10),catches integer not null check(catches between 0 and 10),stumpings integer not null check(stumpings between 0 and 10),
 points integer generated always as (runs+fours+sixes*2+wickets*25+catches*8+stumpings*12) stored,
 primary key(match_id,player),foreign key(match_id,player) references cc_fantasy.roster);
do $$ declare t text;begin
 foreach t in array array['series','matches','roster','leagues','members','entries','scores'] loop
   execute format('alter table cc_fantasy.%I enable row level security',t);
 end loop;
end $$;
create function cc_fantasy.require_user() returns uuid language plpgsql stable set search_path='' as $$
declare u uuid:=auth.uid(); begin
 if u is null or coalesce(auth.jwt()->>'is_anonymous','false')<>'false' then raise exception 'Sign in first';end if;
 return u;
end $$;
create function public.cc_fantasy_create(p_title text,p_nick text) returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); rid uuid; begin
 if p_title is null or char_length(btrim(p_title)) not between 2 and 48 or p_nick is null or char_length(btrim(p_nick)) not between 2 and 24 then raise exception 'Enter a league name and nickname';end if;
 perform pg_advisory_xact_lock(hashtextextended(u::text,20261211));
 if (select count(*) from cc_fantasy.leagues where host=u)>=10 then raise exception 'League limit reached';end if;
 insert into cc_fantasy.leagues(host,title,series_id) values(u,btrim(p_title),'ind-sl-dec26') returning id into rid;
 insert into cc_fantasy.members values(rid,u,btrim(p_nick));
 return rid;
end $$;
create function public.cc_fantasy_join(p_invite uuid,p_nick text) returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); rid uuid; begin
 select id into rid from cc_fantasy.leagues where invite=p_invite for update;
 if rid is null then raise exception 'Invite not found';end if;
 if exists(select 1 from cc_fantasy.members where league_id=rid and user_id=u) then return rid;end if;
 if p_nick is null or char_length(btrim(p_nick)) not between 2 and 24 then raise exception 'Enter a nickname (2–24 characters)';end if;
 if (select count(*) from cc_fantasy.members where league_id=rid)>=32 then raise exception 'This league is full';end if;
 begin
   insert into cc_fantasy.members values(rid,u,btrim(p_nick));
 exception when unique_violation then raise exception 'Nickname already used in this league';end;
 return rid;
end $$;
create function public.cc_fantasy_my() returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'title',l.title) order by l.title,l.id),'[]'::jsonb)
 from cc_fantasy.members m join cc_fantasy.leagues l on l.id=m.league_id where m.user_id=cc_fantasy.require_user()
$$;
create function public.cc_fantasy_save(p_league uuid,p_match text,p_players text[],p_captain text,p_vice text) returns boolean language plpgsql security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); m cc_fantasy.matches%rowtype; begin
 select f.* into m from cc_fantasy.matches f join cc_fantasy.leagues l on l.series_id=f.series_id
 join cc_fantasy.members lm on lm.league_id=l.id and lm.user_id=u
 where l.id=p_league and f.id=p_match for share of f;
 if not found then raise exception 'Match not available in this league';end if;
 if m.state<>'scheduled' or clock_timestamp()>=m.starts_at then raise exception 'Picks are locked';end if;
 if cardinality(p_players) is distinct from 11 or array_ndims(p_players) is distinct from 1
   or (select count(distinct x) from unnest(p_players) x)<>11 then raise exception 'Pick 11 different players';end if;
 if p_captain is null or p_vice is null or p_captain=p_vice or not(p_captain=any(p_players) and p_vice=any(p_players)) then raise exception 'Choose a different captain and vice-captain from your XI';end if;
 if (select count(*) from cc_fantasy.roster where match_id=p_match and player=any(p_players))<>11 then raise exception 'Pick players from the match squad';end if;
 if exists(select 1 from cc_fantasy.roster where match_id=p_match and player=any(p_players) group by side having count(*)>7) then raise exception 'Pick at most 7 from one country';end if;
 if not exists(select 1 from cc_fantasy.roster where match_id=p_match and player=any(p_players) and keeper) then raise exception 'Pick at least one wicketkeeper';end if;
 insert into cc_fantasy.entries values(p_league,u,p_match,p_players,p_captain,p_vice)
 on conflict(league_id,user_id,match_id) do update set players=excluded.players,captain=excluded.captain,vice=excluded.vice;
 return true;
end $$;
create function public.cc_fantasy_view(p_league uuid,p_match text default null) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u uuid:=cc_fantasy.require_user(); l cc_fantasy.leagues%rowtype; mid text; begin
 select x.* into l from cc_fantasy.leagues x join cc_fantasy.members m on m.league_id=x.id where x.id=p_league and m.user_id=u;
 if not found then raise exception 'Join the league first';end if;
 select id into mid from cc_fantasy.matches where series_id=l.series_id and id=coalesce(p_match,
 (select id from cc_fantasy.matches where series_id=l.series_id order by case when state='live' then 0 when starts_at>now() then 1 else 2 end, case when starts_at>now() then starts_at end, starts_at desc limit 1));
 if mid is null then raise exception 'Match not found';end if;
 return jsonb_build_object(
   'id',l.id,'title',l.title,'invite',case when l.host=u then l.invite end,'selected_match',mid,
   'matches',(select jsonb_agg(jsonb_build_object('id',f.id,'label',f.label,'format',f.format,'venue',f.venue,'starts_at',f.starts_at,'state',f.state,'locked',f.state<>'scheduled' or f.starts_at<=now(),'score_at',f.score_at) order by f.starts_at) from cc_fantasy.matches f where f.series_id=l.series_id),
   'roster',(select coalesce(jsonb_agg(jsonb_build_object('player',r.player,'side',r.side,'keeper',r.keeper,'points',s.points) order by r.side,r.player),'[]') from cc_fantasy.roster r left join cc_fantasy.scores s using(match_id,player) where r.match_id=mid),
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
create function public.cc_fantasy_score(p_match text,p_state text,p_as_of timestamptz,p_rows jsonb) returns boolean language plpgsql security definer set search_path='' as $$
declare m cc_fantasy.matches%rowtype; n integer;begin
 select * into m from cc_fantasy.matches where id=p_match for update;
 if not found or p_as_of is null or p_as_of<m.starts_at or p_as_of>clock_timestamp()+interval '5 min' or p_state is null or p_state not in('live','final','void') then raise exception 'Invalid match snapshot';end if;
 if m.score_at>=p_as_of or (m.state in('final','void') and p_state='live') then return false;end if;
 if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'Invalid player stats';end if;
 n:=jsonb_array_length(p_rows);
 if n>40 or (p_state='void' and n<>0) or (p_state in ('live','final') and n=0) then raise exception 'Unexpected scorecard size';end if;
 delete from cc_fantasy.scores where match_id=p_match;
 insert into cc_fantasy.scores(match_id,player,runs,fours,sixes,wickets,catches,stumpings)
 select p_match,x.player,x.runs,x.fours,x.sixes,x.wickets,x.catches,x.stumpings from jsonb_to_recordset(p_rows) x(player text,runs integer,fours integer,sixes integer,wickets integer,catches integer,stumpings integer);
 update cc_fantasy.matches set state=p_state,score_at=p_as_of where id=p_match;
 return true;
end $$;
revoke all on function public.cc_fantasy_create(text,text),public.cc_fantasy_join(uuid,text),public.cc_fantasy_my(),public.cc_fantasy_view(uuid,text),public.cc_fantasy_save(uuid,text,text[],text,text),public.cc_fantasy_score(text,text,timestamptz,jsonb) from public, anon, authenticated, service_role;
grant execute on function public.cc_fantasy_create(text,text),public.cc_fantasy_join(uuid,text),public.cc_fantasy_my(),public.cc_fantasy_view(uuid,text),public.cc_fantasy_save(uuid,text,text[],text,text) to authenticated;
grant execute on function public.cc_fantasy_score(text,text,timestamptz,jsonb) to service_role;
insert into cc_fantasy.series values ('ind-sl-dec26','India vs Sri Lanka · December 2026');
insert into cc_fantasy.matches(id,series_id,format,label,venue,starts_at) values
 ('bcci-237262','ind-sl-dec26','ODI','1st ODI','Visakhapatnam','2026-12-13 14:00:00+05:30'),
 ('bcci-237263','ind-sl-dec26','ODI','2nd ODI','Bengaluru','2026-12-16 14:00:00+05:30'),
 ('bcci-237264','ind-sl-dec26','ODI','3rd ODI','Ahmedabad','2026-12-19 14:00:00+05:30'),
 ('bcci-237265','ind-sl-dec26','T20I','1st T20I','Rajkot','2026-12-22 19:00:00+05:30'),
 ('bcci-237266','ind-sl-dec26','T20I','2nd T20I','Cuttack','2026-12-24 19:00:00+05:30'),
 ('bcci-237267','ind-sl-dec26','T20I','3rd T20I','Pune','2026-12-27 19:00:00+05:30');
insert into cc_fantasy.roster(match_id,player,side,keeper)
select f.id,p.player,s.side,
 p.player in ('KL Rahul','Ishan Kishan','Prabhsimran Singh','Kusal Mendis','Lahiru Udara')
from cc_fantasy.matches f
join (values
 ('ODI','IND',array['Shubman Gill','Rohit Sharma','Virat Kohli','Shreyas Iyer','KL Rahul','Ishan Kishan','Ruturaj Gaikwad','Washington Sundar','Ravindra Jadeja','Nitish Kumar Reddy','Kuldeep Yadav','Jasprit Bumrah','Arshdeep Singh','Gurnoor Brar','Mohammed Siraj']),
 ('T20I','IND',array['Abhishek Sharma','Vaibhav Sooryavanshi','Tilak Varma','Shreyas Iyer','Axar Patel','Shahbaz Ahmed','Naman Dhir','Shivam Dube','Ishan Kishan','Prabhsimran Singh','Varun Chakaravarthy','Arshdeep Singh','Prince Yadav','Mohammed Siraj','Gurnoor Brar']),
 ('ODI','SL',array['Kusal Mendis','Pathum Nissanka','Avishka Fernando','Pavan Rathnayake','Kamindu Mendis','Janith Liyanage','Sonal Dinusha','Dasun Shanaka','Wanindu Hasaranga','Dunith Wellalage','Maheesh Theekshana','Dushmantha Chameera','Asitha Fernando','Dilshan Madushanka','Eshan Malinga']),
 ('T20I','SL',array['Kusal Mendis','Pathum Nissanka','Lahiru Udara','Sineth Jayawardena','Kamindu Mendis','Chamindu Wickramasinghe','Dasun Shanaka','Janith Liyanage','Vijayakanth Viyaskanth','Tharindu Rathnayake','Maheesh Theekshana','Dushmantha Chameera','Binura Fernando','Nuwan Thushara','Eshan Malinga'])
) s(format,side,players) on f.format=s.format cross join lateral unnest(s.players) p(player);
notify pgrst,'reload schema';
commit;
