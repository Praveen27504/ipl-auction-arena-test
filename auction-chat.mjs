const REACTIONS=[
 {id:'fire',icon:'🔥',label:'Steal'},
 {id:'surprised',icon:'😳',label:'Overpay'},
 {id:'respect',icon:'🫡',label:'Respect'},
 {id:'laugh',icon:'😂',label:'What was that?'},
];
const esc=x=>String(x??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const when=x=>{const t=new Date(x);return Number.isFinite(t.getTime())?t.toLocaleTimeString([], {hour:'numeric',minute:'2-digit'}):'';};
const price=x=>{const n=x==null||x===''?NaN:Number(x);return Number.isFinite(n)?`₹${n.toFixed(2)} Cr`:'Price unavailable';};
const arr=x=>Array.isArray(x)?x:[];
const keyOf=x=>String(x.event_id??'');
let serial=0;

export function auctionChatFeed(messages,sales,{newestFirst=false,empty='No messages or sales yet.'}={}) {
 const feed=[...arr(messages).map(x=>({...x,kind:'text'})),...arr(sales).map(x=>({...x,kind:'sale'}))]
   .sort((a,b)=>(Date.parse(a.created_at)||0)-(Date.parse(b.created_at)||0)||(a.kind===b.kind?0:a.kind==='sale'?-1:1)).slice(-85);
 if(newestFirst)feed.reverse();
 return feed.length?feed.map(x=>{
   const time=when(x.created_at);
   if(x.kind==='text')return `<li class="cc-chat-line${x.mine?' cc-chat-mine':''}"><div class="cc-chat-meta"><b>${esc(x.display_name||'Franchise')}${x.mine?' <small>(you)</small>':''}</b><time>${esc(time)}</time></div><p>${esc(x.message)}</p></li>`;
   const chips=REACTIONS.map(r=>{
     const count=Math.max(0,Number(x.reactions?.[r.id])||0),mine=x.own_reaction===r.id;
     return `<button type="button" class="cc-sale-reaction" data-sale="${esc(keyOf(x))}" data-reaction="${r.id}" title="${esc(r.label)}" aria-label="${esc(r.label)}${count?`, ${count} reaction${count===1?'':'s'}`:''}" aria-pressed="${mine}"${x.can_react&&keyOf(x)?'':' disabled'}><span aria-hidden="true">${r.icon}</span>${count?` <span aria-hidden="true">${count}</span>`:''}</button>`;
   }).join('');
   return `<li class="cc-chat-sale"><div class="cc-chat-meta"><b>SOLD</b><time>${esc(time)}</time></div><p><strong>${esc(x.team_name||'Franchise')}</strong> bought <strong>${esc(x.player_name||'Player')}</strong> for <strong>${esc(price(x.price))}</strong>.</p><div class="cc-sale-reactions" aria-label="Reactions to this sale">${chips}</div></li>`;
 }).join(''):'<li class="cc-chat-empty">'+esc(empty)+'</li>';
}

// Count other franchises separately so a confirmed local tap and its sync cannot both pop.
const saleCounts=(sale,id)=>Math.max(0,(Number(sale?.reactions?.[id])||0)-(sale?.own_reaction===id?1:0));
export function gainedAuctionReactions(before,after){
 const old=new Map(arr(before).map(x=>[keyOf(x),x]));
 const ids=arr(before).map(keyOf).filter(x=>/^\d+$/.test(x)).map(BigInt);
 const newest=ids.reduce((max,id)=>id>max?id:max,0n);
 const gained=[];
 for(const sale of arr(after)){
   const key=keyOf(sale),prev=old.get(key);
   if(!/^\d+$/.test(key)||(!prev&&BigInt(key)<=newest))continue;
   for(const r of REACTIONS){
     if(saleCounts(sale,r.id)>saleCounts(prev,r.id))gained.push({reaction:r.id,player:sale.player_name});
     if(gained.length>=3)return gained;
   }
 }
 return gained;
}

export function mountAuctionChat({toggle,panel,shell,client,rpc}) {
 if(!toggle||!panel||!shell)throw Error('Chat controls not found');
 panel.innerHTML=`<div class="cc-chat-head"><div><h2>Auction Chat</h2><span class="cc-chat-status" data-cc-chat-connection></span></div><button type="button" class="alt" data-cc-chat-close aria-label="Close auction chat">×</button></div>
 <div class="cc-chat-tabs" role="tablist" aria-label="Auction Chat sections">
  <button id="ccAuctionMessagesTab" type="button" role="tab" aria-controls="ccAuctionMessagesPane" aria-selected="true" data-cc-chat-tab="messages">Messages</button>
  <button id="ccAuctionPurchasesTab" type="button" role="tab" aria-controls="ccAuctionPurchasesPane" aria-selected="false" tabindex="-1" data-cc-chat-tab="purchases">Purchase Reactions</button>
 </div>
 <div class="cc-chat-panes">
  <section id="ccAuctionMessagesPane" class="cc-chat-column" role="tabpanel" aria-labelledby="ccAuctionMessagesTab" data-cc-chat-pane="messages">
   <ol class="cc-chat-feed" role="log" aria-live="polite" aria-relevant="additions" aria-label="Auction messages" data-cc-chat-feed></ol>
   <form class="cc-chat-form" data-cc-chat-form><label class="cc-chat-sr" for="ccAuctionChatInput">Message your auction room</label><input id="ccAuctionChatInput" name="message" type="text" maxlength="300" placeholder="Message your auction room…" autocomplete="off"><button type="submit">Send</button></form>
   <p class="cc-chat-readonly" data-cc-chat-readonly hidden>Chat is read-only after the auction.</p>
  </section>
  <section id="ccAuctionPurchasesPane" class="cc-chat-column" role="tabpanel" aria-labelledby="ccAuctionPurchasesTab" data-cc-chat-pane="purchases" hidden>
   <ol class="cc-chat-feed cc-chat-purchase-feed" aria-label="Recent purchases" data-cc-chat-sales></ol>
  </section>
 </div>
 <p class="cc-chat-error" role="status" data-cc-chat-error hidden></p>`;
 const feed=panel.querySelector('[data-cc-chat-feed]'),purchases=panel.querySelector('[data-cc-chat-sales]'),form=panel.querySelector('[data-cc-chat-form]'),input=form.querySelector('input'),
   submit=form.querySelector('button'),error=panel.querySelector('[data-cc-chat-error]'),readOnly=panel.querySelector('[data-cc-chat-readonly]'),
   connection=panel.querySelector('[data-cc-chat-connection]'),close=panel.querySelector('[data-cc-chat-close]');
 const doc=panel.ownerDocument,win=doc.defaultView,pops=doc.createElement('div'),dock=doc.createElement('div');
 dock.className='cc-auction-chat-dock';dock.hidden=true;
 doc.body.append(dock);dock.append(panel,toggle);
 toggle.innerHTML='<span aria-hidden="true">💬</span><span>Auction Chat</span><span class="cc-chat-chevron" aria-hidden="true">▴</span>';
 const tabs=Array.from(panel.querySelectorAll('[data-cc-chat-tab]'));
 const panes=Array.from(panel.querySelectorAll('[data-cc-chat-pane]'));
 let tab='messages',frame=0,bidDock=null;
 const watchBid=typeof win.ResizeObserver==='function'?new win.ResizeObserver(queueDockPosition):null;
 function measureDock(){
   frame=0;
   if(!watching())return;
   const candidate=shell.querySelector('.apex-bid-dock.apex-dock-live');
   if(candidate!==bidDock){
     watchBid?.disconnect();bidDock=candidate;
     if(bidDock)watchBid?.observe(bidDock);
   }
   const viewportHeight=doc.documentElement.clientHeight||win.innerHeight;
   const rect=bidDock?.getBoundingClientRect();
   const bottom=rect?.height&&win.getComputedStyle(bidDock).position==='fixed'
      ? Math.max(0,Math.ceil(viewportHeight-rect.top)+8):0;
   const value=bottom+'px';
   if(dock.style.getPropertyValue('--cc-chat-bid-offset')!==value)dock.style.setProperty('--cc-chat-bid-offset',value);
 }
 function queueDockPosition(){
   if(frame||!watching())return;
   frame=win.requestAnimationFrame(measureDock);
 }
 function chooseTab(next,focus=false){
   if(!tabs.some(btn=>btn.dataset.ccChatTab===next))return;
   tab=next;
   for(const btn of tabs){
     const selected=btn.dataset.ccChatTab===tab;
     btn.setAttribute('aria-selected',String(selected));btn.tabIndex=selected?0:-1;
     if(selected&&focus)btn.focus({preventScroll:true});
   }
   for(const pane of panes)pane.hidden=pane.dataset.ccChatPane!==tab;
   if(tab==='messages')feed.scrollTop=feed.scrollHeight;
 }
 tabs.forEach((btn,i)=>{
   btn.addEventListener('click',()=>chooseTab(btn.dataset.ccChatTab));
   btn.addEventListener('keydown',e=>{
     const index=e.key==='Home'?0:e.key==='End'?tabs.length-1:
       e.key==='ArrowLeft'?(i+tabs.length-1)%tabs.length:e.key==='ArrowRight'?(i+1)%tabs.length:-1;
     if(index<0)return;
     e.preventDefault();chooseTab(tabs[index].dataset.ccChatTab,true);
   });
 });
 win.addEventListener('resize',queueDockPosition,{passive:true});
 pops.className='cc-chat-popdock';pops.setAttribute('aria-hidden','true');doc.body.append(pops);
 const popTimers=new Map();
 let state={key:'',roomId:null,enabled:false,canSend:false,saleKey:''},open=false,channel=null,poll=null,delay=null,subscription='',
     generation=0,inflight=null,refreshPending=false,sending=false,messages=[],sales=[],lastHtml='',lastSalesHtml='',atFirstLoad=true,
     saleBaseline=false,saleWrite=0;
 const reacting=new Set();
 const watching=()=>state.enabled&&!!state.roomId;
 const showing=()=>watching()&&open;
 function notice(text=''){error.textContent=text;error.hidden=!text;}
 function updateSend(){submit.disabled=sending||!state.canSend||!input.value.trim();}
 function updateView(){
   dock.hidden=!watching();toggle.hidden=!watching();
   toggle.setAttribute('aria-expanded',String(showing()));
   panel.hidden=!showing();
   form.hidden=!state.canSend;readOnly.hidden=state.canSend;updateSend();
   connection.textContent=subscription==='SUBSCRIBED'?'Live':'Updating';
 }
 function discardPop(node){
   clearTimeout(popTimers.get(node));popTimers.delete(node);node.remove();
 }
 function clearPops(){for(const node of popTimers.keys())discardPop(node);}
 function popup(reaction,player){
   const r=REACTIONS.find(x=>x.id===reaction);
   if(!r||!watching()||doc.hidden)return;
   if(popTimers.size>=3)discardPop(popTimers.keys().next().value);
   const node=doc.createElement('div');node.className='cc-chat-pop';
   const emoji=doc.createElement('span');emoji.className='cc-chat-pop-emoji';emoji.textContent=r.icon;
   const detail=doc.createElement('span');detail.className='cc-chat-pop-label';detail.textContent=r.label+(player?' · '+player:'');
   node.append(emoji,detail);pops.append(node);
   popTimers.set(node,setTimeout(()=>discardPop(node),1800));
 }
 function draw(){
   if(!showing())return;
   const html=auctionChatFeed(messages,[],{empty:'No messages yet. Say hello!'});
   if(html!==lastHtml){
     const nearBottom=feed.scrollHeight-feed.scrollTop-feed.clientHeight<58;
     feed.innerHTML=html;lastHtml=html;
     if(atFirstLoad||nearBottom)feed.scrollTop=feed.scrollHeight;
   }
   const newSales=auctionChatFeed([],sales,{newestFirst:true,empty:'Reactions appear here after a player is sold.'});
   if(newSales!==lastSalesHtml){
     const active=doc.activeElement;
     const saved=purchases.contains(active)?active?.dataset:null;
     purchases.innerHTML=newSales;lastSalesHtml=newSales;
     if(saved?.sale&&saved?.reaction){
       const button=[...purchases.querySelectorAll('[data-sale]')].find(el=>el.dataset.sale===saved.sale&&el.dataset.reaction===saved.reaction);
       if(button&&!button.disabled)button.focus({preventScroll:true});
     }
   }
   atFirstLoad=false;
 }
 function acceptSales(rows,partial=false){
   const next=arr(rows);
   if(saleBaseline)for(const {reaction,player} of gainedAuctionReactions(sales,next))popup(reaction,player);
   if(partial){
     const row=next[0];
     if(row)sales=sales.map(x=>keyOf(x)===keyOf(row)?row:x);
   }else{
     sales=next;saleBaseline=true;
   }
 }
 async function refresh(){
   if(!watching()||doc.hidden)return;
   if(inflight){refreshPending=true;return;}
   const token=generation,roomId=state.roomId,snapshot=saleWrite,readMessages=showing();
   const call=Promise.allSettled([
     readMessages?rpc('auction_chat_list',{p_room:roomId}):null,
     rpc('auction_chat_sale_cards',{p_room:roomId,p_limit:30}),
   ]);
   inflight=call;
   try{
     const [m,s]=await call;
     if(token!==generation||!watching())return;
     if(readMessages&&m.status==='fulfilled')messages=arr(m.value);
     if(s.status==='fulfilled'&&snapshot===saleWrite)acceptSales(s.value);
     else if(snapshot!==saleWrite)refreshPending=true;
     if(showing()&&(m.status==='rejected'||s.status==='rejected'))notice('Chat couldn’t load. It will retry.');
     draw();
   }finally{
     if(inflight===call){inflight=null;if(refreshPending){refreshPending=false;schedule();}}
   }
 }
 function schedule(){
   if(!watching()||delay!==null)return;
   delay=setTimeout(()=>{delay=null;void refresh();},110);
 }
 function stop(){
   if(poll!==null)clearInterval(poll);poll=null;
   if(delay!==null)clearTimeout(delay);delay=null;
   const old=channel;channel=null;subscription='';
   if(old)Promise.resolve(client.removeChannel(old)).catch(()=>{});
 }
 function start(){
   if(!watching()||channel||poll!==null)return;
   const roomId=state.roomId;
   try{
     const sub=client.channel(`cc-auction-chat-${roomId}-${++serial}`)
       .on('postgres_changes',{event:'*',schema:'public',table:'auction_chat_sync',filter:`room_id=eq.${roomId}`},schedule);
     channel=sub;
     sub.subscribe(status=>{if(channel===sub&&watching()){subscription=status;updateView();if(status==='SUBSCRIBED')schedule();}});
   }catch(_){channel=null;}
   let ticks=0;
   poll=setInterval(()=>{ticks++;if(!document.hidden&&(subscription!=='SUBSCRIBED'||ticks%4===0))schedule();},5000);
   schedule();
 }
 function changeOpen(next){
   open=next;
   if(showing()){atFirstLoad=true;notice('');schedule();}
   updateView();
   if(showing()){draw();queueDockPosition();chooseTab(tab,true);}
 }
 toggle.addEventListener('click',()=>{if(state.enabled)changeOpen(!open);});
 panel.addEventListener('keydown',e=>{if(e.key==='Escape'&&!e.defaultPrevented){e.preventDefault();changeOpen(false);toggle.focus({preventScroll:true});}});
 close.addEventListener('click',()=>{changeOpen(false);toggle.focus({preventScroll:true});});
 input.addEventListener('input',updateSend);
 form.addEventListener('submit',async ev=>{
   ev.preventDefault();
   const message=input.value.trim();if(!message||sending||!showing()||!state.canSend)return;
   const token=generation, roomId=state.roomId;
   sending=true;updateSend();notice('');
   try{
     const row=await rpc('auction_chat_send',{p_room:roomId,p_message:message});
     if(token!==generation)return;
     if(input.value.trim()===message)input.value='';
     if(row?.id!=null&&!messages.some(x=>String(x.id)===String(row.id))){messages=[...messages,row];draw();}
     schedule();
   }catch(e){if(token===generation)notice(e?.message||'Couldn’t send message.');}
   finally{if(token===generation){sending=false;updateSend();}}
 });
 purchases.addEventListener('click',async ev=>{
   const btn=ev.target.closest('[data-sale][data-reaction]');if(!btn||btn.disabled||!showing())return;
   const {sale,reaction}=btn.dataset,token=generation,roomId=state.roomId;
   if(!REACTIONS.some(r=>r.id===reaction)||reacting.has(sale))return;
   reacting.add(sale);notice('');
   try{
     const row=await rpc('auction_chat_toggle_sale_reaction',{p_room:roomId,p_event:sale,p_reaction:reaction});
     if(token!==generation)return;
     if(keyOf(row||{})===sale&&watching()){
       saleWrite++;acceptSales([row],true);
       if(row.own_reaction===reaction)popup(reaction,row.player_name);
       draw();
     }
     schedule();
   }catch(e){if(token===generation)notice(e?.message||'Couldn’t save reaction.');}
   finally{if(token===generation)reacting.delete(sale);}
 });
 function sync(next={}){
   const key=next.roomId&&next.userId?`${next.roomId}:${next.userId}`:'';
   const changed=key!==state.key,visibilityChanged=!!next.enabled!==state.enabled;
   const saleChanged=String(next.saleKey??'')!==state.saleKey;
   const sendChanged=!!next.canSend!==state.canSend;
   if(changed||visibilityChanged){
     generation++;stop();inflight=null;refreshPending=false;sending=false;reacting.clear();clearPops();
     sales=[];saleBaseline=false;saleWrite++;lastSalesHtml='';purchases.textContent='';
     if(changed){open=false;messages=[];lastHtml='';atFirstLoad=true;feed.textContent='';input.value='';notice('');chooseTab('messages');}
   }
   state={key,roomId:next.roomId||null,enabled:!!next.enabled,canSend:!!next.canSend,saleKey:String(next.saleKey??'')};
   if(!watching()){
     stop();watchBid?.disconnect();bidDock=null;
     if(frame)win.cancelAnimationFrame(frame);frame=0;
   }else{
     queueDockPosition();
     if(changed||visibilityChanged)start();else if(saleChanged)schedule();
   }
   if(changed||visibilityChanged||sendChanged)updateView();
 }
 doc.addEventListener('visibilitychange',()=>{if(doc.hidden)clearPops();else{saleBaseline=false;schedule();}});
 updateView();
 return {sync};
}
