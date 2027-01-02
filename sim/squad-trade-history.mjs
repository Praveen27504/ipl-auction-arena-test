const h=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
export function historyMarkup(rows,error=''){
 if(error)return '<p class="muted small" role="status">Trade history unavailable. Retrying automatically.</p>';
 if(!rows)return '<p class="muted small" role="status">Loading trade history…</p>';
 if(!rows.length)return '<p class="muted small">No accepted trades yet.</p>';
 return '<ul class="cc-trade-list">'+rows.map(r=>`<li><b>${h(r.sender_team_name)} ↔ ${h(r.recipient_team_name)}</b> <span class="tag">Accepted</span><p>${h(r.offer_player_name)} (${h(r.offer_role)}) → ${h(r.recipient_team_name)}<br>${h(r.request_player_name)} (${h(r.request_role)}) → ${h(r.sender_team_name)}</p><small class="muted">${h(r.resolved_at?new Date(r.resolved_at).toLocaleString():'')}</small></li>`).join('')+'</ul>';
}
export function createTradeHistory({announce,clearAnnouncement=()=>{},now=Date.now,pollMs=3000}){
 let state=null;
 function render(s){
  const root=s.ctx.root;
  if(!root?.isConnected)return;
  const markup=historyMarkup(s.rows,s.error);
  if(root._ccHistoryMarkup!==markup){root.innerHTML=markup;root._ccHistoryMarkup=markup;}
 }
 return {
  sync(ctx){
   if(!ctx?.key){if(state)clearAnnouncement();state=null;return;}
   if(state?.key!==ctx.key){clearAnnouncement();state={key:ctx.key,rows:null,error:'',seen:new Set(),baseline:false,last:-Infinity,inFlight:null};}
   const s=state;s.ctx=ctx;render(s);
   if(s.inFlight||now()-s.last<pollMs)return s.inFlight;
   s.last=now();
   const task=(async()=>{
    try{
     const result=await ctx.rpc('cc_list_squad_trade_history',{p_room:ctx.roomId});
     if(state!==s||!s.ctx.isCurrent())return;
     if(!Array.isArray(result))throw Error('Invalid trade history');
     const rows=result.filter(r=>r&&r.id!=null).sort((a,b)=>String(b.resolved_at||'').localeCompare(String(a.resolved_at||'')));
     const fresh=[];
     for(const r of rows){const id=String(r.id);if(s.baseline&&!s.seen.has(id))fresh.push(r);s.seen.add(id);}
     s.rows=rows;s.error='';s.baseline=true;render(s);
     // Old history is baseline-only. If multiple trades resolve between polls, announce each oldest first.
     fresh.reverse().forEach(announce);
    }catch(e){
     if(state===s&&s.ctx.isCurrent()){s.error=e.message||'Unavailable';s.baseline=false;render(s);}
    }
   })();
   s.inFlight=task;task.finally(()=>{if(s.inFlight===task)s.inFlight=null;});
   return task;
  }
 };
}
export function mountTradeCelebration(doc=document){
 let queue=[],active=null,timer=null;
 function clear(){queue=[];clearTimeout(timer);active?.remove();active=null;}
 function next(){
  if(active||!queue.length)return;
  const r=queue.shift(),box=doc.createElement('aside');
  box.className='cc-trade-toast';box.setAttribute('role','status');box.setAttribute('aria-live','polite');
  const heading=doc.createElement('strong');heading.textContent='🤝 TRADE ACCEPTED!';
  const body=doc.createElement('div');body.textContent=r.sender_team_name+' ↔ '+r.recipient_team_name;
  const players=doc.createElement('small');players.textContent=r.offer_player_name+' ⇄ '+r.request_player_name;
  box.append(heading,body,players);
  if(!globalThis.matchMedia?.('(prefers-reduced-motion: reduce)').matches){
   const colors=['#f6c96d','#ff608b','#61d5f5','#9bef85','#b69dff'];
   for(let i=0;i<18;i++){const bit=doc.createElement('i');bit.className='cc-trade-confetti';bit.style.left=(5+i*90/18)+'%';bit.style.background=colors[i%colors.length];bit.style.animationDelay=(i%5)*.08+'s';box.append(bit);}
  }
  doc.body.append(box);active=box;timer=setTimeout(()=>{box.remove();active=null;next();},5000);
 }
 return {announce:r=>{queue.push(r);next();},clear};
}
