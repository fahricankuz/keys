// WhatsApp CRM (migration whatsapp_crm): yalnız yönetici okur/okundu işaretler/siler; yazma yalnız sunucudan (wa_ingest, wa_status);
// numara eşleşmesi, yinelenen mesaj, "DUR" ile vazgeçme, bildirim ve durum sırası.
import { test, expect } from '@playwright/test';
import { newDb, ID, tryCall } from './db-helpers.mjs';

let db, as, q;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { ({ db, as, q } = await newDb()); });

const LEAD = '00000000-0000-4000-8000-0000000000a1';
const DENIED = /row-level|policy|denied|permission/i;

test('wa_norm: Türkiye numaraları uluslararası biçime çevrilir, geçersiz numara boş döner', async () => {
  await as(null);
  const n = async (v) => (await q(`select public.wa_norm($1) as n`, [v]))[0].n;
  expect(await n('0532 000 00 00')).toBe('905320000000');
  expect(await n('532 000 00 00')).toBe('905320000000');
  expect(await n('+90 532 000 00 00')).toBe('905320000000');
  expect(await n('00905320000000')).toBe('905320000000');
  expect(await n('12345')).toBe('');
  expect(await n('')).toBe('');
});

test('gelen mesaj: numaradan kişi bulunur, yinelenen wamid atlanır, yöneticiye bildirim düşer', async () => {
  await db.exec(`reset role`);
  await q(`insert into public.crm_leads (id, name, phone) values ('${LEAD}', 'Selin Site', '0532 000 00 00')`);
  const r1 = (await q(`select public.wa_ingest('905320000000', 'wamid.A', 'text', 'Merhaba, demo istiyorum', 'Selin', now()) as id`))[0].id;
  expect(r1).toBeTruthy();
  const dup = (await q(`select public.wa_ingest('905320000000', 'wamid.A', 'text', 'Merhaba, demo istiyorum', 'Selin', now()) as id`))[0].id;
  expect(dup).toBeNull();
  const m = await q(`select lead_id, direction, status, body from public.wa_messages`);
  expect(m).toHaveLength(1);
  expect(m[0]).toMatchObject({ lead_id: LEAD, direction: 'in', status: 'received', body: 'Merhaba, demo istiyorum' });
  const nt = await q(`select title, user_id from public.notifications where tag = 'wa-wamid.A'`);
  expect(nt).toHaveLength(1);
  expect(nt[0]).toMatchObject({ title: 'WhatsApp: Selin Site', user_id: ID.A });
  // tanınmayan numara: kişisiz kayıt, başlıkta numara
  await q(`select public.wa_ingest('905559998877', 'wamid.B', 'text', 'Fiyat?', '', now())`);
  expect((await q(`select lead_id from public.wa_messages where wamid = 'wamid.B'`))[0].lead_id).toBeNull();
  expect((await q(`select title from public.notifications where tag = 'wa-wamid.B'`))[0].title).toBe('WhatsApp: +905559998877');
});

test('"DUR" yazan kişinin toplu gönderimi kapanır; sıradan mesaj kapatmaz', async () => {
  await db.exec(`reset role`);
  await q(`update public.crm_leads set wa_consent_at = now() where id = '${LEAD}'`);
  expect((await q(`select wa_stop_at from public.crm_leads where id = '${LEAD}'`))[0].wa_stop_at).toBeNull();
  await q(`select public.wa_ingest('905320000000', 'wamid.C', 'text', 'Teşekkürler', '', now())`);
  expect((await q(`select wa_stop_at from public.crm_leads where id = '${LEAD}'`))[0].wa_stop_at).toBeNull();
  await q(`select public.wa_ingest('905320000000', 'wamid.D', 'text', '  Dur ', '', now())`);
  expect((await q(`select wa_stop_at from public.crm_leads where id = '${LEAD}'`))[0].wa_stop_at).not.toBeNull();
});

test('durum güncellemesi yalnız ileri gider; failed hatayı yazar', async () => {
  await db.exec(`reset role`);
  await q(`insert into public.wa_messages (lead_id, wa_id, direction, kind, body, wamid, status) values ('${LEAD}', '905320000000', 'out', 'text', 'Selam', 'wamid.O1', 'sent')`);
  const st = async (s, e = '') => (await q(`select public.wa_status('wamid.O1', $1, now(), $2) as ok`, [s, e]))[0].ok;
  expect(await st('read')).toBe(true);
  expect(await st('delivered')).toBe(false);      // geri adım yok
  expect((await q(`select status from public.wa_messages where wamid = 'wamid.O1'`))[0].status).toBe('read');
  expect(await st('bilinmeyen')).toBe(false);
  await q(`insert into public.wa_messages (wa_id, direction, body, wamid, status) values ('905320000000', 'out', 'x', 'wamid.O2', 'sent')`);
  expect((await q(`select public.wa_status('wamid.O2', 'failed', now(), 'Numara WhatsApp kullanmıyor') as ok`))[0].ok).toBe(true);
  expect((await q(`select status, error from public.wa_messages where wamid = 'wamid.O2'`))[0]).toMatchObject({ status: 'failed', error: 'Numara WhatsApp kullanmıyor' });
  expect((await q(`select public.wa_status('yok', 'read', now(), '') as ok`))[0].ok).toBe(false);
});

test('yönetici mesajları okur, okundu işaretler, siler; yazamaz', async () => {
  await as(ID.A);
  expect((await q(`select count(*)::int as n from public.wa_messages`))[0].n).toBeGreaterThan(3);
  await q(`update public.wa_messages set read_at = now() where wamid = 'wamid.A'`);
  expect((await q(`select read_at from public.wa_messages where wamid = 'wamid.A'`))[0].read_at).not.toBeNull();
  expect(await tryCall(db, `update public.wa_messages set body = 'değişti' where wamid = 'wamid.A'`)).toMatch(DENIED);
  expect(await tryCall(db, `insert into public.wa_messages (wa_id, direction, body) values ('905320000000', 'out', 'sahte')`)).toMatch(DENIED);
  await q(`delete from public.wa_messages where wamid = 'wamid.B'`);
  expect(await q(`select 1 from public.wa_messages where wamid = 'wamid.B'`)).toEqual([]);
});

test('yönetici olmayan kullanıcı mesajları göremez, değiştiremez; sunucu işlevlerini çağıramaz', async () => {
  await as(ID.L);
  expect(await q(`select 1 from public.wa_messages`)).toEqual([]);
  await q(`delete from public.wa_messages`);
  await as(ID.A);
  expect((await q(`select count(*)::int as n from public.wa_messages`))[0].n).toBeGreaterThan(0);   // silme etkisiz kaldı
  await as(ID.L);
  expect(await tryCall(db, `select public.wa_ingest('905320000000', 'wamid.X', 'text', 'sahte', '', now())`)).toMatch(DENIED);
  expect(await tryCall(db, `select public.wa_status('wamid.O1', 'failed', now(), '')`)).toMatch(DENIED);
  await as(null, true);
  expect(await tryCall(db, `select public.wa_ingest('905320000000', 'wamid.Y', 'text', 'sahte', '', now())`)).toMatch(DENIED);
});

test('kişi silinince konuşması da silinir; tablo kısıtları', async () => {
  await db.exec(`reset role`);
  await q(`delete from public.crm_leads where id = '${LEAD}'`);
  expect(await q(`select 1 from public.wa_messages where lead_id = '${LEAD}'`)).toEqual([]);
  expect(await tryCall(db, `insert into public.wa_messages (wa_id, direction, body) values ('12', 'in', 'x')`)).toMatch(/check/);
  expect(await tryCall(db, `insert into public.wa_messages (wa_id, direction, body, status) values ('905320000000', 'in', 'x', 'bilinmeyen')`)).toMatch(/check/);
});
