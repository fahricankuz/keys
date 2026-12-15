// anahtar — WhatsApp gönderimi (Supabase Edge Function, Deno). Yalnız anahtar yöneticisi, kendi oturum jetonuyla çağırır
// (Authorization: Bearer <jeton>); gövde { action, ... }. Gelen mesajlar ve durumlar whatsapp-hook fonksiyonundan gelir.
//
// action:
//   status                      ayarlar tam mı, hangi numara
//   templates                   Meta'da ONAYLI ve bu uygulamanın gönderebildiği şablonlar
//   send     { to, lead_id?, text }                     serbest metin; yalnız kişi son 24 saatte yazdıysa
//   template { to, lead_id?, template, language, params[] }   onaylı şablon (24 saat kuralı yok, pazarlama izni kişide aranmaz: tek tek elle)
//   bulk     { template, language, lead_ids[], map[] }  izinli kişilere şablon; map: değişken başına 'ad' | 'kurum' | 'paket'
//
// Toplu gönderim yalnız wa_consent_at dolu, wa_stop_at boş, geçerli numaralı kişilere gider; aynı şablon aynı numaraya 7 günde bir gider.
// Kurulum: supabase functions deploy whatsapp   (gizli değişkenler _shared/whatsapp.ts başlığında; ayrıntı docs/whatsapp.md)

import { serviceClient } from '../_shared/keys.ts';
import { graph, waConfigured, waMissing, waNumber, errorText, renderBody, cleanParam, usableTemplates, varCount, waPhoneId, type Tpl } from '../_shared/whatsapp.ts';
import { logger } from '../_shared/log.ts';
import { sentryServe } from '../_shared/sentry.ts';

const log = logger('whatsapp');
const env = (k: string) => Deno.env.get(k) ?? '';
const admin = serviceClient();
const CORS = {
  'access-control-allow-origin': '*',
  'access-control-allow-headers': 'authorization, x-client-info, apikey, content-type',
  'access-control-allow-methods': 'POST, OPTIONS'
};
const json = (b: unknown, status = 200) => Response.json(b, { status, headers: CORS });
const PLAN: Record<string, string> = { tek: 'Başlangıç', bes: 'Profesyonel', kurumsal: 'Kurumsal' };
const DAY = 864e5;

type Sent = { ok: boolean; reason?: string; id?: string };

/** Mesajı Graph'a verir ve sonucu wa_messages'a yazar (başarısız da yazılır: konuşmada görünür). */
async function deliver(uid: string, to: string, leadId: string | null, payload: Record<string, unknown>, rec: { kind: 'text' | 'template'; body: string; template?: string }): Promise<Sent> {
  const r = await graph(`/${waPhoneId()}/messages`, { method: 'POST', body: { messaging_product: 'whatsapp', to, ...payload } });
  const wamid: string | null = r.ok ? (r.data?.messages?.[0]?.id ?? null) : null;
  if (!r.ok) await log.warn('whatsapp gönderilemedi', { status: r.status, code: r.code, message: r.message });
  const reason = r.ok ? '' : errorText(r.code);
  const { data, error } = await admin.from('wa_messages').insert({
    lead_id: leadId, wa_id: to, direction: 'out', kind: rec.kind, body: rec.body, template: rec.template ?? '', wamid,
    status: r.ok ? 'sent' : 'failed', error: reason, created_by: uid, status_at: new Date().toISOString()
  }).select('id').single();
  if (error) await log.error('wa_messages yazılamadı', error.message);
  return { ok: r.ok, reason, id: data?.id };
}

async function loadTemplates(): Promise<{ ok: boolean; list: Tpl[]; reason?: string }> {
  const r = await graph(`/${env('WA_BUSINESS_ACCOUNT_ID')}/message_templates?fields=name,status,language,category,components&limit=100`);
  if (!r.ok) { await log.warn('şablonlar okunamadı', { status: r.status, code: r.code, message: r.message }); return { ok: false, list: [], reason: errorText(r.code) }; }
  return { ok: true, list: usableTemplates(r.data?.data ?? []) };
}

const tplPayload = (t: Tpl, params: string[]) => ({
  type: 'template',
  template: { name: t.name, language: { code: t.language }, components: t.vars ? [{ type: 'body', parameters: params.slice(0, t.vars).map((text) => ({ type: 'text', text })) }] : [] }
});

/** Toplu gönderimde değişken değeri: kişiden. */
function fromLead(src: string, l: any): string {
  if (src === 'kurum') return String(l.company || '').trim() || 'kurumunuz';
  if (src === 'paket') return PLAN[l.plan] ?? '';
  return String(l.name || '').trim().split(/\s+/)[0] || 'merhaba';
}

sentryServe('whatsapp', async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'method' }, 405);
  const jwt = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
  if (!jwt) return json({ error: 'unauthorized' }, 401);
  const { data: who, error: authErr } = await admin.auth.getUser(jwt);
  if (authErr || !who?.user) return json({ error: 'unauthorized' }, 401);
  const uid = who.user.id;
  const { data: isAdmin } = await admin.from('admins').select('user_id').eq('user_id', uid).maybeSingle();
  if (!isAdmin) return json({ error: 'forbidden' }, 403);

  const body = await req.json().catch(() => ({}));
  const action = String(body?.action ?? '');
  if (action === 'status') return json({ ok: true, configured: waConfigured(), webhook: !!env('WA_APP_SECRET') && !!env('WA_VERIFY_TOKEN') });
  if (!waConfigured()) { await log.warn('whatsapp ayarı eksik', waMissing()); return json({ error: 'not_configured' }, 503); }

  if (action === 'templates') {
    const t = await loadTemplates();
    return t.ok ? json({ ok: true, templates: t.list }) : json({ ok: false, reason: t.reason }, 502);
  }

  const leadIdOf = (v: unknown) => (typeof v === 'string' && /^[0-9a-f-]{36}$/i.test(v) ? v : null);

  if (action === 'send') {
    const to = waNumber(body?.to), text = String(body?.text ?? '').trim();
    if (!to) return json({ error: 'to' }, 400);
    if (!text || text.length > 4096) return json({ error: 'text' }, 400);
    const { data: last } = await admin.from('wa_messages').select('created_at').eq('wa_id', to).eq('direction', 'in').order('created_at', { ascending: false }).limit(1).maybeSingle();
    if (!last || Date.now() - Date.parse(last.created_at) > DAY) return json({ ok: false, reason: errorText(131047) });
    const r = await deliver(uid, to, leadIdOf(body?.lead_id), { type: 'text', text: { body: text, preview_url: true } }, { kind: 'text', body: text });
    return json({ ok: r.ok, reason: r.reason });
  }

  if (action === 'template') {
    const to = waNumber(body?.to);
    if (!to) return json({ error: 'to' }, 400);
    const t = await loadTemplates();
    if (!t.ok) return json({ ok: false, reason: t.reason }, 502);
    const tpl = t.list.find((x) => x.name === body?.template && x.language === body?.language);
    if (!tpl) return json({ ok: false, reason: errorText(132001) });
    const params = (Array.isArray(body?.params) ? body.params : []).map(cleanParam);
    if (params.length < tpl.vars) return json({ error: 'params' }, 400);
    const r = await deliver(uid, to, leadIdOf(body?.lead_id), tplPayload(tpl, params), { kind: 'template', template: tpl.name, body: renderBody(tpl.body, params) });
    return json({ ok: r.ok, reason: r.reason });
  }

  if (action === 'bulk') {
    const ids = [...new Set((Array.isArray(body?.lead_ids) ? body.lead_ids : []).map(leadIdOf).filter(Boolean))] as string[];
    if (!ids.length || ids.length > 100) return json({ error: 'lead_ids' }, 400);
    const t = await loadTemplates();
    if (!t.ok) return json({ ok: false, reason: t.reason }, 502);
    const tpl = t.list.find((x) => x.name === body?.template && x.language === body?.language);
    if (!tpl) return json({ ok: false, reason: errorText(132001) });
    const map: string[] = Array.isArray(body?.map) ? body.map.map(String) : [];
    if (map.length < tpl.vars) return json({ error: 'map' }, 400);
    const { data: leads, error } = await admin.from('crm_leads').select('id, name, company, plan, phone, wa_consent_at, wa_stop_at').in('id', ids);
    if (error) { await log.error('kişiler okunamadı', error.message); return json({ error: 'server' }, 500); }
    const since = new Date(Date.now() - 7 * DAY).toISOString();
    const result = { sent: 0, failed: 0, skipped: [] as { id: string; reason: string }[] };
    const todo: { l: any; to: string }[] = [];
    for (const l of leads ?? []) {
      const to = waNumber(l.phone);
      if (!to) { result.skipped.push({ id: l.id, reason: 'numara' }); continue; }
      if (!l.wa_consent_at) { result.skipped.push({ id: l.id, reason: 'izin' }); continue; }
      if (l.wa_stop_at) { result.skipped.push({ id: l.id, reason: 'vazgecti' }); continue; }
      const { data: dup } = await admin.from('wa_messages').select('id').eq('wa_id', to).eq('direction', 'out').eq('template', tpl.name).neq('status', 'failed').gte('created_at', since).limit(1);
      if (dup && dup.length) { result.skipped.push({ id: l.id, reason: 'tekrar' }); continue; }
      todo.push({ l, to });
    }
    for (let i = 0; i < todo.length; i += 5) {
      await Promise.all(todo.slice(i, i + 5).map(async ({ l, to }) => {
        const params = map.slice(0, tpl.vars).map((s) => cleanParam(fromLead(s, l)));
        const r = await deliver(uid, to, l.id, tplPayload(tpl, params), { kind: 'template', template: tpl.name, body: renderBody(tpl.body, params) });
        if (r.ok) result.sent++; else result.failed++;
      }));
    }
    return json({ ok: true, ...result });
  }

  return json({ error: 'action' }, 400);
});
