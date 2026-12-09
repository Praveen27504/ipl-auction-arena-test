import { dismissal, name, outcome, overData, overs, phases, rate, total, validate } from './match-core.mjs';

// The PDF uses built-in fonts and is generated entirely on the viewer's device.
// No player data goes to a CDN or a third-party PDF service.
const WIDTH = 595, HEIGHT = 842, LEFT = 37, INNER = WIDTH - LEFT * 2;
const ink = [.09,.16,.28], teal = [.04,.37,.39], muted = [.27,.33,.40], line = [.82,.88,.90];
const peach = [.95,.97,.98], pale = [.89,.95,.95], white = [1,1,1];
const fmt = (value, digits = 2) => value == null || value === '' || !Number.isFinite(Number(value)) ? '-' : Number(value).toFixed(digits);
const display = value => String(value ?? '-').replace(/[\r\n\t\u0000-\u001f\u007f]/g,' ');
const ansi = '\u20ac\u0000\u201a\u0192\u201e\u2026\u2020\u2021\u02c6\u2030\u0160\u2039\u0152\u0000\u017d\u0000\u0000\u2018\u2019\u201c\u201d\u2022\u2013\u2014\u02dc\u2122\u0161\u203a\u0153\u0000\u017e\u0178';
const byteFor = char => {
  const cp = char.codePointAt(0);
  if ((cp >= 32 && cp <= 126) || (cp >= 160 && cp <= 255)) return cp;
  const i = ansi.indexOf(char);
  return i < 0 ? null : 128 + i;
};
const hexByte = x => x.toString(16).padStart(2,'0');
const color = rgb => rgb.join(' ');
const hexUTF16 = s => 'FEFF' + s.split('').map(c=>c.charCodeAt(0).toString(16).padStart(4,'0')).join('');
function pdfHex(s) {
  return [...s].map(c => {
    const normalized = c.normalize('NFKD').replace(/\p{M}/gu,'');
    return hexByte(byteFor(c) ?? (normalized.length === 1 && byteFor(normalized) !== null ? byteFor(normalized) : 63));
  }).join('');
}
// Approximate conservative text widths; use Canvas for real glyph measurements when available.
function measurer() {
  const canvas = globalThis.document?.createElement?.('canvas');
  const ctx = canvas?.getContext?.('2d');
  return (str, size, bold) => {
    if (ctx) {
      ctx.font = `${bold ? 'bold ' : ''}${size}px Arial, sans-serif`;
      return ctx.measureText(str).width * 1.025;
    }
    const wide = /[WM@%&QGOm]/, narrow = /[ .,:;!ilIjt'|`]/;
    return [...str].reduce((sum,c)=>sum + (wide.test(c) ? .92 : narrow.test(c) ? .35 : /[A-Z]/.test(c) ? .72 : byteFor(c)===null ? 1 : .6),0) * size;
  };
}
function splitLine(value, width, size, bold, measure) {
  const words = display(value).split(/\s+/).filter(Boolean), lines=[];
  let acc = '';
  for (const word of words) {
    if (acc && measure(acc+' '+word,size,bold)>width) { lines.push(acc); acc=''; }
    if (measure(word,size,bold)>width) {
      let part='';
      for (const c of word) {
        if (part && measure(part+c,size,bold)>width) { lines.push(part); part=''; }
        part+=c;
      }
      acc=part;
    } else acc+=(acc?' ':'')+word;
  }
  if (acc || !lines.length) lines.push(acc);
  return lines;
}
// Rasterize only labels outside WinAnsi (e.g. a custom Telugu franchise name).
// Keep original Unicode in ActualText for capable PDF text extractors.
function rasterLabel(str,size,bold,rgb,width) {
  const canvas=globalThis.document?.createElement?.('canvas');
  if (!canvas?.getContext) return null;
  const scale=3, height=size*1.6;
  canvas.width=Math.max(1,Math.ceil((width+3)*scale));
  canvas.height=Math.ceil(height*scale);
  const ctx=canvas.getContext('2d');
  if (!ctx) return null;
  ctx.scale(scale,scale);
  // A tightly fitted white background keeps the image portable across mobile PDF readers.
  ctx.fillStyle='#fff';ctx.fillRect(0,0,width+3,height);
  ctx.fillStyle='rgb('+rgb.map(n=>Math.round(n*255)).join(',')+')';
  ctx.font=`${bold?'bold ':''}${size}px Arial, sans-serif`;
  ctx.textBaseline='alphabetic';ctx.fillText(str,1,size*1.12);
  const data=globalThis.atob(canvas.toDataURL('image/jpeg',.91).split(',')[1]);
  return {w:canvas.width,h:canvas.height,scale,hex:[...data].map(c=>hexByte(c.charCodeAt(0))).join('')+'>'};
}
class Report {
  constructor(edition) {
    this.edition=edition; this.pages=[]; this.images=[]; this.imageCache=new Map(); this.measure=measurer(); this.y=0;
    this.newPage('Tournament overview','Tournament overview');
  }
  draw(op) { this.pages.at(-1).ops.push(op); }
  rect(x,y,w,h,c) { this.draw(`${color(c)} rg ${x.toFixed(2)} ${(HEIGHT-y-h).toFixed(2)} ${w.toFixed(2)} ${h.toFixed(2)} re f`); }
  text(value,x,y,size=9,bold=false,rgb=ink,align='left') {
    const str=display(value), width=this.measure(str,size,bold);
    if (align==='right') x-=width;
    if (align==='center') x-=width/2;
    const nonansi=[...str].some(c=>byteFor(c)===null);
    const op=`BT /F${bold?2:1} ${size} Tf ${color(rgb)} rg 1 0 0 1 ${x.toFixed(2)} ${(HEIGHT-y).toFixed(2)} Tm <${pdfHex(str)}> Tj ET`;
    if (nonansi) {
      const key=JSON.stringify([str,size,bold,rgb]);
      let idx=this.imageCache.get(key);
      if(!idx){
        const picture=rasterLabel(str,size,bold,rgb,width);
        if(picture){ idx=this.images.push(picture); this.imageCache.set(key,idx); }
      }
      if (idx) {
        const picture=this.images[idx-1], hw=picture.w/picture.scale, hh=picture.h/picture.scale;
        // Add a hidden text layer because some readers ignore ActualText on a standalone image.
        this.draw(`q ${hw.toFixed(2)} 0 0 ${hh.toFixed(2)} ${(x-1).toFixed(2)} ${(HEIGHT-y+size*1.12-hh).toFixed(2)} cm /Im${idx} Do Q`);
        this.draw(`q /Span << /ActualText <${hexUTF16(str)}> >> BDC ${op.replace('BT ','BT 3 Tr ')} EMC Q`);
        this.pages.at(-1).images.add(idx);
        return;
      }
    }
    this.draw(nonansi?`/Span << /ActualText <${hexUTF16(str)}> >> BDC ${op} EMC`:op);
  }
  newPage(section=this.pages.at(-1)?.section ?? '', bookmark=null) {
    this.pages.push({section,bookmark,ops:[],images:new Set()});
    this.rect(0,0,WIDTH,8,teal);
    this.text('CRICCHAOS',LEFT,32,12,true,teal);
    this.text(`SIMULATION ${this.edition}`,WIDTH-LEFT,31,8,true,muted,'right');
    this.rect(LEFT,43,INNER,1,line);
    this.y=61;
    if (this.pages.length>1) {
      this.text(section,LEFT,this.y,9,true,teal);
      this.y+=18;
    }
  }
  ensure(n) {
    if (this.y+n>HEIGHT-48) { this.newPage(); return true; }
    return false;
  }
  para(value,{size=9,bold=false,rgb=ink, gap=4, indent=0}={}) {
    for (const row of splitLine(value,INNER-indent,size,bold,this.measure)) {
      this.ensure(size+5); this.text(row,LEFT+indent,this.y+size,size,bold,rgb);
      this.y+=size+3;
    }
    this.y+=gap;
  }
  title(str) { this.ensure(32); this.para(str,{size:22,bold:true,gap:3}); }
  heading(str) { this.ensure(44); this.y+=6; this.para(str,{size:12,bold:true,rgb:teal,gap:5}); }
  table(cols, rows, {size=8, item='No recorded data.', compact=false}={}) {
    const widths=cols.map(c=>c[1]), span=widths.reduce((s,x)=>s+x,0), padding=4, vpad=compact?3:6;
    if(span>INNER) throw Error('Invalid report table width');
    const header=()=>{
      const labels=cols.map(([label,w])=>splitLine(label,w-2*padding,size,true,this.measure));
      const ht=Math.max(15,Math.max(...labels.map(a=>a.length))*(size+2)+6);
      this.rect(LEFT,this.y,span,ht,pale);
      let x=LEFT;
      cols.forEach(([_,w,align],i)=>{
        labels[i].forEach((s,j)=>this.text(s,x+(align==='right'?w-padding:padding),this.y+size+3+j*(size+2),size,true,teal,align));
        x+=w;
      });
      this.y+=ht;
    };
    this.ensure(42); header();
    if (!rows.length) { this.para(item,{size:8,rgb:muted,indent:padding}); return; }
    rows.forEach((row,index)=>{
      const cells=row.map((v,i)=>splitLine(v,widths[i]-2*padding,size,false,this.measure));
      const lh=size+2, max=Math.max(1,...cells.map(a=>a.length));
      for(let offset=0;offset<max;) {
        if(this.ensure(lh+vpad)) header();
        const limit=Math.min(max-offset,Math.floor((HEIGHT-48-this.y-vpad)/lh));
        const ht=limit*lh+vpad;
        if(index%2===0) this.rect(LEFT,this.y,span,ht,peach);
        let x=LEFT;
        cells.forEach((ss,i)=>{
          const align=cols[i][2];
          ss.slice(offset,offset+limit).forEach((s,j)=>this.text(s,x+(align==='right'?widths[i]-padding:padding),this.y+size+(compact?1.5:3)+j*lh,size,false,ink,align));
          x+=widths[i];
        });
        this.y+=ht; offset+=limit;
      }
    });
    this.rect(LEFT,this.y,span,.6,line);
    this.y+=9;
  }
  finish() {
    const objs=[];
    const add=s=>{objs.push(s);return objs.length;};
    const root=add(''), tree=add('');
    const regular=add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>');
    const bold=add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>');
    const images=this.images.map(im=>add(`<< /Type /XObject /Subtype /Image /Width ${im.w} /Height ${im.h} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter [/ASCIIHexDecode /DCTDecode] /Length ${im.hex.length} >>\nstream\n${im.hex}\nendstream`));
    const count=this.pages.length, kids=[];
    for(let i=0;i<count;i++){
      const p=this.pages[i];
      p.ops.push(`${color(line)} rg ${LEFT} 35 ${INNER} 1 re f`);
      p.ops.push(`BT /F1 8 Tf ${color(muted)} rg 1 0 0 1 ${LEFT} 22 Tm <${pdfHex(`CricChaos | Simulation ${this.edition} | ${p.section}`)}> Tj ET`);
      p.ops.push(`BT /F2 8 Tf ${color(muted)} rg 1 0 0 1 ${WIDTH-LEFT-43} 22 Tm <${pdfHex(`Page ${i+1}/${count}`)}> Tj ET`);
      const ops=p.ops.join('\n');
      const stream=add(`<< /Length ${ops.length} >>\nstream\n${ops}\nendstream`);
      const xo=[...p.images].map(j=>`/Im${j} ${images[j-1]} 0 R`).join(' ');
      kids.push(add(`<< /Type /Page /Parent ${tree} 0 R /MediaBox [0 0 ${WIDTH} ${HEIGHT}] /Resources << /Font << /F1 ${regular} 0 R /F2 ${bold} 0 R >>${xo?` /XObject << ${xo} >>`:''} >> /Contents ${stream} 0 R >>`));
    }
    const outline=add(''), markPages=this.pages.flatMap((p,i)=>p.bookmark?[[p.bookmark,kids[i]]]:[]);
    const markIDs=markPages.map(()=>add(''));
    for(let i=0;i<markPages.length;i++){
      const [caption,page]=markPages[i], prev=markIDs[i-1], next=markIDs[i+1];
      objs[markIDs[i]-1]=`<< /Title <${hexUTF16(caption)}> /Parent ${outline} 0 R /Dest [${page} 0 R /Fit]${prev?` /Prev ${prev} 0 R`:''}${next?` /Next ${next} 0 R`:''} >>`;
    }
    objs[outline-1]=`<< /Type /Outlines /First ${markIDs[0]} 0 R /Last ${markIDs.at(-1)} 0 R /Count ${markIDs.length} >>`;
    objs[root-1]=`<< /Type /Catalog /Pages ${tree} 0 R /Outlines ${outline} 0 R >>`;
    objs[tree-1]=`<< /Type /Pages /Count ${count} /Kids [${kids.map(k=>`${k} 0 R`).join(' ')}] >>`;
    const info=add(`<< /Title <${hexUTF16(`CricChaos - Simulation ${this.edition}`)}> /Creator (CricChaos) >>`);
    let txt='%PDF-1.4\n', offsets=[];
    objs.forEach((obj,i)=>{ offsets.push(txt.length); txt+=`${i+1} 0 obj\n${obj}\nendobj\n`; });
    const mark=txt.length;
    txt+=`xref\n0 ${objs.length+1}\n0000000000 65535 f \n`;
    for(const v of offsets) txt+=`${String(v).padStart(10,'0')} 00000 n \n`;
    txt+=`trailer\n<< /Size ${objs.length+1} /Root ${root} 0 R /Info ${info} 0 R >>\nstartxref\n${mark}\n%%EOF\n`;
    return new TextEncoder().encode(txt);
  }
}

const right=(title,w)=>[title,w,'right'];
const formatLabels={round_robin:'Round robin',league_playoffs:'League and playoffs',head_to_head:'Head to head'};
const fixtureLabel=f=>f.stage==='league'?`Match ${f.match_number}`:`Match ${f.match_number} - ${f.label||'Playoff'}`;
function overview(doc,t,fixtures) {
  const team=id=>t.standings.find(x=>x.team_id===id)?.team_name ?? '-';
  doc.para('TOURNAMENT REPORT',{size:9,bold:true,rgb:teal});
  doc.title(`Simulation ${doc.edition}`);
  doc.para(`${formatLabels[t.format]||'IPL tournament'} | ${t.mode==='automatic'?'Automatic':'Match by match'} | ${fixtures.length} published matches`,{rgb:muted,gap:7});
  doc.para(`Champion: ${team(t.champion_team_id)}`,{size:16,bold:true});
  const s=t.statistics;
  const award=(title,entry,key,unit)=>{
    if(entry) doc.para(`${title}: ${entry.name} (${team(entry.team_id)}) - ${entry[key]} ${unit}`,{bold:true,gap:1});
  };
  award('Orange Cap',s.orange_cap,'runs','runs');
  award('Purple Cap',s.purple_cap,'wickets','wickets');
  doc.heading('Final standings');
  doc.table([right('#',28),['Franchise',228],right('P',47),right('W',47),right('L',47),right('NRR',65),right('Pts',59)],
    t.standings.map(x=>[x.rank,x.team_name,x.played,x.won,x.lost,fmt(x.nrr,3),x.points]));
  if(t.format==='league_playoffs') doc.para('Standings are for the league stage. The playoff winner is shown as champion.',{size:8,rgb:muted});
  doc.heading('Match results');
  doc.table([['Match',102],['Fixture',169],['Venue',92],['Result',158]],fixtures.map(({fixture:f,match:m})=>[
    fixtureLabel(f),`${m.meta.home_name} vs ${m.meta.away_name}`,m.result.venue,outcome(m)
  ]));
}
function summaryStats(doc,t) {
  const team=id=>t.standings.find(x=>x.team_id===id)?.team_name ?? '-';
  const s=t.statistics;
  doc.newPage('Tournament statistics','Tournament statistics');
  doc.title('Tournament statistics');
  doc.para('Includes playoff matches. Super Over figures are excluded.',{rgb:muted});
  doc.heading('Batting');
  doc.table([['Player', 90],['Team',79], ...[['M',22],['Inn',23],['R',28],['B',28],['Avg',33],['SR',36],['HS',26],['4s',27],['6s',27],['50',24],['100',28],['0',22]].map(([k,w])=>right(k,w))],
    s.batting.map(x=>[x.name,team(x.team_id),x.matches,x.innings,x.runs,x.balls,fmt(x.average),fmt(x.strike_rate),x.highest,x.fours,x.sixes,x.fifties,x.hundreds,x.ducks]),{size:7.5});
  doc.heading('Bowling');
  doc.table([['Player',90],['Team',79],...([['M',22],['Inn',23],['O',27],['R',28],['W',23],['Avg',34],['Econ',35],['SR',35],['Mdns',30],['WD',22],['NB',22],['4+',21]]).map(([k,w])=>right(k,w))],
    s.bowling.map(x=>[x.name,team(x.team_id),x.matches,x.innings,overs(x.balls),x.runs,x.wickets,fmt(x.average),fmt(x.economy),fmt(x.strike_rate),x.maidens,x.wides,x.noballs,x.four_plus]),{size:7.5});
  doc.heading('Fielding');
  doc.table([['Player',166],['Team',161],right('Catches',62),right('Stumpings',70),right('Run-outs',62)],
    s.fielding.map(x=>[x.name,team(x.team_id),x.catches,x.stumpings,x.run_outs]));
}
function innings(doc,p,i,label) {
  const x=i.extras;
  doc.heading(`${label}: ${name(p,i.team)} - ${total(i)}`);
  if(i.target!=null) doc.para(`Target: ${i.target}`,{size:8,gap:1,rgb:muted});
  doc.table([['Batter',103],['Dismissal',181],right('R',40),right('B',40),right('4s',37),right('6s',37),right('SR',83)],
    i.batting.filter(b=>b.appeared).map(b=>[b.name,dismissal(b),b.runs,b.balls,b.fours,b.sixes,rate(b.runs,b.balls,100)]));
  doc.para(`Extras: ${Object.values(x).reduce((a,b)=>a+b,0)} (b ${x.b}, lb ${x.lb}, w ${x.w}, nb ${x.nb}) | Total: ${total(i)} | Run rate: ${rate(i.total,i.balls)}`,{bold:true,gap:0});
  doc.para(`Did not bat: ${i.did_not_bat.join(', ')||'None'}`,{size:8,rgb:muted,gap:0});
  doc.para(`Fall of wickets: ${i.fall_of_wickets.map(([n,s,b],k)=>`${s}-${k+1} (${n}, ${overs(b)} ov)`).join(' | ')||'No wickets'}`,{size:8,gap:1,rgb:muted});
  doc.para(`Bowling: ${name(p,1-i.team)}`,{bold:true,gap:1,rgb:teal});
  doc.table([['Bowler',165],right('O',48),right('M',45),right('R',45),right('W',45),right('NB',45),right('WD',45),right('Econ',83)],
    i.bowling.filter(b=>b.balls||b.runs||b.wickets||b.wides||b.noballs).map(b=>[b.name,overs(b.balls),b.maidens,b.runs,b.wickets,b.noballs,b.wides,rate(b.runs,b.balls)]));
}
function token(e) {
  let out=e.bat_runs?String(e.bat_runs):'';
  if(e.wides) out+=`+${e.wides}wd`;
  if(e.no_balls) out+=`+${e.no_balls}nb`;
  if(e.byes) out+=`+${e.byes}b`;
  if(e.leg_byes) out+=`+${e.leg_byes}lb`;
  if(e.dismissal) out+='+W';
  return out.replace(/^\+/,'') || (e.runs ? String(e.runs) : '0');
}
function detail(doc,p,i,label,superOver=false) {
  doc.heading(`${label}: ${name(p,i.team)}`);
  if(!superOver) {
    doc.para('Phase breakdown',{size:8,bold:true,gap:0});
    doc.table([['Phase',201],right('Runs',80),right('W',70),right('Balls',76),right('RR',94)],phases(i).map(x=>[x.label,x.runs,x.wickets,x.balls,rate(x.runs,x.balls)]),{size:8,compact:true});
  }
  doc.para('Partnerships',{size:8,bold:true,gap:0});
  doc.table([['Batters',275],right('Runs',63),right('Balls',63),['Status',120]],i.partnerships.map(x=>[x.batters.join(' & '),x.runs,x.balls,x.broken?'Broken':'Unbroken']),{size:8,compact:true});
  const field=Object.entries(i.fielding||{});
  if(field.length) {
    doc.para(`Fielding contributions: ${name(p,1-i.team)}`,{size:8,bold:true,gap:0});
    doc.table([['Fielder',275],right('Catches',82),right('Stumpings',82),right('Run-outs',82)],field.map(([n,x])=>[n,x.catches||0,x.stumpings||0,x.run_outs||0]),{size:8,compact:true});
  }
  const deliveries=[];
  let legal=0;
  for(const b of i.events){
    const k=Math.floor(legal/6);
    (deliveries[k]??=[]).push(token(b));
    if(b.legal) legal++;
  }
  doc.para('Over-by-over deliveries (0 = dot, W = wicket, wd = wide, nb = no ball, b/lb = byes/leg byes).',{size:8,gap:0,rgb:muted});
  doc.table([right('Over',46),['Deliveries',295],right('Runs',56),right('W',42),right('Score',82)],overData(i).map((o,k)=>[overs(o.cumulativeBalls),deliveries[k].join(' · '),o.runs,o.wickets,o.score]),{size:8,compact:true});
}
function scorecard(doc,{fixture:f,match:p}) {
  doc.newPage(fixtureLabel(f)+' | Scorecard',fixtureLabel(f)+': '+p.meta.home_name+' vs '+p.meta.away_name);
  doc.title(`${p.meta.home_name} vs ${p.meta.away_name}`);
  doc.para(`${fixtureLabel(f)} | ${p.result.venue}`,{rgb:muted,gap:2});
  doc.para(outcome(p),{bold:true,size:13,gap:2});
  doc.para(`Player of the Match: ${p.result.player_of_match?.player || 'Not recorded'} | Batting first: ${name(p,p.result.innings[0].team)}`,{gap:3});
  doc.para('Playing XIs',{bold:true,rgb:teal,gap:0});
  p.result.teams.forEach((team,side)=>doc.para(`${name(p,side)}: ${team.map(n=>n+(n===p.result.captains[side]?' (C)':'')+(n===p.result.keepers[side]?' (WK)':'')).join(', ')}`,{size:8,gap:1}));
  p.result.innings.forEach((i,k)=>innings(doc,p,i,`Innings ${k+1}`));
  p.result.super_overs.forEach((pair,k)=>pair.forEach(i=>innings(doc,p,i,`Super Over ${k+1}`)));
  p.result.innings.forEach((i,k)=>{
    doc.newPage(fixtureLabel(f)+' | Innings detail');
    detail(doc,p,i,`Innings ${k+1}`);
  });
  p.result.super_overs.forEach((pair,k)=>pair.forEach(i=>detail(doc,p,i,`Super Over ${k+1}`,true)));
}

export async function buildTournamentReport({edition, tournament, loadMatch, onProgress, isCurrent=()=>true}={}) {
  const n=Number(edition ?? tournament?.edition ?? tournament?.edition_number ?? 1);
  if(!Number.isSafeInteger(n)||n<1) throw Error('Invalid simulation number.');
  if(tournament?.state!=='completed'||!Array.isArray(tournament?.fixtures)||!tournament.fixtures.length) throw Error('Finish the tournament before downloading its report.');
  if(!Array.isArray(tournament.standings)||!['batting','bowling','fielding'].every(k=>Array.isArray(tournament.statistics?.[k]))) throw Error('Tournament standings or statistics are unavailable.');
  if(typeof loadMatch!=='function') throw Error('No scorecard loader is available.');
  const ordered=[...tournament.fixtures].sort((a,b)=>a.match_number-b.match_number);
  if(ordered.some(f=>f.status!=='completed'||!f.fixture_id)||new Set(ordered.map(f=>f.fixture_id)).size!==ordered.length) throw Error('One or more final scorecards are unavailable.');
  const fixtures=[];
  let fetched=0;
  // Limit concurrent reads to four, preserving match order and the existing access checks.
  for(let i=0;i<ordered.length;i+=4) {
    if(!isCurrent()) throw Error('Tournament report export was cancelled.');
    const chunk=await Promise.all(ordered.slice(i,i+4).map(async fixture=>{
      try {
        const match=validate(await loadMatch(fixture.fixture_id));
        if(match.meta.fixture_id!==fixture.fixture_id || match.meta.tournament_id!==tournament.tournament_id || match.meta.match_number!==fixture.match_number) throw Error('Scorecard identity mismatch');
        if(!Array.isArray(match.result.teams)||!Array.isArray(match.result.captains)||!Array.isArray(match.result.keepers)) throw Error('Incomplete scorecard');
        onProgress?.(++fetched,ordered.length);
        return {fixture,match};
      } catch (error) {
        throw Error(`Could not load the scorecard for match ${fixture.match_number}. Try downloading again.`,{cause:error});
      }
    }));
    fixtures.push(...chunk);
  }
  if(!isCurrent()) throw Error('Tournament report export was cancelled.');
  const doc=new Report(n);
  overview(doc,tournament,fixtures);
  summaryStats(doc,tournament);
  fixtures.forEach(x=>scorecard(doc,x));
  return {bytes:doc.finish(),fileName:`CricChaos-Simulation-${n}-Tournament-Report.pdf`};
}

export async function downloadTournamentReport(options) {
  // Append the anchor for Firefox and revoke after mobile browsers finish opening the Blob.
  const {bytes,fileName}=await buildTournamentReport(options);
  if(options?.isCurrent && !options.isCurrent()) return null;
  const url=URL.createObjectURL(new Blob([bytes],{type:'application/pdf'}));
  const anchor=document.createElement('a');
  anchor.href=url; anchor.download=fileName; anchor.rel='noopener'; anchor.hidden=true;
  document.body.append(anchor);
  try { anchor.click(); } finally {
    anchor.remove(); setTimeout(()=>URL.revokeObjectURL(url),60000);
  }
  return fileName;
}
