import {createClient} from 'https://esm.sh/@supabase/supabase-js@2';
import {SUPABASE_URL,SUPABASE_KEY} from './games/config.js';
import {compareXis,rankPlayerPoints} from './fantasy-compare.mjs?v=4';
const db=createClient(SUPABASE_URL,SUPABASE_KEY);
const $=id=>document.getElementById(id);
const app=$('app');
const esc=x=>String(x??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const uid=x=>/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x||'')?x:null;
const pending=()=>uid(new URL(location.href).searchParams.get('invite'))||uid(sessionStorage.getItem('ccFantasyPending'));
const date=x=>new Intl.DateTimeFormat('en-IN',{day:'numeric',month:'short',hour:'numeric',minute:'2-digit',timeZone:'Asia/Kolkata'}).format(new Date(x))+' IST';
async function rpc(n,args){const {data,error}=await db.rpc('cc_fantasy_'+n,args||{});if(error)throw Error(error.message);return data;}
const roles=['Batsman','Bowler','Keeper','All-rounder'];
const fixtureId=x=>/^[a-z0-9-]{1,80}$/i.test(x||'')?x:null;
let comparisons=null,refreshing=false,lastChecked=null,playerPointsKey=null;
let league=null,view=null,selected=null,draft={players:[],captain:'',vice:''},busy=false,readGeneration=0;
function message(text,error=false){$('notice').textContent=text;$('notice').classList.toggle('error',error);}
function guard(fn){return async(e)=>{e?.preventDefault();if(busy)return;busy=true;try{await fn(e)}catch(x){message(x.message||'Could not load Fantasy Club',true)}finally{busy=false}}}
function on(id,event,fn){$(id)?.addEventListener(event,guard(fn));}
function replaceQuery(key,value){const u=new URL(location.href);u.search='';if(key)u.searchParams.set(key,value);history.replaceState(null,'',u);}
function fixturesHtml(list){
 return '<section class="panel"><h2>Choose a fixture</h2><p class="soft">Start a private league as soon as a fixture is published. Picks still lock at the scheduled start.</p><div class="fixture-grid">'+list.map(x=>'<button data-fixture="'+esc(x.id)+'" class="fixture"><strong>'+esc(x.label)+' · '+esc(x.venue)+'</strong><small>'+esc(x.series)+'</small><small>'+esc(date(x.starts_at))+(x.locked?' · Picks locked':'')+'</small></button>').join('')+'</div></section>';
}
async function start(){
 const invite=pending(), requested=fixtureId(new URL(location.href).searchParams.get('fixture'))||fixtureId(sessionStorage.getItem('ccFantasyFixture'));
 if(invite)sessionStorage.setItem('ccFantasyPending',invite);
 const {data:{session}}=await db.auth.getSession();
 if(!session){
   const fixtures=invite?[]:await rpc('fixtures');
   app.innerHTML=(invite?'':fixturesHtml(fixtures))+'<section class="panel"><h2>Join with Google</h2><p class="soft">Use the Google account you play CricChaos with.</p><button class="primary" id="login">Continue with Google</button></section>';
   const login=async id=>{const u=new URL(location.pathname,location.origin);if(invite)u.searchParams.set('invite',invite);else if(id){u.searchParams.set('fixture',id);sessionStorage.setItem('ccFantasyFixture',id);} const {error}=await db.auth.signInWithOAuth({provider:'google',options:{redirectTo:u.href}});if(error)throw error;};
   on('login','click',()=>login(requested));
   for(const b of app.querySelectorAll('[data-fixture]'))b.addEventListener('click',guard(()=>login(b.dataset.fixture)));
   return;
 }
 if(invite){
   app.innerHTML='<section class="panel"><h2>You have a league invite</h2><form id="join"><label>Nickname<input name="nick" required minlength="2" maxlength="24" autocomplete="nickname"></label><button class="primary">Join friends’ league</button></form><br><button id="skip">Back to my leagues</button></section>';
   on('join','submit',async e=>{const id=await rpc('join',{p_invite:invite,p_nick:new FormData(e.currentTarget).get('nick')});sessionStorage.removeItem('ccFantasyPending');await openLeague(id);});
   on('skip','click',async()=>{sessionStorage.removeItem('ccFantasyPending');replaceQuery();await lobby();});
   return;
 }
 const id=uid(new URL(location.href).searchParams.get('league'));if(id){try{await openLeague(id);return;}catch(x){message(x.message,true);}}
 await lobby(requested);
}
async function lobby(requested=null){
 ++readGeneration;league=null;selected=null;view=null;comparisons=null;
 const [list,fixtures]=await Promise.all([rpc('my'),rpc('fixtures')]);
 app.innerHTML=fixturesHtml(fixtures)+'<div id="leagueSetup"></div><section class="panel"><h2>My leagues</h2><div id="leagues" class="row">'+(list.length?list.map(x=>'<button data-league="'+esc(x.id)+'">'+esc(x.title)+'</button>').join(''):'<p class="soft">No leagues yet. Choose a fixture or open an invite from a friend.</p>')+'</div></section>';
 function choose(id,focus){
   const f=fixtures.find(x=>x.id===id);if(!f)return;
   [...app.querySelectorAll('[data-fixture]')].forEach(b=>{b.classList.toggle('selected',b.dataset.fixture===id);b.setAttribute('aria-pressed',String(b.dataset.fixture===id));});
   $('leagueSetup').innerHTML='<section class="panel"><h2>Create league · '+esc(f.label)+'</h2><p class="soft">'+esc(f.venue)+' · '+esc(date(f.starts_at))+(f.locked?' · Picks already locked':'')+'</p><form id="create"><label>League name<input name="title" value="'+esc(('Fantasy · '+f.label).slice(0,48))+'" required minlength="2" maxlength="48"></label><label>Your nickname<input name="nick" autocomplete="nickname" required minlength="2" maxlength="24"></label><button class="primary">Create league</button></form></section>';
   on('create','submit',async e=>{const data=new FormData(e.currentTarget);const key=await rpc('create_match',{p_fixture:id,p_title:data.get('title'),p_nick:data.get('nick')});sessionStorage.removeItem('ccFantasyFixture');await openLeague(key);});
   if(focus)$('leagueSetup').scrollIntoView({block:'nearest',behavior:'smooth'});
 }
 for(const b of app.querySelectorAll('[data-fixture]'))b.addEventListener('click',()=>choose(b.dataset.fixture,true));
 for(const b of $('leagues').querySelectorAll('button'))b.addEventListener('click',guard(()=>openLeague(b.dataset.league)));
 if(requested){choose(requested,false);sessionStorage.removeItem('ccFantasyFixture');replaceQuery();}
}
async function openLeague(id){
 const gen=++readGeneration;
 const next=await rpc('view',{p_league:id,p_match:null});
 if(gen!==readGeneration)return;
 league=id;view=next;selected=next.selected_match;comparisons=null;lastChecked=new Date();replaceQuery('league',id);loadDraft();render();message('');
}
function loadDraft(){draft=view.entry?structuredClone(view.entry):{players:[],captain:'',vice:''};}
function score(x){return Number(x||0).toLocaleString('en-IN',{maximumFractionDigits:1});}
function match(){return view.matches.find(x=>x.id===selected);}
function boardHtml(){return '<h2>'+ (view.fixture_id?'Match leaderboard':'Series leaderboard')+'</h2><table class="leader"><thead><tr><th>Friend</th><th>This match</th>'+(!view.fixture_id?'<th>Series</th>':'')+'</tr></thead><tbody>'+view.board.map((x,i)=>'<tr class="'+(x.you?'you':'')+'"><td>'+esc(i+1)+' · '+esc(x.name)+(x.you?' (you)':'')+'</td><td>'+score(x.match_points)+'</td>'+(!view.fixture_id?'<td><strong>'+score(x.series_points)+'</strong></td>':'')+'</tr>').join('')+'</tbody></table>';}
function drawPlayerPoints(){
 const shell=$('playerPoints');if(!shell)return;
 const f=match();
 const rows=rankPlayerPoints(view.roster,view.entry,f.state);
 const key=JSON.stringify([selected,f.state,rows.map(x=>[x.player,x.side,x.role,x.points,x.mine,x.multiplier])]);
 if(playerPointsKey===key&&shell.hasChildNodes())return;
 playerPointsKey=key;
 const scroll=shell.querySelector('.points-scroll')?.scrollTop??0;
 shell.innerHTML='<h2>Player points</h2><p class="soft points-note">Highest first · Your saved XI is highlighted.</p>'+
  (f.state==='void'?'<p class="soft">Match voided. No points awarded.</p>':!rows.some(p=>p.points!==null)?'<p class="soft">Waiting for verified scores.</p>':'')+
  '<div class="points-scroll" tabindex="0" aria-label="All players ranked by match points"><table class="leader points-table"><thead><tr><th scope="col">Player</th><th scope="col">Points</th></tr></thead><tbody>'+
  rows.map(p=>'<tr'+(p.mine?' class="points-mine"':'')+'><th scope="row">'+
   (p.rank===null?'':'<span class="points-rank">'+p.rank+'.</span> ')+esc(p.player)+
   '<small>'+esc(p.side)+' · '+esc(p.role)+(p.mine?' · My XI':'')+(p.multiplier===2?' · C':p.multiplier===1.5?' · VC':'')+'</small></th>'+
   '<td>'+(p.points===null?'—':'<strong>'+score(p.points)+'</strong>')+
   (p.adjusted!==null&&p.multiplier!==1?'<small>'+score(p.adjusted)+' for you</small>':'')+'</td></tr>').join('')+'</tbody></table></div>';
 shell.querySelector('.points-scroll').scrollTop=scroll;
}
function showRefresh(){
 const t=$('pointsRefresh');if(!t)return;
 t.textContent='Checks every 20 sec while open'+(lastChecked?' · Last checked '+new Intl.DateTimeFormat('en-IN',{hour:'numeric',minute:'2-digit',second:'2-digit',timeZone:'Asia/Kolkata'}).format(lastChecked)+' IST':'');
}
function liveText(f){return f.score_at?'Scorecard updated '+date(f.score_at):f.locked?'Waiting for verified scorecard data.':'Picks lock '+date(f.starts_at)+'. Live-score connection not yet verified.';}
function render(){
 const f=match();
 app.innerHTML='<div class="row spread"><h2>'+esc(view.title)+'</h2><div class="row">'+(view.invite?'<button id="copy">Copy invite link</button>':'')+'<button id="back">My leagues</button></div></div>'+
 '<nav class="matches" aria-label="Matches">'+view.matches.map(x=>'<button class="'+(x.id===selected?'selected':'')+'" data-match="'+esc(x.id)+'">'+esc(x.label)+'<br><small>'+esc(x.venue)+'</small></button>').join('')+'</nav>'+
 '<div class="layout fantasy-three"><section class="panel picks-panel"><h2>'+esc(f.label)+' · '+esc(f.venue)+'</h2><p class="soft" id="matchInfo">'+esc(liveText(f))+'</p><div id="picks"></div></section><section class="panel"><div id="board">'+boardHtml()+'</div><p class="soft points-note" id="pointsRefresh"></p></section><section class="panel" id="playerPoints"></section></div><section class="panel" id="comparison"></section>';
 drawPicks();drawCompare();drawPlayerPoints();showRefresh();
 on('back','click',async()=>{replaceQuery();await lobby();});
 on('copy','click',async()=>{const u=new URL(location.pathname,location.origin);u.searchParams.set('invite',view.invite);try{await navigator.clipboard.writeText(u.href);message('Invite copied. Share it with the friends you want to join.')}catch{message(u.href)}});
 for(const b of app.querySelectorAll('[data-match]'))b.addEventListener('click',guard(async()=>{const gen=++readGeneration;const next=await rpc('view',{p_league:league,p_match:b.dataset.match});if(gen!==readGeneration)return;view=next;selected=next.selected_match;comparisons=null;lastChecked=new Date();loadDraft();render();message('');}));
}
function drawPicks(){
 const f=match();const picks=$('picks');const roster=view.roster;
 const options=v=>'<option value="">Choose</option>'+draft.players.map(x=>'<option value="'+esc(x)+'"'+(x===v?' selected':'')+'>'+esc(x)+'</option>').join('');
 const stat=x=>x.points==null?'': ' · '+score(x.points)+' pts';
 if(f.locked){
   const mine=roster.filter(x=>draft.players.includes(x.player));
   picks.innerHTML='<h3>Your XI · locked</h3>'+(mine.length?'<div class="playerlist">'+mine.map(x=>'<label><span>'+esc(x.player)+'<small>'+esc(x.side)+(x.player===draft.captain?' · C':x.player===draft.vice?' · VC':'')+stat(x)+'</small></span></label>').join('')+'</div>':'<p class="soft">No XI submitted for this match.</p>');
   return;
 }
 picks.innerHTML='<h3>Pick your XI <small>'+draft.players.length+'/11</small></h3>'+
 '<div class="role-status">'+roles.map(role=>{const n=roster.filter(x=>x.role===role&&draft.players.includes(x.player)).length;return '<span class="'+(n?'role-ok':'')+'">'+esc(role)+' '+n+'</span>';}).join('')+'</div><div class="playerlist role-list">'+roles.map(role=>'<fieldset><legend>'+esc(role)+'</legend><div class="role-players">'+roster.filter(x=>x.role===role).map(x=>'<label><input type="checkbox" value="'+esc(x.player)+'"'+(draft.players.includes(x.player)?' checked':'')+'><span>'+esc(x.player)+'<small>'+esc(x.side)+'</small></span></label>').join('')+'</div></fieldset>').join('')+'</div>'+
 '<div class="cap-setup"><label>Captain · 2×<select id="cap">'+options(draft.captain)+'</select></label><label>Vice-captain · 1.5×<select id="vice">'+options(draft.vice)+'</select></label></div>'+
 '<button class="primary" id="save">Save XI</button>';
 for(const b of picks.querySelectorAll('input'))b.addEventListener('change',()=>{
   const list=picks.querySelector('.playerlist'), scroll=list.scrollTop;
   if(b.checked&&draft.players.length>=11){b.checked=false;message('Your XI is full. Remove a player first.',true);return}
   draft.players=b.checked?[...draft.players,b.value]:draft.players.filter(v=>v!==b.value);
   if(!draft.players.includes(draft.captain))draft.captain='';
   if(!draft.players.includes(draft.vice))draft.vice='';
   drawPicks();const fresh=picks.querySelector('.playerlist');fresh.scrollTop=scroll;[...fresh.querySelectorAll('input')].find(x=>x.value===b.value)?.focus({preventScroll:true});
 });
 $('cap').onchange=e=>draft.captain=e.currentTarget.value;
 $('vice').onchange=e=>draft.vice=e.currentTarget.value;
 on('save','click',async()=>{++readGeneration;await rpc('save',{p_league:league,p_match:selected,p_players:draft.players,p_captain:draft.captain,p_vice:draft.vice});view.entry=structuredClone(draft);drawPlayerPoints();message('XI saved. You can edit it until the match locks.');});
}
const compareStamp=()=>String(match()?.state)+':'+String(match()?.score_at);
async function getComparison(){const stamp=compareStamp();return {...await rpc('compare',{p_league:league,p_match:selected}),stamp};}
function drawCompare(){
 const slot=$('comparison');if(!slot||!match())return;
 slot.innerHTML='<h2>Compare XIs</h2>';
 if(!match().locked){slot.innerHTML+='<p class="soft">Friends’ picks are hidden until this match locks.</p>';return;}
 if(!comparisons){slot.innerHTML+='<button id="compareLoad">Compare participants</button>';
  on('compareLoad','click',async()=>{comparisons=await getComparison();drawCompare();});return;}
 const entries=comparisons.entries||[];
 if(entries.length<2){slot.innerHTML+='<p class="soft">At least two players need to save an XI for this match.</p><button id="compareRefresh">Refresh XIs</button>';on('compareRefresh','click',async()=>{comparisons=await getComparison();drawCompare();});return;}
 const left=Math.min(comparisons.left??Math.max(0,entries.findIndex(x=>x.you)),entries.length-1),right=Math.min(comparisons.right??(left===0?1:0),entries.length-1);
 const opts=idx=>entries.map((e,i)=>'<option value="'+i+'"'+(i===idx?' selected':'')+'>'+esc(e.name)+'</option>').join('');
 slot.innerHTML+='<div class="cap-setup"><label>Participant 1<select id="compareLeft">'+opts(left)+'</select></label><label>Participant 2<select id="compareRight">'+opts(right)+'</select></label></div><div id="compareResult"></div>';
 function update(){
  const a=Number($('compareLeft').value),b=Number($('compareRight').value);
  comparisons.left=a;comparisons.right=b;
  if(a===b){$('compareResult').innerHTML='<p class="soft">Choose two different participants.</p>';return;}
  const l=entries[a],r=entries[b],result=compareXis(l,r,match().state);
  const label=m=>m===2?'C · 2×':m===1.5?'VC · 1.5×':'';
  function playerSide(p,m){
   if(m===null)return '<td class="swing-muted">Not picked</td>';
   return '<td><strong>'+(p===null?'—':score(p))+'</strong>'+(label(m)?'<small>'+label(m)+'</small>':'')+'</td>';
  }
  function table(title,desc,rows,empty){
   return '<div class="swing-group"><h3>'+title+' <small>'+rows.length+'</small></h3><p class="soft">'+desc+'</p>'+
     (rows.length?'<div class="swing-scroll"><table class="swing-table"><thead><tr><th>Player</th><th>'+esc(l.name)+'</th><th>'+esc(r.name)+'</th><th>Point swing</th></tr></thead><tbody>'+rows.map(row=>{
      const d=row.swing;
      return '<tr><th scope="row">'+esc(row.name)+'<small>'+esc(row.side)+' · '+esc(row.role)+'</small></th>'+
       playerSide(row.aPoints,row.aWeight)+playerSide(row.bPoints,row.bWeight)+
       '<td class="'+(d?'swing-positive':'swing-muted')+'">'+(d===null?'Pending':d===0?'No swing':'+'+score(Math.abs(d))+' '+esc(d>0?l.name:r.name))+'</td></tr>';
     }).join('')+'</tbody></table></div>':'<p class="soft">'+empty+'</p>')+'</div>';
  }
  const diff=result.leftTotal-result.rightTotal;
  const points=!result.hasRecorded?'Waiting for verified player scores.':score(result.leftTotal)+' to '+score(result.rightTotal)+(diff?' · '+(diff>0?l.name:r.name)+' leads by '+score(Math.abs(diff)):' · Tied');
  $('compareResult').innerHTML='<p class="swing-total"><strong>'+esc(points)+'</strong></p>'+
   table('1. Different picks','Players picked by only one participant, largest point swing first.',result.distinct,'Both participants picked the same players.')+
   table('2. Captaincy differences','Shared players with different captain, vice-captain, or standard multipliers.',result.captaincy,'No shared players have different multipliers.')+
   table('3. Common picks','Same player and same multiplier. These points cancel out in the comparison.',result.same,'No shared picks with the same multiplier.');

 }
 $('compareLeft').onchange=update;$('compareRight').onchange=update;update();
}
async function refreshLeague(){
 if(!league||!selected||busy||refreshing||document.hidden)return;
 refreshing=true;
 const gen=readGeneration;
 try{const data=await rpc('view',{p_league:league,p_match:selected});if(gen!==readGeneration||busy)return;
 const lockedBefore=match()?.locked;view=data;lastChecked=new Date();
 const nextBoard=boardHtml();if($('board').innerHTML!==nextBoard)$('board').innerHTML=nextBoard;
 $('matchInfo').textContent=liveText(match());drawPlayerPoints();showRefresh();
 if(match().locked){
   if(!lockedBefore){loadDraft();drawCompare();}
   drawPicks();
   if(comparisons&&comparisons.stamp!==compareStamp()){
    const previous=comparisons;
    const next=await getComparison();
    if(gen===readGeneration&&comparisons===previous){comparisons={...next,left:previous.left,right:previous.right};drawCompare();}
   }
 }
 }catch{/* Last verified snapshot remains visible. */}finally{refreshing=false;}
}
setInterval(refreshLeague,20000);
document.addEventListener('visibilitychange',()=>{if(!document.hidden)refreshLeague();});
start().catch(x=>{app.textContent='Could not load the league.';message(x.message,true)});
