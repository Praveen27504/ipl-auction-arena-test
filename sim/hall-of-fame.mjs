const esc = value => String(value ?? '').replace(/[&<>"']/g, c => ({
  '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;', "'":'&#39;',
})[c]);
const rows = value => Array.isArray(value) ? value : [];
const number = value => value !== null && value !== '' && Number.isFinite(Number(value)) ? Number(value).toLocaleString('en-IN') : '–';
const score = (r) => `${number(r?.runs)}/${number(r?.wickets)}`;
const margin = (r, unit) => `${number(r?.margin)} ${unit}${Number(r?.margin) === 1 ? '' : 's'}`;
const categories = [
  ['highest_team_total','Highest team total',r => score(r)],
  ['largest_chase','Largest successful chase',r => `${number(r.target)} target · finished ${score(r)}`],
  ['highest_innings','Highest individual innings',r => `${number(r.runs)}${r.not_out ? '*' : ''} off ${number(r.balls)}`],
  ['best_bowling','Best bowling figures',r => `${number(r.wickets)}/${number(r.runs)}`],
  ['closest_runs','Closest win by runs',r => margin(r,'run')],
  ['closest_wickets','Closest win by wickets',r => margin(r,'wicket')],
  ['super_over_finishes','Super Over finishes',r => `Won after ${number(r.super_overs)} Super Over${Number(r.super_overs) === 1 ? '' : 's'}`],
];
const source = r => `Simulation ${number(r.edition)} · ${esc(r.label)}${r.venue ? ' · '+esc(r.venue) : ''}`;
function record(r, value, mention) {
  const tournament = esc(r.tournament_id), fixture = esc(r.fixture_id);
  const team = esc(r.team_name), opponent = esc(r.opponent_name), player = r.player?mention(r.player,r.player_id,'large'):'';
  return `<div class="fixture"><div><b>${esc(value)}</b> · ${player ? player+' ('+team+')' : team}${opponent ? ' vs '+opponent : ''}</div><div class="small muted">${source(r)}</div>${
    tournament && fixture ? `<button type="button" class="secondary" data-action="hof-scorecard" data-tournament="${tournament}" data-fixture="${fixture}">View scorecard</button>` : ''
  }</div>`;
}
export function renderHallOfFame(payload,{mention=esc}={}) {
  const data = payload && typeof payload === 'object' ? payload : {};
  const open = Number(data.matches) > 0;
  const recordList = categories.map(([key,label,value]) => {
    const all = rows(data.records?.[key]);
    if (!all.length && key === 'super_over_finishes') return '';
    return `<section class="section"><h3>${label}${all.length>1 && key!=='super_over_finishes' ? ' <span class="chip">Joint record</span>' : ''}</h3>${
      all.length ? record(all[0],value(all[0]),mention) : '<p class="muted">No qualifying match yet.</p>'
    }${all.length>1 ? `<details><summary>${all.length-1} more ${key==='super_over_finishes' ? 'result' : 'record holder'}${all.length===2 ? '' : 's'}</summary>${
      all.slice(1).map(r => record(r,value(r),mention)).join('')
    }</details>` : ''}</section>`;
  }).join('');
  const titles = rows(data.titles);
  const rivalries = rows(data.rivalries);
  return `<section class="section"><h2>🏆 Hall of Fame</h2>${open
    ? `<p class="muted">${number(data.matches)} completed ${Number(data.matches)===1 ? 'match' : 'matches'} across ${number(data.editions)} ${Number(data.editions)===1 ? 'edition' : 'editions'}. Regulation records and Super Over finishes are shown separately.</p>
      ${recordList}
      <section class="section"><h3>Tournament titles</h3>${titles.length ? `<ul>${titles.map(t => `<li><b>${esc(t.team_name)}</b> · ${number(t.titles)} title${Number(t.titles)===1 ? '' : 's'} · Simulation ${rows(t.editions).map(number).join(', ')}</li>`).join('')}</ul>` : '<p class="muted">No completed editions yet.</p>'}</section>
      <section class="section"><h3>Head-to-head records</h3>${rivalries.length ? `<ul>${rivalries.map(r => `<li><b>${esc(r.team_name)} ${number(r.team_wins)}–${number(r.opponent_wins)} ${esc(r.opponent_name)}</b> · ${number(r.played)} played</li>`).join('')}</ul>` : '<p class="muted">No head-to-head results yet.</p>'}</section>`
    : '<p class="muted">Records will appear after the first match finishes.</p>'}</section>`;
}
