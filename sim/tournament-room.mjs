import {esc as e,overs} from './match-core.mjs';
import {mountScorecard} from './embedded-match.mjs?v=20270102-portraits';
import {fixtureResult,renderTournamentNews} from './tournament-news.mjs?v=20270102-portraits';
import {createPlayerMention,installPortraitFallback} from './player-portraits.mjs?v=20270102-portraits';
export const nextFixture=d=>d.fixtures.find(f=>f.status!=='completed'&&f.status!=='cancelled');
export const fixedSelection=d=>d.state==='switch_pending'||d.mode==='automatic';
export function validateSelection(ids,cap,wk,roster){const list=ids.map(id=>roster.find(p=>p.id===id));if(ids.length!==11||new Set(ids).size!==11||list.some(p=>!p))return 'Select 11 distinct squad players.';if(list.some(p=>!['IN','OS'].includes(p.nationality)))return 'Every player needs a known nationality.';if(list.filter(p=>p.nationality==='OS').length>4)return 'Maximum four overseas players.';if(!ids.includes(cap)||!ids.includes(wk)||list.find(p=>p.id===wk)?.role!=='Wicketkeeper')return 'Select captain and specialist wicketkeeper from XI.';if(list.filter(p=>p.id!==wk&&['Bowler','All-rounder'].includes(p.role)).length<5)return 'Select at least five eligible bowlers, excluding keeper.';return null;}
const table=(headers,rows,firstCell=null)=>`<div class="table-wrap"><table><thead><tr>${headers.map(h=>`<th>${e(h)}</th>`).join('')}</tr></thead><tbody>${rows.map((r,i)=>`<tr>${r.map((v,j)=>`<td>${j===0&&firstCell?firstCell(v,i):e(v)}</td>`).join('')}</tr>`).join('')}</tbody></table></div>`;
const fnum=(v,n=2)=>v==null?'—':Number(v).toFixed(n);
const button=(action,label,extra='',cls='')=>`<button type="button" data-action="${e(action)}" ${extra} class="${cls}">${e(label)}</button>`;
const select=(id,items,v)=>`<select id="${id}">${items.map(([k,l])=>`<option value="${e(k)}" ${String(k)===String(v)?'selected':''}>${e(l)}</option>`).join('')}</select>`;
const venueChoices=[["Chepauk","Chepauk, Chennai"],["Wankhede","Wankhede, Mumbai"],["Ekana","Ekana, Lucknow"],["Eden Gardens","Eden Gardens, Kolkata"],["Chinnaswamy","M. Chinnaswamy Stadium, Bengaluru"],["Arun Jaitley","Arun Jaitley Stadium, Delhi"],["Hyderabad","Rajiv Gandhi International Stadium, Hyderabad"],["Jaipur","Sawai Mansingh Stadium, Jaipur"],["Mohali","PCA IS Bindra Stadium, Mohali"],["Ahmedabad","Narendra Modi Stadium, Ahmedabad"],["Pune","MCA Stadium, Pune"],["Dharamshala","HPCA Stadium, Dharamshala"],["Visakhapatnam","ACA–VDCA Stadium, Visakhapatnam"],["Rotate India","Rotate Indian stadiums by fixture"]];
export function mountTournament(host,ctx){
 const root=host.attachShadow({mode:'open'});root.innerHTML='<link rel="stylesheet" href="sim/match-centre.css"><link rel="stylesheet" href="sim/tournament-room.css?v=20270102-portraits"><div id="app" class="section"><p>Loading tournament…</p></div><p id="message" role="status" aria-live="polite"></p>';
 installPortraitFallback(root);
 const mention=createPlayerMention(ctx.getPlayers,ctx.getPlayerPhoto);
 const $=id=>root.getElementById(id),app=$('app');let boot=null,data=null,xis=null,section='Matches',stat='batting',draft=null,dirty=false,busy=false,matchId=null,selectedEdition=null,editionMeta=null,custom=null,fantasyView=null,hofView=null,reviewView=null,setup={mode:'manual',format:'league_playoffs',legs:'1',playoffs:'2',venue:'Chepauk'},last='';
 const live=()=>ctx.isCurrent(),call=(name,args)=>ctx.call(name,args),tid=()=>boot.tournament_id,params=()=>({p_tournament:tid()}),teamName=id=>data?.standings.find(t=>t.team_id===id)?.team_name||ctx.getTeams().find(t=>t.id===id)?.name||'TBD',playerName=id=>ctx.getPlayers().find(p=>p.id===id)?.name||'Unknown player',roster=()=>ctx.getPlayers().filter(p=>p.owner_team===boot.own_team_id&&p.status==='sold'),msg=(text,bad=false)=>{if(live()){$('message').textContent=text;$('message').className=bad?'error':'muted';}}, scope=()=>fixedSelection(data)?null:nextFixture(data)?.fixture_id, editable=()=>data&&((data.mode==='manual'&&data.state==='running'&&nextFixture(data)?.status==='scheduled')||data.state==='switch_pending'||(data.mode==='automatic'&&data.state==='setup'));
 function setupHtml(){const l=boot.legacy, incompatible=l&&(!['setup','ready'].includes(l.status)||l.pool_mode!=='single'||l.overs!==20||!['round_robin','league_playoffs','head_to_head'].includes(l.format)||l.tie_rule!=='super_over'||l.venue_mode==='dubai');return `<h2>🏆 Tournament setup</h2><p>20-over IPL simulation · confidential XIs · Super Over tie-break</p>${l?`<p class="warning">Existing saved configuration: ${e(l.format)} · ${e(l.overs)} overs · ${e(l.legs)} leg(s) · top ${e(l.playoffs)}. Existing settings take precedence and will not be overwritten.</p>`:''}${incompatible?'<p class="warning">This saved configuration is not supported by 10F. It has been preserved. Use a new supported IPL room to simulate.</p>'+button('legacy','Open existing tournament configuration','','secondary'):boot.is_host?`<div class="select-grid"><label>Mode${select('setupMode',[['manual','Match by match'],['automatic','Automatic tournament']],setup.mode)}</label>${l?'':`<label>Format${select('setupFormat',[['league_playoffs','League + playoffs'],['round_robin','Round robin'],['head_to_head','Head to head']],setup.format)}</label><label>League legs${select('setupLegs',[[1,'Single'],[2,'Double']],setup.legs)}</label><label>Playoff teams${select('setupPlayoffs',[[2,'Top two final'],[4,'Top four IPL playoffs']],setup.playoffs)}</label>`}<label>Venue or rotation${select('setupVenue',venueChoices,setup.venue)}</label></div><p class="muted">The stadium rotation changes grounds by fixture, not your fixed XI. New grounds and rotation require the updated TEST Python worker. The original three still work with the old worker.</p><p class="muted">Activation freezes the auction roster and configuration. ${setup.mode==='automatic'?'Eligible XIs saved in Squads are copied as editable drafts. Each manager still locks their own XI.':'Match-by-match mode does not import Squads XIs.'}</p>${button('activate','Activate tournament')}`:'<p>Waiting for the host to activate this tournament.</p>'}`;}
 function syncDraft(){if(!xis||!editable()) {draft=null;dirty=false;return;}const own=xis.teams.find(x=>x.team_id===boot.own_team_id);if(!own||own.locked){draft=null;dirty=false;return;}const key=String(scope())+':'+xis.epoch;if(!draft||draft.key!==key||!dirty){draft={key,ids:[...(own.xi?.player_ids||[])],cap:own.xi?.captain_id||'',wk:own.xi?.wicketkeeper_id||''};dirty=false;}}
 function xiHtml(){if(!xis)return '';const own=xis.teams.find(t=>t.team_id===boot.own_team_id),r=roster();return `<div class="section"><h2>${fixedSelection(data)?'Fixed Playing XIs':'Next match Playing XIs'}</h2><p class="muted">${xis.revealed?'All required XIs locked and revealed.':'Selections remain private until all required franchises lock.'}</p>${data.mode==='automatic'&&data.state==='setup'?'<p class="muted">Any prefilled XI is an editable draft. Review and lock your XI here, with at least five eligible bowlers.</p>':''}${xis.teams.map(t=>`<div class="fixture"><b>${e(t.team_name)}</b> · ${t.locked?'Locked':t.submitted?'Draft saved':'Not submitted'}${t.xi?.player_ids?`<div class="small">${t.xi.player_ids.map(id=>mention(playerName(id),id)+(id===t.xi.captain_id?' (C)':'')+(id===t.xi.wicketkeeper_id?' (WK)':'')).join(' · ')}</div>`:''}</div>`).join('')}${own&&!own.locked&&draft&&editable()?`<h3>Your confidential selection · ${draft.ids.length}/11</h3><p class="muted">Choose players in batting order; use arrows to adjust. Saving a draft is optional. Unsaved edits pause automatic refresh; save or use Refresh to check other franchises.</p><div>${draft.ids.map((id,i)=>`<div class="xi-row"><span>${i+1}. ${mention(playerName(id),id)} · ${e(r.find(p=>p.id===id)?.role||'')}</span><div class="actions">${button('up','↑',`data-index="${i}" ${i===0?'disabled':''}`,'secondary')}${button('down','↓',`data-index="${i}" ${i===draft.ids.length-1?'disabled':''}`,'secondary')}${button('remove','×',`data-index="${i}"`,'secondary')}</div></div>`).join('')}</div><div class="form-line"><label>Add player${select('addPlayer',[['','Choose squad player'],...r.filter(p=>!draft.ids.includes(p.id)).map(p=>[p.id,`${p.name} · ${p.role} · ${p.nationality||'?'} `])],'')}</label>${button('add','Add to XI',draft.ids.length>=11?'disabled':'')}</div><div class="select-grid"><label>Captain${select('captain',[['','Select captain'],...draft.ids.map(id=>[id,playerName(id)])],draft.cap)}</label><label>Wicketkeeper${select('keeper',[['','Select keeper'],...draft.ids.filter(id=>r.find(p=>p.id===id)?.role==='Wicketkeeper').map(id=>[id,playerName(id)])],draft.wk)}</label></div><div class="actions form-line">${button('save','Save draft')}${button('lock','Lock permanently')}</div>`:''}</div>`;}
 const fixtureTitle=f=>{
   const n=Number(f.match_number);
   if(f.stage!=='league'||!Number.isSafeInteger(n)||n<1)return f.label;
   const rest=n%100, last=n%10;
   return `${n}${rest>=11&&rest<=13?'th':({1:'st',2:'nd',3:'rd'}[last]||'th')} Match`;
 };
 function fixtureScores(f){
   const scores=f.scores;
   if(f.status!=='completed'||!Array.isArray(scores)||scores.length!==2||new Set(scores.map(x=>x.team_id)).size!==2||
      !scores.every(x=>[x.runs,x.wickets,x.balls].every(Number.isSafeInteger)))return '';
   const winner=f.winner_team_id,result=fixtureResult(f,teamName);
   return `<ul class="fixture-scores" aria-label="Final scores">${scores.map(x=>{
     const won=x.team_id===winner,name=teamName(x.team_id);
     const words=name.trim().split(/\s+/), initials=words.length===1?Array.from(words[0]).slice(0,2).join(''):words.slice(0,2).map(w=>Array.from(w)[0]).join('');
     const shade=Array.from(name).reduce((sum,c)=>(sum*31+c.codePointAt(0))%6,0);
     const total=x.wickets===10?`${x.runs}`:`${x.runs}-${x.wickets}`;
     const ov=x.balls%6===0?String(x.balls/6):overs(x.balls);
     return `<li class="fixture-score${won?' won':''}"><span class="fixture-side"><span class="fixture-team-mark mark-${shade}" aria-hidden="true">${e(initials.toUpperCase())}</span><span>${e(name)}</span></span><span class="fixture-numbers">${e(total)} (${e(ov)})</span></li>`;
   }).join('')}</ul>${result?`<p class="fixture-result">${e(result)}</p>`:''}`;
 }
 function matches(){let n=nextFixture(data);return `${data.champion_team_id?`<div class="hero"><div class="eyebrow">Tournament champion</div><h1>🏆 ${e(teamName(data.champion_team_id))}</h1></div>`:''}<p class="muted">${data.mode==='automatic'?(data.state==='completed'?'Automatic simulation complete.':'Automatic mode: keep the TEST Python worker running.'):'Manual mode: both franchises lock before the host queues each match.'}</p>${boot.is_host&&data.mode==='manual'&&data.state==='running'&&n?.status==='scheduled'&&!xis?.teams.some(t=>t.locked)?button('switch','Switch remaining matches to automatic') : ''}${n?`<p><b>Next fixture:</b> ${e(n.label)} · ${e(teamName(n.home_team_id))} vs ${e(teamName(n.away_team_id))}</p>`:''}${xiHtml()}${data.fixtures.map(f=>{const scores=fixtureScores(f);return `<article class="fixture${scores?' fixture-finished':''}"><div class="toolbar"><span class="fixture-heading">${e(fixtureTitle(f))} · ${e(f.venue)}</span>${scores?'':`<span class="chip">${e(f.status)}</span>`}</div>${scores||`<h3>${e(teamName(f.home_team_id))} vs ${e(teamName(f.away_team_id))}</h3>${f.winner_team_id?`<p>Winner: <b>${e(teamName(f.winner_team_id))}</b></p>`:''}`}<div class="actions">${f.status==='completed'?button('scorecard','View scorecard',`data-fixture="${e(f.fixture_id)}"`)+button('matchFantasy','Fantasy & Best XI',`data-fixture="${e(f.fixture_id)}"`,'secondary'):''}${boot.is_host&&f.fixture_id===n?.fixture_id&&f.status==='scheduled'&&data.mode==='manual'&&data.state==='running'&&xis?.revealed?button('queue','Simulate match',`data-fixture="${e(f.fixture_id)}"`):''}${boot.is_host&&f.status==='failed'&&f.attempts<3?button('retry','Retry original match',`data-fixture="${e(f.fixture_id)}"`):''}${f.status==='failed'&&f.attempts>=3?'<p class="warning">Retry limit reached. Backend review needed.</p>':''}</div></article>`;}).join('')}${boot.is_host&&data.state==='running'?button('advance','Advance / check progression','','secondary'):''}`;}
 function stats(){const s=data.statistics,rows=s[stat]||[],cap=(title,x,k)=>`<div class="cap"><b>${title}</b><strong>${mention(x?.name||'—',x?.player_id,'large')}</strong>${x?e(teamName(x.team_id))+' · '+e(x[k]):'No results yet'}</div>`;let headers,values;if(stat==='batting'){headers=['Player','Team','M','Inn','R','B','Avg','SR','HS','4s','6s','50','100','0'];values=x=>[x.name,teamName(x.team_id),x.matches,x.innings,x.runs,x.balls,fnum(x.average),fnum(x.strike_rate),x.highest,x.fours,x.sixes,x.fifties,x.hundreds,x.ducks];}else if(stat==='bowling'){headers=['Player','Team','M','Inn','O','R','W','Avg','Econ','SR','Maidens','WD','NB','4+'];values=x=>[x.name,teamName(x.team_id),x.matches,x.innings,overs(x.balls),x.runs,x.wickets,fnum(x.average),fnum(x.economy),fnum(x.strike_rate),x.maidens,x.wides,x.noballs,x.four_plus];}else{headers=['Player','Team','Catches','Stumpings','Run-outs'];values=x=>[x.name,teamName(x.team_id),x.catches,x.stumpings,x.run_outs];}return `<div class="caps">${cap('Orange Cap',s.orange_cap,'runs')}${cap('Purple Cap',s.purple_cap,'wickets')}</div><nav class="stats-nav">${['batting','bowling','fielding'].map(k=>button('stat',k,`data-value="${k}" aria-selected="${k===stat}"`)).join('')}</nav>${table(headers,rows.map(values),(name,i)=>mention(name,rows[i]?.player_id))}<p class="muted">Includes playoff matches; excludes Super Overs.</p>`;}
 const currentEdition=()=>editionMeta?.current_edition||1;
 const visibleEdition=()=>selectedEdition||currentEdition();
 const tournamentSections=()=>['Matches','Table','Stats',...(data.state==='completed'?['Fantasy']:[]),'News / Review','Hall of Fame'];
 const activeFantasyId=()=>historicId()||tid();
 async function fantasyMarkup(fixture=null) {
   const [{buildFantasyView},payload]=await Promise.all([
     import('./fantasy.mjs?v=20270102-portraits'),
     call('sim_fantasy_points',{p_tournament:activeFantasyId(),p_fixture:fixture})
   ]);
   return buildFantasyView(payload,{scope:fixture?'match':'tournament',mention});
 }
 function appearanceDenominators(){
   const counts={};
   for(const f of data.fixtures)if(f.status==='completed')for(const id of [f.home_team_id,f.away_team_id])counts[id]=(counts[id]||0)+1;
   return counts;
 }
 async function loadInsight(which){
   const edition=activeFantasyId();
   if(which==='Hall of Fame'){
     const [{renderHallOfFame},payload]=await Promise.all([import('./hall-of-fame.mjs?v=20270102-portraits'),call('sim_hall_of_fame',{p_room:ctx.roomId})]);
     if(live())hofView=renderHallOfFame(payload,{mention});
   }else if(which==='News / Review'&&data.state==='completed'){
     const [{buildAuctionReview},payload]=await Promise.all([import('./auction-review.mjs?v=20270102-portraits'),
       call('sim_fantasy_points',{p_tournament:edition,p_fixture:null})]);
     if(live()&&edition===activeFantasyId()){
       reviewView={edition,markup:buildAuctionReview({fantasy:payload,players:ctx.getPlayers(),mention,
         denominatorByTeam:appearanceDenominators(),standings:data.standings,edition:visibleEdition(),champion:data.champion_team_id})};
     }
   }
   if(live()){render();msg('');}
 }
 const historicId=()=>editionMeta?.history.find(h=>h.edition===selectedEdition)?.tournament_id;
 const loadMatch=id=>call('sim12a_match',{p_tournament:historicId()||tid(),p_fixture:id});
 function editionHtml(){
   const history=editionMeta?.history||[];
   return '<div class="actions form-line">'+
     (history.length?'<label>Simulation edition'+select('simulationEdition',[
       ['',`Simulation ${currentEdition()} (current)`],
       ...history.map(({edition})=>[edition,`Simulation ${edition} (history)`])
     ],selectedEdition||'')+'</label>':'')+
     (data.state==='completed'?button('download','Download tournament PDF'):'')+
     (!selectedEdition&&boot.is_host&&data.state==='completed'?button('customEdition',`Set up Simulation ${currentEdition()+1}`):'')+
     (!selectedEdition&&boot.is_host&&data.state==='completed'&&data.mode==='automatic'?
       button('newEdition','Replay same settings','','secondary'):'')+
     '</div>'+
     (selectedEdition?'<p class="muted">Archived edition. Scorecards, table and stats are read-only.</p>':'');
 }
 function customHtml(){
   const pending=custom, eligible=data.standings.length;
   const formats=[['league_playoffs','League + playoffs'],['round_robin','Round robin'],...(eligible===2?[['head_to_head','Head to head']]:[])];
   const playoffs=eligible>=4?[[2,'Top two final'],[4,'Top four IPL playoffs']]:[[2,'Top two final']];
   return `<section class="section">
     <h2>Set up Simulation ${e(currentEdition()+1)}</h2>
     <p>Simulation ${e(currentEdition())} stays in History with its results and PDF. This edition uses the same auction squads.</p>
     <div class="select-grid">
       <label>Mode${select('custom-mode',[['automatic','Automatic tournament'],['manual','Match by match']],pending.mode)}</label>
       <label>Format${select('custom-format',formats,pending.format)}</label>
       <label>League legs${select('custom-legs',[[1,'Single'],[2,'Double']],pending.legs)}</label>
       ${pending.format==='league_playoffs'?`<label>Playoff teams${select('custom-playoffs',playoffs,pending.playoffs)}</label>`:''}
       <label>Stadium plan${select('custom-venue',[['same','Same venue plan'],...venueChoices],pending.venue)}</label>
       ${pending.mode==='automatic'?`<label>Starting Playing XIs${select('custom-xiSource',[...(data.mode==='automatic'?[['previous','Previous XI (editable draft)']]:[]),['squads','Squads page XI (editable draft)'],['empty','Start with blank XIs']],pending.xiSource)}</label>`:''}
     </div>
     <p class="muted">${pending.mode==='automatic'?'Each franchise manager can change their batting order, captain and keeper, then lock one XI for the whole edition. No matches run until everyone locks.':'Franchise managers select and lock XIs for each match before the host queues it.'} Matches are 20 overs with Super Over tie-breaks.</p>
     <div class="actions form-line">${button('applyCustom',`Create Simulation ${currentEdition()+1}`)}${button('closeCustom','Cancel','','secondary')}</div>
   </section>`;
 }
 function render(){if(!live()||matchId)return;if(!boot){app.innerHTML='<p>Loading tournament…</p>';return;}if(!boot.active){app.innerHTML=`<div class="toolbar"><span class="chip">IPL simulation</span>${button('refresh','Refresh','','secondary')}</div>${setupHtml()}`;return;}if(!data)return;if(custom){app.innerHTML=customHtml();return;}app.innerHTML=`<div class="toolbar"><h2>🏆 Simulation ${e(visibleEdition())}</h2><div class="actions"><span class="chip">${e(data.mode)} · ${e(data.state)}</span>${button('refresh','Refresh','','secondary')}</div></div>${editionHtml()}<nav class="tournament-nav" aria-label="Tournament sections">${tournamentSections().map(k=>button('section',k,`data-value="${k}" aria-selected="${k===section}"`)).join('')}</nav>${section==='Matches'?matches():section==='Table'?table(['#','Team','P','W','L','NRR','Pts'],data.standings.map(x=>[x.rank,x.team_name,x.played,x.won,x.lost,fnum(x.nrr,3),x.points])):section==='Stats'?stats():section==='Fantasy'?(fantasyView?.id===activeFantasyId()?fantasyView.markup:'<p class="muted">Loading fantasy points…</p>'):section==='Hall of Fame'?(hofView||'<p class="muted">Loading room records…</p>'):section==='News / Review'?`${renderTournamentNews(data,visibleEdition(),{mention})}${data.state==='completed'?(reviewView?.edition===activeFantasyId()?reviewView.markup:'<p class="muted">Comparing auction fees with performances…</p>'):'<p class="muted">Auction review and roasts unlock when this edition finishes.</p>'}`:''}`;}
 async function refresh(force=false){
   if(!live())return;
   if(selectedEdition&&boot?.active){
     if(force){
       const archived=await call('sim_get_tournament',{p_tournament:historicId()});
       if(live()){data=archived;xis=null;render();}
     }
     return;
   }
   const b=await call('sim12b_room',{p_room:ctx.roomId});
   if(!live())return;
   let d=null,x=null,h=null;
   if(b.active){
     [d,h]=await Promise.all([
       call('sim_get_tournament',{p_tournament:b.tournament_id}),
       !force&&editionMeta&&boot?.tournament_id===b.tournament_id
         ?Promise.resolve(null):call('sim_list_editions',{p_room:ctx.roomId})
     ]);
     h=h?{current_edition:h.find(x=>x.is_current)?.edition||b.edition||1,history:h.filter(x=>!x.is_current)}:editionMeta;
     const f=nextFixture(d);
     if(d.state!=='completed'&&(fixedSelection(d)||f))x=await call('sim_get_xis',{p_tournament:b.tournament_id,p_fixture:fixedSelection(d)?null:f.fixture_id});
   }
   if(!live())return;
   if(section==='Fantasy'&&(!d||d.state!=='completed'||(boot?.tournament_id&&boot.tournament_id!==b.tournament_id)))section='Matches';
   boot=b;data=d;xis=x;editionMeta=h;syncDraft();
   const key=JSON.stringify([b,d,x,h]);
   if(force||key!==last){last=key;render();}
   if(!force&&section==='News / Review'&&d?.state==='completed'&&reviewView?.edition!==activeFantasyId()){
     try {await loadInsight(section);}
     catch(err){if(live()){reviewView={edition:activeFantasyId(),markup:'<p class="muted">Auction review couldn’t be loaded. Try Refresh.</p>'};render();}throw err;}
   }
 }
 async function perform(fn){if(busy||!live())return;busy=true;try{await fn();}catch(err){msg(err.message||String(err),true);}finally{busy=false;}}
 root.addEventListener('change',ev=>{const t=ev.target;if(custom&&t.id.startsWith('custom-')){
   const field=t.id.slice(7);
   if(Object.hasOwn(custom,field)){custom[field]=t.value;if(field==='mode'||field==='format')render();}
   return;
 }if(t.id==='simulationEdition'){
   const n=t.value?Number(t.value):null;
   if(n!==null&&!(editionMeta?.history||[]).some(h=>h.edition===n))return;
   perform(async()=>{
     const before=selectedEdition;
     if(dirty&&!confirm('Discard unsaved XI changes before switching editions?')){render();return;}
     draft=null;dirty=false;selectedEdition=n;section='Matches';
     try{await refresh(true);msg('');}catch(err){selectedEdition=before;render();throw err;}
   });
   return;
 }if(t.id==='captain'||t.id==='keeper'){if(draft){draft[t.id==='captain'?'cap':'wk']=t.value;dirty=true;}}const map={setupMode:'mode',setupFormat:'format',setupLegs:'legs',setupPlayoffs:'playoffs',setupVenue:'venue'};if(map[t.id])setup[map[t.id]]=t.value;});
 root.addEventListener('click',ev=>{const t=ev.target.closest('button[data-action]');if(!t)return;const a=t.dataset.action,i=Number(t.dataset.index);if(busy)return;if(a==='customEdition'){
   if(selectedEdition||!boot.is_host||data.state!=='completed')return;
   custom={mode:data.mode,format:boot.legacy?.format||data.format||'league_playoffs',
     legs:String(boot.legacy?.legs||1),playoffs:String(data.standings.length>=4?(boot.legacy?.playoffs||2):2),
     venue:'same',xiSource:data.mode==='automatic'?'previous':'squads'};
   msg('');render();return;
 }if(a==='closeCustom'){custom=null;render();return;}if(a==='section'){
   if(!tournamentSections().includes(t.dataset.value))return;
   section=t.dataset.value;render();
   if(section==='Hall of Fame'||(section==='News / Review'&&data.state==='completed'))perform(async()=>{
     const which=section;
     try {await loadInsight(which);}
     catch(err){
       const error='<p class="muted">Results couldn’t be loaded. Try Refresh.</p>';
       if(which==='Hall of Fame')hofView=error;else reviewView={edition:activeFantasyId(),markup:error};
       render();throw err;
     }
   });
   if(section==='Fantasy'&&fantasyView?.id!==activeFantasyId())perform(async()=>{
     const id=activeFantasyId();
     try {const markup=await fantasyMarkup();if(live()&&id===activeFantasyId()){fantasyView={id,markup};render();msg('');}}
     catch(err){if(live()&&id===activeFantasyId()){fantasyView={id,markup:'<p>Fantasy points couldn’t be loaded. Try Refresh.</p>'};render();}throw err;}
   });
   return;
 }if(a==='stat'){stat=t.dataset.value;render();return;}if(['add','up','down','remove'].includes(a)&&draft){if(a==='add'){let id=$('addPlayer').value;if(id&&!draft.ids.includes(id)&&draft.ids.length<11)draft.ids.push(id);}else if(a==='remove'){let [id]=draft.ids.splice(i,1);if(draft.cap===id)draft.cap='';if(draft.wk===id)draft.wk='';}else{let j=i+(a==='up'?-1:1);if(j>=0&&j<draft.ids.length)[draft.ids[i],draft.ids[j]]=[draft.ids[j],draft.ids[i]];}dirty=true;render();return;}
 perform(async()=>{t.disabled=true;try{msg('');if(a==='legacy'){ctx.legacy();return;}if(a==='refresh'){await refresh(true);if(section==='Hall of Fame'||(section==='News / Review'&&data?.state==='completed'))await loadInsight(section);if(section==='Fantasy'&&data.state==='completed'){const id=activeFantasyId();const markup=await fantasyMarkup();if(live()&&id===activeFantasyId()){fantasyView={id,markup};render();}}return;}if(a==='back'){matchId=null;render();await refresh(true);return;}if(a==='hof-scorecard'){
   if(section!=='Hall of Fame'||!t.dataset.tournament||!t.dataset.fixture)return;
   const payload=await call('sim12a_match',{p_tournament:t.dataset.tournament,p_fixture:t.dataset.fixture});
   if(!live())return;
   const card=document.createElement('div');card.className='match-shell';mountScorecard(card,payload,{mention});
   matchId=t.dataset.fixture;app.innerHTML=button('back','← Back to Hall of Fame','','secondary');app.append(card);return;
 }if(a==='matchFantasy'){
   const f=data?.fixtures.find(x=>x.fixture_id===t.dataset.fixture&&x.status==='completed');
   if(!f)return;
   msg('Loading fantasy points…');
   const markup=await fantasyMarkup(f.fixture_id);
   if(!live())return;
   matchId=f.fixture_id;
   app.innerHTML=`<div class="actions">${button('back','← Back to tournament matches','','secondary')}${button('scorecard','View scorecard',`data-fixture="${e(f.fixture_id)}"`,'secondary')}</div><h2>${e(f.label)} · Fantasy &amp; Best XI</h2>${markup}`;
   msg('');return;
 }if(a==='scorecard'){let p=await loadMatch(t.dataset.fixture);if(!live())return;const card=document.createElement('div');card.className='match-shell';mountScorecard(card,p,{mention});matchId=t.dataset.fixture;app.innerHTML=`<div class="actions">${button('back','← Back to tournament matches','','secondary')}${button('matchFantasy','Fantasy & Best XI',`data-fixture="${e(matchId)}"`,'secondary')}</div>`;app.append(card);return;}if(a==='download'){
   if(data?.state!=='completed')return;
   msg('Preparing PDF with all scorecards…');
   const {downloadTournamentReport}=await import('./tournament-report.mjs');
   await downloadTournamentReport({edition:visibleEdition(),tournament:data,loadMatch,isCurrent:live,onProgress:(n,total)=>msg(`Preparing PDF: ${n} of ${total} scorecards ready…`)});
   msg('Tournament PDF ready.');return;
 }if(a==='applyCustom'){
   if(!custom||selectedEdition||!boot.is_host||data.state!=='completed')return;
   const n=currentEdition(), choices={...custom};
   if(!confirm(`Save Simulation ${n} to History and create Simulation ${n+1} with these settings?`))return;
   await call('sim_start_custom_edition',{p_room:ctx.roomId,p_expected_tournament:tid(),
     p_mode:choices.mode,p_format:choices.format,p_legs:Number(choices.legs),p_playoffs:Number(choices.playoffs),
     p_venue:choices.venue,p_xi_source:choices.xiSource});
   custom=null;selectedEdition=null;section='Matches';await refresh(true);
   msg(choices.mode==='automatic'?`Simulation ${n+1} created. Managers can now edit and lock their XIs.`:`Simulation ${n+1} created. Managers can now select the first match XIs.`);
   return;
 }if(a==='newEdition'){
   if(selectedEdition||!boot.is_host||data.state!=='completed'||data.mode!=='automatic')return;
   const n=currentEdition();
   if(!confirm(`Save Simulation ${n} to history and start Simulation ${n+1} with the same XIs, format and venues?`))return;
   await call('sim_start_next_edition',{p_room:ctx.roomId,p_expected_tournament:tid()});
   selectedEdition=null;section='Matches';await refresh(true);
   msg(`Simulation ${n} saved. Simulation ${n+1} started.`);return;
 }if(a==='activate'){const expanded=!['Chepauk','Wankhede','Ekana'].includes(setup.venue);if(!confirm('Activate and freeze auction roster permanently?'+(expanded?'\nThe expanded venues require the updated TEST worker.':'') ))return;await call('sim_activate',{p_room:ctx.roomId,p_mode:setup.mode,p_format:setup.format,p_legs:Number(setup.legs),p_playoffs:Number(setup.playoffs),p_venue:setup.venue});}else if(a==='save'||a==='lock'){const error=validateSelection(draft.ids,draft.cap,draft.wk,roster());if(error)throw Error(error);if(a==='lock'&&!confirm('Lock this XI permanently? It cannot be changed for this match or fixed-XI period.'))return;await call('sim_save_xi',{...params(),p_team:boot.own_team_id,p_fixture:scope(),p_players:draft.ids,p_captain:draft.cap,p_keeper:draft.wk,p_lock:a==='lock'});dirty=false;draft=null;}else if(a==='switch'){if(!confirm('Switch permanently to automatic mode? Every franchise must submit a fresh fixed XI for remaining matches.'))return;await call('sim_begin_automatic',params());}else if(a==='queue'||a==='retry'){await call(a==='queue'?'sim_queue_match':'sim_retry_match',{...params(),p_fixture:t.dataset.fixture});}else if(a==='advance'){await call('sim_advance_tournament',params());}else return;await refresh(true);msg('Updated successfully.');}finally{t.disabled=false;}});});
 app.innerHTML='<p>Loading tournament…</p>'+button('refresh','Retry / refresh','','secondary');perform(()=>refresh(true));const timer=setInterval(()=>{if(!live()){clearInterval(timer);return;}if(!busy&&!matchId&&!dirty&&!custom&&!['SELECT','INPUT'].includes(root.activeElement?.tagName))perform(()=>refresh());},6000);
}
