/* Genel kurul toplantı paketi (PDF). İçerik eski HTML paketle (meeting.js → meetingPackHtml) aynıdır: toplantı çağrısı, hazirun cetveli,
   vekâletname, gelir-gider özeti, işletme projesi. Biçim yeni: anahtar kimliği (koyu başlık bandı, kırmızı "a" işareti, tek vurgulu kelime,
   bölüm başlıklarında "Anahtar Noktası" halkası, krem özet kartları, Inter). Web, telefon ve testte aynı PDF üretilir (pdf.js).
   Masaüstünde yeni sekmede PDF olarak açılır; telefonda ve dar ekranda dosya olarak kaydedilir / paylaşılır. */

import { t, locale } from './i18n.js';
import { CONFIG } from './config.js';
import { tl, fmtFull } from './util.js';
import { siteReport, unitLabel, sortUnits } from './site.js';
import { Pdf, A4 } from './pdf.js';

const C = { ink: '#1D1A19', brick: '#C8302E', cream: '#FAF5F0', mut: '#5C4F4A', soft: '#8A807A', line: '#D9CFC6', band: '#CFC6BF', ok: '#2A6B3A' };
const up = (s) => String(s).toLocaleUpperCase(locale() === 'en-GB' ? 'en' : 'tr-TR');
const when = (v) => { const d = new Date(v); return fmtFull(d) + ' ' + d.toLocaleTimeString('tr-TR', { hour: '2-digit', minute: '2-digit', timeZone: 'Europe/Istanbul' }); };
const answers = () => ({ katilacak: t('Katılacağım'), katilmayacak: t('Katılmayacağım'), vekalet: t('Vekâlet verdim') });

/** Yazı tipi dosyaları (TrueType) sitenin kendi /fonts klasöründen alınır; bir kez indirilir. Telefonda adres sitenin genel adresidir. */
let fontCache = null;
export async function loadPdfFonts() {
  if (fontCache) return fontCache;
  const origin = typeof window !== 'undefined' && window.location && /^https?:/.test(window.location.origin || '') ? window.location.origin : String(CONFIG.publicUrl).replace(/\/$/, '');
  const get = async (file) => {
    const r = await fetch(origin + '/fonts/' + file);
    if (!r.ok) throw new Error('Yazı tipi alınamadı: ' + file);
    return new Uint8Array(await r.arrayBuffer());
  };
  const [regular, bold] = await Promise.all([get('inter-400.ttf'), get('inter-700.ttf')]);
  fontCache = { regular: { name: 'Inter-Regular', bytes: regular }, bold: { name: 'Inter-Bold', bytes: bold } };
  return fontCache;
}

/** Bölüm başlığı: "Anahtar Noktası" halkası + küçük büyük harfli başlık + ince çizgi. */
function section(doc, title) {
  doc.ensure(64);
  doc.y += 10;
  const y = doc.y;
  doc.ring(doc.margin + 4.5, y + 7.5, 3.4, { width: 1.5 });
  doc.put(up(title), doc.margin + 15, y + 11, { weight: 'bold', size: 9.5, color: C.mut });
  doc.line(doc.margin, y + 19, doc.margin + doc.width, y + 19, { color: C.line });
  doc.y = y + 28;
}

/** İlk sayfanın üstü: koyu bant (kırmızı "a" işareti + wordmark), site adı, vurgulu tür ve hazırlanma tarihi. */
function header(doc, { org, m, now }) {
  const x = doc.margin, w = doc.width, y = doc.y, bold = doc.font('bold');
  doc.rect(x, y, w, 64, { fill: C.ink, radius: 14 });
  doc.rect(x + 18, y + 19, 26, 26, { fill: C.brick, radius: 7 });
  doc.put('a', x + 18 + (26 - bold.width('a', 19)) / 2, y + 19 + 19.5, { weight: 'bold', size: 19, color: C.cream });
  doc.put('anahtar', x + 52, y + 40, { weight: 'bold', size: 22, color: C.cream });
  const tag = up(t('Genel kurul paketi'));
  doc.put(tag, x + w - 18 - doc.font('regular').width(tag, 8.5), y + 36.5, { size: 8.5, color: C.band });
  doc.y = y + 64 + 26;
  doc.text(org, { weight: 'bold', size: 26, lead: 1.1, gap: 4 });
  const kind = m.kind === 'olaganustu' ? t('Olağanüstü genel kurul') : t('Olağan genel kurul');
  const yy = doc.y;
  doc.put(kind, x, yy + 13, { weight: 'bold', size: 13, color: C.brick });
  doc.put('· ' + t('Hazırlanma') + ': ' + fmtFull(now), x + bold.width(kind, 13) + 8, yy + 13, { size: 11, color: C.soft });
  doc.y = yy + 22;
}

/** Üç özet kartı (krem, yuvarlak köşeli): etiket + büyük değer. */
function cards(doc, items) {
  const gap = 10, w = (doc.width - gap * (items.length - 1)) / items.length, h = 54;
  doc.ensure(h + 8);
  const y = doc.y;
  items.forEach((it, i) => {
    const x = doc.margin + i * (w + gap);
    doc.rect(x, y, w, h, { fill: C.cream, radius: 11 });
    doc.put(it.label, x + 14, y + 20, { size: 9, color: C.mut });
    doc.put(it.value, x + 14, y + 42, { weight: 'bold', size: 17, color: it.color || C.ink });
  });
  doc.y = y + h + 12;
}

/** Notu krem kutuda yazar (sarılan metin, kutu yüksekliği metne göre). */
function note(doc, text) {
  const size = 9, pad = 10, lines = doc.wrap(text, doc.width - 2 * pad, { size });
  const h = lines.length * size * 1.45 + 2 * pad - 2;
  doc.ensure(h + 6);
  doc.rect(doc.margin, doc.y, doc.width, h, { fill: C.cream, radius: 9 });
  lines.forEach((ln, i) => doc.put(ln, doc.margin + pad, doc.y + pad + size + i * size * 1.45 - 1, { size, color: C.mut }));
  doc.y += h + 8;
}

/** Paketin PDF baytları. args: { org, m, d, replies, now }; fonts: loadPdfFonts() sonucu. */
export function meetingPackPdf({ org, m, d, replies = [], now = new Date() }, fonts) {
  const units = [...d.units].sort(sortUnits);
  const owners = (uid) => d.residents.filter((r) => r.unit_id === uid && r.role === 'malik').map((r) => r.name).filter(Boolean).join(', ');
  const rep = Object.fromEntries(replies.filter((r) => r.meeting_id === m.id && r.role !== 'kiraci').map((r) => [r.unit_id, r]));
  const held = new Date(m.held_at);
  const ref = held.getMonth() < 6 ? (held.getFullYear() - 1) + '-12' : held.getFullYear() + '-' + String(held.getMonth() + 1).padStart(2, '0');
  const rpt = siteReport(d, 'year', ref);
  const year = Number(ref.slice(0, 4));
  const budget = (d.budgets || []).find((b) => Number(b.year) === year + 1) || (d.budgets || []).find((b) => Number(b.year) === year) || null;
  const totalShare = units.reduce((a, u) => a + (Number(u.share) || 0), 0);
  const income = rpt.charges.reduce((a, x) => a + x.collected, 0), spent = rpt.expenses.reduce((a, x) => a + x.total, 0);
  const KIND = { aidat: t('Aidat'), yakit: t('Yakıt'), demirbas: t('Demirbaş'), ozel: t('Özel toplama') };
  const ans = answers();

  const doc = new Pdf({ title: org + ' · ' + m.title, fonts });
  header(doc, { org, m, now });

  // 1) Toplantı çağrısı
  section(doc, t('Toplantı çağrısı'));
  doc.text(t('Sayın kat maliki,'), { gap: 3 });
  doc.text(t('{org} kat malikleri genel kurulu aşağıdaki gündemle toplanacaktır. Katılamayacaksanız yazılı vekâletname ile temsil edilebilirsiniz.', { org }), { gap: 10 });
  doc.table([{ w: 1.1 }, { w: 2 }], [
    [t('Tarih ve saat'), when(m.held_at)],
    [t('Yer'), m.place || '—'],
    ...(m.second_at ? [[t('Çoğunluk sağlanamazsa ikinci toplantı'), when(m.second_at)]] : [])
  ], { head: false, firstBold: true, firstFill: C.cream, size: 10.5, pad: 7 });
  doc.y += 14;
  doc.text(t('Gündem'), { weight: 'bold', size: 12, gap: 5 });
  const agenda = (m.agenda || []).length ? m.agenda : [t('Açılış ve divan seçimi')];
  agenda.forEach((a, i) => {
    const lines = doc.wrap(a, doc.width - 26, { size: 11 });
    doc.ensure(lines.length * 16 + 4);
    doc.put(String(i + 1) + '.', doc.margin, doc.y + 11, { weight: 'bold', size: 11, color: C.brick });
    lines.forEach((ln, j) => doc.put(ln, doc.margin + 22, doc.y + 11 + j * 16, { size: 11 }));
    doc.y += lines.length * 16 + 3;
  });
  doc.y += 8;
  note(doc, t('Çağrının Kat Mülkiyeti Kanunu’na uygun biçimde (imza karşılığı ya da taahhütlü mektupla, süresi içinde) iletilmesi yönetimin sorumluluğundadır. Uygulamadaki görüş yoklamaları bağlayıcı değildir; kararlar genel kurulda alınır ve karar defterine yazılır.'));

  // 2) Hazirun cetveli (imza için yüksek satırlar; başlık sayfa sonunda tekrarlanır)
  doc.newPage();
  section(doc, t('Hazirun cetveli'));
  doc.table(
    [{ w: 1.45, head: t('Bağımsız bölüm') }, { w: 2.0, head: t('Malik') }, { w: 1.05, head: t('Arsa payı'), align: 'right' }, { w: 1.75, head: t('Ön bildirim') }, { w: 1.4, head: t('Vekil') }, { w: 1.5, head: t('İmza') }],
    [...units.map((u) => { const r = rep[u.id]; return [unitLabel(u), owners(u.id), String(u.share ?? ''), r ? ans[r.answer] : '', r && r.answer === 'vekalet' ? (r.proxy_name || '') : '', '']; }),
      [t('Toplam') + ': ' + units.length, '', String(totalShare || ''), '', '', '']],
    { minRow: 30, size: 9.5, footRow: true });

  // 3) Vekâletname
  doc.newPage();
  section(doc, t('Vekâletname'));
  doc.text(t('{org} kat malikleri genel kurulunun {date} tarihli toplantısında ve ertelenmesi hâlinde yapılacak toplantıda, maliki bulunduğum bağımsız bölüm adına oy kullanmaya ve gerekli işlemleri yapmaya aşağıda adı yazılı kişiyi vekil tayin ediyorum.', { org, date: fmtFull(m.held_at) }), { gap: 12 });
  doc.table([{ w: 1.1 }, { w: 2 }], [[t('Bağımsız bölüm'), ''], [t('Malik adı soyadı'), ''], [t('Vekil adı soyadı'), ''], [t('Tarih ve imza'), '']], { head: false, firstBold: true, firstFill: C.cream, size: 10.5, pad: 7, minRow: 40 });

  // 4) Gelir-gider özeti
  doc.newPage();
  section(doc, t('Gelir-gider özeti') + ' · ' + year);
  cards(doc, [{ label: t('Tahsil edilen'), value: tl(income) }, { label: t('Gider'), value: tl(spent) }, { label: t('Tahsilat − gider'), value: tl(income - spent), color: income - spent < 0 ? C.brick : C.ok }]);
  doc.table([{ w: 2, head: t('Gelir') }, { w: 1, head: t('Tahakkuk'), align: 'right' }, { w: 1, head: t('Tahsil edilen'), align: 'right' }],
    rpt.charges.length ? rpt.charges.map((x) => [KIND[x.kind] || x.kind, tl(x.charged), tl(x.collected)]) : [['—', '', '']], { size: 10, minRow: 22 });
  doc.y += 14;
  doc.table([{ w: 3, head: t('Gider') }, { w: 1, head: t('Tutar'), align: 'right' }],
    [...(rpt.expenses.length ? rpt.expenses.map((x) => [x.cat, tl(x.total)]) : [['—', '']]), [t('Tahsilat − gider'), tl(income - spent)]], { size: 10, minRow: 22, footRow: true });
  doc.y += 8;
  doc.text(t('Uygulamadaki son 13 ayın kayıtlarından hazırlanmıştır.'), { size: 9, color: C.soft, gap: 6 });
  if (budget) {
    section(doc, t('İşletme projesi') + ' · ' + budget.year);
    doc.table([{ w: 3, head: t('Kalem') }, { w: 1, head: t('Yıllık tutar'), align: 'right' }],
      [...(budget.items || []).map((i) => [i.cat, tl(i.amount)]), [t('Toplam'), tl((budget.items || []).reduce((a, i) => a + (Number(i.amount) || 0), 0))]], { size: 10, minRow: 22, footRow: true });
  }
  void A4;
  return doc.finish();
}

/** Yazı tiplerini alıp PDF'i üretir. */
export async function buildMeetingPackPdf(args) {
  return meetingPackPdf(args, await loadPdfFonts());
}
