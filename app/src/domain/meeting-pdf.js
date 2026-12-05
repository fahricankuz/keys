/* Genel kurul toplantı paketi (PDF): toplantı çağrısı, hazirun cetveli, vekâletname, gelir-gider özeti, işletme projesi. Biçim anahtar kimliği
   (pdf-brand.js): koyu bantta gerçek logo, Inter Tight başlıklar, bölüm başlıklarında "Anahtar Noktası" halkası, krem kutular; ikinci sayfadan itibaren
   kurum ve belge adı sayfa başlığı. Web, telefon ve testte aynı PDF üretilir (pdf.js).
   Masaüstünde yeni sekmede PDF olarak açılır; telefonda ve dar ekranda dosya olarak kaydedilir / paylaşılır. */
import { t } from './i18n.js';
import { tl, fmtFull } from './util.js';
import { siteReport, unitLabel, sortUnits } from './site.js';
import { Pdf, A4 } from './pdf.js';
import { C, brandBand, cards, loadPdfFonts, runningHeader, section } from './pdf-brand.js';

const when = (v) => { const d = new Date(v); return fmtFull(d) + ' ' + d.toLocaleTimeString('tr-TR', { hour: '2-digit', minute: '2-digit', timeZone: 'Europe/Istanbul' }); };
const answers = () => ({ katilacak: t('Katılacağım'), katilmayacak: t('Katılmayacağım'), vekalet: t('Vekâlet verdim') });

/** İlk sayfanın üstü: marka bandı (gerçek logo), kurum adı (Inter Tight), vurgulu tür ve hazırlanma tarihi. */
function header(doc, { org, m, now }) {
  brandBand(doc, t('Genel kurul paketi'));
  doc.text(org, { weight: 'display', size: 28, lead: 1.1, gap: 4 });
  const x = doc.margin, bold = doc.font('bold');
  const kind = m.kind === 'olaganustu' ? t('Olağanüstü genel kurul') : t('Olağan genel kurul');
  const yy = doc.y;
  doc.put(kind, x, yy + 13, { weight: 'bold', size: 13, color: C.brick });
  doc.put('· ' + t('Hazırlanma') + ': ' + fmtFull(now), x + bold.width(kind, 13) + 8, yy + 13, { size: 11, color: C.soft });
  doc.y = yy + 22;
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
  runningHeader(doc, org + ' · ' + m.title);      // ikinci sayfadan itibaren kurum ve belge adı
  header(doc, { org, m, now });

  // 1) Toplantı çağrısı
  section(doc, t('Toplantı çağrısı'));
  doc.text(t('Sayın kat maliki,'), { size: 12, gap: 3 });
  doc.text(t('{org} kat malikleri genel kurulu aşağıdaki gündemle toplanacaktır. Katılamayacaksanız yazılı vekâletname ile temsil edilebilirsiniz.', { org }), { size: 12, gap: 12 });
  doc.table([{ w: 1.1 }, { w: 2 }], [
    [t('Tarih ve saat'), when(m.held_at)],
    [t('Yer'), m.place || '—'],
    ...(m.second_at ? [[t('Çoğunluk sağlanamazsa ikinci toplantı'), when(m.second_at)]] : [])
  ], { head: false, firstBold: true, firstFill: C.cream, size: 11.5, pad: 8 });
  doc.y += 16;
  doc.text(t('Gündem'), { weight: 'display', size: 15, gap: 7 });
  const agenda = (m.agenda || []).length ? m.agenda : [t('Açılış ve divan seçimi')];
  agenda.forEach((a, i) => {
    const lines = doc.wrap(a, doc.width - 28, { size: 12 });
    doc.ensure(lines.length * 18 + 6);
    doc.put(String(i + 1) + '.', doc.margin, doc.y + 12, { weight: 'bold', size: 12, color: C.brick });
    lines.forEach((ln, j) => doc.put(ln, doc.margin + 24, doc.y + 12 + j * 18, { size: 12 }));
    doc.y += lines.length * 18 + 4;
  });
  doc.y += 8;
  note(doc, t('Çağrının Kat Mülkiyeti Kanunu’na uygun biçimde (imza karşılığı ya da taahhütlü mektupla, süresi içinde) iletilmesi yönetimin sorumluluğundadır. Uygulamadaki görüş yoklamaları bağlayıcı değildir; kararlar genel kurulda alınır ve karar defterine yazılır.'));

  // 2) Hazirun cetveli (imza için yüksek satırlar; başlık sayfa sonunda tekrarlanır). Çağrının altında sığıyorsa aynı sayfada, sığmıyorsa yeni sayfada başlar.
  doc.ensure(190);
  section(doc, t('Hazirun cetveli'));
  doc.table(
    [{ w: 1.5, head: t('Bağımsız bölüm') }, { w: 1.9, head: t('Malik') }, { w: 1.3, head: t('Arsa payı'), align: 'right' }, { w: 1.7, head: t('Ön bildirim') }, { w: 1.35, head: t('Vekil') }, { w: 1.4, head: t('İmza') }],
    [...units.map((u) => { const r = rep[u.id]; return [unitLabel(u), owners(u.id), String(u.share ?? ''), r ? ans[r.answer] : '', r && r.answer === 'vekalet' ? (r.proxy_name || '') : '', '']; }),
      [t('Toplam') + ': ' + units.length, '', String(totalShare || ''), '', '', '']],
    { minRow: 44, size: 10, footRow: true });

  // 3) Vekâletname
  doc.newPage();
  section(doc, t('Vekâletname'));
  doc.text(t('{org} kat malikleri genel kurulunun {date} tarihli toplantısında ve ertelenmesi hâlinde yapılacak toplantıda, maliki bulunduğum bağımsız bölüm adına oy kullanmaya ve gerekli işlemleri yapmaya aşağıda adı yazılı kişiyi vekil tayin ediyorum.', { org, date: fmtFull(m.held_at) }), { size: 12.5, lead: 1.6, gap: 16 });
  doc.table([{ w: 1.1 }, { w: 2 }], [[t('Bağımsız bölüm'), ''], [t('Malik adı soyadı'), ''], [t('Vekil adı soyadı'), ''], [t('Tarih ve imza'), '']], { head: false, firstBold: true, firstFill: C.cream, size: 11.5, pad: 8, minRow: 64 });

  // 4) Gelir-gider özeti
  doc.newPage();
  section(doc, t('Gelir-gider özeti') + ' · ' + year);
  cards(doc, [{ label: t('Tahsil edilen'), value: tl(income) }, { label: t('Gider'), value: tl(spent) }, { label: t('Tahsilat − gider'), value: tl(income - spent), color: income - spent < 0 ? C.brick : C.ok }]);
  doc.table([{ w: 2, head: t('Gelir') }, { w: 1, head: t('Tahakkuk'), align: 'right' }, { w: 1, head: t('Tahsil edilen'), align: 'right' }],
    rpt.charges.length ? rpt.charges.map((x) => [KIND[x.kind] || x.kind, tl(x.charged), tl(x.collected)]) : [['—', '', '']], { size: 10.5, minRow: 26 });
  doc.y += 14;
  doc.table([{ w: 3, head: t('Gider') }, { w: 1, head: t('Tutar'), align: 'right' }],
    [...(rpt.expenses.length ? rpt.expenses.map((x) => [x.cat, tl(x.total)]) : [['—', '']]), [t('Tahsilat − gider'), tl(income - spent)]], { size: 10.5, minRow: 26, footRow: true });
  doc.y += 8;
  doc.text(t('Uygulamadaki son 13 ayın kayıtlarından hazırlanmıştır.'), { size: 9, color: C.soft, gap: 6 });
  if (budget) {
    section(doc, t('İşletme projesi') + ' · ' + budget.year);
    doc.table([{ w: 3, head: t('Kalem') }, { w: 1, head: t('Yıllık tutar'), align: 'right' }],
      [...(budget.items || []).map((i) => [i.cat, tl(i.amount)]), [t('Toplam'), tl((budget.items || []).reduce((a, i) => a + (Number(i.amount) || 0), 0))]], { size: 10.5, minRow: 26, footRow: true });
  }
  void A4;
  return doc.finish();
}

/** Yazı tiplerini alıp PDF'i üretir. */
export async function buildMeetingPackPdf(args) {
  return meetingPackPdf(args, await loadPdfFonts());
}
