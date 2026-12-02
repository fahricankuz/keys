/* Doldurulan belge formları (PDF): kira artış bildirimi, genel kurul çağrı mektubu, karar defteri sayfası. İçerik ve uyarılar belge-form.js'tedir
   (belge kısa ve nötr bir iskelet; hukuki madde yazmaz, sorumluluk girenindir). Biçim anahtar kimliği: koyu başlık bandı + kırmızı "a" işareti,
   başlıkta tek vurgulu kelime, bölüm başlıklarında "Anahtar Noktası" halkası, krem kutular, yumuşak köşeler, Inter. Web ve telefonda aynı PDF üretilir (pdf.js);
   masaüstünde yeni sekmede açılır, telefonda dosya olarak kaydedilir (pdf-out.js). Belge cihazda üretilir, sunucuya kayıt gitmez. */

import { t, locale } from './i18n.js';
import { tl, fmtFull } from './util.js';
import { Pdf } from './pdf.js';
import { loadPdfFonts, section, C } from './meeting-pdf.js';
import { formDef, disclaimer, day, lines, num, pct } from './belge-form.js';

const up = (s) => String(s).toLocaleUpperCase(locale() === 'en-GB' ? 'en' : 'tr-TR');

/** Üst bant: kırmızı "a" işareti + wordmark, sağda belge türü. */
function band(doc, tag) {
  const x = doc.margin, w = doc.width, y = doc.y, bold = doc.font('bold');
  doc.rect(x, y, w, 56, { fill: C.ink, radius: 14 });
  doc.rect(x + 16, y + 15, 26, 26, { fill: C.brick, radius: 7 });
  doc.put('a', x + 16 + (26 - bold.width('a', 19)) / 2, y + 15 + 19.5, { weight: 'bold', size: 19, color: C.cream });
  doc.put('anahtar', x + 50, y + 36, { weight: 'bold', size: 21, color: C.cream });
  const lab = up(tag);
  doc.put(lab, x + w - 16 - doc.font('regular').width(lab, 8.5), y + 32.5, { size: 8.5, color: C.band });
  doc.y = y + 56 + 28;
}

/** Başlık: tek kelime kiremit vurgulu (kimlik kuralı: "tek vurgulu kelime"). Başlık satıra sığmazsa sarılır, vurgu yapılmaz. */
function title(doc, text, kind) {
  const size = 24, bold = doc.font('bold'), words = text.split(' ');
  const hl = kind === 'karar' ? 0 : Math.min(2, Math.max(0, words.length - 2));
  if (bold.width(text, size) > doc.width) { doc.text(text, { weight: 'bold', size, lead: 1.15, gap: 8 }); return; }
  let x = doc.margin;
  const y = doc.y + size;
  words.forEach((wd, i) => {
    doc.put(wd, x, y, { weight: 'bold', size, color: i === hl ? C.brick : C.ink });
    x += bold.width(wd + ' ', size);
  });
  doc.y = y + 12;
}

/** Ad-değer tablosu (sol sütun krem). */
function facts(doc, rows) {
  doc.table([{ w: 1.1 }, { w: 2 }], rows.map(([k, v]) => [k, v || '—']), { head: false, firstBold: true, firstFill: C.cream, size: 10.5, pad: 7 });
  doc.y += 10;
}

/** İmza alanı: etiket, ad, çizgi, "İmza". */
function signatures(doc, items) {
  const gap = 24, w = (doc.width - gap) / 2, h = 84;
  doc.ensure(h + 10);
  doc.y += 12;
  const y = doc.y;
  items.forEach((it, i) => {
    if (!it) return;
    const x = doc.margin + i * (w + gap);
    doc.put(up(it.label), x, y + 9, { weight: 'bold', size: 8.5, color: C.mut });
    if (it.name) doc.put(it.name, x, y + 25, { weight: 'bold', size: 10.5 });
    doc.line(x, y + 66, x + w, y + 66, { color: C.ink, width: 0.8 });
    doc.put(t('İmza'), x, y + 78, { size: 8, color: C.soft });
  });
  doc.y = y + h;
}

/** Sorumluluk uyarısı (bal rengi kutu, sarılan metin). */
function warning(doc, text) {
  const size = 8.5, pad = 10, ls = doc.wrap(text, doc.width - 2 * pad, { weight: 'bold', size });
  const h = ls.length * size * 1.5 + 2 * pad - 2;
  doc.ensure(h + 8);
  doc.y += 8;
  doc.rect(doc.margin, doc.y, doc.width, h, { fill: '#FBEFD2', radius: 10 });
  ls.forEach((ln, i) => doc.put(ln, doc.margin + pad, doc.y + pad + size + i * size * 1.5 - 1, { weight: 'bold', size, color: '#8A5A00' }));
  doc.y += h;
}

function artis(doc, v) {
  const rent = num(v.rent), nr = num(v.newRent), rate = num(v.rate);
  doc.text(t('{landlord}, {property} adresindeki mülkün kira bedelinin {date} tarihinden itibaren aşağıdaki şekilde güncellenmesini bildirir.',
    { landlord: v.landlord || '—', property: v.property || '—', date: day(v.effective) }), { size: 12, gap: 12 });
  facts(doc, [[t('Mülk sahibi'), v.landlord], [t('Kiracı'), v.tenant], [t('Mülk / adres'), v.property], [t('Mevcut kira'), rent == null ? '—' : tl(rent)],
    [t('Artış oranı'), pct(rate)], [t('Yeni kira'), nr == null ? '—' : tl(nr)], [t('Geçerlilik tarihi'), day(v.effective)], [t('Bildirim yöntemi'), v.method]]);
  if (lines(v.note).length) { section(doc, t('Ek not')); lines(v.note).forEach((l) => doc.text(l, { size: 11, gap: 3 })); }
  signatures(doc, [{ label: t('Bildirimi yapan (mülk sahibi)'), name: v.landlord }, { label: t('Tebellüğ eden (kiracı)'), name: v.tenant }]);
  doc.y += 12;
  doc.text(t('Belge tarihi') + ': ' + day(v.date), { size: 10.5, color: C.mut });
}

function cagri(doc, v) {
  const ag = lines(v.agenda);
  doc.text(t('Sayın kat maliki, {org} {kind} aşağıdaki gün, saat ve yerde toplanacaktır.', { org: v.org || '—', kind: String(v.kind || t('Olağan genel kurul')).toLocaleLowerCase(locale() === 'en-GB' ? 'en-GB' : 'tr-TR') }), { size: 12, gap: 12 });
  facts(doc, [[t('Site / bina'), v.org], [t('Toplantı türü'), v.kind], [t('Tarih'), day(v.date)], [t('Saat'), v.time], [t('Yer'), v.place],
    ...(v.date2 || v.time2 ? [[t('İkinci toplantı'), day(v.date2) + (v.time2 ? ' · ' + v.time2 : '')]] : []), [t('Çağrı yöntemi'), v.method]]);
  section(doc, t('Gündem'));
  (ag.length ? ag : ['—']).forEach((a, i) => {
    const ls = doc.wrap(a, doc.width - 26, { size: 11 });
    doc.ensure(ls.length * 16 + 4);
    doc.put(String(i + 1) + '.', doc.margin, doc.y + 11, { weight: 'bold', size: 11, color: C.brick });
    ls.forEach((ln, j) => doc.put(ln, doc.margin + 22, doc.y + 11 + j * 16, { size: 11 }));
    doc.y += ls.length * 16 + 3;
  });
  signatures(doc, [{ label: t('Yönetici'), name: v.manager }, null]);
  doc.y += 12;
  doc.text(t('Belge tarihi') + ': ' + day(v.sent), { size: 10.5, color: C.mut });
}

function karar(doc, v) {
  const dec = lines(v.decisions), att = num(v.present), tot = num(v.total);
  facts(doc, [[t('Site / bina'), v.org], [t('Toplantı türü'), v.kind], [t('Toplantı tarihi'), day(v.date)], [t('Toplantı yeri'), v.place],
    ...(att != null || tot != null ? [[t('Katılım'), (att == null ? '—' : att) + (tot != null ? ' / ' + tot : '')]] : []), ...(v.votes ? [[t('Oylama sonucu'), v.votes]] : [])]);
  section(doc, t('Kararlar'));
  doc.table([{ w: 0.5, align: 'center' }, { w: 7 }], (dec.length ? dec : ['—']).map((d, i) => [String(i + 1), d]), { head: false, size: 10.5, pad: 7 });
  signatures(doc, [{ label: t('Toplantı başkanı'), name: v.chair }, { label: t('Katip'), name: v.clerk }]);
}

/** Belgenin PDF baytları. kind: 'artis' | 'cagri' | 'karar'; v: kullanıcının girdiği değerler. */
export function formDocPdf(kind, v = {}, fonts, now = new Date()) {
  const def = formDef(kind);
  if (!def) throw new Error('Bilinmeyen belge');
  const doc = new Pdf({ title: def.title, fonts });
  band(doc, def.title);
  title(doc, def.title, kind);
  (kind === 'artis' ? artis : kind === 'cagri' ? cagri : karar)(doc, v);
  warning(doc, disclaimer());
  doc.y += 8;
  doc.text(t('Hazırlanma') + ': ' + fmtFull(now), { size: 9, color: C.soft });
  return doc.finish();
}

export async function buildFormDocPdf(kind, v, now) {
  return formDocPdf(kind, v, await loadPdfFonts(), now);
}
