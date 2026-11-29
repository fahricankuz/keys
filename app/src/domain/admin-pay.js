/* Kurumsal ödeme (yönetici paneli): banka hesapları, ödeme istekleri (Havale/EFT, Sanal POS), sonuçlandırma.
   Sunucu: supabase/migrations/*_kurumsal_odeme.sql (pay_accounts, corp_payments, admin_pay_request, admin_pay_set) ve
   supabase/functions/pos (Sanal POS bağlantısı; sağlayıcı bilgileri girilene kadar kapalı). */
import { t } from './i18n.js';
import { client } from './backend.js';
import { waLink } from './wa.js';
import { tl } from './util.js';

function must(res){ if (res.error) throw res.error; return res.data; }

/** IBAN: boşluksuz, büyük harf; geçerliyse TR + 24 rakam. */
export const ibanClean = (s) => String(s || '').replace(/\s+/g, '').toUpperCase();
export const ibanOk = (s) => /^TR\d{24}$/.test(ibanClean(s));
export const ibanShow = (s) => ibanClean(s).replace(/(.{4})/g, '$1 ').trim();

export async function loadPayAccounts(){
  const c = await client();
  return must(await c.from('pay_accounts').select('*').order('created_at')) || [];
}
export async function savePayAccount(a){
  const c = await client();
  const row = { bank: String(a.bank || '').trim(), holder: String(a.holder || '').trim(), iban: ibanClean(a.iban), note: String(a.note || '').trim(), is_default: !!a.is_default };
  if (row.is_default) must(await c.from('pay_accounts').update({ is_default: false }).eq('is_default', true));
  must(a.id ? await c.from('pay_accounts').update(row).eq('id', a.id) : await c.from('pay_accounts').insert(row));
}
export async function deletePayAccount(id){
  const c = await client();
  must(await c.from('pay_accounts').delete().eq('id', id));
}
export async function loadCorpPayments(){
  const c = await client();
  return must(await c.from('corp_payments').select('*').order('created_at', { ascending: false }).limit(200)) || [];
}
/** p: {method, plan, units, sector, until, amount, account_id, why} → {id, ref, email, phone, name, account}. */
export async function payRequest(uid, p){
  const c = await client();
  return must(await c.rpc('admin_pay_request', { uid, p }));
}
export async function paySet(id, st){
  const c = await client();
  must(await c.rpc('admin_pay_set', { pid: id, st }));
}
/** Sanal POS bağlı mı: {configured, provider}. Fonksiyona ulaşılamazsa kapalı sayılır. */
export async function posStatus(){
  try { const c = await client(); const r = await c.functions.invoke('pos', { body: { action: 'status' } }); return r.error ? { configured: false } : r.data; }
  catch { return { configured: false }; }
}
export async function posLink(id){
  const c = await client();
  const r = await c.functions.invoke('pos', { body: { action: 'link', id } });
  if (r.error || !r.data?.url) throw new Error(t('Ödeme bağlantısı alınamadı.'));
  return r.data.url;
}

/** Müşteriye WhatsApp ile gidecek ödeme metni. */
export function payText(r, amount){
  const a = r.account || {};
  return r.url
    ? t('Merhaba, anahtar paketinin ödemesini bu bağlantıdan kartla yapabilirsin: {url} (tutar {amount}, ödeme kodu {ref}).', { url: r.url, amount: tl(amount), ref: r.ref })
    : t('Merhaba, anahtar paketinin ödeme bilgileri: Tutar {amount} · Banka {bank} · Alıcı {holder} · IBAN {iban} · Açıklamaya ödeme kodunu yaz: {ref}', {
        amount: tl(amount), bank: a.bank || '', holder: a.holder || '', iban: ibanShow(a.iban), ref: r.ref });
}
export const payWa = (r, amount) => waLink(r.phone || '', payText(r, amount));

/** Kurumlar → "Ödeme iste" (migration kurumsal_odeme_kurum). p: {method, amount, period: 'YYYY-MM', due_on?, units?, sector?, account_id?, why?}
    → {id, ref, code, email, phone, name, account}. İstek kurumun master yöneticisine gider; açıklama kodu kurumun kalıcı kodudur. */
export async function orgPayRequest(oid, p){
  const c = await client();
  return must(await c.rpc('admin_org_pay_request', { oid, p }));
}
/** Kurumun aylık otomatik ödeme isteği (her ayın 1'i). */
export async function orgAutoPay(oid, on){
  const c = await client();
  must(await c.rpc('admin_org_auto_pay', { oid, on_: !!on }));
}
/** Bu ay ("YYYY-AA") ve ayın 10'u (son ödeme önerisi). */
export function payPeriodNow(d = new Date()){
  const p = (n) => String(n).padStart(2, '0');
  const period = d.getFullYear() + '-' + p(d.getMonth() + 1);
  return { period, due: period + '-10' };
}

/* ---- Ekstreden kurum ödemesi (migration kurumsal_ekstre_paket) ----------------------------------------------
   anahtar'ın banka ekstresi yönetici cihazında okunur; gelen havaleler kurumun açıklama koduna (pay_code) ve master yöneticinin ya da
   fatura unvanının adına göre bekleyen isteklere eşleşir (ekstre.js → matchTxns, site ekranıyla aynı bileşen). */

/** Eşleştirme kaynağı: kurumlar (birim gibi), adlar, istekler (tahakkuk gibi: bekleyen açık, ödenen "paid"). */
export function corpSource(pays, orgs){
  const units = [], residents = [], charges = [];
  for (const o of orgs || []) {
    units.push({ id: o.id, pay_code: o.pay_code || '', name: o.name });
    [o.master?.name, o.billing?.title, o.name].filter((x) => x && String(x).trim().split(/\s+/).length >= 2)
      .forEach((name) => residents.push({ unit_id: o.id, name }));
  }
  for (const p of pays || []) {
    if (!p.org_id || p.status === 'cancelled') continue;
    charges.push({ id: p.id, unit_id: p.org_id, month: String(p.period || p.created_at || '').slice(0, 7), kind: 'corp', title: p.ref,
      amount: Number(p.amount), status: p.status === 'paid' ? 'paid' : 'open', paid_amount: p.status === 'paid' ? Number(p.amount) : 0, paid_on: p.paid_at || null });
  }
  return { units, residents, charges };
}
/** Daha önce işlenmiş hareketlerin parmak izleri. */
export async function seenCorpTxns(fps){
  const c = await client(), seen = new Set();
  for (let i = 0; i < fps.length; i += 200) {
    const { data, error } = await c.from('corp_bank_txns').select('fp').in('fp', fps.slice(i, i + 200));
    if (error) throw error;
    (data || []).forEach((r) => seen.add(r.fp));
  }
  return seen;
}
/** Eşleşen havaleyle isteği ödendi yapar (paket, sözleşme uzaması, bildirim: "Ödeme alındı" ile aynı). Daha önce işlendiyse false. */
export async function applyCorpTxn(m, bank){
  if (m.parts.length !== 1) throw new Error(t('Bu ödeme birden çok isteği kapatıyor; istekleri tek tek "Ödeme alındı" ile işaretle.'));
  const c = await client();
  const { data, error } = await c.rpc('admin_corp_bank_apply', { pid: m.parts[0].charge.id, fp: m.txn.fp, txn_date: m.txn.date, amount: m.txn.amount, bank: bank || '' });
  if (error) throw error;
  return data;
}
