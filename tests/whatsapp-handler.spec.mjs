// whatsapp ve whatsapp-hook Edge Function'larının gerçek işleyicileri (supabase/functions/whatsapp*/index.ts), sahte Graph API ve sahte
// veritabanıyla: yetki, 24 saat kuralı, şablon, toplu gönderim (izin, vazgeçme, tekrar), webhook imzası, gelen mesaj ve durum.
import { test, expect } from '@playwright/test';
import { createHmac } from 'node:crypto';
import { withEdge, post } from './edge-harness.mjs';

const ADMIN = { id: '00000000-0000-0000-0000-00000000000e' }, USER = { id: '00000000-0000-0000-0000-00000000000a' };
const TOKEN = 'EAAG-gizli-erisim-jetonu', APP_SECRET = 'uygulama-gizlisi', VERIFY = 'dogrulama-degeri';
const ENV = () => ({
  SUPABASE_URL: 'https://x.supabase.co', SUPABASE_SECRET_KEYS: JSON.stringify({ default: 'sb_secret_test' }),
  WA_ACCESS_TOKEN: TOKEN, WA_PHONE_NUMBER_ID: 'PHONE1', WA_BUSINESS_ACCOUNT_ID: 'WABA1', WA_APP_SECRET: APP_SECRET, WA_VERIFY_TOKEN: VERIFY
});
const LID = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const TEMPLATES = [
  { name: 'tanitim', status: 'APPROVED', language: 'tr', category: 'MARKETING', components: [{ type: 'BODY', text: 'Merhaba {{1}}, {{2}} için anahtar tanıtımı.' }] },
  { name: 'taslak', status: 'PENDING', language: 'tr', category: 'MARKETING', components: [{ type: 'BODY', text: 'Onaysız' }] },
  { name: 'resimli', status: 'APPROVED', language: 'tr', category: 'MARKETING', components: [{ type: 'HEADER', format: 'IMAGE' }, { type: 'BODY', text: 'Resimli' }] },
  { name: 'duz', status: 'APPROVED', language: 'tr', category: 'UTILITY', components: [{ type: 'BODY', text: 'Düz metin' }] }
];

/** Sahte Supabase: select/eq/neq/in/gte/order/limit/maybeSingle/single, insert().select().single(), rpc. */
function fakeDb(state) {
  state.tables ??= {}; state.rpcCalls ??= []; state.inserts ??= [];
  const rows = (t) => (state.tables[t] ??= []);
  function from(table) {
    const q = { op: 'select', f: [], payload: null, order: null, lim: null };
    const run = async (mode) => {
      if (q.op === 'insert') {
        const r = { id: 'm' + (rows(table).length + 1), created_at: new Date().toISOString(), ...q.payload };
        rows(table).push(r); state.inserts.push([table, q.payload]);
        return { data: { ...r }, error: null };
      }
      let hit = rows(table).filter((r) => q.f.every((fn) => fn(r)));
      if (q.order) hit = [...hit].sort((a, b) => (a[q.order.k] < b[q.order.k] ? 1 : -1) * (q.order.asc ? -1 : 1));
      if (q.lim != null) hit = hit.slice(0, q.lim);
      if (mode === 'one') return { data: hit[0] ? { ...hit[0] } : null, error: null };
      return { data: hit.map((r) => ({ ...r })), error: null };
    };
    const b = {
      select() { return b; },
      eq(k, v) { q.f.push((r) => r[k] === v); return b; },
      neq(k, v) { q.f.push((r) => r[k] !== v); return b; },
      in(k, v) { q.f.push((r) => v.includes(r[k])); return b; },
      gte(k, v) { q.f.push((r) => r[k] >= v); return b; },
      order(k, o) { q.order = { k, asc: !!o?.ascending }; return b; },
      limit(n) { q.lim = n; return b; },
      insert(p) { q.op = 'insert'; q.payload = p; return b; },
      maybeSingle: () => run('one'), single: () => run('one'),
      then: (res, rej) => run('many').then(res, rej)
    };
    return b;
  }
  return {
    from,
    rpc: async (name, args) => { state.rpcCalls.push([name, args]); return state.rpcError ? { data: null, error: { message: 'veritabanı hatası' } } : { data: null, error: null }; },
    auth: { getUser: async (t) => (state.users[t] ? { data: { user: state.users[t] }, error: null } : { data: { user: null }, error: { message: 'yok' } }) }
  };
}

/** Sahte Graph: çağrılar kaydedilir; gönderimde sıradaki cevap kullanılır. */
function graph(opts = {}) {
  const calls = [];
  let n = 0;
  const fetch = async (url, init = {}) => {
    const u = String(url);
    if (u.includes('/rest/v1/function_logs')) return new Response(null, { status: 201 });
    const body = init.body ? JSON.parse(init.body) : null;
    calls.push({ url: u, method: init.method || 'GET', auth: init.headers?.authorization, body });
    if (u.includes('/message_templates')) return opts.tplFail ? Response.json({ error: { code: 190, message: 'Invalid OAuth ' + TOKEN } }, { status: 401 }) : Response.json({ data: TEMPLATES });
    if (u.includes('/messages')) {
      if (opts.sendError) return Response.json({ error: { code: opts.sendError, message: 'iç hata ayrıntısı +905320000000' } }, { status: 400 });
      return Response.json({ messages: [{ id: 'wamid.OUT' + ++n }] });
    }
    return new Response('{}', { status: 404 });
  };
  return { fetch, calls };
}

const call = (handler, body, token = 'admin-jetonu') => handler(post('https://x.supabase.co/functions/v1/whatsapp', body, token ? { authorization: 'Bearer ' + token } : {}));
const base = (extra = {}) => ({ users: { 'admin-jetonu': ADMIN, 'kullanici-jetonu': USER }, tables: { admins: [{ user_id: ADMIN.id }] }, ...extra });

test('whatsapp: jetonsuz 401, yönetici olmayan 403; status ayar durumunu söyler', async () => {
  const state = base(); const g = graph();
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: g.fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    expect((await call(handler, { action: 'status' }, null)).status).toBe(401);
    expect((await call(handler, { action: 'status' }, 'yanlis')).status).toBe(401);
    expect((await call(handler, { action: 'status' }, 'kullanici-jetonu')).status).toBe(403);
    const r = await call(handler, { action: 'status' });
    expect(await r.json()).toMatchObject({ ok: true, configured: true, webhook: true });
  });
  expect(g.calls).toEqual([]);
});

test('whatsapp: ayar eksikse 503; bilinmeyen eylem 400', async () => {
  const state = base(); const env = ENV(); delete env.WA_ACCESS_TOKEN;
  await withEdge('whatsapp/index.ts', { env, fetch: graph().fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    expect((await call(handler, { action: 'templates' })).status).toBe(503);
    expect(await (await call(handler, { action: 'status' })).json()).toMatchObject({ configured: false });
  });
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: graph().fetch, createClient: () => fakeDb(base()) }, async ({ handler }) => {
    expect((await call(handler, { action: 'sil' })).status).toBe(400);
  });
});

test('templates: yalnız onaylı ve gönderilebilir şablonlar (resimli üst bilgi ve onaysız elenir); jeton yalnız başlıkta', async () => {
  const g = graph();
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: g.fetch, createClient: () => fakeDb(base()) }, async ({ handler }) => {
    const r = await (await call(handler, { action: 'templates' })).json();
    expect(r.templates.map((t) => [t.name, t.vars])).toEqual([['tanitim', 2], ['duz', 0]]);
  });
  expect(g.calls[0].url).toContain('/WABA1/message_templates');
  expect(g.calls[0].url).not.toContain(TOKEN);
  expect(g.calls[0].auth).toBe('Bearer ' + TOKEN);
});

test('templates: Meta hatasında ham metin (jeton, numara) dönmez', async () => {
  const g = graph({ tplFail: true });
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: g.fetch, createClient: () => fakeDb(base()) }, async ({ handler }) => {
    const res = await call(handler, { action: 'templates' });
    const txt = await res.text();
    expect(res.status).toBe(502);
    expect(txt).not.toContain(TOKEN);
    expect(txt).toContain('yetkisiz');
  });
});

test('send: kişi 24 saatte yazmadıysa gitmez; yazdıysa gider ve kayda geçer', async () => {
  const state = base({ tables: { admins: [{ user_id: ADMIN.id }], wa_messages: [{ wa_id: '905320000000', direction: 'in', created_at: new Date(Date.now() - 30 * 3600e3).toISOString() }] } });
  const g = graph();
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: g.fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    let r = await (await call(handler, { action: 'send', to: '0532 000 00 00', text: 'Selam' })).json();
    expect(r.ok).toBe(false);
    expect(r.reason).toMatch(/24 saat/);
    expect(g.calls).toEqual([]);
    state.tables.wa_messages.push({ wa_id: '905320000000', direction: 'in', created_at: new Date(Date.now() - 3600e3).toISOString() });
    r = await (await call(handler, { action: 'send', to: '0532 000 00 00', lead_id: LID(1), text: 'Selam, size nasıl yardımcı olabilirim?' })).json();
    expect(r.ok).toBe(true);
    expect((await call(handler, { action: 'send', to: '123', text: 'x' })).status).toBe(400);
    expect((await call(handler, { action: 'send', to: '905320000000', text: '   ' })).status).toBe(400);
  });
  expect(g.calls).toHaveLength(1);
  expect(g.calls[0].url).toContain('/PHONE1/messages');
  expect(g.calls[0].body).toMatchObject({ messaging_product: 'whatsapp', to: '905320000000', type: 'text', text: { body: 'Selam, size nasıl yardımcı olabilirim?' } });
  const saved = state.inserts.find(([t]) => t === 'wa_messages')[1];
  expect(saved).toMatchObject({ lead_id: LID(1), wa_id: '905320000000', direction: 'out', kind: 'text', status: 'sent', wamid: 'wamid.OUT1', created_by: ADMIN.id });
});

test('send: Meta hatası genel Türkçe metne çevrilir, başarısız satır konuşmaya yazılır, ham ayrıntı sızmaz', async () => {
  const state = base({ tables: { admins: [{ user_id: ADMIN.id }], wa_messages: [{ wa_id: '905320000000', direction: 'in', created_at: new Date().toISOString() }] } });
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: graph({ sendError: 131026 }).fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    const res = await call(handler, { action: 'send', to: '905320000000', text: 'Selam' });
    const txt = await res.text();
    expect(JSON.parse(txt)).toMatchObject({ ok: false, reason: expect.stringMatching(/ulaştırılamadı/) });
    expect(txt).not.toContain('905320000000 ');
    expect(txt).not.toContain('iç hata');
  });
  expect(state.inserts.find(([t]) => t === 'wa_messages')[1]).toMatchObject({ status: 'failed', wamid: null, error: expect.stringMatching(/ulaştırılamadı/) });
});

test('template: değişkenler Graph gövdesine girer, kayıtta doldurulmuş metin saklanır; eksik değişken 400, bilinmeyen şablon reddedilir', async () => {
  const state = base(); const g = graph();
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: g.fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    expect((await call(handler, { action: 'template', to: '905320000000', template: 'tanitim', language: 'tr', params: ['Selin'] })).status).toBe(400);
    const bad = await (await call(handler, { action: 'template', to: '905320000000', template: 'taslak', language: 'tr', params: [] })).json();
    expect(bad.ok).toBe(false);
    const r = await (await call(handler, { action: 'template', to: '905320000000', template: 'tanitim', language: 'tr', params: ['Selin\n  Hanım', ''] })).json();
    expect(r.ok).toBe(true);
  });
  const sent = g.calls.find((c) => c.url.includes('/messages')).body;
  expect(sent.template).toMatchObject({ name: 'tanitim', language: { code: 'tr' }, components: [{ type: 'body', parameters: [{ type: 'text', text: 'Selin Hanım' }, { type: 'text', text: '-' }] }] });
  expect(state.inserts.find(([t]) => t === 'wa_messages')[1]).toMatchObject({ kind: 'template', template: 'tanitim', body: 'Merhaba Selin Hanım, - için anahtar tanıtımı.' });
});

test('bulk: yalnız izinli, vazgeçmemiş, numaralı ve son 7 günde almamış kişilere gider', async () => {
  const lead = (n, o) => ({ id: LID(n), name: 'Kişi ' + n, company: 'Kurum ' + n, plan: 'bes', phone: '0532 000 00 0' + n, wa_consent_at: '2026-12-01T00:00:00Z', wa_stop_at: null, ...o });
  const state = base({ tables: { admins: [{ user_id: ADMIN.id }], crm_leads: [
    lead(1, {}), lead(2, { wa_consent_at: null }), lead(3, { wa_stop_at: '2026-12-10T00:00:00Z' }), lead(4, { phone: '' }), lead(5, {}), lead(6, { company: '', plan: 'kurumsal' })
  ], wa_messages: [{ wa_id: '905320000005', direction: 'out', template: 'tanitim', status: 'sent', created_at: new Date(Date.now() - 2 * 864e5).toISOString() }] } });
  const g = graph();
  let out;
  await withEdge('whatsapp/index.ts', { env: ENV(), fetch: g.fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    expect((await call(handler, { action: 'bulk', template: 'tanitim', language: 'tr', lead_ids: [], map: ['ad', 'kurum'] })).status).toBe(400);
    expect((await call(handler, { action: 'bulk', template: 'tanitim', language: 'tr', lead_ids: [LID(1)], map: ['ad'] })).status).toBe(400);
    out = await (await call(handler, { action: 'bulk', template: 'tanitim', language: 'tr', lead_ids: [1, 2, 3, 4, 5, 6].map(LID), map: ['ad', 'kurum'] })).json();
  });
  expect(out).toMatchObject({ ok: true, sent: 2, failed: 0 });
  expect(Object.fromEntries(out.skipped.map((s) => [s.id, s.reason]))).toEqual({ [LID(2)]: 'izin', [LID(3)]: 'vazgecti', [LID(4)]: 'numara', [LID(5)]: 'tekrar' });
  const sends = g.calls.filter((c) => c.url.includes('/messages'));
  expect(sends.map((c) => c.body.to).sort()).toEqual(['905320000001', '905320000006']);
  expect(sends.find((c) => c.body.to === '905320000006').body.template.components[0].parameters[1].text).toBe('kurumunuz');
  expect(state.inserts.filter(([t]) => t === 'wa_messages').map(([, r]) => r.lead_id).sort()).toEqual([LID(1), LID(6)]);
});

/* ---- webhook ---- */

const sign = (raw) => 'sha256=' + createHmac('sha256', APP_SECRET).update(raw).digest('hex');
const hook = (handler, payload, sig) => {
  const raw = typeof payload === 'string' ? payload : JSON.stringify(payload);
  return handler(new Request('https://x.supabase.co/functions/v1/whatsapp-hook', { method: 'POST', headers: { 'content-type': 'application/json', 'x-hub-signature-256': sig ?? sign(raw) }, body: raw }));
};
const change = (value) => ({ object: 'whatsapp_business_account', entry: [{ id: 'WABA1', changes: [{ field: 'messages', value: { metadata: { phone_number_id: 'PHONE1' }, ...value } }] }] });

test('whatsapp-hook GET: doğru doğrulama değeriyle challenge döner, yanlışta 403', async () => {
  await withEdge('whatsapp-hook/index.ts', { env: ENV(), fetch: graph().fetch, createClient: () => fakeDb(base()) }, async ({ handler }) => {
    const u = (t) => `https://x.supabase.co/functions/v1/whatsapp-hook?hub.mode=subscribe&hub.verify_token=${t}&hub.challenge=12345`;
    const ok = await handler(new Request(u(VERIFY)));
    expect([ok.status, await ok.text()]).toEqual([200, '12345']);
    expect((await handler(new Request(u('yanlis')))).status).toBe(403);
    expect((await handler(new Request(u('')))).status).toBe(403);
  });
});

test('whatsapp-hook POST: imzasız ya da yanlış imzalı istek 401, veritabanına dokunmaz', async () => {
  const state = base();
  await withEdge('whatsapp-hook/index.ts', { env: ENV(), fetch: graph().fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    const p = change({ messages: [{ from: '905320000000', id: 'wamid.X', timestamp: '1765800000', type: 'text', text: { body: 'sahte' } }] });
    expect((await hook(handler, p, 'sha256=' + '0'.repeat(64))).status).toBe(401);
    expect((await hook(handler, p, '')).status).toBe(401);
    expect((await hook(handler, JSON.stringify(p) + ' ', sign(JSON.stringify(p)))).status).toBe(401);   // gövde imzadan sonra değişti
  });
  expect(state.rpcCalls).toEqual([]);
});

test('whatsapp-hook POST: gelen mesaj ve durum güncellemesi işlenir; medya yer tutucuya indirgenir; başka numaranın olayı yok sayılır', async () => {
  const state = base();
  await withEdge('whatsapp-hook/index.ts', { env: ENV(), fetch: graph().fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    const r = await hook(handler, change({
      contacts: [{ wa_id: '905320000000', profile: { name: 'Selin' } }],
      messages: [
        { from: '905320000000', id: 'wamid.1', timestamp: '1765800000', type: 'text', text: { body: 'Demo istiyorum' } },
        { from: '905320000000', id: 'wamid.2', timestamp: '1765800001', type: 'image', image: { caption: 'Logo' } },
        { from: '905320000000', id: 'wamid.3', timestamp: '1765800002', type: 'interactive', interactive: { button_reply: { title: 'Evet' } } }
      ],
      statuses: [{ id: 'wamid.OUT1', status: 'read', timestamp: '1765800003' }, { id: 'wamid.OUT2', status: 'failed', timestamp: '1765800004', errors: [{ code: 131026, title: 'iç ayrıntı' }] }]
    }));
    expect(r.status).toBe(200);
    const other = await hook(handler, { object: 'whatsapp_business_account', entry: [{ changes: [{ value: { metadata: { phone_number_id: 'BASKA' }, messages: [{ from: '905320000000', id: 'wamid.Z', type: 'text', text: { body: 'x' } }] } }] }] });
    expect(other.status).toBe(200);
    expect((await handler(new Request('https://x.supabase.co/functions/v1/whatsapp-hook', { method: 'POST', headers: { 'x-hub-signature-256': sign('{bozuk') }, body: '{bozuk' }))).status).toBe(400);
  });
  const ing = state.rpcCalls.filter(([n]) => n === 'wa_ingest').map(([, a]) => a);
  expect(ing).toHaveLength(3);
  expect(ing[0]).toMatchObject({ p_wa_id: '905320000000', p_wamid: 'wamid.1', p_kind: 'text', p_body: 'Demo istiyorum', p_name: 'Selin' });
  expect(ing[1]).toMatchObject({ p_kind: 'media', p_body: '[Görsel] Logo' });
  expect(ing[2]).toMatchObject({ p_kind: 'text', p_body: 'Evet' });
  const st = state.rpcCalls.filter(([n]) => n === 'wa_status').map(([, a]) => a);
  expect(st[0]).toMatchObject({ p_wamid: 'wamid.OUT1', p_status: 'read', p_error: '' });
  expect(st[1]).toMatchObject({ p_status: 'failed', p_error: expect.stringMatching(/ulaştırılamadı/) });
  expect(JSON.stringify(st)).not.toContain('iç ayrıntı');
});

test('whatsapp-hook POST: veritabanı hatasında 500 (Meta yeniden dener); webhook ayarı eksikse 503', async () => {
  const state = base({ rpcError: true });
  await withEdge('whatsapp-hook/index.ts', { env: ENV(), fetch: graph().fetch, createClient: () => fakeDb(state) }, async ({ handler }) => {
    const r = await hook(handler, change({ messages: [{ from: '905320000000', id: 'wamid.1', timestamp: '1', type: 'text', text: { body: 'x' } }] }));
    expect(r.status).toBe(500);
    expect(await r.text()).toBe('error');
  });
  const env = ENV(); delete env.WA_APP_SECRET;
  await withEdge('whatsapp-hook/index.ts', { env, fetch: graph().fetch, createClient: () => fakeDb(base()) }, async ({ handler }) => {
    expect((await hook(handler, change({}), 'x')).status).toBe(503);
  });
});
