// anahtar — WhatsApp webhook alıcısı (Supabase Edge Function, Deno). Meta gelen mesajları ve gönderim durumlarını buraya yollar.
// verify_jwt = false (config.toml): Meta oturum jetonu taşımaz; istek Meta imzasıyla doğrulanır (X-Hub-Signature-256, WA_APP_SECRET).
//
// GET  ?hub.mode=subscribe&hub.verify_token=…&hub.challenge=…   Meta'nın adres doğrulaması (WA_VERIFY_TOKEN)
// POST                                                          gelen mesaj → public.wa_ingest, durum → public.wa_status
//
// Kurulum: docs/whatsapp.md (Meta uygulaması → WhatsApp → Yapılandırma → Webhook adresi + "messages" alanı).
// Hata gövdeleri genel; ayrıntı function_logs ve Sentry'de. Müşteri numarası ve mesaj metni log'a yazılmaz.

import { serviceClient } from '../_shared/keys.ts';
import { errorText, waNumber } from '../_shared/whatsapp.ts';
import { logger } from '../_shared/log.ts';
import { sentryServe } from '../_shared/sentry.ts';

const log = logger('whatsapp-hook');
const env = (k: string) => Deno.env.get(k) ?? '';
const admin = serviceClient();

function safeEqual(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let d = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) d |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return d === 0;
}

async function signature(raw: string): Promise<string> {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(env('WA_APP_SECRET')), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const mac = new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(raw)));
  return 'sha256=' + [...mac].map((b) => b.toString(16).padStart(2, '0')).join('');
}

const MEDIA: Record<string, string> = { image: '[Görsel]', video: '[Video]', audio: '[Ses]', document: '[Belge]', sticker: '[Çıkartma]' };

/** Gelen mesajı (tür ne olursa olsun) kayıt metnine indirger; medya indirilmez. */
function describe(m: any): { kind: string; body: string } {
  switch (m.type) {
    case 'text': return { kind: 'text', body: String(m.text?.body ?? '') };
    case 'button': return { kind: 'text', body: String(m.button?.text ?? m.button?.payload ?? '') };
    case 'interactive': return { kind: 'text', body: String(m.interactive?.button_reply?.title ?? m.interactive?.list_reply?.title ?? '') };
    case 'image': case 'video': case 'audio': case 'document': case 'sticker': {
      const cap = String(m[m.type]?.caption ?? '').trim();
      return { kind: 'media', body: MEDIA[m.type] + (cap ? ' ' + cap : '') };
    }
    case 'location': return { kind: 'other', body: '[Konum]' };
    case 'contacts': return { kind: 'other', body: '[Kişi kartı]' };
    case 'reaction': return { kind: 'other', body: '[Tepki] ' + String(m.reaction?.emoji ?? '') };
    default: return { kind: 'other', body: '[Desteklenmeyen mesaj]' };
  }
}

sentryServe('whatsapp-hook', async (req) => {
  if (!env('WA_APP_SECRET') || !env('WA_VERIFY_TOKEN')) { await log.warn('webhook ayarı eksik (WA_APP_SECRET / WA_VERIFY_TOKEN)'); return new Response('not configured', { status: 503 }); }

  if (req.method === 'GET') {
    const q = new URL(req.url).searchParams;
    if (q.get('hub.mode') === 'subscribe' && safeEqual(q.get('hub.verify_token') ?? '', env('WA_VERIFY_TOKEN'))) return new Response(q.get('hub.challenge') ?? '', { status: 200 });
    return new Response('forbidden', { status: 403 });
  }
  if (req.method !== 'POST') return new Response('method', { status: 405 });

  const raw = await req.text();
  if (raw.length > 1_000_000 || !safeEqual(req.headers.get('x-hub-signature-256') ?? '', await signature(raw))) return new Response('unauthorized', { status: 401 });
  let payload: any;
  try { payload = JSON.parse(raw); } catch { return new Response('bad request', { status: 400 }); }
  if (payload?.object !== 'whatsapp_business_account') return new Response('ok', { status: 200 });

  let failed = false;
  for (const entry of payload.entry ?? []) {
    for (const ch of entry.changes ?? []) {
      const v = ch?.value;
      if (!v || (env('WA_PHONE_NUMBER_ID') && v.metadata?.phone_number_id !== env('WA_PHONE_NUMBER_ID'))) continue;
      const names = new Map<string, string>((v.contacts ?? []).map((c: any) => [String(c.wa_id), String(c.profile?.name ?? '')]));
      for (const m of v.messages ?? []) {
        const from = waNumber(m.from);
        if (!from || !m.id) continue;
        const d = describe(m);
        const { error } = await admin.rpc('wa_ingest', { p_wa_id: from, p_wamid: String(m.id), p_kind: d.kind, p_body: d.body, p_name: names.get(String(m.from)) ?? '', p_at: new Date(Number(m.timestamp) * 1000 || Date.now()).toISOString() });
        if (error) { failed = true; await log.error('wa_ingest', error.message); }
      }
      for (const s of v.statuses ?? []) {
        if (!s.id) continue;
        const e = s.errors?.[0];
        const { error } = await admin.rpc('wa_status', { p_wamid: String(s.id), p_status: String(s.status), p_at: new Date(Number(s.timestamp) * 1000 || Date.now()).toISOString(), p_error: s.status === 'failed' ? errorText(Number(e?.code)) : '' });
        if (error) { failed = true; await log.error('wa_status', error.message); }
      }
    }
  }
  // Başarısız kayıtta 500: Meta yeniden dener; yinelenen wamid zaten atlanır.
  return new Response(failed ? 'error' : 'ok', { status: failed ? 500 : 200 });
});
