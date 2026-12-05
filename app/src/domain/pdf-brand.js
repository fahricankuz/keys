/* Belgelerin ortak marka parçaları (PDF): renkler, yazı tipi ve logo yükleme, başlık bandı, bölüm başlığı, özet kartları, sayfa başlığı.
   Kimlik: koyu başlık bandında gerçek anahtar logosu (kırmızı "a" + anahtar deliği, "t"de anahtarlık halkası), başlıklarda Inter Tight ExtraBold,
   gövdede Inter, bölüm başlıklarında "Anahtar Noktası" halkası, krem özet kutuları, kiremit vurgu. Logo PNG'si sitenin /marka klasöründen alınır. */

import { locale } from './i18n.js';
import { CONFIG } from './config.js';

export const C = { ink: '#1D1A19', brick: '#C8302E', cream: '#FAF5F0', mut: '#5C4F4A', soft: '#8A807A', line: '#D9CFC6', band: '#CFC6BF', ok: '#2A6B3A' };
export const up = (s) => String(s).toLocaleUpperCase(locale() === 'en-GB' ? 'en' : 'tr-TR');

let cache = null;
/**
 * Yazı tipleri (TrueType) ve logo (PNG), sitenin kendi /fonts ve /marka klasöründen alınır; bir kez indirilir. Telefonda adres sitenin genel adresidir.
 * Inter (normal, kalın) zorunludur; Inter Tight başlık yazı tipi ve logo yoksa belge yine üretilir (kalın Inter ve yazı wordmark'ı ile).
 */
export async function loadPdfFonts() {
  if (cache) return cache;
  const origin = typeof window !== 'undefined' && window.location && /^https?:/.test(window.location.origin || '') ? window.location.origin : String(CONFIG.publicUrl).replace(/\/$/, '');
  const get = async (path) => {
    const r = await fetch(origin + path);
    if (!r.ok) throw new Error('Dosya alınamadı: ' + path);
    return new Uint8Array(await r.arrayBuffer());
  };
  const opt = (path) => get(path).catch(() => null);
  const [regular, bold, display, logo] = await Promise.all([get('/fonts/inter-400.ttf'), get('/fonts/inter-700.ttf'), opt('/fonts/intertight-800.ttf'), opt('/marka/anahtar-logo-pdf.png')]);
  cache = { regular: { name: 'Inter-Regular', bytes: regular }, bold: { name: 'Inter-Bold', bytes: bold }, display: display ? { name: 'InterTight-ExtraBold', bytes: display } : null, logo };
  return cache;
}

/**
 * Üst bant: koyu zeminde gerçek logo (PDF için hazırlanan sürüm: krem "a", kiremit kare; PNG'nin zemini bantla aynı #1D1A19), sağda belge türü. Logo yoksa yazı wordmark'ı.
 * İlk sayfanın başında çağrılır; döner: bandın altındaki y.
 */
export function brandBand(doc, tag) {
  const x = doc.margin, w = doc.width, y = doc.y, h = 64;
  doc.rect(x, y, w, h, { fill: C.ink, radius: 14 });
  if (doc.logo) {
    const lh = 30, lw = (lh * doc.logo.w) / doc.logo.h;
    doc.image(doc.logo, x + 20, y + (h - lh) / 2, lw, lh);
  } else {
    doc.put('anahtar', x + 20, y + 40, { weight: 'display', size: 24, color: C.cream });
  }
  const lab = up(tag);
  doc.put(lab, x + w - 20 - doc.font('regular').width(lab, 8.5), y + h / 2 + 3, { size: 8.5, color: C.band });
  doc.y = y + h + 26;
}

/** İkinci sayfadan itibaren her sayfanın başında: kiremit halka, kurum ve belge adı, ince çizgi. */
export function runningHeader(doc, left) {
  doc.header = (d) => {
    const y = d.top;
    d.ring(d.margin + 4.5, y + 5, 3.4, { width: 1.5 });
    d.put(left, d.margin + 15, y + 8.5, { weight: 'bold', size: 9, color: C.mut });
    d.line(d.margin, y + 17, d.margin + d.width, y + 17, { color: C.line });
    d.y = y + 34;
  };
}

/** Başlık: Inter Tight ExtraBold, tek kelime kiremit vurgulu (kimlik kuralı: "tek vurgulu kelime"). Sığmazsa sarılır, vurgu yapılmaz. */
export function brandTitle(doc, text, hl, size = 26) {
  const f = doc.font('display');
  if (f.width(text, size) > doc.width) { doc.text(text, { weight: 'display', size, lead: 1.1, gap: 8 }); return; }
  let x = doc.margin;
  const y = doc.y + size;
  text.split(' ').forEach((wd, i) => {
    doc.put(wd, x, y, { weight: 'display', size, color: i === hl ? C.brick : C.ink });
    x += f.width(wd + ' ', size);
  });
  doc.y = y + 12;
}

/** Bölüm başlığı: "Anahtar Noktası" halkası + küçük büyük harfli başlık + ince çizgi. */
export function section(doc, title) {
  doc.ensure(64);
  doc.y += 10;
  const y = doc.y;
  doc.ring(doc.margin + 4.5, y + 7.5, 3.4, { width: 1.5 });
  doc.put(up(title), doc.margin + 15, y + 11, { weight: 'bold', size: 9.5, color: C.mut });
  doc.line(doc.margin, y + 19, doc.margin + doc.width, y + 19, { color: C.line });
  doc.y = y + 28;
}

/** Özet kartları (krem, yuvarlak köşeli): etiket + büyük değer. */
export function cards(doc, items) {
  const gap = 10, w = (doc.width - gap * (items.length - 1)) / items.length, h = 58;
  doc.ensure(h + 8);
  const y = doc.y;
  items.forEach((it, i) => {
    const x = doc.margin + i * (w + gap);
    doc.rect(x, y, w, h, { fill: C.cream, radius: 11 });
    doc.put(it.label, x + 14, y + 21, { size: 9, color: C.mut });
    doc.put(it.value, x + 14, y + 45, { weight: 'display', size: 19, color: it.color || C.ink });
  });
  doc.y = y + h + 12;
}

