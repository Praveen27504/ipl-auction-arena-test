import {esc as e} from './match-core.mjs';

export function fixtureResult(f, teamName) {
  const scores=f?.scores,winner=f?.winner_team_id;
  if(f?.status!=='completed'||!winner)return '';
  const label=teamName(winner);
  if(f.decided_by_super_over)return `${label} won in the Super Over`;
  if(!Array.isArray(scores)||scores.length!==2||!scores.every(x=>[x.runs,x.wickets].every(Number.isSafeInteger)))return `${label} won`;
  const [first,second]=scores,batFirst=winner===first.team_id;
  if(!batFirst&&winner!==second.team_id)return `${label} won`;
  const margin=batFirst?first.runs-second.runs:10-second.wickets,unit=batFirst?'run':'wicket';
  return margin>0?`${label} won by ${margin} ${unit}${margin===1?'':'s'}`:`${label} won`;
}

const article=(label,heading,body,extra='')=>`<article class="fixture news-article"><span class="news-eyebrow">${e(label)}</span><h3>${e(heading)}</h3><p>${e(body)}</p>${extra}</article>`;

export function renderTournamentNews(data,edition=1,{mention=e}={}) {
  const standings=data?.standings||[], fixtures=data?.fixtures||[];
  const completed=fixtures.filter(f=>f.status==='completed').sort((a,b)=>b.match_number-a.match_number);
  const pending=fixtures.find(f=>!['completed','cancelled'].includes(f.status));
  const teamName=id=>standings.find(t=>t.team_id===id)?.team_name||'TBD';
  const champion=data?.state==='completed'&&data.champion_team_id?teamName(data.champion_team_id):null;
  const top=standings.find(t=>t.rank===1)||standings[0];
  const lines=[];
  if(champion){
    const others=top&&top.team_id!==data.champion_team_id&&top.played>0
      ?` ${top.team_name} led the league table with ${top.points} points.`:'';
    lines.push(article('Final verdict',`${champion} are the Simulation ${edition} champions`,`${completed.length} matches completed.${others}`));
  }else if(pending){
    lines.push(article('Up next',`${teamName(pending.home_team_id)} vs ${teamName(pending.away_team_id)}`,`${pending.label} · ${pending.venue}. ${completed.length} of ${fixtures.length} matches completed so far.`));
  }
  const stats=data?.statistics||{},o=stats.orange_cap,p=stats.purple_cap;
  if(o?.name&&p?.name){
    lines.push(`<article class="fixture news-article"><span class="news-eyebrow">${champion?'Awards':'Cap watch'}</span><h3>${mention(o.name,o.player_id)} leads the runs; ${mention(p.name,p.player_id)} leads the wickets</h3><p>${mention(o.name,o.player_id)}: ${e(o.runs)} runs for ${e(teamName(o.team_id))}. ${mention(p.name,p.player_id)}: ${e(p.wickets)} wickets for ${e(teamName(p.team_id))}.</p></article>`);
  }
  const latest=completed.slice(0,3).filter(f=>f.winner_team_id&&f.fixture_id);
  return `<section class="section tournament-news" aria-label="Tournament news">
    <h2>Simulation ${e(edition)} News</h2>
    ${lines.join('')}
    ${latest.length?`<h3>Latest results</h3>${latest.map(f=>article(`${f.label} · ${f.venue}`,fixtureResult(f,teamName),
      `${teamName(f.home_team_id)} vs ${teamName(f.away_team_id)}`,
      `<button type="button" class="secondary" data-action="scorecard" data-fixture="${e(f.fixture_id)}">View scorecard</button>`)).join('')}`:(!lines.length?'<p class="muted">News appears as results come in.</p>':'')}
  </section>`;
}
