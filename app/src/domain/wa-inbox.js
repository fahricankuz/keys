/* WhatsApp gelen kutusu (yönetici paneli → CRM → Mesajlar): konuşmalar, gönderim ve toplu şablon (migration whatsapp_crm,
   Edge Function whatsapp / whatsapp-hook). Mesajlar wa_messages'tan okunur; gönderim yalnız `whatsapp` fonksiyonundan geçer
   (Meta anahtarı sunucuda kalır). Tablo henüz yoksa (site migration'dan önce yayınlanır) ekran "güncelleme sonrası açılır" der. */
import { t } from './i18n.js';
import { waNumber } from './wa.js';

export const WINDOW_MS = 24 * 3600 * 1000;
const LIMIT = 2000;

async function db(){ const { client } = await import('./backend.js'); return client(); }
const missing = (e) => !!e && (e.code === '42P01' || e.code === 'PGRST205' || /wa_messages/.test(e.message || ''));

/** Son LIMIT mesaj (eskiden yeniye). */
export async function loadWaMessages(){
  const r = await (await db()).from('wa_messages').select('*').order('created_at', { ascending: false }).limit(LIMIT);
  if (missing(r.error)) return { messages: [], unavailable: true };
  if (r.error) throw r.error;
  return { messages: (r.data || []).slice().reverse(), unavailable: false };
}

/** Kişi kendi yazdıktan sonraki 24 saat: serbest metin yalnız bu sürede gider (Meta kuralı). */
export function windowOpen(msgs, now = Date.now()){
  const last = [...msgs].reverse().find((m) => m.direction === 'in');
  return !!last && now - Date.parse(last.created_at) <= WINDOW_MS;
}
export const unreadCount = (msgs) => msgs.filter((m) => m.direction === 'in' && !m.read_at).length;

/** Konuşmalar numaraya göre; kişi, mesajdaki lead_id'den ya da telefondan bulunur. En yeni üstte. */
export function threadsOf(messages, leads = []){
  const byId = new Map(leads.map((l) => [l.id, l]));
  const byNum = new Map();
  leads.forEach((l) => { const n = waNumber(l.phone); if (n && !byNum.has(n)) byNum.set(n, l); });
  const map = new Map();
  messages.forEach((m) => { if (!map.has(m.wa_id)) map.set(m.wa_id, []); map.get(m.wa_id).push(m); });
  return [...map.entries()].map(([waId, msgs]) => {
    const lead = (msgs.map((m) => m.lead_id && byId.get(m.lead_id)).find(Boolean)) || byNum.get(waId) || null;
    const profile = [...msgs].reverse().map((m) => m.sender_name).find(Boolean) || '';
    const last = msgs[msgs.length - 1];
    return { waId, msgs, lead, name: (lead && lead.name) || profile || '+' + waId, last, lastAt: Date.parse(last.created_at) || 0, unread: unreadCount(msgs), open: windowOpen(msgs) };
  }).sort((a, b) => b.lastAt - a.lastAt);
}

/** Toplu gönderime uygun kişiler: izin işaretli, vazgeçmemiş, geçerli numaralı. */
export const eligible = (l) => !!l.wa_consent_at && !l.wa_stop_at && !!waNumber(l.phone);

export const VAR_SOURCES = () => [['ad', t('Adı')], ['kurum', t('Kurum')], ['paket', t('Paket')]];
const FIRST = (name) => String(name || '').trim().split(/\s+/)[0] || '';
const PLAN = { tek: 'Başlangıç', bes: 'Profesyonel', kurumsal: 'Kurumsal' };
/** Tek kişiye şablon değişkeni önerisi (gönderim öncesi düzenlenebilir): {{1}} ad, {{2}} kurum, {{3}} paket, sonrası boş. */
export function suggestParams(vars, lead){
  const l = lead || {};
  return ['ad', 'kurum', 'paket'].slice(0, vars).map((k) => (k === 'ad' ? FIRST(l.name) : k === 'kurum' ? (l.company || '') : (PLAN[l.plan] || ''))).concat(Array(Math.max(0, vars - 3)).fill(''));
}
export const fillBody = (body, params) => String(body || '').replace(/\{\{(\d+)\}\}/g, (_m, i) => params[Number(i) - 1] || '…');

/** whatsapp fonksiyonunu çağırır; sonuç her zaman { ok, reason?, ...} (Meta hatası ya da ayar eksikliği metne çevrilir). */
async function invoke(body){
  const c = await db();
  const r = await c.functions.invoke('whatsapp', { body });
  if (r.error){
    let j = null;
    try { j = await r.error.context.json(); } catch { /* gövde yok */ }
    if (j && j.reason) return { ok: false, reason: j.reason };
    if (j && j.error === 'not_configured') return { ok: false, reason: 'WhatsApp bağlantısı henüz kurulmadı.' };
    return { ok: false, reason: 'İşlem başarısız oldu. Biraz sonra yeniden dene.' };
  }
  return r.data || { ok: false, reason: 'İşlem başarısız oldu. Biraz sonra yeniden dene.' };
}
export const waStatus = () => invoke({ action: 'status' });
export const waTemplates = () => invoke({ action: 'templates' });
export const sendText = (to, leadId, text) => invoke({ action: 'send', to, lead_id: leadId || null, text });
export const sendTemplate = (to, leadId, tpl, params) => invoke({ action: 'template', to, lead_id: leadId || null, template: tpl.name, language: tpl.language, params });
export const sendBulk = (tpl, leadIds, map) => invoke({ action: 'bulk', template: tpl.name, language: tpl.language, lead_ids: leadIds, map });

function must(r){ if (r.error) throw r.error; return r.data; }
export async function markRead(waId){
  must(await (await db()).from('wa_messages').update({ read_at: new Date().toISOString() }).eq('wa_id', waId).eq('direction', 'in').is('read_at', null));
}
export async function deleteThread(waId){ must(await (await db()).from('wa_messages').delete().eq('wa_id', waId)); }

export const BULK_SKIP = () => ({ izin: t('izin işaretli değil'), vazgecti: t('vazgeçti'), numara: t('numara geçersiz'), tekrar: t('son 7 günde aynı şablon gitti') });
