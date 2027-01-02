import {esc} from './match-core.mjs';

// Use only the room's existing player records and the auction's existing portrait
// resolver. Exact IDs win; ambiguous names never get somebody else's photograph.
const tidy=v=>String(v??'').trim().normalize('NFKC');
const key=v=>tidy(v).toLocaleLowerCase('en').replace(/\s+/g,' ');
const initials=v=>tidy(v).split(/\s+/).filter(Boolean).slice(0,2).map(w=>Array.from(w)[0]||'').join('').toUpperCase()||'?';
export function portraitUrl(value){
  const source=String(value??'').trim();
  if(!source||/[\u0000-\u001f\u007f]/.test(source))return '';
  // URL from room photo upload or existing, same-site portrait asset.
  if(/^https:\/\//i.test(source)){
    try{const u=new URL(source);return u.protocol==='https:'&&!u.username&&!u.password?u.href:'';}catch{return '';}
  }
  return /^\/?auction-portraits\/[a-z0-9][a-z0-9._-]*\.(?:jpe?g|png|webp|svg)(?:\?[a-z0-9_.=&%-]+)?$/i.test(source)?source:'';
}
export function createPlayerMention(getPlayers,photoFor=p=>p.photo_url){
  let previous=null,byId=new Map(),byName=new Map();
  function lookup(name,id){
    const rows=getPlayers()||[];
    if(rows!==previous){
      previous=rows;byId=new Map();byName=new Map();
      for(const p of rows){
        if(!p?.name)continue;
        if(p.id!=null)byId.set(String(p.id),p);
        const k=key(p.name);if(!byName.has(k))byName.set(k,p);else byName.set(k,null);
      }
    }
    const exact=byId.get(String(id??''));
    return exact||byName.get(key(name));
  }
  return (name,id=null,size='small')=>{
    const value=tidy(name);
    if(!value||['—','–','Not recorded','Unknown player'].includes(value))return esc(value);
    const p=lookup(value,id),url=p?portraitUrl(photoFor(p)):'';
    return `<span class="player-mention${size==='large'?' player-mention-large':''}"><span class="player-portrait" aria-hidden="true"><span class="player-initials">${esc(initials(value))}</span>${url?`<img src="${esc(url)}" alt="" loading="lazy" decoding="async" referrerpolicy="no-referrer">`:''}</span><span class="player-mention-name">${esc(value)}</span></span>`;
  };
}
// The fallback stays visible behind the portrait. Hide broken images without
// inline executable markup, external image lookups, or additional RPCs.
export function installPortraitFallback(root){
  root.addEventListener('error',event=>{
    const img=event.target;
    if(img?.tagName==='IMG'&&img.closest('.player-portrait'))img.hidden=true;
  },true);
}
