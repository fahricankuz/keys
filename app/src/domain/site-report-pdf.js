/* Yönetim kurulu raporu (PDF): ekrandaki rapor bir A4 belge olarak. Veriyi ekran hazırlar (para birimi ve kur dahil, değerler biçimlenmiş dizgedir);
   bu modül yalnız yerleşimi çizer. Masaüstünde yeni sekmede PDF açılır, telefonda dosya olarak kaydedilir (pdf-out.js). */

import { t, locale } from './i18n.js';
import { fmtFull } from './util.js';
import { Pdf } from './pdf.js';
import { loadPdfFonts, section, cards, C } from './meeting-pdf.js';

const up = (s) => String(s).toLocaleUpperCase(locale() === 'en-GB' ? 'en' : 'tr-TR');

/** Koyu başlık bandı (anahtar işareti + wordmark), kurum adı ve rapor başlığı. */
function header(doc, { org, title, units, now }) {
  const x = doc.margin, w = doc.width, y = doc.y, bold = doc.font('bold');
  doc.rect(x, y, w, 64, { fill: C.ink, radius: 14 });
  doc.rect(x + 18, y + 19, 26, 26, { fill: C.brick, radius: 7 });
  doc.put('a', x + 18 + (26 - bold.width('a', 19)) / 2, y + 19 + 19.5, { weight: 'bold', size: 19, color: C.cream });
  doc.put('anahtar', x + 52, y + 40, { weight: 'bold', size: 22, color: C.cream });
  const tag = up(t('Yönetim kurulu raporu'));
  doc.put(tag, x + w - 18 - doc.font('regular').width(tag, 8.5), y + 36.5, { size: 8.5, color: C.band });
  doc.y = y + 64 + 26;
  doc.text(org, { weight: 'bold', size: 26, lead: 1.1, gap: 4 });
  const yy = doc.y;
  doc.put(title, x, yy + 13, { weight: 'bold', size: 13, color: C.brick });
  doc.put('· ' + t('{n} daire', { n: units }) + ' · ' + t('Hazırlanma') + ': ' + fmtFull(now), x + bold.width(title, 13) + 8, yy + 13, { size: 10, color: C.soft });
  doc.y = yy + 24;
}

/**
 * r: { org, title, units, now, cards: [{label, value, sub?}], charges: [[ad, tahsil, istenen]], fxDiff?: [ad, değer],
 *      expenses: [[ad, tutar]], budget: { year, rows: [[kalem, harcanan, öngörülen, aşıldı]] } | null,
 *      debtors: [[daire, tutar]], requests: dizge, note?: dizge }
 */
export function siteReportPdf(r, fonts) {
  const doc = new Pdf({ title: r.org + ' · ' + r.title, fonts });
  header(doc, { org: r.org, title: r.title, units: r.units, now: r.now || new Date() });
  cards(doc, r.cards.map((c) => ({ label: c.label, value: c.value })));
  r.cards.forEach((c) => { if (c.sub) doc.text(c.label + ': ' + c.sub, { size: 9, color: C.soft }); });

  section(doc, t('İstenen ve tahsil edilen'));
  doc.table([{ w: 2, head: t('Gelir') }, { w: 1.4, head: t('Tahsil edilen'), align: 'right' }, { w: 1.4, head: t('İstenen'), align: 'right' }],
    r.charges.length ? [...r.charges, ...(r.fxDiff ? [[r.fxDiff[0], r.fxDiff[1], '']] : [])] : [['—', '', '']], { size: 10, minRow: 22 });

  section(doc, t('Giderler'));
  doc.table([{ w: 3, head: t('Kalem') }, { w: 1.2, head: t('Tutar'), align: 'right' }], r.expenses.length ? r.expenses : [['—', '']], { size: 10, minRow: 22 });

  if (r.budget) {
    section(doc, t('İşletme projesi {year} · harcanan / öngörülen', { year: r.budget.year }));
    doc.table([{ w: 2.2, head: t('Kalem') }, { w: 1.3, head: t('Harcanan'), align: 'right' }, { w: 1.3, head: t('Öngörülen'), align: 'right' }], r.budget.rows.map((x) => [x[0], x[1], x[2]]), { size: 10, minRow: 22 });
  }

  section(doc, t('Borçlu daireler'));
  if (r.debtors.length) doc.table([{ w: 3, head: t('Daire') }, { w: 1.2, head: t('Borç'), align: 'right' }], r.debtors, { size: 10, minRow: 22 });
  else doc.text(t('Gecikmiş borç yok.'), { size: 10.5, color: C.mut, gap: 4 });

  doc.y += 6;
  doc.text(r.requests, { size: 10, color: C.mut, gap: 4 });
  if (r.note) doc.text(r.note, { size: 9, color: C.soft });
  return doc.finish();
}

export async function buildSiteReportPdf(r) {
  return siteReportPdf(r, await loadPdfFonts());
}
