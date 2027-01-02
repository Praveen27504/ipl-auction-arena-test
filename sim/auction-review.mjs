// Auction outcomes joined to the selected tournament edition by room player UUID.
// All thresholds below are comparison heuristics, not real-world player ratings.
const num = v => v==null || (typeof v==='string'&&!v.trim()) ? null : Number.isFinite(Number(v)) ? Number(v) : null;
const txt = v => String(v??'').trim();
const key = v => txt(v).normalize('NFKC').toLowerCase();
const compare = (a,b) => a<b?-1:a>b?1:0;
const stable = (a,b) => compare(key(a.name),key(b.name)) || compare(a.playerId??a.teamId,b.playerId??b.teamId);
const read = (map,k) => map instanceof Map ? map.get(k) : map && Object.hasOwn(map,k) ? map[k] : undefined;
const roles = new Map([['batter','Batter'],['batsman','Batter'],['bat','Batter'],['bowler','Bowler'],['bowl','Bowler'],['all-rounder','All-rounder'],['all rounder','All-rounder'],['allrounder','All-rounder'],['ar','All-rounder'],['wicketkeeper','Wicketkeeper'],['wicket keeper','Wicketkeeper'],['wicket-keeper','Wicketkeeper'],['wk','Wicketkeeper']]);
const median = xs => {
  if(!xs.length) return null;
  const ys=[...xs].sort((a,b)=>a-b), i=Math.floor(ys.length/2);
  return ys.length%2?ys[i]:(ys[i-1]+ys[i])/2;
};
const esc = v => txt(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const formatter = new Intl.NumberFormat('en-IN',{maximumFractionDigits:2});
const f = v => num(v)==null?'–':formatter.format(Number(v));
const money = v => '₹'+f(v)+' Cr';
const showPct = v => f(v*100)+'%';
const appearances = v => f(v)+' '+(v===1?'appearance':'appearances');
const minAppearances = g => Math.min(5, Math.max(2,Math.ceil(g/3)));
const origName=(owners,id,teamNames)=>{
  const v=read(owners,id);
  if(typeof v==='string') return teamNames.get(v)||undefined;
  if(v&&typeof v==='object') return txt(v.team_name||v.name)||teamNames.get(txt(v.team_id||v.id));
  return undefined;
};

export function reviewAuction({fantasy,players,fixtures,standings,champion,denominatorByTeam,originalOwners}={}) {
  const completed=num(fantasy?.matches);
  const empty={ready:false,matches:0,best:null,worst:null,steals:[],teams:[],rated:[],all:[],bench:[],unpriced:0};
  if(!Number.isInteger(completed)||completed<1||fantasy?.fixture_id||!Array.isArray(fantasy?.players)||!Array.isArray(players)) return empty;
  const teamNames=new Map(), fallbackGames=new Map(), fixtureGames=new Map(), teamRanks=new Map(), league=new Map(), perf=new Map();
  for(const t of Array.isArray(standings)?standings:[]){
    const id=txt(t?.team_id);
    if(id&&txt(t.team_name)) teamNames.set(id,txt(t.team_name));
    if(id&&num(t.rank)!=null) teamRanks.set(id,num(t.rank));
    if(id&&[t.won,t.lost].every(v=>Number.isInteger(num(v)))) league.set(id,{won:num(t.won),lost:num(t.lost)});
  }
  for(const match of Array.isArray(fixtures)?fixtures:[]) {
    if(match?.status!=='completed') continue;
    for(const k of new Set([txt(match.home_team_id),txt(match.away_team_id)].filter(Boolean))) fixtureGames.set(k,(fixtureGames.get(k)||0)+1);
  }
  for(const x of fantasy.players){
    const id=txt(x?.player_id), teamId=txt(x?.team_id), played=num(x?.played), points=num(x?.points);
    if(!id||!teamId||!Number.isInteger(played)||played<0||played>completed||points==null) continue;
    if(txt(x.team_name)) teamNames.set(teamId,txt(x.team_name));
    if(played>0) fallbackGames.set(teamId,Math.max(fallbackGames.get(teamId)||0,played));
    const current={playerId:id,teamId,name:txt(x.name),role:roles.get(key(x.role)),played,points,
      batting:num(x.batting),bowling:num(x.bowling),fielding:num(x.fielding)};
    const prev=perf.get(id);
    if(!prev||prev.played<played||prev.played===played&&(prev.points<points||prev.points===points&&compare(teamId,prev.teamId)<0)) perf.set(id,current);
  }
  const participating = new Set([...fallbackGames.keys(),...fixtureGames.keys()]);
  if(!participating.size) return {...empty,matches:completed};
  const games = id => {
    const observed=fallbackGames.get(id)||0;
    const configured=num(read(denominatorByTeam,id));
    const fixed=Number.isInteger(configured)&&configured>=observed&&configured<=completed&&configured>0 ? configured : fixtureGames.get(id)||0;
    return Math.max(observed,fixed);
  };
  const exact = id => {
    const configured=num(read(denominatorByTeam,id));
    return (Number.isInteger(configured)&&configured>=games(id)&&configured<=completed&&configured>0)
      || (fixtureGames.get(id)||0)>=games(id)&&games(id)>0;
  };
  const used=new Set(), sold=[];
  for(const p of players){
    const id=txt(p?.id??p?.player_id), pa=perf.get(id), teamId=pa?.teamId||txt(p?.owner_team);
    if(!id||used.has(id)||p?.status!=='sold'||!participating.has(teamId)) continue;
    used.add(id);
    const price=num(p.sold_price), played=pa?.played||0, teamGames=games(teamId);
    sold.push({
      ...pa,playerId:id,teamId,teamName:teamNames.get(teamId)||'Franchise',name:pa?.name||txt(p.name)||'Unnamed player',
      role:pa?.role||roles.get(key(p.role)),price:price!=null&&price>0?price:null, points:played>0?pa.points:null,
      originalOwner:origName(originalOwners,id,teamNames), played,teamGames, sample:minAppearances(teamGames),
      ppm:played>0?pa.points/played:null,
    });
  }
  const roleSamples=new Map(), rolePrices=new Map();
  const usable=sold.filter(p=>p.played>=p.sample&&p.price!=null&&p.role);
  for(const p of usable){
    const a=roleSamples.get(p.role)||[];a.push(p.ppm);roleSamples.set(p.role,a);
  }
  for(const p of sold) if(p.price!=null&&p.role){
    const a=rolePrices.get(p.role)||[];a.push(p.price);rolePrices.set(p.role,a);
  }
  const rated=usable.flatMap(p=>{
    const samples=roleSamples.get(p.role)||[];
    const rolePPM=median(samples), rolePrice=median(rolePrices.get(p.role)||[]);
    if(samples.length<3||!(rolePPM>0)||!(rolePrice>0)) return [];
    const pointsRatio=p.ppm/rolePPM, feeRatio=p.price/rolePrice, valueRatio=pointsRatio/feeRatio;
    return [{...p,rolePPM,rolePrice,pointsRatio,feeRatio,valueRatio,overBenchmark:p.points-rolePPM*p.played,
      shortfallPrice:p.price*Math.min(1,Math.max(0,1-pointsRatio))}];
  });
  const best=rated.filter(p=>p.overBenchmark>0&&p.valueRatio>=1).sort((a,b)=>b.overBenchmark-a.overBenchmark||b.valueRatio-a.valueRatio||stable(a,b))[0]||null;
  const worst=rated.filter(p=>p.feeRatio>=1.25&&p.pointsRatio<=.8).sort((a,b)=>b.shortfallPrice-a.shortfallPrice||b.price-a.price||stable(a,b))[0]||null;
  const steals=rated.filter(p=>p.feeRatio<=.6&&p.pointsRatio>=1).sort((a,b)=>b.valueRatio-a.valueRatio||b.overBenchmark-a.overBenchmark||stable(a,b)).slice(0,4);
  const bench=sold.filter(p=>p.played===0&&p.price!=null).sort((a,b)=>b.price-a.price||stable(a,b));
  const teams=[...participating].map(teamId=>{
    const squad=sold.filter(p=>p.teamId===teamId), priced=squad.filter(p=>p.price!=null);
    const contributed=[...perf.values()].filter(p=>p.teamId===teamId&&p.played>0), points=contributed.reduce((s,p)=>s+p.points,0);
    const price=priced.reduce((s,p)=>s+p.price,0), benchPlayers=bench.filter(p=>p.teamId===teamId);
    const benchPrice=benchPlayers.reduce((s,p)=>s+p.price,0), teamGames=games(teamId), exactGames=exact(teamId);
    const leader=contributed.sort((a,b)=>b.points-a.points||stable(a,b))[0]||null;
    const evaluated=rated.filter(p=>p.teamId===teamId);
    const bright=evaluated.filter(p=>p.overBenchmark>0&&p.valueRatio>=1).sort((a,b)=>b.overBenchmark-a.overBenchmark||stable(a,b))[0]||null;
    const rethink=evaluated.filter(p=>p.feeRatio>=1.25&&p.pointsRatio<=.8).sort((a,b)=>b.shortfallPrice-a.shortfallPrice||stable(a,b))[0]||null;
    return {teamId,name:teamNames.get(teamId)||'Franchise',games:teamGames,exactGames,points,price,benchPrice,benchPlayers,
      playersUsed:contributed.length,rosterCount:squad.length,unpriced:squad.length-priced.length,
      pointsPerGame:exactGames?points/teamGames:null,leader,bright,rethink,rank:teamRanks.get(teamId)??null,league:league.get(teamId),champion:teamId===txt(champion)};
  }).sort((a,b)=>(a.rank??Infinity)-(b.rank??Infinity)||stable(a,b));
  const evaluatedById=new Map(rated.map(p=>[p.playerId,p]));
  const order=new Map(teams.map((t,i)=>[t.teamId,i]));
  const all=sold.map(p=>evaluatedById.get(p.playerId)||p).sort((a,b)=>order.get(a.teamId)-order.get(b.teamId)||(b.points??-Infinity)-(a.points??-Infinity)||stable(a,b));
  return {ready:sold.some(p=>p.price!=null),matches:completed,best,worst,steals,teams,rated,all,bench,unpriced:sold.filter(p=>p.price==null).length};
}

const identity = (p,mention,size='small') => `${mention(p.name,p.playerId,size)} <span class="muted">· ${esc(p.teamName)}</span>`;
function metric(p) {
  return `${money(p.price)} original fee · ${f(p.points)} fantasy pts in ${appearances(p.played)} · ${f(p.ppm)} pts/app vs ${f(p.rolePPM)} ${esc(p.role)} median.${p.originalOwner?` Original buyer: ${esc(p.originalOwner)}.`:''}`;
}
function card(label,p,fallback,feedback,mention) {
  return `<div class="fixture"><h3>${label}</h3>${!p?`<p class="muted">${fallback}</p>`:`<p><strong>${identity(p,mention,'large')}</strong></p><p>${metric(p)}</p><p>${feedback(p)}</p>`}</div>`;
}
const worstOpeners={
  Batter:'The fee said powerplay fireworks; this edition sent up a flare.',
  Bowler:'The fee said death-over insurance. The scorecards filed a claim.',
  'All-rounder':'The price covered two disciplines. The points looked like neither wanted the bill.',
  Wicketkeeper:'The price went upstairs. The scorecards came back as not enough.',
};
export function buildAuctionReview(input={}) {
  const r=reviewAuction(input),mention=input.mention||esc;
  if(!r.ready) return '<section class="section auction-review"><h2>Auction review</h2><p class="muted">The review needs completed tournament matches and recorded auction sale prices.</p></section>';
  const highlights=[
    card('Best purchase',r.best,'No purchase cleared both the performance and price checks.',p=>`The bid paid off: <b>+${f(p.overBenchmark)} points</b> above the role benchmark over those appearances, with at least benchmark value for the fee.`,mention),
    card('Worst purchase · expensive underperformer',r.worst,'No high-priced purchase with enough appearances fell far enough below its role benchmark.',p=>`${worstOpeners[p.role]||'The auction paddle went for a six; the return barely cleared the circle.'} The original fee was <b>${showPct(p.feeRatio-1)} above</b> the role median, while the points rate was <b>${showPct(1-p.pointsRatio)} below</b> its role median.`,mention),
  ].join('');
  const steals=r.steals.length?`<div class="table-wrap" tabindex="0" role="region" aria-label="Auction steals"><table><thead><tr>${['Player / current franchise','Original fee','Points per appearance','Role price discount','Relative value'].map(x=>`<th scope="col">${x}</th>`).join('')}</tr></thead><tbody>${r.steals.map(p=>`<tr><th scope="row">${identity(p,mention)}</th><td>${money(p.price)}</td><td>${f(p.ppm)} vs ${f(p.rolePPM)}</td><td>${showPct(1-p.feeRatio)}</td><td>${f(p.valueRatio)}×</td></tr>`).join('')}</tbody></table></div><p class="muted">The auction room looked the other way. The scorecards didn’t.</p>`:'<p class="muted">No qualifying low-fee buy matched or beat its role’s median points rate.</p>';
  const teams=r.teams.map(t=>{
    const summary=`${f(t.points)} fantasy points${t.exactGames?` · ${f(t.pointsPerGame)} per team match, across ${t.games} ${t.games===1?'match':'matches'}`:''} · ${f(t.playersUsed)} players used${t.rosterCount?` · ${money(t.price)} in known original fees for the current squad`:''}.`;
    const details=[];
    if(t.league) details.push(`<p class="muted">League: ${t.league.won} won, ${t.league.lost} lost${t.rank!=null?` · rank ${f(t.rank)}`:''}. ${t.champion?'Tournament champion.':''}</p>`);
    if(t.leader) details.push(`<p><b>Top scorer:</b> ${mention(t.leader.name,t.leader.playerId)} · ${f(t.leader.points)} fantasy points in ${appearances(t.leader.played)}.</p>`);
    if(t.bright) details.push(`<p><b>What worked:</b> ${mention(t.bright.name,t.bright.playerId)} added ${f(t.bright.overBenchmark)} points above the role benchmark for an original fee of ${money(t.bright.price)}.</p>`);
    if(t.rethink) details.push(`<p><b>Rethink:</b> ${mention(t.rethink.name,t.rethink.playerId)} averaged ${f(t.rethink.ppm)} points per appearance vs a ${f(t.rethink.rolePPM)} role median after ${appearances(t.rethink.played)}. That’s the premium slot to revisit.</p>`);
    if(t.benchPrice>0) details.push(`<p><b>Unused investment:</b> ${money(t.benchPrice)} in original fees across ${t.benchPlayers.length} unused ${t.benchPlayers.length===1?'player':'players'}${t.price>0?` (${showPct(t.benchPrice/t.price)} of known squad fees)`:''}. Biggest: ${mention(t.benchPlayers[0].name,t.benchPlayers[0].playerId)} at ${money(t.benchPlayers[0].price)}. A selection call, not a form grade.</p>`);
    if(!t.bright&&!t.rethink&&t.benchPrice===0) details.push('<p class="muted">No clear price or selection outlier under these rules.</p>');
    if(t.unpriced) details.push(`<p class="muted">${t.unpriced} ${t.unpriced===1?'player has':'players have'} no positive recorded fee.</p>`);
    return `<div class="fixture"><h4>${esc(t.name)}</h4><p>${summary}</p>${details.join('')}</div>`;
  }).join('');
  const roster=`<details class="detail"><summary>All players in the review (${r.all.length})</summary>
  <div class="table-wrap" tabindex="0" role="region" aria-label="All auction review players"><table><thead><tr>${
    ['Player / edition franchise','Role','Original fee','Apps','Fantasy pts','Pts/app','Relative value'].map(x=>`<th scope="col">${x}</th>`).join('')
  }</tr></thead><tbody>${r.all.map(p=>{
    const value=p.valueRatio!=null?`${f(p.valueRatio)}×`:p.price==null?'Fee unavailable':p.played===0?'Unused':p.played<p.sample?'Small sample':'No role benchmark';
    return `<tr><th scope="row">${identity(p,mention)}</th><td>${esc(p.role||'–')}</td><td>${p.price==null?'–':money(p.price)}</td><td>${p.played}</td><td>${f(p.points)}</td><td>${f(p.ppm)}</td><td>${value}</td></tr>`;
  }).join('')}</tbody></table></div></details>`;
  return `<section class="section auction-review"><h2>Auction review</h2><p class="muted">${r.matches} completed ${r.matches===1?'match':'matches'} · Original sale fees are compared with performance for the listed edition franchise. A player’s current franchise didn’t necessarily pay that fee.</p>
  <div class="squad-grid">${highlights}</div><h3>Steals</h3>${steals}<h3>Franchise feedback</h3>${teams}${roster}
  <details class="detail"><summary>How the review is calculated</summary><p>Only sold players with a positive recorded fee are valued. A performance grade requires at least 2 appearances, rising to one-third of team games (rounded up, capped at 5), and at least 3 comparable players in that role. The price benchmark is the median original fee for priced players in the same role; the performance benchmark is the median fantasy points per appearance among qualifying players in that role. Different roles are benchmarked separately.</p>
  <p><b>Best purchase:</b> Most additional points above the role benchmark among players whose rate per rupee meets or beats the role benchmarks. <b>Worst purchase:</b> At least 25% dearer than the role’s median fee and at least 20% below its points rate; ranked by fee × rate shortfall (capped at 100%). <b>Steals:</b> Cost no more than 60% of the role’s median fee and meet or exceed the role’s points rate; sorted by relative value. Relative value divides the player’s rate vs the role median by the fee vs the role median.</p>
  <p>Unused players are listed separately, not treated as poor performances. Team fantasy points include the entire edition’s match results. This review judges this simulation, not a player’s real-world ability.</p></details></section>`;
}
