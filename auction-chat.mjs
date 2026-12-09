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

export function auctionChatFeed(messages,sales) {
 const feed=[...arr(messages).map(x=>({...x,kind:'text'})),...arr(sales).map(x=>({...x,kind:'sale'}))]
   .sort((a,b)=>(Date.parse(a.created_at)||0)-(Date.parse(b.created_at)||0)||(a.kind===b.kind?0:a.kind==='sale'?-1:1)).slice(-85);
 return feed.length?feed.map(x=>{
   const time=when(x.created_at);
   if(x.kind==='text')return `<li class="cc-chat-line${x.mine?' cc-chat-mine':''}"><div class="cc-chat-meta"><b>${esc(x.display_name||'Franchise')}${x.mine?' <small>(you)</small>':''}</b><time>${esc(time)}</time></div><p>${esc(x.message)}</p></li>`;
   const chips=REACTIONS.map(r=>{
     const count=Math.max(0,Number(x.reactions?.[r.id])||0),mine=x.own_reaction===r.id;
     return `<button type="button" class="cc-sale-reaction" data-sale="${esc(keyOf(x))}" data-reaction="${r.id}" title="${esc(r.label)}" aria-label="${esc(r.label)}${count?`, ${count} reaction${count===1?'':'s'}`:''}" aria-pressed="${mine}"${x.can_react&&keyOf(x)?'':' disabled'}><span aria-hidden="true">${r.icon}</span>${count?` <span aria-hidden="true">${count}</span>`:''}</button>`;
   }).join('');
   return `<li class="cc-chat-sale"><div class="cc-chat-meta"><b>SOLD</b><time>${esc(time)}</time></div><p><strong>${esc(x.team_name||'Franchise')}</strong> bought <strong>${esc(x.player_name||'Player')}</strong> for <strong>${esc(price(x.price))}</strong>.</p><div class="cc-sale-reactions" aria-label="Reactions to this sale">${chips}</div></li>`;
 }).join(''):'<li class="cc-chat-empty">No messages or sales yet.</li>';
}

export function mountAuctionChat({toggle,panel,shell,client,rpc}) {
 if(!toggle||!panel||!shell)throw Error('Chat controls not found');
 panel.innerHTML=`<div class="cc-chat-head"><div><h2>Auction Chat</h2><span class="cc-chat-status" data-cc-chat-connection></span></div><button type="button" class="alt" data-cc-chat-close aria-label="Close auction chat">×</button></div>
 <ol class="cc-chat-feed" role="log" aria-live="polite" aria-relevant="additions" aria-label="Auction messages and purchases" data-cc-chat-feed></ol>
 <form class="cc-chat-form" data-cc-chat-form><label class="cc-chat-sr" for="ccAuctionChatInput">Message your auction room</label><input id="ccAuctionChatInput" name="message" type="text" maxlength="300" placeholder="Message your auction room…" autocomplete="off"><button type="submit">Send</button></form>
 <p class="cc-chat-readonly" data-cc-chat-readonly hidden>Chat is read-only after the auction.</p><p class="cc-chat-error" role="status" data-cc-chat-error hidden></p>`;
 const feed=panel.querySelector('[data-cc-chat-feed]'),form=panel.querySelector('[data-cc-chat-form]'),input=form.querySelector('input'),
   submit=form.querySelector('button'),error=panel.querySelector('[data-cc-chat-error]'),readOnly=panel.querySelector('[data-cc-chat-readonly]'),
   connection=panel.querySelector('[data-cc-chat-connection]'),close=panel.querySelector('[data-cc-chat-close]');
 let state={key:'',roomId:null,enabled:false,canSend:false,saleKey:''},open=false,channel=null,poll=null,delay=null,subscription='',
     generation=0,inflight=null,refreshPending=false,sending=false,messages=[],sales=[],lastHtml='',atFirstLoad=true;
 const reacting=new Set();
 const showing=()=>state.enabled&&open&&!!state.roomId;
 function notice(text=''){error.textContent=text;error.hidden=!text;}
 function updateSend(){submit.disabled=sending||!state.canSend||!input.value.trim();}
 function updateView(){
   toggle.hidden=!state.enabled;
   toggle.setAttribute('aria-expanded',String(showing()));
   toggle.textContent=showing()?'Close chat':'💬 Auction Chat';
   panel.hidden=!showing();shell.classList.toggle('cc-auction-chat-open',showing());
   form.hidden=!state.canSend;readOnly.hidden=state.canSend;updateSend();
   connection.textContent=subscription==='SUBSCRIBED'?'Live':'Updating';
 }
 function draw(){
   const html=auctionChatFeed(messages,sales);if(html===lastHtml)return;
   const closeToBottom=feed.scrollHeight-feed.scrollTop-feed.clientHeight<58;
   const reactionFocus=feed.contains(document.activeElement)?document.activeElement?.dataset:null;
   feed.innerHTML=html;lastHtml=html;
   if(atFirstLoad||closeToBottom)feed.scrollTop=feed.scrollHeight;
   if(reactionFocus?.sale&&reactionFocus?.reaction){
     const button=[...feed.querySelectorAll('[data-sale]')].find(el=>el.dataset.sale===reactionFocus.sale&&el.dataset.reaction===reactionFocus.reaction);
     if(button&&!button.disabled)button.focus({preventScroll:true});
   }
   atFirstLoad=false;
 }
 async function refresh(){
   if(!showing())return;
   if(inflight){refreshPending=true;return;}
   const token=generation,roomId=state.roomId;
   const call=Promise.all([
     rpc('auction_chat_list',{p_room:roomId}),
     rpc('auction_chat_sale_cards',{p_room:roomId,p_limit:30}),
   ]);
   inflight=call;
   try{
     const [m,s]=await call;
     if(token!==generation||!showing())return;
     messages=arr(m);sales=arr(s);draw();
   }catch(e){if(token===generation&&showing())notice(e?.message||'Chat couldn’t load. It will retry.');}
   finally{
     if(inflight===call){inflight=null;if(refreshPending){refreshPending=false;schedule();}}
   }
 }
 function schedule(){
   if(!showing()||delay!==null)return;
   delay=setTimeout(()=>{delay=null;void refresh();},110);
 }
 function stop(){
   if(poll!==null)clearInterval(poll);poll=null;
   if(delay!==null)clearTimeout(delay);delay=null;
   const old=channel;channel=null;subscription='';
   if(old)Promise.resolve(client.removeChannel(old)).catch(()=>{});
 }
 function start(){
   if(!showing()||channel||poll!==null)return;
   const roomId=state.roomId;
   try{
     const sub=client.channel(`cc-auction-chat-${roomId}-${++serial}`)
       .on('postgres_changes',{event:'*',schema:'public',table:'auction_chat_sync',filter:`room_id=eq.${roomId}`},schedule);
     channel=sub;
     sub.subscribe(status=>{if(channel===sub&&showing()){subscription=status;updateView();if(status==='SUBSCRIBED')schedule();}});
   }catch(_){channel=null;}
   let ticks=0;
   poll=setInterval(()=>{ticks++;if(!document.hidden&&(subscription!=='SUBSCRIBED'||ticks%4===0))schedule();},5000);
   schedule();
 }
 function changeOpen(next){
   open=next;
   if(!showing())stop();
   else{atFirstLoad=true;notice('');start();}
   updateView();
 }
 toggle.addEventListener('click',()=>{if(state.enabled)changeOpen(!open);});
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
 feed.addEventListener('click',async ev=>{
   const btn=ev.target.closest('[data-sale][data-reaction]');if(!btn||btn.disabled||!showing())return;
   const {sale,reaction}=btn.dataset,token=generation,roomId=state.roomId;
   if(!REACTIONS.some(r=>r.id===reaction)||reacting.has(sale))return;
   reacting.add(sale);notice('');
   try{
     const row=await rpc('auction_chat_toggle_sale_reaction',{p_room:roomId,p_event:sale,p_reaction:reaction});
     if(token!==generation)return;
     if(keyOf(row||{})===sale){sales=sales.map(x=>keyOf(x)===sale?row:x);draw();}
     schedule();
   }catch(e){if(token===generation)notice(e?.message||'Couldn’t save reaction.');}
   finally{if(token===generation)reacting.delete(sale);}
 });
 function sync(next={}){
   const key=next.roomId&&next.userId?`${next.roomId}:${next.userId}`:'';
   const changed=key!==state.key,visibilityChanged=!!next.enabled!==state.enabled;
   const saleChanged=String(next.saleKey??'')!==state.saleKey;
   const sendChanged=!!next.canSend!==state.canSend;
   if(changed){
     generation++;stop();open=false;inflight=null;refreshPending=false;sending=false;reacting.clear();
     messages=[];sales=[];lastHtml='';atFirstLoad=true;feed.textContent='';input.value='';notice('');
   }
   state={key,roomId:next.roomId||null,enabled:!!next.enabled,canSend:!!next.canSend,saleKey:String(next.saleKey??'')};
   if(!showing())stop();else if(changed||visibilityChanged)start();else if(saleChanged)schedule();
   if(changed||visibilityChanged||sendChanged)updateView();
 }
 updateView();
 return {sync};
}
