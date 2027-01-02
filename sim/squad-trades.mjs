let current;
const labels={pending:'Pending',accepted:'Accepted',declined:'Declined',withdrawn:'Withdrawn',superseded:'Player moved in another trade'};
const h=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const opt=(id,label,selected)=>`<option value="${h(id)}"${id===selected?' selected':''}>${h(label)}</option>`;
const details=p=>`${p.name} · ${p.role} · ${p.nationality}`;
export function tradeValidation(ctx,outgoing,incoming){
 if(!outgoing||!incoming)return '';
 const roster=(id)=>ctx.players.filter(p=>p.status==='sold'&&p.owner_team===id);
 const teamName=id=>ctx.teams.find(t=>t.id===id)?.name||'This franchise';
 for(const [give,get] of [[outgoing,incoming],[incoming,outgoing]]){
  const owned=roster(give.owner_team);
  if(give.role!==get.role){
   const minimum=Number(ctx.minimums?.[give.role]||0);
   const after=owned.filter(p=>p.role===give.role).length-1;
   if(after<minimum)return teamName(give.owner_team)+' would have only '+after+' '+give.role+' (minimum '+minimum+').';
  }
  const os=owned.filter(p=>p.nationality==='OS').length-(give.nationality==='OS'?1:0)+(get.nationality==='OS'?1:0);
  if(Number.isFinite(ctx.overseasMax)&&os>ctx.overseasMax)return teamName(give.owner_team)+' would exceed the overseas player limit ('+ctx.overseasMax+').';
 }
 return '';
}
function show(s){
 const {root,ctx}=s;if(!root.isConnected||!ctx.isCurrent())return;
 if(!s.data){const html=s.error?`<p class="error" role="status">${h(s.error)}</p><button type="button" class="alt" data-trade-action="retry">Retry</button>`:'<p class="muted" role="status">Loading trade offers…</p>';paint(root,html);return;}
 const eligible=p=>p.status==='sold'&&['IN','OS'].includes(p.nationality);
 const roster=ctx.players.filter(p=>eligible(p)&&p.owner_team===ctx.myTeam);
 const other=p=>ctx.teams.find(t=>t.id===p.owner_team&&t.id!==ctx.myTeam&&!t.retired_at&&t.manager_id&&t.manager_id!==ctx.userId);
 const opponents=ctx.teams.filter(t=>t.id!==ctx.myTeam&&!t.retired_at&&t.manager_id&&t.manager_id!==ctx.userId);
 if(!opponents.some(t=>t.id===s.to))s.to='';
 const outgoing=roster.find(p=>p.id===s.offer);if(!outgoing)s.offer='';
 const incoming=ctx.players.filter(p=>eligible(p)&&other(p)&&p.owner_team===s.to);
 if(!incoming.some(p=>p.id===s.request))s.request='';
 const warning=tradeValidation(ctx,outgoing,incoming.find(p=>p.id===s.request));
 const open=s.data.open;
 const offerForm=open?(opponents.length&&roster.length?`<div class="cc-trade-fields">
 <label>Trade with<select id="ccTradeTo" data-trade-field="to">${opt('','Choose franchise',s.to)}${opponents.map(t=>opt(t.id,t.name,s.to)).join('')}</select></label>
 <label>You give<select id="ccTradeGive" data-trade-field="offer">${opt('','Choose your player',s.offer)}${roster.map(p=>opt(p.id,details(p),s.offer)).join('')}</select></label>
 <label>You get<select id="ccTradeGet" data-trade-field="request"${!s.to||!s.offer?' disabled':''}>${opt('',s.to&&s.offer&&!incoming.length?'No eligible players':'Choose their player',s.request)}${incoming.map(p=>opt(p.id,details(p),s.request)).join('')}</select></label>
 </div>${warning?`<p class="warn small" role="status">${h(warning)}</p>`:''}<button type="button" data-trade-action="propose"${s.action||!s.to||!s.offer||!s.request||warning?' disabled':''}>Send trade offer</button>`:'<p class="muted">A trade needs two managed franchises with eligible players.</p>'):'<p class="warn">Trading is closed once tournament fixtures are generated.</p>';
 const history=s.data.offers.map(o=>`<li><div><b>${o.incoming?'From':'To'} ${h(o.incoming?o.sender_name:o.recipient_name)}</b> · <span class="tag">${h(labels[o.status]||o.status)}</span></div><p>You give <b>${h(o.incoming?o.request_name:o.offer_name)}</b> · You get <b>${h(o.incoming?o.offer_name:o.request_name)}</b></p>${o.status==='pending'?`<div class="row">${o.incoming?`<button type="button" data-trade-action="accept" data-trade-id="${h(o.id)}"${s.action||!open?' disabled':''}>Accept</button><button type="button" class="alt" data-trade-action="decline" data-trade-id="${h(o.id)}"${s.action?' disabled':''}>Decline</button>`:`<button type="button" class="alt" data-trade-action="withdraw" data-trade-id="${h(o.id)}"${s.action?' disabled':''}>Withdraw</button>`}</div>`:''}</li>`).join('');
 paint(root,`<p class="muted small">Swap any two players while respecting both franchises’ role minimums and overseas limits. Both managers must agree. Purses don’t change.</p>${offerForm}
 <p class="${s.error?'error':'success'} small" role="status"${!s.error&&!s.message?' hidden':''}>${h(s.error||s.message)}</p>
 <div class="row between"><h3>Trade offers</h3><button type="button" class="alt" data-trade-action="retry"${s.action?' disabled':''}>Refresh offers</button></div>${history?`<ul class="cc-trade-list">${history}</ul>`:'<p class="muted small">No trade offers yet.</p>'}`);
}
function paint(root,html){if(root._tradeMarkup!==html){root.innerHTML=html;root._tradeMarkup=html;}}
async function load(s,force=false){
 if(s.load)return s.load;
 if(!force&&Date.now()-s.last<4200)return;
 s.last=Date.now();const ctx=s.ctx;
 const task=(async()=>{try{s.data=await ctx.rpc('cc_list_squad_trades',{p_room:ctx.roomId});}
 catch(e){s.error=e.message||'Trade offers could not load.';}
 finally{show(s);}})();
 s.load=task;
 try{return await task;}finally{if(s.load===task)s.load=null;}
}
async function action(s,btn){
 const {ctx}=s;
 if(s.action||!ctx.isCurrent())return;
 const act=btn.dataset.tradeAction;
 if(act==='retry'){s.error='';return load(s,true);}
 const id=btn.dataset.tradeId;
 if(act==='propose'&&(!s.to||!s.offer||!s.request||!s.data?.open||tradeValidation(ctx,ctx.players.find(p=>p.id===s.offer),ctx.players.find(p=>p.id===s.request))))return;
 if(act==='accept'){
  const offer=s.data?.offers.find(o=>o.id===id&&o.incoming&&o.status==='pending');
  if(!s.data?.open||!offer||!confirm(`Trade ${offer.request_name} for ${offer.offer_name}? Any saved XI using a traded player will need to be selected again.`))return;
 }
 s.action=true;s.message='';s.error='';show(s);
 try{
  if(act==='propose'){
   await ctx.rpc('cc_propose_squad_trade',{p_room:ctx.roomId,p_to:s.to,p_offer:s.offer,p_request:s.request});
   s.offer='';s.request='';s.message='Trade offer sent.';
  }else{
   const result=await ctx.rpc('cc_respond_squad_trade',{p_room:ctx.roomId,p_trade:id,p_action:act});
   s.message=result.status==='accepted'?'Trade accepted. Both squads have been updated.':result.status==='declined'?'Offer declined.':'Offer withdrawn.';
   if(result.status==='accepted'&&ctx.isCurrent())await ctx.refresh();
  }
 }catch(e){s.error=e.message||'Could not complete that trade.';}
 finally{
  if(s.load)await s.load;
  s.action=false;await load(s,true);show(s);
 }
}
export function mountSquadTrades(root,ctx){
 const key=ctx.roomId+':'+ctx.userId+':'+ctx.myTeam;
 if(!current||current.key!==key)current={key,data:null,last:0,action:false,to:'',offer:'',request:'',error:'',message:''};
 const s=current;s.root=root;s.ctx=ctx;
 root.onchange=e=>{
  const field=e.target.dataset.tradeField;
  if(!['to','offer','request'].includes(field))return;
  s[field]=e.target.value;if(field!=='request')s.request='';s.error='';s.message='';show(s);
  root.querySelector('[data-trade-field="'+field+'"]')?.focus({preventScroll:true});
 };
 root.onclick=e=>{const btn=e.target.closest('[data-trade-action]');if(!btn)return;e.stopPropagation();action(s,btn);};
 show(s);load(s);
}
