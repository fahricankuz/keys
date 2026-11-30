/* Doldurulan belge formları: kira artış bildirimi, genel kurul çağrı mektubu, karar defteri sayfası.

   Belge kısa ve nötr bir iskelettir: kullanıcının girdiği bilgileri düzenli bir sayfaya koyar. Hukuki madde, süre ya da yöntem kuralı
   YAZMAZ; uygulama hesapladığı değeri belgeye kesin diye koymaz (TÜFE yalnız ekranda "öneri" olarak gösterilir, belgeye kullanıcının
   onayladığı değer girer). Belge oluşturulmadan önce kişi bilgilerin doğruluğundan ve yasal uygunluktan kendisinin sorumlu olduğunu onaylar;
   aynı uyarı belgenin altında yazar. Belge kullanıcının cihazında üretilir, sunucuya kayıt gitmez.
   Giriş tutanağıyla aynı yol: yeni pencerede açılır, "PDF olarak kaydet" ile PDF olur; belgede betik yoktur (içerik güvenliği kuralı). */

import { t, locale } from './i18n.js';
import { tl } from './util.js';

const C = { tugla: '#C8302E', krem: '#FAF5F0', kart: '#FFFDFB', baca: '#1D1A19', kahve: '#5C4F4A', duman: '#8A807A', kil: '#E8DDD5', bal: '#8A5A00', balBg: '#FBEFD2' };
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
/** Çok satırlı metin: kaçışlanır, satır sonları korunur. */
const lines = (s) => String(s ?? '').split(/\r?\n/).map((x) => x.trim()).filter(Boolean);
const loc = () => (locale() === 'en-GB' ? 'en-GB' : 'tr-TR');
/** "2026-11-30" → "30 Kasım 2026"; geçersiz ya da boşsa "—". */
const day = (v) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(v || ''));
  if (!m) return '—';
  const d = new Date(Date.UTC(+m[1], +m[2] - 1, +m[3], 12));
  return isNaN(d.getTime()) ? '—' : d.toLocaleDateString(loc(), { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC' });
};
function safeOrigin(o){
  const m = /^(https?):\/\/([A-Za-z0-9.-]+)(:[0-9]{1,5})?$/.exec(String(o || '').trim().replace(/\/$/, ''));
  return m ? m[1] + '://' + m[2] + (m[3] || '') : '';
}
const num = (v) => { const n = Number(String(v ?? '').replace(',', '.')); return isFinite(n) && String(v ?? '').trim() !== '' ? n : null; };
const pct = (n) => (n == null ? '—' : loc() === 'en-GB' ? n.toLocaleString(loc(), { maximumFractionDigits: 2 }) + '%' : '%' + n.toLocaleString(loc(), { maximumFractionDigits: 2 }));

/** Belge türleri ve alanları. Metinler okunurken çevrilir (modül yüklenirken t() çağrılmaz). */
export const FORM_KINDS = ['artis', 'cagri', 'karar'];
export function formDef(kind){
  const yontem = () => [t('Elden imza karşılığı'), t('Noter aracılığıyla'), t('Taahhütlü mektup'), t('E-posta'), t('Diğer')];
  const defs = {
    artis: {
      title: t('Kira bedeli artış bildirimi'), button: t('Bildirim belgesi hazırla'),
      fields: [
        { k: 'property', label: t('Mülk / adres'), req: true },
        { k: 'landlord', label: t('Mülk sahibi (ad soyad ya da unvan)'), req: true },
        { k: 'tenant', label: t('Kiracı (ad soyad ya da unvan)'), req: true },
        { k: 'rent', label: t('Mevcut kira (₺)'), type: 'money', req: true },
        { k: 'rate', label: t('Artış oranı (%)'), type: 'percent', req: true },
        { k: 'newRent', label: t('Yeni kira (₺)'), type: 'money', req: true, hint: t('Orana göre hesaplanır; istersen değiştir. Belgeye bu tutar yazılır.') },
        { k: 'effective', label: t('Yeni kiranın geçerli olacağı tarih'), type: 'date', req: true },
        { k: 'method', label: t('Bildirim yöntemi'), type: 'choice', options: yontem, req: true },
        { k: 'date', label: t('Belge tarihi'), type: 'date', req: true },
        { k: 'note', label: t('Ek not (isteğe bağlı)'), type: 'area' }
      ]
    },
    cagri: {
      title: t('Genel kurul çağrı mektubu'), button: t('Çağrı mektubu hazırla'),
      fields: [
        { k: 'org', label: t('Site / bina adı'), req: true },
        { k: 'kind', label: t('Toplantı türü'), type: 'choice', options: () => [t('Olağan genel kurul'), t('Olağanüstü genel kurul')], req: true },
        { k: 'date', label: t('Toplantı tarihi'), type: 'date', req: true },
        { k: 'time', label: t('Saat (ör. 19:00)'), req: true },
        { k: 'place', label: t('Toplantı yeri'), req: true },
        { k: 'agenda', label: t('Gündem (her satıra bir madde)'), type: 'area', req: true },
        { k: 'date2', label: t('İkinci toplantı tarihi (isteğe bağlı)'), type: 'date' },
        { k: 'time2', label: t('İkinci toplantı saati (isteğe bağlı)') },
        { k: 'method', label: t('Çağrı yöntemi'), type: 'choice', options: yontem, req: true },
        { k: 'manager', label: t('Yönetici (ad soyad)'), req: true },
        { k: 'sent', label: t('Belge tarihi'), type: 'date', req: true }
      ]
    },
    karar: {
      title: t('Karar defteri sayfası'), button: t('Karar defteri sayfası hazırla'),
      fields: [
        { k: 'org', label: t('Site / bina adı'), req: true },
        { k: 'kind', label: t('Toplantı türü'), type: 'choice', options: () => [t('Olağan genel kurul'), t('Olağanüstü genel kurul')], req: true },
        { k: 'date', label: t('Toplantı tarihi'), type: 'date', req: true },
        { k: 'place', label: t('Toplantı yeri'), req: true },
        { k: 'present', label: t('Toplantıya katılan daire sayısı (isteğe bağlı)'), type: 'number' },
        { k: 'total', label: t('Toplam daire sayısı (isteğe bağlı)'), type: 'number' },
        { k: 'decisions', label: t('Kararlar (her satıra bir karar)'), type: 'area', req: true },
        { k: 'votes', label: t('Oylama sonucu (isteğe bağlı)') },
        { k: 'chair', label: t('Toplantı başkanı (ad soyad)'), req: true },
        { k: 'clerk', label: t('Katip (ad soyad)'), req: true }
      ]
    }
  };
  return defs[kind] || null;
}

/** Zorunlu alanlar dolu mu? Eksik alanların anahtarlarını döner. */
export function missingFields(kind, v){
  const def = formDef(kind);
  if (!def) return [];
  return def.fields.filter((f) => f.req && !String(v?.[f.k] ?? '').trim()).map((f) => f.k);
}

/** Oran ve mevcut kiradan yeni kira önerisi (yalnız ekranda öneri; belgeye kullanıcının onayladığı tutar girer). */
export function suggestNewRent(rent, rate){
  const r = num(rent), p = num(rate);
  return r == null || p == null ? null : Math.round(r * (1 + p / 100));
}

/** Mevcut kira ve yeni kiradan artış oranı (%, iki ondalık). Hesaplanamazsa null. */
export function rateFromRent(rent, newRent){
  const r = num(rent), n = num(newRent);
  return r == null || n == null || r <= 0 ? null : Math.round((n / r - 1) * 10000) / 100;
}

/** Belgenin altındaki sabit uyarı. */
export const disclaimer = () => t('Bu belge, kullanıcı tarafından girilen bilgilerle düzenlenmiş bir taslaktır. anahtar hukuki danışmanlık vermez ve belgenin içeriğinden ya da yasal şartlara uygunluğundan sorumlu değildir. Bilgilerin doğruluğundan ve belgenin yasal şartlara uygunluğundan belgeyi hazırlayan kişi sorumludur.');
/** Belge oluşturmadan önce işaretlenen onay. */
export const consentText = () => t('Girdiğim bilgilerin doğruluğundan ve belgenin yasal şartlara uygunluğundan ben sorumluyum. anahtar hukuki danışmanlık vermez.');

const kv = (k, val) => `<tr><th>${esc(k)}</th><td>${esc(val || '—')}</td></tr>`;
const sigBox = (label, name = '') => `<div class="sig"><div class="sl">${esc(label)}</div><div class="sn">${esc(name)}</div><div class="line"></div><div class="fl">${esc(t('İmza'))}</div></div>`;

function body(kind, v){
  if (kind === 'artis'){
    const rent = num(v.rent), nr = num(v.newRent), rate = num(v.rate);
    return `<h1>${esc(t('Kira bedeli artış bildirimi'))}</h1>
<p class="lead">${esc(t('{landlord}, {property} adresindeki mülkün kira bedelinin {date} tarihinden itibaren aşağıdaki şekilde güncellenmesini bildirir.', { landlord: v.landlord || '—', property: v.property || '—', date: day(v.effective) }))}</p>
<table class="kv">${kv(t('Mülk sahibi'), v.landlord)}${kv(t('Kiracı'), v.tenant)}${kv(t('Mülk / adres'), v.property)}${kv(t('Mevcut kira'), rent == null ? '—' : tl(rent))}${kv(t('Artış oranı'), pct(rate))}${kv(t('Yeni kira'), nr == null ? '—' : tl(nr))}${kv(t('Yeni kiranın geçerli olacağı tarih'), day(v.effective))}${kv(t('Bildirim yöntemi'), v.method)}</table>
${lines(v.note).length ? `<h2>${esc(t('Ek not'))}</h2><p>${lines(v.note).map(esc).join('<br>')}</p>` : ''}
<div class="two">${sigBox(t('Bildirimi yapan (mülk sahibi)'), v.landlord)}${sigBox(t('Tebellüğ eden (kiracı)'), v.tenant)}</div>
<div class="when">${esc(t('Belge tarihi'))}: ${esc(day(v.date))}</div>`;
  }
  if (kind === 'cagri'){
    const ag = lines(v.agenda);
    const second = v.date2 || v.time2 ? `<tr><th>${esc(t('İkinci toplantı'))}</th><td>${esc(day(v.date2))}${v.time2 ? ' · ' + esc(v.time2) : ''}</td></tr>` : '';
    return `<h1>${esc(t('Genel kurul çağrı mektubu'))}</h1>
<p class="lead">${esc(t('Sayın kat maliki, {org} {kind} aşağıdaki gün, saat ve yerde toplanacaktır.', { org: v.org || '—', kind: String(v.kind || t('Olağan genel kurul')).toLocaleLowerCase(loc()) }))}</p>
<table class="kv">${kv(t('Site / bina'), v.org)}${kv(t('Toplantı türü'), v.kind)}${kv(t('Tarih'), day(v.date))}${kv(t('Saat'), v.time)}${kv(t('Yer'), v.place)}${second}${kv(t('Çağrı yöntemi'), v.method)}</table>
<h2>${esc(t('Gündem'))}</h2>
<ol class="ag">${ag.length ? ag.map((a) => `<li>${esc(a)}</li>`).join('') : `<li>—</li>`}</ol>
<div class="two">${sigBox(t('Yönetici'), v.manager)}<div></div></div>
<div class="when">${esc(t('Belge tarihi'))}: ${esc(day(v.sent))}</div>`;
  }
  const dec = lines(v.decisions);
  const att = num(v.present), tot = num(v.total);
  return `<h1>${esc(t('Karar defteri sayfası'))}</h1>
<table class="kv">${kv(t('Site / bina'), v.org)}${kv(t('Toplantı türü'), v.kind)}${kv(t('Toplantı tarihi'), day(v.date))}${kv(t('Toplantı yeri'), v.place)}${att != null || tot != null ? kv(t('Katılım'), (att == null ? '—' : att) + ' / ' + (tot == null ? '—' : tot) + ' ' + t('daire')) : ''}${v.votes ? kv(t('Oylama sonucu'), v.votes) : ''}</table>
<h2>${esc(t('Kararlar'))}</h2>
<table class="dec">${dec.length ? dec.map((d, i) => `<tr><td class="no">${i + 1}</td><td>${esc(d)}</td></tr>`).join('') : '<tr><td class="no">1</td><td>—</td></tr>'}</table>
<div class="two">${sigBox(t('Toplantı başkanı'), v.chair)}${sigBox(t('Katip'), v.clerk)}</div>`;
}

/** Belgenin HTML'i. v: kullanıcının girdiği değerler; o: { origin }. */
export function formDocHtml(kind, v = {}, o = {}){
  const def = formDef(kind);
  if (!def) return '';
  const origin = safeOrigin(o.origin);
  const font = (w, f) => `@font-face{font-family:Inter;font-weight:${w};font-display:swap;src:url(${origin}/fonts/${f}) format('woff2')}`;
  return `<!doctype html><html lang="${loc() === 'en-GB' ? 'en' : 'tr'}"><head><meta charset="utf-8"><title>${esc(def.title)}</title>
<style>
${font(400, 'inter-400.woff2')}${font(600, 'inter-600.woff2')}${font(700, 'inter-700.woff2')}
@font-face{font-family:InterTight;font-weight:800;font-display:swap;src:url(${origin}/fonts/intertight-800.woff2) format('woff2')}
@page{size:A4;margin:14mm}
*{box-sizing:border-box;-webkit-print-color-adjust:exact;print-color-adjust:exact}
html,body{margin:0;background:#D9D2CC;font-family:Inter,system-ui,sans-serif;color:${C.baca};font-size:12px;line-height:1.55}
.page{width:182mm;margin:12px auto;background:${C.krem};padding:0 0 8mm;box-shadow:0 2px 14px rgba(0,0,0,.18)}
.band{background:${C.baca};border-radius:14px;margin:0 8mm 8mm;padding:8mm 9mm;display:flex;align-items:center}
.band img{width:140px;height:auto;display:block}
.in{padding:0 8mm}
h1{font-family:InterTight,Inter,sans-serif;font-weight:800;font-size:22px;letter-spacing:-.015em;margin:0 0 4mm}
h2{font-size:10px;letter-spacing:.14em;text-transform:uppercase;color:${C.duman};margin:7mm 0 2.5mm;font-weight:700}
.lead{margin:0 0 5mm;font-size:13px}
table{width:100%;border-collapse:collapse;background:${C.kart};border:1px solid ${C.kil}}
table.kv th{width:36%;text-align:left;background:#F7F0E9;color:${C.kahve};font-size:11px;padding:2.6mm 3.5mm;border-top:1px solid ${C.kil};vertical-align:top}
table.kv td{padding:2.6mm 3.5mm;border-top:1px solid ${C.kil};font-weight:600;overflow-wrap:anywhere}
table.kv tr:first-child th,table.kv tr:first-child td{border-top:0}
.ag{margin:0;padding:4mm 6mm 4mm 10mm;background:${C.kart};border:1px solid ${C.kil}}.ag li{margin:1mm 0;overflow-wrap:anywhere}
table.dec td{padding:3mm 3.5mm;border-top:1px solid ${C.kil};vertical-align:top;overflow-wrap:anywhere}table.dec tr:first-child td{border-top:0}
table.dec td.no{width:10mm;font-weight:800;color:${C.tugla};text-align:center}
.two{display:grid;grid-template-columns:1fr 1fr;gap:6mm;margin-top:12mm}
.sig{break-inside:avoid}.sl{font-size:9.5px;font-weight:800;letter-spacing:.1em;text-transform:uppercase;color:${C.kahve}}.sn{font-weight:600;margin-top:1mm;min-height:5mm}
.line{border-bottom:1px solid ${C.baca};height:14mm}.fl{font-size:9px;color:${C.duman};margin-top:1mm}
.when{margin-top:7mm;color:${C.kahve}}
.note{margin:9mm 8mm 0;padding:4mm 5mm;border-radius:12px;background:${C.balBg};color:${C.bal};font-size:10px;line-height:1.55;font-weight:600;break-inside:avoid}
.foot{margin:5mm 8mm 0;color:${C.duman};font-size:9px;display:flex;justify-content:space-between}
@media print{html,body{background:${C.krem}}.page{margin:0;width:auto;box-shadow:none}}
</style></head><body>
<div class="page">
<div class="band"><img src="${esc(origin)}/marka/anahtar-logo-seffaf-beyaz.png" alt="anahtar"></div>
<div class="in">${body(kind, v)}</div>
<div class="note">${esc(disclaimer())}</div>
<div class="foot"><span>${esc(t('Hazırlanma'))}: ${esc(new Date(o.now || Date.now()).toLocaleDateString(loc(), { day: 'numeric', month: 'long', year: 'numeric' }))}</span><span>anahtar.io</span></div>
</div></body></html>`;
}

/**
 * Belgeyi yeni pencerede açar (web) ve yazdırma penceresini ("PDF olarak kaydet") çağırır. Pencere tıklama anında açılır
 * (açılır pencere engeli aşılır). Telefonda yoktur (false döner).
 */
export function openFormDoc(kind, v, { print = true } = {}){
  if (typeof window === 'undefined' || typeof window.open !== 'function') return false;
  const def = formDef(kind);
  if (!def) return false;
  const w = window.open('', '_blank');
  if (!w) return false;
  w.document.open(); w.document.write(formDocHtml(kind, v, { origin: window.location.origin })); w.document.close();
  if (print){
    const t0 = Date.now();
    const ready = () => {
      try {
        const imgs = [...w.document.images];
        if (imgs.every((i) => i.complete) || Date.now() - t0 > 8000){ w.focus(); setTimeout(() => { try { w.print(); } catch { /* kullanıcı kendisi yazdırır */ } }, 300); return; }
      } catch { return; }
      setTimeout(ready, 250);
    };
    setTimeout(ready, 400);
  }
  return true;
}
