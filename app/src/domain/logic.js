/* Türetilmiş veriler: dönem hesabı, hatırlatmalar, raporlar, arama. */

import { t } from './i18n.js';
import { depositRefund, rentAtStart } from './deposit.js';
import { S, ui, STEPS, isCommercial } from './state.js';
import { stopajRate } from './tax.js';
import { t0, iso, add, addM, mkey, between, daysTo, parse, fmt, fmtFull, monthName, monthYear, tl, match } from './util.js';

export function P(id){ return S.props[id]; }
export function role(){ return ui.role; }

/* Alıcılar t()'yi her okumada çağırır (getter): modül yüklenirken değil, dil belirlendikten sonra çevrilir. */
export const ST = {
  get approved(){ return [t('Ödendi'),'ok']; },
  get review(){ return [t('Onay bekliyor'),'wait']; },
  get partial(){ return [t('Kısmi ödeme'),'wait']; },
  get rejected(){ return [t('Dekont reddedildi'),'bad']; },
  get pending(){ return [t('Bekliyor'),'']; },
  get late(){ return [t('Gecikti'),'bad']; }
};

export function chip(st){
  const s = ST[st] || ST.pending;
  return '<span class="chip '+s[1]+'">'+s[0]+'</span>';
}

/** Bir ayın ödeme durumu; kayıt yoksa vadeye göre bekliyor/gecikti. */
export function statusOf(p, key){
  const rec = p.pay[key];
  if (rec) return rec.status;
  return t0() > dueDate(p, key) ? 'late' : 'pending';
}

/** Vade günü. Sözleşmenin ilk ayında vade, sözleşme başlangıcından önceye düşmez
    (ayın 25'inde başlayan sözleşme için 5'i vadeli ilk kira, başlangıçta gecikmiş görünmez). */
export function dueDate(p, key){
  const d = parse(key+'-01');
  let due = new Date(d.getFullYear(), d.getMonth(), p.dueDay);
  if (p.startDate){
    const s = parse(p.startDate);
    if (mkey(s) === key && s > due) due = s;
  }
  return due;
}

/**
 * Odaklanılacak dönem: sözleşme başından bu yana kapanmamış ilk ay,
 * hepsi kapalıysa gelecek ay. Böylece geçmiş bir gecikme gözden kaçmaz.
 */
export function period(p){
  const today = t0(), cur = mkey(today);
  // Sözleşme başından tara; çok eski kayıtlarda 24 ayla sınırla.
  const start = p.startDate ? parse(p.startDate) : addM(today, -11);
  let cursor = new Date(Math.max(start.getTime(), addM(today, -24).getTime()));
  cursor = new Date(cursor.getFullYear(), cursor.getMonth(), 1);

  while (mkey(cursor) <= cur){
    const key = mkey(cursor);
    const st = statusOf(p, key);
    if (st !== 'approved'){
      return { key, due: dueDate(p, key), status: st, rec: p.pay[key] };
    }
    cursor = addM(cursor, 1);
  }
  const nx = addM(new Date(today.getFullYear(), today.getMonth(), 1), 1), nk = mkey(nx);
  return { key: nk, due: dueDate(p, nk), status: statusOf(p, nk), rec: p.pay[nk] };
}

/**
 * Belirli bir ay (YYYY-MM) ya da tarih (YYYY-MM-DD) için geçerli kira.
 * Kira tutarı geçmişinden okunur; yenilemeden sonra yeni tutar kendiliğinden devreye girer.
 */
export function rentAt(p, when){
  const hist = (p.rentHistory || []).slice().sort((a, b) => a.from < b.from ? -1 : 1);
  if (!hist.length) return p.rent;
  // Ay anahtarı verilmişse o ayın vade gününe bakılır.
  const date = String(when).length === 7 ? when + '-' + String(p.dueDay).padStart(2, '0') : String(when);
  let amount = hist[0].amount;
  for (const h of hist) if (h.from <= date) amount = h.amount;
  return amount;
}

/**
 * Kiracının o ay mülk sahibine ödeyeceği tutar. Kiracı stopaj kesiyorsa
 * sözleşmedeki brüt kiradan stopaj düşülür; stopajı kiracı vergi dairesine öder.
 */
export function expectedAt(p, key){
  const gross = rentAt(p, key);
  return p.stopaj ? Math.round(gross * (1 - stopajRate(String(key).slice(0, 4)))) : gross;
}

/** Ödenen net tutarın brüt karşılığı ve kesilen stopaj. */
export function grossOf(p, key, net){
  if (!p.stopaj) return { gross:net, withheld:0 };
  const gross = Math.round(net / (1 - stopajRate(String(key).slice(0, 4))));
  return { gross, withheld: gross - net };
}

/* ---- Aidat (tahakkuk kalemi) ------------------------------------
   Kira ile aynı ay anahtarı, ayrı kayıt (p.aidatPay). Aidat ay içinde ödenir: vade ayın son günüdür.
   Aidatı kiracı ödüyorsa kiracı dekont yükler, mülk sahibi onaylar; mülk sahibi ödüyorsa kendisi işaretler. */

/** Kalem haritası: 'kira' → p.pay, 'aidat' → p.aidatPay. */
export function payMap(p, kind){
  if (kind !== 'aidat') return p.pay;
  if (!p.aidatPay) p.aidatPay = {};
  return p.aidatPay;
}
export const aidatOn = (p) => !!p && Number(p.aidat) > 0;
export const aidatByTenant = (p) => aidatOn(p) && (p.aidatPayer || 'Kiracı') === 'Kiracı';
export function aidatDue(p, key){
  const d = parse(key + '-01');
  return new Date(d.getFullYear(), d.getMonth() + 1, 0);
}
export function aidatStatus(p, key){
  const rec = (p.aidatPay || {})[key];
  if (rec) return rec.status;
  return t0() > aidatDue(p, key) ? 'late' : 'pending';
}
/** Son n ay (yeniden eskiye), sözleşme başından önceye gitmez. */
export function aidatMonths(p, n = 6){
  const today = t0(), out = [];
  const start = p.startDate ? mkey(parse(p.startDate)) : '';
  for (let i = 0; i < n; i++){
    const key = mkey(addM(new Date(today.getFullYear(), today.getMonth(), 1), -i));
    if (start && key < start) break;
    out.push({ key, status: aidatStatus(p, key), rec: (p.aidatPay || {})[key] || null });
  }
  return out;
}
/** Ödeme yolu adları (bugün dekont; sanal POS geldiğinde "pos"). */
export const METHOD = { dekont:'Dekont', havale:'Havale / EFT', nakit:'Nakit', pos:'Kartla ödeme' };
/** Kalemin o ayki beklenen tutarı. */
export const dueOf = (p, kind, key) => (kind === 'aidat' ? Number(p.aidat) || 0 : expectedAt(p, key));
export const statusFor = (p, kind, key) => (kind === 'aidat' ? aidatStatus(p, key) : statusOf(p, key));

/** Kısmi ödemede kalan bakiye. */
export function remaining(p, key){
  const rec = p.pay[key];
  if (!rec || rec.status !== 'partial') return 0;
  return Math.max(0, expectedAt(p, key) - (Number(rec.amount) || 0));
}

/**
 * Ödenmemiş kira: sözleşme başından bugüne vadesi geçmiş ve kapanmamış aylar.
 * Çıkışta depozitodan düşülecek kalemi önermek için kullanılır.
 */
export function unpaid(p){
  const today = t0(), cur = mkey(today);
  let c = parse(p.startDate);
  c = new Date(c.getFullYear(), c.getMonth(), 1);
  const months = [];
  let total = 0;
  while (mkey(c) <= cur){
    const key = mkey(c);
    const st = statusOf(p, key);
    let owed = 0;
    if (st === 'late' || st === 'rejected') owed = expectedAt(p, key);
    else if (st === 'partial') owed = remaining(p, key);
    if (owed > 0){ months.push({ key, owed }); total += owed; }
    c = addM(c, 1);
  }
  return { total, months };
}

/**
 * Sözleşme süresi dolmuşsa bir yıl uzatır (konut kirasında sözleşme
 * kendiliğinden yenilenir) ve güncel kirayı geçmişten yeniden okur.
 * Değişiklik olduysa true döner.
 */
export function normalize(p){
  let changed = false;
  const today = iso(t0());
  while (p.contractEnd < today){
    const d = parse(p.contractEnd);
    p.contractEnd = iso(new Date(d.getFullYear() + 1, d.getMonth(), d.getDate()));
    if (p.renewal) p.renewal = null;
    changed = true;
  }
  const r = rentAt(p, today);
  if (r !== p.rent){ p.rent = r; changed = true; }
  return changed;
}

export function normalizeAll(){
  let changed = false;
  Object.values(S.props).forEach(p => { if (normalize(p)) changed = true; });
  return changed;
}

/* ---- kiracılar ---- */

export function tenantsLabel(p){
  const names = (p.tenants || []).map(x => x.name);
  if (!names.length) return t('Kiracı yok');
  if (names.length === 1) return names[0];
  return names.slice(0, -1).join(', ') + ' ' + t('ve') + ' ' + names[names.length - 1];
}

/** Demo'da kiracı görünümü evin ilk kiracısı olarak açılır; gerçek hesapta oturum sahibidir. */
export function meTenant(p){
  const id = ui.meTenant && p.tenants.some(x => x.id === ui.meTenant) ? ui.meTenant : p.tenants[0]?.id;
  return p.tenants.find(x => x.id === id) || null;
}

export function senderName(p, m){
  if (m.from === 'landlord') return p.landlord.name;
  if (m.from === 'system') return t('Sistem');
  return (p.tenants.find(x => x.id === m.by) || p.tenants[0] || { name:'Kiracı' }).name;
}

/* ---- giderler ---- */

export function expensesIn(p, year){
  return (p.expenses || []).filter(e => String(e.date).startsWith(String(year)));
}
export function sum(list, f = x => x.amount){ return list.reduce((a, x) => a + (Number(f(x)) || 0), 0); }

/* ---- çıkış ve depozito ---- */

/** Çıkış hesabı (domain/deposit.js): yöntem çıkış kaydında (moveOut.method). Yöntemi olmayan eski çıkışlar "aynen iade" sayılır
    (onaylanmış tutar değişmesin); yeni çıkışlar kira adedi yöntemiyle başlar. Teminat mektubunda tutar güncellenmez. */
export function moveOutSummary(p){
  const mo = p.moveOut;
  const deducted = mo ? sum(mo.deductions || []) : 0;
  const deposit = Number(p.deposit) || 0;
  const letter = p.depositKind === 'Teminat mektubu';
  const rentStart = mo && Number(mo.rentStart) > 0 ? Number(mo.rentStart) : rentAtStart(p);
  const r = depositRefund({ deposit, rentStart, rentNow: rentAt(p, (mo && mo.date) || iso(t0())), method: letter ? 'aynen' : ((mo && mo.method) || 'aynen'),
    interest: mo ? mo.interest : 0, deductions: deducted });
  return { ...r, deposit, deducted, rentStart, rentNow: rentAt(p, (mo && mo.date) || iso(t0())), letter };
}

export function openReqs(p){ return p.requests.filter(r => r.status < 3); }
export function newReqs(p){ return p.requests.filter(r => r.status === 0); }

export function otherPerson(p){
  if (ui.role === 'tenant') return p.landlord;
  return { name: tenantsLabel(p), phone: p.tenants[0]?.phone || '' };
}
export function otherLabel(){ return ui.role === 'tenant' ? t('Mülk sahibi') : t('Kiracı'); }

/** Kiracı tarafının görünen adı: şirketse unvan, değilse kişiler. */
export function lesseeLabel(p){ return p.company && p.company.name ? p.company.name : tenantsLabel(p); }

/** Bu ayın tahsilat tablosu — portföy kartındaki oranın kaynağı. */
export function monthCollection(){
  const key = mkey(t0());
  let expected = 0, collected = 0, waiting = 0, late = 0;
  S.order.forEach(id => {
    const p = P(id);
    const due = expectedAt(p, key);
    expected += due;
    const rec = p.pay[key];
    const st = statusOf(p, key);
    if (st === 'approved') collected += Number(rec?.amount) || due;
    else if (st === 'partial'){ collected += Number(rec?.amount) || 0; waiting += remaining(p, key); }
    else if (st === 'review') waiting += Number(rec?.amount) || due;
    else if (st === 'late' || st === 'rejected') late += due;
  });
  return { key, expected, collected, waiting, late, pct: expected ? collected/expected : 0 };
}

export function yearIncome(){
  const y = String(new Date().getFullYear());
  const per = {};
  let total = 0;
  S.order.forEach(id => {
    const p = P(id);
    let s = 0;
    Object.keys(p.pay).forEach(k => {
      const rec = p.pay[k];
      if (incomeYear(k, rec) === y && (rec.status === 'approved' || rec.status === 'partial')) s += Number(rec.amount) || 0;
    });
    per[id] = s;
    total += s;
  });
  return { per, total, year:y };
}

/**
 * Kira tahsilatının vergi yılı (GVK md. 72, tahsil esası): kira tahsil edildiği yılın geliridir; ait olduğu yıldan sonra
 * ödenen kira (ör. Aralık kirası Ocak'ta) ödendiği yıla yazılır. Gelecek yıla ait peşin kira ise ait olduğu yılın geliridir.
 * Ödeme tarihi yoksa (eski kayıt) ait olduğu ay esas alınır.
 */
export function incomeYear(key, rec){
  const due = String(key).slice(0, 4);
  const paid = /^\d{4}-/.test(String(rec?.date || '')) ? String(rec.date).slice(0, 4) : '';
  return paid && paid > due ? paid : due;
}

/**
 * Yıl bazında tahsilat, gider ve net — rapor ve vergi tahmini için.
 * received: hesaba geçen; gross: stopaj dahil brüt kira; withheld: kiracının kestiği stopaj.
 * Net getiri hesaba geçenden değil brütten hesaplanır: stopaj mülk sahibinin vergisidir.
 */
export function yearNumbers(year, ids = S.order){
  const y = String(year);
  const rows = ids.map(id => {
    const p = P(id);
    let received = 0, gross = 0, withheld = 0;
    Object.keys(p.pay).forEach(k => {
      const rec = p.pay[k];
      if (incomeYear(k, rec) !== y || !(rec.status === 'approved' || rec.status === 'partial')) return;
      const amount = Number(rec.amount) || 0;
      const g = grossOf(p, k, amount);
      received += amount; gross += g.gross; withheld += g.withheld;
    });
    const exp = sum(expensesIn(p, y));
    const net = gross - exp;
    // Vergi grubu: konut / stopajlı işyeri / stopajsız işyeri.
    const group = !isCommercial(p) ? 'konut' : p.stopaj ? 'stopajli' : 'diger';
    return { id, name:p.name, type:p.type, group, received, gross, withheld, exp, net, value:p.value, yieldPct: p.value ? net / p.value : null };
  });
  const groups = {};
  ['konut','stopajli','diger'].forEach(g => {
    const rs = rows.filter(r => r.group === g);
    groups[g] = { gross: sum(rs, r => r.gross), withheld: sum(rs, r => r.withheld), exp: sum(rs, r => r.exp) };
  });
  return {
    year: y, rows, groups,
    received: sum(rows, r => r.received),
    gross: sum(rows, r => r.gross),
    withheld: sum(rows, r => r.withheld),
    exp: sum(rows, r => r.exp),
    net: sum(rows, r => r.net)
  };
}

/** Bir mülkün yıl içindeki ay ay beklenen kira, tahsilat ve gideri (rapor tablosu). */
export function monthlyBreakdown(p, year){
  const y = String(year);
  const from = String(p.startDate || '').slice(0, 7), to = String(p.contractEnd || '').slice(0, 7);
  return Array.from({ length: 12 }, (_, i) => {
    const key = y + '-' + String(i + 1).padStart(2, '0');
    const inLease = (!from || key >= from) && (!to || key <= to);
    const rec = p.pay[key];
    const collected = rec && (rec.status === 'approved' || rec.status === 'partial') ? Number(rec.amount) || 0 : 0;
    const exp = sum((p.expenses || []).filter(e => String(e.date).startsWith(key)), e => e.amount);
    return { key, expected: inLease ? expectedAt(p, key) : 0, collected, exp, status: inLease ? statusOf(p, key) : null };
  });
}

/** Yıl içindeki giderler kategoriye göre, büyükten küçüğe. */
export function expensesByCat(p, year){
  const by = {};
  expensesIn(p, String(year)).forEach(e => { by[e.cat] = (by[e.cat] || 0) + (Number(e.amount) || 0); });
  return Object.entries(by).map(([cat, amount]) => ({ cat, amount })).sort((a, b) => b.amount - a.amount);
}

/** Kayıtlarda geçen yıllar (ödeme ya da gider), yeniden eskiye. */
export function dataYears(ids = S.order){
  const ys = new Set([String(new Date().getFullYear())]);
  ids.forEach(id => {
    const p = P(id);
    Object.keys(p.pay).forEach(k => ys.add(incomeYear(k, p.pay[k])));
    (p.expenses || []).forEach(e => ys.add(String(e.date).slice(0, 4)));
  });
  return [...ys].sort().reverse();
}

/** Takvim: bir ayın kira vadesi (sözleşme dışındaki aylar boş). */
export function rentDuesIn(p, key){
  const from = String(p.startDate || '').slice(0, 7), to = String(p.contractEnd || '').slice(0, 7);
  if ((from && key < from) || (to && key > to)) return [];
  const due = dueDate(p, key), st = statusOf(p, key);
  return [{
    kind:'pay', date: iso(due), title: monthYear(key) + ' ' + t('kirası'),
    sub: (ST[st] || ST.pending)[0] + ' · ' + tl(expectedAt(p, key)),
    go:'/'+(ui.role==='tenant' ? 'kiraci/odemeler' : 'mulk-sahibi/mulk/'+p.id+'/odeme'),
    status: st
  }];
}

/** Ev bazlı yaklaşan işler — hem gündem listesinde hem takvimde kullanılır. */
export function agendaItems(p){
  const items = [];
  openReqs(p).forEach(r => items.push({
    kind:'req', date:r.date, title:r.title, sub:t(r.cat)+' · '+t(STEPS[r.status]),
    go:'/'+(ui.role==='tenant' ? 'kiraci/talepler/'+r.id : 'mulk-sahibi/mulk/'+p.id+'/talep?req='+r.id),
    chip:t('Talep'), cls:'acc'
  }));
  const per = period(p);
  if (per.status !== 'approved') items.push({
    kind:'pay', date: iso(per.due), title: monthYear(per.key)+(' '+t('kirası')), sub: t('Vade {date}', { date:fmtFull(per.due) }),
    go:'/'+(ui.role==='tenant' ? 'kiraci/odemeler' : 'mulk-sahibi/mulk/'+p.id+'/odeme'),
    chip: between(t0(), per.due) + (' '+t('gün')), days: between(t0(), per.due)
  });
  items.push({
    kind:'contract', date:p.contractEnd, title:t('Sözleşme yenileme'), sub: fmtFull(parse(p.contractEnd)),
    go:'/'+(ui.role==='tenant' ? 'kiraci/odemeler' : 'mulk-sahibi/mulk/'+p.id+'/odeme'),
    chip: t('{n} gün', { n:daysTo(p.contractEnd) }), days: daysTo(p.contractEnd)
  });
  if (p.dask) items.push({
    kind:'dask', date:p.dask, title:t('DASK poliçesi'), sub: t('Bitiş {date}', { date:fmtFull(parse(p.dask)) }),
    go:'/'+(ui.role==='tenant' ? 'kiraci/belgeler' : 'mulk-sahibi/mulk/'+p.id+'/belge'),
    chip: t('{n} gün', { n:daysTo(p.dask) }), days: daysTo(p.dask)
  });
  if (p.moveOut && !p.moveOut.refunded){
    const done = p.moveOut.tenantOk && p.moveOut.landlordOk;
    items.push({
      kind:'moveout', date:p.moveOut.date || null, title:t('Çıkış ve depozito iadesi'),
      sub: done ? t('İki taraf onayladı · iade bekleniyor') : t('Onay bekleniyor'),
      go: ui.role === 'tenant' ? '/kiraci/belgeler/cikis' : '/mulk-sahibi/mulk/'+p.id+'/cikis',
      chip: p.moveOut.date ? t('{n} gün', { n:daysTo(p.moveOut.date) }) : t('Süreçte'),
      days: p.moveOut.date ? daysTo(p.moveOut.date) : null, cls:'acc'
    });
  }
  p.docs.forEach(d => {
    // DASK poliçesinin bitişi yukarıdaki DASK satırında zaten var.
    if (!d.until || d.cat === 'DASK poliçesi') return;
    items.push({
      kind: d.cat === 'Tahliye taahhütnamesi' ? 'eviction' : 'doc', date:d.until, title:t(d.cat),
      sub: d.cat === 'Tahliye taahhütnamesi' ? t('Tahliye {date}', { date:fmtFull(parse(d.until)) }) : t('Bitiş {date}', { date:fmtFull(parse(d.until)) }),
      go:'/'+(ui.role==='tenant' ? 'kiraci/belgeler' : 'mulk-sahibi/mulk/'+p.id+'/belge'),
      chip: t('{n} gün', { n:daysTo(d.until) }), days: daysTo(d.until)
    });
  });
  return items;
}

/** Ayarlardaki eşiklere göre öne çıkan hatırlatmalar. */
export function reminders(){
  const out = [], s = S.settings;
  const ids = ui.role === 'tenant' ? [S.myHome].filter(Boolean) : S.order;

  ids.forEach(id => {
    const p = P(id);
    const per = period(p);
    const dd = between(t0(), per.due);
    const pre = ui.role === 'landlord' ? p.name + ': ' : '';
    const payGo = ui.role === 'tenant' ? '/kiraci/odemeler' : '/mulk-sahibi/mulk/'+id+'/odeme';
    const docGo = ui.role === 'tenant' ? '/kiraci/belgeler' : '/mulk-sahibi/mulk/'+id+'/belge';

    if (ui.role === 'tenant'){
      if (s.remindRent !== false && per.status === 'pending' && dd <= s.rentDays)
        out.push({ t:t('Kira günü yaklaşıyor'), b: dd === 0
          ? t('{month} kirası bugün ödenmeli.', { month: monthYear(per.key) })
          : t('{month} kirası {n} gün sonra ödenmeli.', { month: monthYear(per.key), n: dd }), go:payGo, w:1 });
      if (s.lateNotice !== false && per.status === 'late')
        out.push({ t:t('Kira gecikti'), b: t('{month} kirası için dekont yüklenmedi ({n} gün).', { month: monthYear(per.key), n: -dd }), go:payGo, w:2 });
      if (per.status === 'partial')
        out.push({ t:t('Kısmi ödeme'), b: t('{month} için {amount} bakiye görünüyor.', { month: monthYear(per.key), amount: tl(remaining(p, per.key)) }), go:payGo, w:2 });
      if (per.status === 'rejected')
        out.push({ t:t('Dekont reddedildi'), b:(per.rec?.rejectReason || t('Mülk sahibi dekontu onaylamadı.')), go:payGo, w:2 });
      if (p.renewal && p.renewal.status === 'sent')
        out.push({ t:t('Yenileme teklifi bekliyor'), b: tl(p.renewal.amount)+(' '+t('önerildi; yanıtını bekliyor.')), go:payGo, w:2 });
    } else {
      if (per.status === 'review')
        out.push({ t:pre+t('dekont onayı bekliyor'), b: monthYear(per.key)+(' '+t('kirası için dekont yüklendi.')), go:payGo, w:2 });
      if (per.status === 'partial')
        out.push({ t:pre+t('kısmi ödeme'), b: t('{month} için {amount} eksik.', { month: monthYear(per.key), amount: tl(remaining(p, per.key)) }), go:payGo, w:2 });
      if (s.lateNotice !== false && per.status === 'late')
        out.push({ t:pre+t('kira gecikti'), b: t('{month} kirası {n} gündür ödenmedi.', { month: monthYear(per.key), n: -dd }), go:payGo, w:2 });
      if (newReqs(p).length)
        out.push({ t:pre+t('yeni talep'), b: t('{n} talep yanıt bekliyor.', { n: newReqs(p).length }), go:'/mulk-sahibi/mulk/'+id+'/talep', w:1 });
      if (s.remindIns !== false && p.dask && daysTo(p.dask) <= s.insDays)
        out.push({ t:pre+t('DASK yenileme'), b: t('Poliçe {date} tarihinde bitiyor.', { date: fmtFull(parse(p.dask)) }), go:docGo, w:2 });
    }

    // Aidat: geçen ay kapanmadıysa ödeyene, kiracının yüklediği dekont onay bekliyorsa mülk sahibine.
    if (aidatOn(p)){
      const prevKey = mkey(addM(new Date(t0().getFullYear(), t0().getMonth(), 1), -1));
      const ast = aidatStatus(p, prevKey), mine = ui.role === 'tenant' ? aidatByTenant(p) : !aidatByTenant(p);
      if (mine && s.lateNotice !== false && (ast === 'late' || ast === 'rejected'))
        out.push({ t: pre ? pre+t('aidat ödenmedi') : t('Aidat ödenmedi'), b: t('{month} aidatı kaydedilmedi.', { month: monthYear(prevKey) }), go:payGo, w:1 });
      const waiting = ui.role === 'landlord' && aidatByTenant(p) ? Object.keys(p.aidatPay || {}).filter(k => p.aidatPay[k].status === 'review') : [];
      if (waiting.length)
        out.push({ t:pre+t('aidat dekontu onay bekliyor'), b: waiting.map(k => monthYear(k)).join(', '), go:payGo, w:2 });
    }

    const rd = daysTo(p.contractEnd);
    if (s.remindRenew !== false && rd <= s.renewDays && !(p.renewal && p.renewal.status === 'accepted'))
      out.push({ t:pre+t('sözleşme yenileme'), b: fmtFull(parse(p.contractEnd))+' · '+t('{n} gün kaldı', { n:rd }), go:payGo, w: rd <= 30 ? 2 : 1 });

    p.docs.forEach(d => {
      if (s.remindEvict !== false && d.until && d.cat === 'Tahliye taahhütnamesi' && daysTo(d.until) <= s.evictDays)
        out.push({ t:pre+t('tahliye tarihi yaklaşıyor'), b:(t('Taahhütnamedeki tarih:')+' ')+fmtFull(parse(d.until)), go:docGo, w:1 });
    });

    if (p.moveOut && !p.moveOut.refunded){
      const mine = ui.role === 'tenant' ? p.moveOut.tenantOk : p.moveOut.landlordOk;
      const both = p.moveOut.tenantOk && p.moveOut.landlordOk;
      const go = ui.role === 'tenant' ? '/kiraci/belgeler/cikis' : '/mulk-sahibi/mulk/'+id+'/cikis';
      if (!mine) out.push({ t:pre+t('çıkış tutanağı onayını bekliyor'), b:t('Kesintileri inceleyip onayla.'), go, w:2 });
      else if (both && ui.role === 'landlord') out.push({ t:pre+t('depozito iadesi'), b: t('{amount} iade edilecek.', { amount: tl(moveOutSummary(p).refund) }), go, w:2 });
    }
    // Aşama 2a: iade yapıldı, son adım "Kiracılığı bitir" (mülk ekranındaki çıkış rehberinde).
    if (p.moveOut && p.moveOut.refunded && ui.role === 'landlord')
      out.push({ t:pre+t('kiracılığı bitir'), b:t('İade yapıldı. Son adım: dönemi kapat, mülk yeni kiracı için hazırlansın.'), go:'/mulk-sahibi/mulk/'+id, w:2 });

    if (!(p.inspect.tenantOk && p.inspect.landlordOk))
      out.push({ t:pre+t('tutanak onayı eksik'), b:t('Giriş tutanağını iki taraf da onaylamalı.'),
        go: ui.role === 'tenant' ? '/kiraci/belgeler/tutanak' : '/mulk-sahibi/mulk/'+id+'/tutanak', w:1 });
  });

  return out.sort((a,b) => b.w - a.w);
}

/** Mesaj bu oturumdaki kişiden mi? (aynı evdeki diğer kiracının mesajı "benim" sayılmaz) */
export function isMineMsg(p, m){
  return m.from === ui.role && (ui.role !== 'tenant' || !m.by || m.by === meTenant(p)?.id);
}

const OPENED = Date.now();
/** Yazışmanın en son okunduğu an; hiç okunmadıysa uygulamanın açıldığı an. */
export const readAt = (pid) => (S.reads || {})[pid] ?? OPENED;

/** Bir mülkün okunmamış mesaj sayısı. */
export function unreadIn(p){
  if (!p) return 0;
  const since = readAt(p.id);
  return (p.msgs || []).filter(m => m.from !== 'system' && Number(m.at) > since && !isMineMsg(p, m)).length;
}

/** Tüm okunmamış mesajlar; filtre ekip üyesinin mesaj görebildiği mülkleri seçer. */
export function unreadMessages(allowed = () => true){
  const ids = ui.role === 'tenant' ? [S.myHome].filter(Boolean) : S.order.filter(id => allowed(id, 'message'));
  return ids.reduce((n, id) => n + unreadIn(P(id)), 0);
}

export function unreadCount(){
  return reminders().length + S.inbox.filter(x => !x.read).length;
}

/** Rol bazlı genel arama: evler, talepler, belgeler, mesajlar. */
export function search(q){
  if (!q || q.trim().length < 2) return [];
  const ids = ui.role === 'tenant' ? [S.myHome].filter(Boolean) : S.order;
  const out = [];

  ids.forEach(id => {
    const p = P(id);
    const base = ui.role === 'tenant' ? '/kiraci' : '/mulk-sahibi/mulk/'+id;

    if (ui.role === 'landlord' && (match(p.name, q) || match(p.addr, q) || p.tenants.some(x => match(x.name, q))))
      out.push({ icon:'home', title:p.name, sub:p.addr, go:'/mulk-sahibi/mulk/'+id });

    p.requests.forEach(r => {
      if (match(r.title, q) || match(r.desc, q) || match(r.cat, q))
        out.push({ icon:'wrench', title:r.title, sub:p.name+' · '+t(r.cat)+' · '+t(STEPS[r.status]),
          go: ui.role === 'tenant' ? '/kiraci/talepler/'+r.id : base+'/talep?req='+r.id });
    });

    p.docs.forEach(d => {
      if (match(d.name, q) || match(d.cat, q))
        out.push({ icon:'doc', title:d.name, sub:p.name+' · '+t(d.cat), go: base+(ui.role==='tenant'?'/belgeler':'/belge') });
    });

    if (ui.role === 'landlord') (p.expenses || []).forEach(e => {
      if (match(e.note, q) || match(e.cat, q))
        out.push({ icon:'chart', title:t(e.cat)+' · '+tl(e.amount), sub:p.name+(e.note ? ' · '+e.note : ''), go: base+'/gider' });
    });

    p.msgs.forEach(m => {
      if (match(m.text, q))
        out.push({ icon:'chat', title:m.text.slice(0,60), sub:p.name+' · '+t('mesaj'),
          go: ui.role === 'tenant' ? '/kiraci/mesajlar' : base+'/mesaj' });
    });
  });

  return out.slice(0, 24);
}
