// Arşiv silme (migration arsiv_silme, Aşama 2b): kapanıştan 1 yıl sonra uyarı (eski kiracı ve mülk sahibine, bir kez), 23 gün sonra
// hatırlatma, 30. gün silme: döneme ait belgeler ve dosyalar kuyruğa alınır, dekont / mesaj eki bağlantısı kalkar, ödeme kaydı kalır,
// mülke ait belge ve yeni dönemin dosyası kalır, eski kiracının arşivi kapanır. Site dönemi için aynı. Kullanıcı çağıramaz. PGlite.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

let db, as, q, tid, closed;
const reset = () => as(null);
const n = async (sql, params) => Number((await q(sql, params))[0].n);
const at = (days) => `(select closed_at + interval '1 year' + interval '${days} days' from public.tenancies where id = '${tid}')`;

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await as(ID.T);
  await q(`insert into public.payments (property_id, month, kind, status, amount, receipt_path) values ('p1', '2025-03', 'kira', 'review', 30000, 'p1/dekont.jpg')`);
  await q(`insert into public.messages (id, property_id, from_role, body, image_path) values ('m1', 'p1', 'tenant', 'Foto', 'p1/foto.jpg')`);
  await q(`insert into public.documents (id, property_id, cat, name, path) values ('d1', 'p1', 'Kimlik', 'Kimlik', 'p1/kimlik.pdf')`);
  await reset();
  await q(`insert into public.documents (id, property_id, cat, name, path, uploaded_by) values ('dg', 'p1', 'DASK', 'DASK', 'p1/dask.pdf', $1)`, [ID.L]);
  await q(`update public.documents set tenancy_id = null where id = 'dg'`);
  await q(`insert into storage.objects (bucket_id, name, owner) values ('evim', 'p1/dekont.jpg', $1), ('evim', 'p1/foto.jpg', $1), ('evim', 'p1/kimlik.pdf', $1),
           ('evim', 'p1/tutanak-salon.jpg', $2), ('evim', 'p1/dask.pdf', $2)`, [ID.T, ID.L]);
  await as(ID.L);
  [{ tenancy_close: tid }] = await q(`select public.tenancy_close('p1')`);
  await reset();
  [{ c: closed }] = await q(`select closed_at c from public.tenancies where id = $1`, [tid]);
});

test('kullanıcı silme ve kuyruk işlevlerini çağıramaz', async () => {
  await as(ID.L);
  for (const sql of [`select public.archive_daily()`, `select public.tenancy_archive_delete('${tid}')`, `select * from public.storage_purge_take(10)`, `select * from public.storage_purge`])
    expect(await tryCall(db, sql)).toMatch(/permission denied/);
});

test('1 yıl dolmadan bir şey olmaz; 1. yılda uyarı bir kez; 23. günde hatırlatma; alıcılar eski kiracı ve mülk sahibi', async () => {
  await reset();
  expect((await q(`select public.archive_daily(${at(-1)}) r`))[0].r).toEqual({ warned: 0, reminded: 0, deleted: 0 });
  expect((await q(`select public.archive_daily(${at(0)}) r`))[0].r.warned).toBe(2);
  expect((await q(`select public.archive_daily(${at(1)}) r`))[0].r.warned).toBe(0);           // bir kez
  const notes = await q(`select user_id, title, tag, url from public.notifications where tag like 'acct-arsiv-warn-%' order by user_id`);
  expect(notes.map((x) => x.user_id).sort()).toEqual([ID.L, ID.T].sort());
  expect(notes[0].title).toBe('Arşiv 30 gün sonra silinecek');
  expect(notes[0].url).toBe('/uygulama/arsiv?t=' + tid);
  expect((await q(`select public.archive_daily(${at(23)}) r`))[0].r.reminded).toBe(2);
  expect((await q(`select public.archive_daily(${at(24)}) r`))[0].r.reminded).toBe(0);
});

test('30. gün silme: döneme ait belge ve dosyalar gider, ödeme kaydı ve mülke ait belge kalır; eski kiracı arşivi kapanır', async () => {
  await reset();
  expect((await q(`select public.archive_daily(${at(30)}) r`))[0].r.deleted).toBe(1);
  expect(await n(`select count(*) n from public.documents where id = 'd1'`)).toBe(0);
  expect(await n(`select count(*) n from public.documents where id = 'dg'`)).toBe(1);
  const [pay] = await q(`select amount::int a, receipt_path from public.payments where property_id = 'p1' and month = '2025-03'`);
  expect(pay).toEqual({ a: 30000, receipt_path: null });
  expect((await q(`select image_path from public.messages where id = 'm1'`))[0].image_path).toBeNull();
  const purge = (await q(`select path from public.storage_purge order by path`)).map((x) => x.path);
  for (const p of ['p1/dekont.jpg', 'p1/foto.jpg', 'p1/kimlik.pdf', 'p1/tutanak-salon.jpg']) expect(purge).toContain(p);
  expect(purge).not.toContain('p1/dask.pdf');
  expect((await q(`select archive_deleted_at is not null d, inspect from public.tenancies where id = $1`, [tid]))[0]).toEqual({ d: true, inspect: null });
  expect(await n(`select count(*) n from public.admin_audit where action = 'archive.delete' and target = $1`, [tid])).toBe(1);
  await as(ID.T);
  expect((await q(`select public.my_past_tenancies() l`))[0].l).toEqual([]);
  // İkinci çalıştırma bir şey silmez.
  await reset();
  expect((await q(`select public.archive_daily(${at(31)}) r`))[0].r.deleted).toBe(0);
});

test('kuyruk: dosyalar alınır, silinince kuyruktan çıkar; 5 denemeden sonra bırakılır', async () => {
  await reset();
  const taken = await q(`select * from public.storage_purge_take(3)`);
  expect(taken).toHaveLength(3);
  expect((await q(`select public.storage_purge_done($1) n`, [taken.map((x) => x.path)]))[0].n).toBe(3);
  const left = await n(`select count(*) n from public.storage_purge`);
  for (let i = 0; i < 5; i++) await q(`select * from public.storage_purge_take(100)`);
  expect(await q(`select * from public.storage_purge_take(100)`)).toHaveLength(0);
  expect(await n(`select count(*) n from public.storage_purge`)).toBe(left);
});

test('site dönemi: eski sakin ve master yöneticiye uyarı; 30. gün daire belgesi ve dekont dosyası silinir, tahakkuk kalır', async () => {
  const M = '00000000-0000-0000-0000-0000000000d1';
  await reset();
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'y@site.com', '{"name":"Yönetim","role":"team"}')`, [M]);
  await as(ID.A);
  const [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Örnek Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'y@site.com')`, [org]);
  await as(M);
  const [{ id: unit }] = await q(`insert into public.site_units (org_id, block, no, aidat) values ($1, 'A', '1', 1500) returning id`, [org]);
  const [{ id: rid }] = await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Sakin') returning id`, [org, unit]);
  const [{ code }] = await q(`select public.site_resident_code($1) code`, [rid]);
  await as(ID.X);
  await q(`select public.accept_site_invite($1)`, [code]);
  await as(M);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, receipt_path) values ($1, $2, '2026-10', 'aidat', 1500, $3)`, [org, unit, 'site-' + org + '/aidat.jpg']);
  await q(`insert into public.site_documents (org_id, unit_id, audience, title, name, path) values ($1, $2, 'daire', 'Sözleşme', 's.pdf', $3)`, [org, unit, 'site-' + org + '/s.pdf']);
  await q(`delete from public.site_residents where id = $1`, [rid]);
  await reset();
  const [{ id: spid }] = await q(`select id from public.site_periods where resident_id = $1`, [rid]);
  const sat = (days) => `(select ended_at + interval '1 year' + interval '${days} days' from public.site_periods where id = '${spid}')`;
  expect((await q(`select public.archive_daily(${sat(0)}) r`))[0].r.warned).toBe(2);
  const users = (await q(`select user_id from public.notifications where tag = $1 order by user_id`, ['acct-arsiv-warn-' + spid])).map((x) => x.user_id);
  expect(users.sort()).toEqual([ID.X, M].sort());
  await q(`select public.archive_daily(${sat(30)})`);
  expect(await n(`select count(*) n from public.site_documents where unit_id = $1`, [unit])).toBe(0);
  expect((await q(`select amount::int a, receipt_path from public.site_charges where unit_id = $1`, [unit]))[0]).toEqual({ a: 1500, receipt_path: null });
  const purge = (await q(`select path from public.storage_purge`)).map((x) => x.path);
  expect(purge).toContain('site-' + org + '/aidat.jpg');
  expect(purge).toContain('site-' + org + '/s.pdf');
});
