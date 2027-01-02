const roleMap = new Map([
  ['batter','Batter'], ['batsman','Batter'], ['bowler','Bowler'],
  ['all-rounder','All-rounder'], ['all rounder','All-rounder'], ['allrounder','All-rounder'],
  ['wicketkeeper','Wicketkeeper'], ['wicket-keeper','Wicketkeeper'], ['wicket keeper','Wicketkeeper'],
]);
const clean=v=>String(v??'').trim(), key=v=>clean(v).normalize('NFKC').toLowerCase();
const cmp=(a,b)=>a<b?-1:a>b?1:0;
const compare=(a,b)=>b.points-a.points||cmp(key(a.name),key(b.name))||cmp(key(a.team_name),key(b.team_name))||cmp(a.player_id,b.player_id);
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const field=v=>v==null||!Number.isFinite(Number(v))?'–':Number(v).toLocaleString('en-IN',{maximumFractionDigits:2});
const known=p=>['IN','OS'].includes(p.nationality), bowls=p=>['Bowler','All-rounder'].includes(p.role);
const bats=p=>p.role!=='Bowler', keeps=p=>p.role==='Wicketkeeper';
function eligible(rows) {
  const distinct=new Map();
  for(const item of Array.isArray(rows)?rows:[]) {
    if(!clean(item?.player_id)||!clean(item?.name)||!(Number(item.played)>0)||item.points==null||!Number.isFinite(Number(item.points))) continue;
    const p={...item,player_id:clean(item.player_id),name:clean(item.name),points:Number(item.points),
      role:roleMap.get(key(item.role))||null,nationality:clean(item.nationality).toUpperCase()||null};
    const old=distinct.get(p.player_id);
    if(!old||compare(p,old)<0) distinct.set(p.player_id,p);
  }
  return [...distinct.values()].sort(compare);
}
// Exhaustive dynamic program with capped role counters, not greedy role swaps.
// BigInt bit priority gives earlier individually ranked players precedence on a tied XI.
function optimize(list,cap) {
  const stateKey=(n,bat,bowl,os,keep)=>((((n*4+bat)*6+bowl)*5+os)*2+keep);
  let states=new Map([[0,{n:0,bat:0,bowl:0,os:0,keeper:-1,points:0,mask:0n}]]);
  const better=(a,b)=>a.points>b.points||(a.points===b.points&&(a.mask>b.mask||(a.mask===b.mask&&a.keeper<b.keeper)));
  for(let i=0;i<list.length;i++) {
    const p=list[i];
    if(cap&&!known(p)) continue;
    const bit=1n<<BigInt(list.length-1-i), next=new Map(states);
    for(const s of states.values()) {
      if(s.n===11) continue;
      const os=cap?s.os+Number(p.nationality==='OS'):0;
      if(os>4) continue;
      const choose=designate=>{
        const keeper=designate?i:s.keeper,n=s.n+1,bat=Math.min(3,s.bat+Number(bats(p))),bowl=Math.min(5,s.bowl+Number(!designate&&bowls(p)));
        const k=stateKey(n,bat,bowl,os,Number(keeper>=0));
        const v={n,bat,bowl,os,keeper,points:s.points+p.points,mask:s.mask|bit}, old=next.get(k);
        if(!old||better(v,old)) next.set(k,v);
      };
      choose(false);
      if(s.keeper<0&&keeps(p)) choose(true);
    }
    states=next;
  }
  let winner=null;
  for(const s of states.values()) if(s.n===11&&s.bat===3&&s.bowl===5&&s.keeper>=0&&(!winner||better(s,winner))) winner=s;
  return winner&&{players:list.filter((_,i)=>!!(winner.mask&(1n<<BigInt(list.length-1-i)))),keeper:list[winner.keeper],points:winner.points};
}
export function selectFantasyXI(input) {
  const list=eligible(Array.isArray(input)?input:input?.players).filter(p=>p.role);
  const no=reason=>({players:[],keeper:null,points:null,overseas:0,capApplied:false,reason});
  if(list.length<11) return no('Not enough players with recorded points and known roles to make a Best XI.');
  if(!list.some(keeps)) return no('No specialist wicketkeeper recorded points.');
  if(list.filter(bats).length<3) return no('Fewer than three batting options recorded points.');
  if(list.filter(bowls).length<5) return no('Fewer than five bowling options recorded points.');
  const capped=optimize(list,true), winner=capped||optimize(list,false);
  if(!winner) return no('No XI meets the keeper, batting and bowling requirements.');
  const overseas=winner.players.filter(p=>p.nationality==='OS').length;
  const reason=capped?null:winner.players.some(p=>!known(p))
    ?'No balanced XI with known nationalities meets the four-overseas limit. The XI below uses role balance only.'
    :'No balanced XI meets the four-overseas limit. The XI below uses role balance only.';
  return {...winner,overseas,capApplied:!!capped,reason};
}

const rules=`<details class="detail"><summary>Fantasy points and selection rules</summary>
<p><strong>Batting:</strong> 1 per run, +1 per four, +2 per six. Highest milestone only: +4 for 30, +8 for 50, +16 for 100. −2 for a dismissed duck, except specialist bowlers.</p>
<p><strong>Bowling:</strong> +25 per credited wicket, +8 per maiden. Highest haul bonus only: +4 for 3 wickets, +8 for 4, +12 for 5.</p>
<p><strong>Fielding:</strong> +8 per catch, +12 per stumping, +6 per credited run-out. Super Overs are excluded.</p>
<p>The XI maximizes total points with a specialist keeper, at least three batting options (batters, keepers or all-rounders) and at least five bowling options (bowlers or all-rounders, excluding the designated keeper). The four-overseas limit applies when a valid XI can meet it. Ties use individual points, then player name, franchise and player ID.</p></details>`;

export function buildFantasyView(payload,{scope='tournament',mention=esc}={}) {
  const match=scope==='match', title=match?'Match fantasy awards':'Tournament fantasy awards';
  const players=eligible(payload?.players), mvp=players[0];
  if(!mvp) return `<section class="section fantasy-awards"><h2>${title}</h2><p class="muted">Fantasy points are available after a match finishes.</p>${rules}</section>`;
  const xi=selectFantasyXI(players), count=Number(payload?.matches);
  const table=xi.players.length?`<div class="table-wrap" tabindex="0" role="region" aria-label="Fantasy Best XI points"><table><caption>Selected players, ordered by total fantasy points</caption><thead><tr>${
    ['Player','Franchise','Role','Bat','Bowl','Field','Total'].map(k=>`<th scope="col">${k}</th>`).join('')
  }</tr></thead><tbody>${xi.players.map(p=>`<tr><th scope="row">${mention(p.name,p.player_id)}${p.player_id===xi.keeper.player_id?' (WK)':''}</th><td>${esc(p.team_name||'–')}</td><td>${esc(p.role)}${p.nationality==='OS'?' (OS)':''}</td><td>${field(p.batting)}</td><td>${field(p.bowling)}</td><td>${field(p.fielding)}</td><td><strong>${field(p.points)}</strong></td></tr>`).join('')}</tbody></table></div>`:'';
  const leaderboard=`<details class="detail"><summary>Fantasy leaderboard · ${players.length} players</summary><div class="table-wrap" tabindex="0" role="region" aria-label="Full fantasy leaderboard"><table><thead><tr>${['Rank','Player','Franchise','M','Bat','Bowl','Field','Total'].map(k=>`<th scope="col">${k}</th>`).join('')}</tr></thead><tbody>${players.map((p,i)=>`<tr><td>${i+1}</td><th scope="row">${mention(p.name,p.player_id)}</th><td>${esc(p.team_name||'–')}</td><td>${field(p.played)}</td><td>${field(p.batting)}</td><td>${field(p.bowling)}</td><td>${field(p.fielding)}</td><td><strong>${field(p.points)}</strong></td></tr>`).join('')}</tbody></table></div></details>`;
  const summary=xi.players.length?`<p><strong>${field(xi.points)} points</strong>${xi.capApplied?` · ${xi.overseas} overseas (max 4)`:''}</p>`:'';
  return `<section class="section fantasy-awards"><h2>${title}</h2>${!match&&Number.isInteger(count)&&count>0?`<p class="muted">Based on ${count} completed ${count===1?'match':'matches'}.</p>`:''}
<div class="caps"><div class="cap"><b>Fantasy MVP</b><strong> ${mention(mvp.name,mvp.player_id,'large')} </strong><span>${esc(mvp.team_name||'')} · ${field(mvp.points)} points</span></div></div>
<h3>Fantasy Best XI</h3>${summary}${xi.reason?`<p class="muted">${esc(xi.reason)}</p>`:''}${table}${leaderboard}${rules}</section>`;
}
