/* Tarih, biçimlendirme ve küçük yardımcılar. */

import { randomBytes } from './random';
import { locale, t } from './i18n.js';

export const DAY = 864e5;

export function t0(){ const d = new Date(); d.setHours(0,0,0,0); return d; }
export function iso(d){ d = new Date(d); return d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0')+'-'+String(d.getDate()).padStart(2,'0'); }
export function parse(s){ const p = String(s).split('-').map(Number); return new Date(p[0], p[1]-1, p[2]||1); }
export function add(d,n){ const x = new Date(d); x.setDate(x.getDate()+n); return x; }
/** Ay ekler; hedef ayda o gün yoksa ayın son gününe yaslar (31 Ocak + 1 ay = 28/29 Şubat, 3 Mart değil). */
export function addM(d,n){
  const x = new Date(d), day = x.getDate();
  x.setDate(1);
  x.setMonth(x.getMonth()+n);
  x.setDate(Math.min(day, new Date(x.getFullYear(), x.getMonth()+1, 0).getDate()));
  return x;
}
export function mkey(d){ d = new Date(d); return d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0'); }

/* Ödeme günü 1–31; 31 "ayın son günü" demektir. Gün o ayda yoksa vade ayın son günüdür (30 → Şubat'ta 28/29).
   Sunucudaki karşılığı public.due_in(ay, gün). */
export const LAST_DAY = 31;
export const okDueDay = (v) => { const n = Number(v); return v !== '' && v != null && Number.isInteger(n) && n >= 1 && n <= LAST_DAY; };
/** Ayın (yıl, 0'dan ay) ödeme günü; gün o ayda yoksa ayın son günü. */
export function dueIn(y, m0, day){
  const last = new Date(y, m0 + 1, 0).getDate();
  return new Date(y, m0, Math.min(Math.max(1, Number(day) || 1), last));
}
/** "2026-02" + 31 → "2026-02-28". */
export function dueIso(month, day){ const [y, m] = String(month).split('-').map(Number); return iso(dueIn(y, m - 1, day)); }
/** "Her ayın 5. günü" ya da "Ayın son günü" (lower: cümle içinde küçük harfle). */
export function dueDayText(day, lower = false){
  const n = Number(day);
  const s = n === LAST_DAY ? t('Ayın son günü') : t('Her ayın {n}. günü', { n });
  return lower ? s.charAt(0).toLocaleLowerCase(locale()) + s.slice(1) : s;
}
/** Birimin ödeme günü (1–31, 31 = ay sonu). Kira, ciro ve özel: sözleşmedeki gün, yoksa kurumun kira günü. Ortak gider: birimin
    ortak gider günü, yoksa kurumun ortak gider günü (yalnız kurumun kira günü girilmişse; eski ayarda yoktu), yoksa kira günü.
    Sunucudaki site_auto_run aynı sırayı izler. Gün yoksa null (vade ay sonu). */
export function unitDueDay(u, kind = 'kira', auto = null){
  const rent = Number(u?.due_day) || Number(auto?.rent_due_day) || null;
  if (kind !== 'ortak_gider') return rent;
  return Number(u?.aidat_due_day) || (auto?.rent_due_day ? Number(auto.due_day) || null : null) || rent;
}
export function between(a,b){ return Math.round((b-a)/DAY); }
export function daysTo(s){ return between(t0(), parse(s)); }

/** Geçersiz ya da eksik tarih ekranda "Invalid Date" yerine "—" olarak görünür. */
const valid = (d) => d != null && d !== '' && !isNaN(new Date(d).getTime());
export function fmt(d){ return valid(d) ? new Date(d).toLocaleDateString(locale(),{day:'numeric',month:'long'}) : '—'; }
export function fmtFull(d){ return valid(d) ? new Date(d).toLocaleDateString(locale(),{day:'numeric',month:'long',year:'numeric'}) : '—'; }
export function monthName(k){
  const s = parse(k+'-01').toLocaleDateString(locale(),{month:'long'});
  return up(s);
}
export function monthYear(k){
  const d = parse(k+'-01');
  if (isNaN(d.getTime())) return '—';
  return up(d.toLocaleDateString(locale(),{month:'long'})) + ' ' + d.getFullYear();
}
export function up(s){ s = String(s); return s.charAt(0).toLocaleUpperCase(locale()) + s.slice(1); }
// Yüzde: Türkçede işaret önde (%4,4), İngilizcede sonda (4.4%). v zaten yüzde cinsinden.
export function percent(v, digits = 1){
  const n = Number(v).toLocaleString(locale(), { maximumFractionDigits:digits });
  return locale().startsWith('tr') ? '%' + n : n + '%';
}
/** Eksi tutar "−₺24.500" yazılır (işaret para biriminin önünde). */
export function tl(n){ const v = Math.round(Number(n)||0); return (v < 0 ? '−' : '') + '₺' + Math.abs(v).toLocaleString(locale()); }
/** Tutar alanı: kayıtlı ham değer "20000.5" → ekranda "20.000,5" (İngilizcede "20,000.5"). */
export function numShow(raw){
  const s = String(raw ?? '');
  if (!s) return '';
  const en = locale().startsWith('en');
  const [i, d] = s.split('.');
  const int = i.replace(/\D/g, '').replace(/^0+(?=\d)/, '').replace(/\B(?=(\d{3})+(?!\d))/g, en ? ',' : '.');
  return d === undefined ? int : int + (en ? '.' : ',') + d;
}
/** Yazılanı ham değere çevirir: binlik ayırıcılar atılır, ondalık "." olur, en çok 2 hane. */
export function numRaw(text, decimals = 2){
  const en = locale().startsWith('en');
  let s = String(text ?? '').split(en ? ',' : '.').join('');
  if (!en) s = s.replace(',', '.');
  s = s.replace(/[^0-9.]/g, '');
  const [i, ...rest] = s.split('.');
  if (!rest.length || !decimals) return i;
  return i + '.' + rest.join('').slice(0, decimals);
}
export function tm(ts){ return valid(ts) ? new Date(ts).toLocaleTimeString(locale(),{hour:'2-digit',minute:'2-digit'}) : '—'; }

/** Bugün / dün / tarih — sohbet gün ayraçları için. */
export function dayLabel(ts){
  const d = new Date(ts); d.setHours(0,0,0,0);
  const diff = between(d, t0());
  if (diff === 0) return t('Bugün');
  if (diff === 1) return t('Dün');
  return fmtFull(d);
}

/** Göreli zaman: "3 gün önce", "az önce". */
export function ago(ts){
  const m = Math.round((Date.now()-ts)/60000);
  if (m < 1) return t('az önce');
  if (m < 60) return t('{n} dk önce', { n:m });
  const h = Math.round(m/60);
  if (h < 24) return t('{n} saat önce', { n:h });
  const d = Math.round(h/24);
  if (d < 30) return t('{n} gün önce', { n:d });
  return fmtFull(ts);
}

const ESCAPES = {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'};
export function esc(s){ return String(s == null ? '' : s).replace(/[&<>"']/g, c => ESCAPES[c]); }

/** Türkçe duyarsız arama karşılaştırması. */
export function norm(s){
  return String(s||'').toLocaleLowerCase(locale())
    .replace(/ı/g,'i').replace(/ş/g,'s').replace(/ğ/g,'g')
    .replace(/ü/g,'u').replace(/ö/g,'o').replace(/ç/g,'c');
}
export function match(hay, q){ return norm(hay).includes(norm(q)); }

/** Ekran okuyucu bildirimi: RN'de erişilebilirlik katmanı üstlenir. */
export function announce(){}


/** Çakışmasız kimlik: sunucuda birincil anahtar olarak da kullanılır (UUID v4 biçimi, kriptografik rastgelelik). */
export function uid(prefix = ''){
  if (globalThis.crypto && crypto.randomUUID) return prefix + crypto.randomUUID();
  const b = randomBytes(16);
  b[6] = (b[6] & 15) | 64; b[8] = (b[8] & 63) | 128;
  const h = Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
  return prefix + h.slice(0, 8) + '-' + h.slice(8, 12) + '-' + h.slice(12, 16) + '-' + h.slice(16, 20) + '-' + h.slice(20);
}
