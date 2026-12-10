const gameRoutes={
 auction:{label:'IPL Auction',path:'/auction.html',param:'room'},
 impostor:{label:'Cricket Impostor',path:'/games/cricket-impostor.html',param:'code'},
 duel:{label:'Cricket Duel',path:'/games/cricket-duel.html',param:'code'},
 higher_lower:{label:'Higher or Lower',path:'/games/higher-or-lower.html',param:'code'},
};
const e=x=>String(x??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const asList=x=>Array.isArray(x)?x:[];
const validId=id=>typeof id==='string'&&/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(id);
const cleanRoom=x=>String(x??'').trim().toUpperCase();
const roomCode=x=>/^[A-Z0-9]{6}$/.test(cleanRoom(x))?cleanRoom(x):null;
const friendCode=x=>String(x??'').toUpperCase().replace(/[ -]+/g,'');
let serial=0;

export function gameInvitePath(kind,code) {
 const game=Object.hasOwn(gameRoutes,kind)?gameRoutes[kind]:null,key=roomCode(code);
 return game&&key?`${game.path}?${game.param}=${encodeURIComponent(key)}`:null;
}
export function renderGameInvite(invite) {
 const link=gameInvitePath(invite?.kind,invite?.room_code);
 if(!link||!validId(invite.id)||invite.seen_at||!(Date.parse(invite.expires_at)>Date.now()))return '';
 return `<div class="cc-social-toast-card"><p class="cc-social-kicker">GAME INVITE · ${e(gameRoutes[invite.kind].label)}</p><strong>${e(invite.sender_name||'A friend')} invited you</strong><p>${e(invite.room_name||'Room '+invite.room_code)}</p><div class="cc-social-actions"><a href="${e(link)}" data-social-toast="join" data-id="${e(invite.id)}">Open room</a><button type="button" data-social-toast="dismiss" data-id="${e(invite.id)}">Not now</button></div></div>`;
}
function friendMarkup(home) {
 const friends=asList(home?.friends);
 return friends.length?friends.map(x=>`<li><b>${e(x.display_name)}</b><span class="cc-social-actions"><button type="button" data-social-action="invite" data-id="${e(x.peer_id)}"${x.can_invite?'':' disabled'}>Invite</button><button type="button" data-social-action="remove" data-id="${e(x.peer_id)}">Remove</button></span></li>`).join(''):'<li class="cc-social-muted">No friends yet. Share your code or enter a friend’s code.</li>';
}
function requestsMarkup(rows,incoming) {
 return asList(rows).map(x=>`<li><b>${e(x.display_name)}</b><span class="cc-social-actions">${incoming?`<button type="button" data-social-action="accept" data-id="${e(x.request_id)}">Accept</button><button type="button" data-social-action="decline" data-id="${e(x.request_id)}">Decline</button>`:`<button type="button" data-social-action="withdraw" data-id="${e(x.request_id)}">Withdraw</button>`}</span></li>`).join('');
}

export function mountSocial({client,profileHost=null,gameHeader=null,document:doc=document,location:loc=location}={}) {
 if(!client)return null;
 if(!doc.querySelector('[data-cc-social-css]')){
   const link=doc.createElement('link');link.rel='stylesheet';link.href=new URL('./cricchaos-social.css',import.meta.url).href;link.dataset.ccSocialCss='';doc.head.append(link);
 }
 const toast=doc.createElement('aside');toast.className='cc-social-toast';toast.setAttribute('aria-label','Game invite notifications');
 toast.setAttribute('aria-live','polite');toast.hidden=true;doc.body.append(toast);
 let sheet=null,launcher=null;
 if(!profileHost){
   if(gameHeader){
     launcher=doc.createElement('button');launcher.type='button';launcher.className='alt cc-social-launch';launcher.textContent='Friends';launcher.hidden=true;
     gameHeader.append(launcher);
   }
   sheet=doc.createElement('dialog');sheet.className='cc-social-dialog';sheet.setAttribute('aria-label','CricChaos friends');
   sheet.innerHTML='<button type="button" class="cc-social-close" aria-label="Close Friends">×</button><div class="cc-social-panel"></div>';
   doc.body.append(sheet);sheet.querySelector('.cc-social-close').onclick=()=>sheet.close();
   profileHost=sheet.querySelector('.cc-social-panel');
 }
 profileHost.classList.add('cc-social-panel');
 profileHost.innerHTML=`<h2>Friends</h2><p class="cc-social-muted">Share your private friend code, then accept requests before sending game invites.</p>
 <p data-social-username hidden>Your username: <strong></strong></p>
 <form class="cc-social-form" data-social-form="profile" hidden><label for="ccUsername">Choose your unique username</label><input id="ccUsername" maxlength="21" placeholder="e.g. cricket_fan" autocomplete="off" autocapitalize="none" spellcheck="false" aria-describedby="ccUsernameHelp ccUsernameError"><small id="ccUsernameHelp">3–20 letters, numbers or underscores. Friends will see this username, and it can’t be changed after saving.</small><button type="submit">Save username</button></form>
 <p id="ccUsernameError" class="cc-social-message" role="alert" hidden></p>
 <p data-social-enable-row hidden><button type="button" data-social-action="enable">Turn on Friends</button></p>
 <div data-social-enabled hidden><div class="cc-social-code"><div><span class="cc-social-muted">Your friend code</span><code data-social-code></code></div><button type="button" data-social-action="copy">Copy code</button></div>
 <form class="cc-social-form" data-social-form="request"><label for="ccFriendCode">Add a friend</label><input id="ccFriendCode" maxlength="28" placeholder="Enter their friend code" autocomplete="off" autocapitalize="characters"><button type="submit">Send request</button></form>
 <div data-social-incoming hidden><h3>Friend requests</h3><ul class="cc-social-list" data-social-incoming-list></ul></div>
 <div data-social-outgoing hidden><h3>Sent requests</h3><ul class="cc-social-list" data-social-outgoing-list></ul></div>
 <div class="cc-social-room"><label for="ccInviteRoom">Game room to invite to</label><select id="ccInviteRoom"><option value="">Select a room</option></select><button type="button" data-social-action="rooms">Refresh rooms</button></div>
 <p class="cc-social-muted">Only rooms your friend can join are listed. Invites appear on CricChaos while they’re signed in.</p>
 <ul class="cc-social-list" data-social-friends></ul>
 <div data-social-inbox hidden><h3>Game invites</h3><ul class="cc-social-list" data-social-inbox-list></ul></div>
 <p><button type="button" data-social-action="disable">Turn off Friends</button></p></div>
 <p class="cc-social-message" role="status" data-social-message></p>`;
 const q=s=>profileHost.querySelector(s);
 const nameInput=q('#ccUsername'),codeInput=q('#ccFriendCode'),roomSelect=q('#ccInviteRoom'),enabled=q('[data-social-enabled]'),
    nameForm=q('[data-social-form="profile"]'),nameMsg=q('#ccUsernameError'),handle=q('[data-social-username]'),enableRow=q('[data-social-enable-row]'),inbound=q('[data-social-incoming]'),outbound=q('[data-social-outgoing]'),inbox=q('[data-social-inbox]'),msgEl=q('[data-social-message]');
 let viewRequested=false,roomLoadStarted=false,nameEdited=false;
 let identity=null,generation=0,channel=null,poll=null,timer=null,live=false,home=null,invites=[],rooms=[],busy=false,request=null,again=false,localDismissed=new Set(),toastLast='';
 const rpc=async(name,args={})=>{const {data,error}=await client.rpc(name,args);if(error)throw Error(error.message);return data;};
 const assign=(el,html)=>{if(el._ccSocialMarkup!==html){el._ccSocialMarkup=html;el.innerHTML=html;}};
 const say=s=>{msgEl.textContent=s||'';};
 const usernameError=s=>{nameMsg.hidden=!s;nameMsg.textContent=s||'';if(s)nameInput.setAttribute('aria-invalid','true');else nameInput.removeAttribute('aria-invalid');};
 function render(){
   const p=home?.profile||{},active=!!p.enabled;
   enabled.hidden=!active;
   nameForm.hidden=!home||!!p.username;
   handle.hidden=!p.username;
   handle.querySelector('strong').textContent=p.username?'@'+p.username:'';
   enableRow.hidden=!p.username||active;
   if(!nameEdited&&doc.activeElement!==nameInput)nameInput.value='';
   q('[data-social-code]').textContent=p.code||'';
   const i=asList(home?.incoming),o=asList(home?.outgoing);
   inbound.hidden=!i.length;outbound.hidden=!o.length;
   assign(q('[data-social-incoming-list]'),requestsMarkup(i,true));
   assign(q('[data-social-outgoing-list]'),requestsMarkup(o,false));
   assign(q('[data-social-friends]'),friendMarkup(home));
   const inRows=invites.filter(x=>gameInvitePath(x.kind,x.room_code)&&validId(x.id)&&Date.parse(x.expires_at)>Date.now());
   inbox.hidden=!inRows.length;
   assign(q('[data-social-inbox-list]'),inRows.map(x=>`<li><span><b>${e(x.sender_name||'Friend')}</b> · ${e(gameRoutes[x.kind].label)}</span><a data-social-action="open-invite" data-id="${e(x.id)}" href="${e(gameInvitePath(x.kind,x.room_code))}">Open room</a></li>`).join(''));
   const top=active?inRows.find(x=>!x.seen_at&&!localDismissed.has(x.id)):null,html=top?renderGameInvite(top):'';
   if(html!==toastLast){toast.innerHTML=html;toastLast=html;}
   toast.hidden=!html;
 }
 async function loadRooms(){
   if(!identity||!home?.profile?.enabled)return;
   const token=generation;
   const next=await rpc('cc_game_invite_rooms');
   if(token!==generation)return;
   const selected=roomSelect.value;
   rooms=asList(next).filter(x=>gameInvitePath(x.kind,x.room_code));
   assign(roomSelect,`<option value="">${rooms.length?'Select a room':'No joinable rooms yet'}</option>`+
     rooms.map(x=>`<option value="${e(gameInvitePath(x.kind,x.room_code))}">${e(gameRoutes[x.kind].label)} · ${e(x.room_name||x.room_code)} (${e(x.room_code)})</option>`).join(''));
   if(selected&&rooms.some(x=>gameInvitePath(x.kind,x.room_code)===selected))roomSelect.value=selected;
 }
 function queue(){
   if(!identity||timer!==null)return;
   timer=setTimeout(()=>{timer=null;void refresh();},140);
 }
 async function refresh(){
   if(!identity)return;
   if(request){again=true;return;}
   const token=generation;
   const task=Promise.allSettled([rpc('cc_friends_home'),rpc('cc_game_invites')]);
   request=task;
   try{
     const [f,g]=await task;
     if(token!==generation)return;
     if(f.status==='fulfilled')home=f.value;
     if(g.status==='fulfilled')invites=asList(g.value);
     if(f.status==='rejected'&&home===null)say('Friends are temporarily unavailable.');
     render();
     if(viewRequested&&home?.profile?.enabled&&!roomLoadStarted){roomLoadStarted=true;loadRooms().catch(e=>{if(token===generation)say(e?.message||'Couldn’t load game rooms.');});}
   }finally{if(request===task){request=null;if(again){again=false;queue();}}}
 }
 function stop(){
   if(poll!==null)clearInterval(poll);poll=null;
   if(timer!==null)clearTimeout(timer);timer=null;
   const last=channel;channel=null;live=false;
   if(last)Promise.resolve(client.removeChannel(last)).catch(()=>{});
 }
 function identityChanged(session){
   const u=session?.user, id=u&&!u.is_anonymous&&validId(u.id)?u.id:null;
   if(id===identity)return;
   generation++;stop();identity=id;home=null;invites=[];rooms=[];busy=false;request=null;again=false;localDismissed=new Set();
   nameEdited=false;roomLoadStarted=false;nameInput.value='';usernameError('');codeInput.value='';assign(roomSelect,'<option value="">Select a room</option>');say('');render();
   if(launcher)launcher.hidden=!id;
   if(!id){if(sheet?.open)sheet.close();return;}
   try{
     const sub=client.channel(`cc-social-${id}-${++serial}`).on('postgres_changes',
       {event:'*',schema:'public',table:'cc_social_sync',filter:`owner_id=eq.${id}`},queue);
     channel=sub;sub.subscribe(s=>{if(channel===sub){live=s==='SUBSCRIBED';if(live)queue();}});
   }catch(_){channel=null;}
   let beat=0;poll=setInterval(()=>{beat++;if(!doc.hidden&&(!live||beat%4===0))queue();},15000);
   queue();
 }
 async function act(fn){
   if(!identity||busy)return;
   const token=generation;busy=true;
   try{await fn(token);}
   catch(err){if(token===generation)say(err?.message||'Couldn’t finish that action.');}
   finally{if(token===generation)busy=false;}
 }
 async function openInvite(id,go){
   const invite=invites.find(x=>x.id===id),href=invite&&gameInvitePath(invite.kind,invite.room_code),token=generation;
   if(!invite||!href||Date.parse(invite.expires_at)<=Date.now())return;
   localDismissed.add(id);render();
   const safeAck=rpc('cc_game_invite_ack',{p_invite:id}).catch(()=>{});
   if(go){await Promise.race([safeAck,new Promise(r=>setTimeout(r,350))]);if(token===generation)loc.assign(href);}
   else await safeAck;
   queue();
 }
 toast.addEventListener('click',ev=>{
   const target=ev.target.closest('[data-social-toast]');if(!target)return;
   ev.preventDefault();void openInvite(target.dataset.id,target.dataset.socialToast==='join');
 });
 nameInput.addEventListener('input',()=>{nameEdited=true;usernameError('');say('');});
 profileHost.addEventListener('submit',ev=>{
   const type=ev.target.dataset.socialForm;if(!type)return;ev.preventDefault();
   void act(async token=>{
     const name=nameInput.value.trim().replace(/^@/,'').toLowerCase(),code=friendCode(codeInput.value);
     if(type==='profile'&&!/^[a-z0-9_]{3,20}$/.test(name)){
       usernameError('Use 3–20 letters, numbers, or underscores.');nameInput.focus();return;
     }
     if(type==='request'&&!/^[0-9A-F]{16}$/.test(code))throw Error('Enter a valid 16-character friend code.');
     let result;
     try{
       result=await (type==='profile'?rpc('cc_profile_claim_username',{p_username:name}):rpc('cc_friends_send',{p_code:code}));
     }catch(err){
       if(type!=='profile')throw err;
       if(token===generation){usernameError(err.message||'Couldn’t save that username.');nameInput.focus();}
       return;
     }
     if(token!==generation)return;
     home=result;if(type==='request')codeInput.value='';else {nameEdited=false;usernameError('');}
     say(type==='profile'?'Username saved.':'Friend request sent.');render();
     if(type==='profile'&&home?.profile?.enabled)await loadRooms();
   });
 });
 profileHost.addEventListener('click',ev=>{
   const t=ev.target.closest('[data-social-action]');if(!t)return;ev.preventDefault();
   const action=t.dataset.socialAction,id=t.dataset.id;
   if(action==='open-invite'){void openInvite(id,true);return;}
   void act(async token=>{
     if(action==='copy'){
       await navigator.clipboard.writeText(home?.profile?.code||'');if(token===generation)say('Friend code copied.');return;
     }
     if(action==='rooms'){await loadRooms();return;}
     if(action==='invite'){
       const room=rooms.find(x=>gameInvitePath(x.kind,x.room_code)===roomSelect.value);
       if(!room)throw Error('Choose a room first.');
       const friend=asList(home?.friends).find(f=>f.peer_id===id&&f.can_invite);
       if(!friend)throw Error('This friend can’t receive invites right now.');
       await rpc('cc_game_invite_send',{p_kind:room.kind,p_room_code:room.room_code,p_recipient:id});
       if(token===generation)say(`Invite sent to ${friend.display_name}.`);return;
     }
     if(action==='remove'&&!confirm('Remove this friend?'))return;
     if(action==='disable'&&!confirm('Turn off new friend requests and game invites?'))return;
     let result;
     if(action==='remove')result=await rpc('cc_friends_remove',{p_peer:id});
     else if(action==='enable'||action==='disable')result=await rpc('cc_friends_set_profile',{p_enabled:action==='enable'});
     else if(['accept','decline','withdraw'].includes(action))result=await rpc('cc_friends_respond',{p_request:id,p_action:action});
     else return;
     if(token!==generation)return;home=result;render();
     say(action==='accept'?'Friend added.':action==='disable'?'Friends turned off.':action==='enable'?'Friends turned on.':'Friends updated.');
     if(action==='enable')await loadRooms();
   });
 });
 async function showProfile(){
   viewRequested=true;roomLoadStarted=false;
   if(sheet&&!sheet.open)sheet.showModal();
   if(!identity)return;
   if(!home?.profile?.enabled){queue();return;}
   roomLoadStarted=true;
   try{await loadRooms();}catch(e){say(e?.message||'Couldn’t load your game rooms.');}
 }
 if(sheet)sheet.addEventListener('close',()=>{viewRequested=false;});
 if(launcher)launcher.onclick=()=>void showProfile();
 let authSignaled=false;
 const auth=client.auth.onAuthStateChange((_event,s)=>{authSignaled=true;setTimeout(()=>identityChanged(s),0);});
 // getSession covers a controller mounted after the page has already processed INITIAL_SESSION.
 client.auth.getSession().then(({data})=>{if(!authSignaled)identityChanged(data?.session);}).catch(()=>{});
 doc.addEventListener('visibilitychange',()=>{if(!doc.hidden)queue();});
 return {showProfile,hideProfile(){viewRequested=false;},dispose(){stop();auth?.data?.subscription?.unsubscribe();}};
}
