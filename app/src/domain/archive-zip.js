/* Arşivi indir (Aşama 2b): dönemin arşivi tek ZIP dosyası olur. İçinde özet (ozet.html, tarayıcıda açılır ve PDF olarak yazdırılabilir),
   ödeme listesi (odemeler.xlsx), mesaj dökümü (mesajlar.txt) ve bütün belge ve dekont dosyaları (dosyalar/). Dosyalar depodan
   kullanıcının kendi yetkisiyle indirilir; indirilemeyen dosya ZIP'te "eksik-dosyalar.txt" içinde listelenir. Sıkıştırma: fflate. */
import { client } from './backend.js';
import { toXlsx } from './sheet.js';
import { t } from './i18n.js';

const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const tlv = (n) => (n == null || n === '' ? '' : Number(n).toLocaleString('tr-TR', { minimumFractionDigits: 2, maximumFractionDigits: 2 }) + ' ₺');
const d10 = (v) => (v ? String(v).slice(0, 10) : '');
const safe = (s) => String(s || 'dosya').normalize('NFKD').replace(/[^\w.\- ]+/g, '').replace(/\s+/g, '-').slice(0, 80) || 'dosya';

async function fetchFile(c, path){
  const res = await c.storage.from('evim').download(path);
  if (res.error || !res.data) return null;
  return new Uint8Array(await res.data.arrayBuffer());
}

/** Mülk kiracılığı arşivi (tenancy_archive) ya da site dönemi arşivi (site_period_archive) → { name, bytes }. */
export async function buildArchiveZip(a){
  const { zipSync, strToU8 } = await import('fflate');
  const c = await client();
  const site = !!a.period;
  const head = site ? a.period : a.tenancy;
  const title = site ? `${head.org} · ${head.unit}` : head.property;
  const rows = site ? a.charges : a.payments;
  const files = {}; const missing = [];
  const add = async (path, label) => {
    if (!path) return;
    const b = await fetchFile(c, path);
    const ext = (String(path).match(/\.([a-z0-9]{2,5})$/i) || [])[1] || 'bin';
    const name = 'dosyalar/' + safe(label) + '.' + ext;
    if (b) files[name in files ? name.replace(/(\.[^.]+)$/, '-' + Object.keys(files).length + '$1') : name] = b; else missing.push(label + ' (' + path + ')');
  };
  for (const r of rows) if (r.receipt_path) await add(r.receipt_path, t('Dekont') + ' ' + r.month + ' ' + (r.kind || ''));
  for (const d of a.documents || []) await add(d.path, (d.cat ? d.cat + ' ' : '') + (d.name || d.title || ''));
  for (const m of a.messages || []) if (m.image_path) await add(m.image_path, t('Mesaj eki') + ' ' + d10(m.at));
  // Ödeme listesi.
  const sheet = { name: site ? t('Tahakkuklar') : t('Ödemeler'),
    columns: [{ header: t('Ay'), type: 'text' }, { header: t('Tür'), type: 'text' }, { header: t('Tutar'), type: 'money' },
              { header: t('Durum'), type: 'text' }, { header: t('Ödeme tarihi'), type: 'date' }],
    rows: rows.map((r) => [r.month, r.title || r.kind || '', Number(r.amount) || 0, r.status || '', d10(r.paid_on)]) };
  files[site ? 'tahakkuklar.xlsx' : 'odemeler.xlsx'] = await toXlsx([sheet]);
  if ((a.messages || []).length)
    files['mesajlar.txt'] = strToU8(a.messages.map((m) => `${String(m.at).slice(0, 16).replace('T', ' ')} · ${m.from_role === 'tenant' ? t('Kiracı') : m.from_role === 'landlord' ? t('Mülk sahibi') : t('Sistem')}: ${m.body}`).join('\n'));
  const mo = a.move_out;
  // Site dönemi: ticari çıkışta yazılan sözleşme ve depozito kaydı (site_period_archive → lease).
  const ls = site ? a.lease : null;
  const cur = (n, c) => (!c || c === 'TRY' ? tlv(n) : Number(n || 0).toLocaleString('tr-TR', { maximumFractionDigits: 2 }) + ' ' + c);
  const lsRows = ls ? [
    ls.rent != null ? [t('Aylık kira'), cur(ls.rent, ls.currency)] : null,
    ls.lease_start || ls.lease_end ? [t('Sözleşme'), d10(ls.lease_start) + ' – ' + d10(ls.lease_end)] : null,
    ls.handover_on ? [t('Teslim tarihi'), d10(ls.handover_on)] : null,
    ls.handover_note ? [t('Teslim notu (isteğe bağlı)'), ls.handover_note] : null,
    ls.deposit_amount != null ? [t('Depozito'), cur(ls.deposit_amount, ls.deposit_currency)] : null,
    Number(ls.deposit_deducted) > 0 ? [t('Kesinti'), cur(ls.deposit_deducted, ls.deposit_currency) + (ls.deposit_cut_reason ? ' · ' + ls.deposit_cut_reason : '')] : null,
    ls.deposit_refund != null ? [t('İade edilecek'), cur(ls.deposit_refund, ls.deposit_currency)] : null,
    ls.deposit_amount != null ? [t('İade günü'), ls.deposit_returned_on ? d10(ls.deposit_returned_on) : t('Henüz iade edilmedi')] : null,
  ].filter(Boolean) : [];
  const html = `<!doctype html><html lang="tr"><meta charset="utf-8"><title>${esc(title)}</title>
<style>body{font:14px/1.5 -apple-system,Segoe UI,Roboto,sans-serif;max-width:760px;margin:24px auto;padding:0 16px;color:#1d1a19}h1{font-size:22px}h2{font-size:16px;margin-top:24px}table{border-collapse:collapse;width:100%}td,th{border-bottom:1px solid #e5ded8;padding:6px;text-align:left}small{color:#6b625d}</style>
<h1>${esc(title)}</h1><p><small>${esc(t('anahtar arşivi'))} · ${esc(new Date().toISOString().slice(0, 10))}</small></p>
<p>${site ? `${esc(t('Rol'))}: ${esc(head.role === 'malik' ? t('Malik') : t('Kiracı'))} · ${esc(t('Ayrılış'))}: ${esc(d10(head.ended_at))}`
  : `${esc(t('Dönem'))}: ${esc(d10(head.started_on))} – ${esc(d10(head.ended_on))}${head.deposit ? ` · ${esc(t('Depozito'))}: ${esc(tlv(head.deposit))}` : ''}`}</p>
${mo ? `<h2>${esc(t('Çıkış ve depozito'))}</h2><table>${(mo.deductions || []).map((x) => `<tr><td>${esc(x.label)}</td><td>− ${esc(tlv(x.amount))}</td></tr>`).join('')}
${mo.refunded ? `<tr><th>${esc(t('İade'))}</th><th>${esc(tlv(mo.refunded.amount))} · ${esc(d10(mo.refunded.date))}</th></tr>` : ''}</table>` : ''}
${lsRows.length ? `<h2>${esc(t('Sözleşme ve depozito'))}</h2><table>${lsRows.map(([k, v]) => `<tr><td>${esc(k)}</td><td>${esc(v)}</td></tr>`).join('')}</table>` : ''}
<h2>${esc(site ? t('Tahakkuklar ve ödemeler') : t('Ödemeler'))}</h2><table><tr><th>${esc(t('Ay'))}</th><th>${esc(t('Tür'))}</th><th>${esc(t('Tutar'))}</th><th>${esc(t('Ödeme tarihi'))}</th></tr>
${rows.map((r) => `<tr><td>${esc(r.month)}</td><td>${esc(r.title || r.kind || '')}</td><td>${esc(tlv(r.amount))}</td><td>${esc(d10(r.paid_on))}</td></tr>`).join('')}</table>
${(a.documents || []).length ? `<h2>${esc(t('Belgeler'))}</h2><ul>${a.documents.map((d) => `<li>${esc((d.cat ? d.cat + ' · ' : '') + (d.name || d.title || ''))}</li>`).join('')}</ul>` : ''}
${(a.requests || []).length ? `<h2>${esc(t('Talepler'))}</h2><ul>${a.requests.map((r) => `<li>${esc(r.title)} · ${esc(d10(r.req_date))}</li>`).join('')}</ul>` : ''}
<p><small>${esc(t('Dosyalar "dosyalar" klasöründe, ödeme listesi Excel dosyasında. Bu sayfayı tarayıcıdan PDF olarak kaydedebilirsin.'))}</small></p></html>`;
  files['ozet.html'] = strToU8(html);
  if (missing.length) files['eksik-dosyalar.txt'] = strToU8(missing.join('\n'));
  const name = 'anahtar-arsiv-' + safe(title).toLowerCase() + '.zip';
  return { name, bytes: zipSync(files, { level: 6 }), missing: missing.length };
}
