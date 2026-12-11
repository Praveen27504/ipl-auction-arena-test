const collator = new Intl.Collator('en', { sensitivity: 'base' });
const weight = (entry, name) => entry.captain === name ? 2 : entry.vice === name ? 1.5 : 1;
const value = (player, settled) => {
  if (!player) return 0;
  if (player.adjusted != null && player.adjusted !== '' && Number.isFinite(Number(player.adjusted))) return Number(player.adjusted);
  return settled ? 0 : null;
};
const bySwing = (a,b) => {
  if ((a.swing === null) !== (b.swing === null)) return a.swing === null ? 1 : -1;
  return Math.abs(b.swing ?? 0) - Math.abs(a.swing ?? 0) || collator.compare(a.name,b.name);
};
export function compareXis(left, right, state = 'scheduled') {
  const settled = state === 'final' || state === 'void';
  const l = new Map(left.players.map(p => [p.name,p]));
  const r = new Map(right.players.map(p => [p.name,p]));
  const groups = { distinct: [], captaincy: [], same: [] };
  let leftTotal=0, rightTotal=0, hasRecorded=false;
  for (const name of new Set([...l.keys(),...r.keys()])) {
    const a=l.get(name), b=r.get(name), aWeight=a?weight(left,name):null, bWeight=b?weight(right,name):null;
    const aPoints = state === 'void' ? 0 : value(a,settled), bPoints = state === 'void' ? 0 : value(b,settled);
    const group = !a || !b ? 'distinct' : aWeight !== bWeight ? 'captaincy' : 'same';
    const swing = group === 'same' ? 0 : aPoints === null || bPoints === null ? null : aPoints-bPoints;
    groups[group].push({name,role:(a??b).role,side:(a??b).side,aWeight,bWeight,aPoints,bPoints,swing});
    leftTotal += aPoints ?? 0;
    rightTotal += bPoints ?? 0;
    if ((a && aPoints !== null) || (b && bPoints !== null)) hasRecorded=true;
  }
  groups.distinct.sort(bySwing);
  groups.captaincy.sort(bySwing);
  groups.same.sort((a,b)=>collator.compare(a.name,b.name));
  return {...groups,leftTotal,rightTotal,hasRecorded};
}

export function rankPlayerPoints(roster, entry, state) {
  const picked = new Set(entry?.players ?? []);
  let rows = roster.map(p => {
    const raw = p.points == null || p.points === '' ? null : Number(p.points);
    const points = state === 'void' ? null : Number.isFinite(raw) ? raw : state === 'final' ? 0 : null;
    const mine = picked.has(p.player);
    const multiplier = mine ? weight(entry,p.player) : 1;
    return {...p,points,mine,multiplier,adjusted:mine && points !== null ? points*multiplier : null};
  });
  rows.sort((a,b)=>{
    if ((a.points===null)!==(b.points===null)) return a.points===null?1:-1;
    return (b.points??0)-(a.points??0)||collator.compare(a.player,b.player);
  });
  let rank=0,previous=null;
  return rows.map((p,i)=>{
    if (p.points===null) return {...p,rank:null};
    if (p.points!==previous)rank=i+1;
    previous=p.points;
    return {...p,rank};
  });
}
