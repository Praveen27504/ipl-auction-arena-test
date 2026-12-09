-- Seed fixed-XI drafts, never lock them or replace a manager's existing selection.
create schema if not exists sim_internal;
revoke all on schema sim_internal from public, anon, authenticated;

create or replace function sim_internal.import_squads_xis(p_room uuid, p_team uuid)
returns void language plpgsql set search_path = '' as $function$
declare s public.sim_tournament_settings%rowtype;
begin
  select st.* into s
  from public.tournaments t
  join public.sim_tournament_settings st on st.tournament_id = t.id
  where t.room_id = p_room and st.mode = 'automatic' and st.state = 'setup'
  for update of st;
  if not found then return; end if;

  insert into public.sim_fixed_xis
    (tournament_id, team_id, epoch, player_ids, captain_id, wicketkeeper_id)
  select s.tournament_id, x.team_id, s.fixed_xi_epoch, x.player_ids, x.captain_id, x.wicketkeeper_id
  from public.playing_xis x
  join public.sim_tournament_teams a on a.tournament_id = s.tournament_id and a.team_id = x.team_id
  cross join lateral (
    select count(*) as mapped, count(*) filter (where p.nationality = 'OS') as overseas,
      count(*) filter (where p.role in ('Bowler','All-rounder') and p.id <> x.wicketkeeper_id) as bowlers,
      count(*) filter (where p.id = x.wicketkeeper_id and p.role = 'Wicketkeeper') as keeper
    from public.players p
    join public.sim_player_identity_map i on i.player_name = p.name
    where p.room_id = p_room and p.owner_team = x.team_id and p.status = 'sold'
      and p.nationality in ('IN','OS') and p.id = any(x.player_ids)
  ) v
  where x.room_id = p_room and (p_team is null or x.team_id = p_team)
    and array_ndims(x.player_ids) = 1 and array_lower(x.player_ids,1) = 1
    and cardinality(x.player_ids) = 11
    and x.captain_id = any(x.player_ids) and x.wicketkeeper_id = any(x.player_ids)
    and v.mapped = 11 and v.overseas <= 4 and v.bowlers >= 5 and v.keeper = 1
    -- BEFORE INSERT validation also runs on conflicts. Skip existing drafts outright.
    and not exists (
      select 1 from public.sim_fixed_xis f where f.tournament_id = s.tournament_id
        and f.team_id = x.team_id and f.epoch = s.fixed_xi_epoch
    )
  on conflict (tournament_id,team_id,epoch) do nothing;
end;
$function$;
revoke all on function sim_internal.import_squads_xis(uuid,uuid) from public, anon, authenticated;

create or replace function sim_internal.seed_fixed_xi()
returns trigger language plpgsql security definer set search_path = '' as $function$
declare rid uuid;
begin
  if tg_table_schema <> 'public' then raise exception 'Unexpected XI trigger source'; end if;
  if tg_table_name = 'playing_xis' then
    rid := new.room_id;
  elsif tg_table_name = 'sim_tournament_teams' then
    select t.room_id into strict rid from public.tournaments t where t.id = new.tournament_id;
  else
    raise exception 'Unexpected XI trigger source';
  end if;
  perform sim_internal.import_squads_xis(rid,new.team_id);
  return new;
end;
$function$;
revoke all on function sim_internal.seed_fixed_xi() from public, anon, authenticated;

create trigger sim_import_xi_on_tournament_team
after insert on public.sim_tournament_teams for each row execute function sim_internal.seed_fixed_xi();
create trigger sim_import_xi_on_squads_save
after insert or update of player_ids,captain_id,wicketkeeper_id on public.playing_xis
for each row execute function sim_internal.seed_fixed_xi();

-- Existing Automatic tournaments still collecting lineups (including those activated before this release).
do $backfill$
declare rid uuid;
begin
  for rid in
    select t.room_id from public.tournaments t
    join public.sim_tournament_settings s on s.tournament_id = t.id
    where s.mode = 'automatic' and s.state = 'setup'
    order by t.room_id
  loop
    perform sim_internal.import_squads_xis(rid,null);
  end loop;
end
$backfill$;
