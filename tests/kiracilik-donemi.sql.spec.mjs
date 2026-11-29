// Kiracılık dönemi (migration kiracilik_donemi, Aşama 1a): yeni kiracı önceki kiracının ödemesini, mesajını, talebini, belgesini ve
// dosyasını göremez; eski kiracı yenininkini göremez; mülk sahibi hepsini görür. Dönem kiracı eklenince açılır, son kiracı çıkınca kapanır;
// mülke ait belge herkese görünür; kira geçmişi belgesi yalnız kiracının dönemini içerir. Gerçek Postgres'te (PGlite).
// newDb: p1 (sahibi L, kiracısı T, sözleşme 2025-01-01), p2 (sahibi L2). X: yeni kiracı.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

let db, as, q;
const reset = () => db.exec('reset role');
const count = async (sql, params) => Number((await q(sql, params))[0].n);

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  // T'nin döneminde: ödeme, mesaj, talep, dönem belgesi ve dosyası; mülke ait (genel) belge mülk boşken yüklendiği varsayılır.
  await as(ID.T);
  await q(`insert into public.payments (property_id, month, kind, status, amount, paid_on, receipt_path) values ('p1', '2025-06', 'kira', 'review', 30000, '2025-06-03', 'p1/eski-dekont.jpg')`);
  await q(`insert into public.messages (id, property_id, from_role, body) values ('m-eski', 'p1', 'tenant', 'Eski kiracının mesajı')`);
  await q(`insert into public.requests (id, property_id, cat, title) values ('r-eski', 'p1', 'Tesisat', 'Eski talep')`);
  await q(`insert into public.documents (id, property_id, cat, name, path) values ('d-eski', 'p1', 'Kimlik', 'Eski kimlik', 'p1/eski-kimlik.pdf')`);
  await reset();
  await q(`insert into storage.objects (bucket_id, name, owner) values ('evim', 'p1/eski-kimlik.pdf', $1), ('evim', 'p1/eski-dekont.jpg', $1)`, [ID.T]);
  // Mülk boşken yüklenmiş gibi: genel belge (döneme bağlı değil).
  await q(`insert into public.documents (id, property_id, cat, name, path, uploaded_by) values ('d-genel', 'p1', 'DASK', 'DASK poliçesi', 'p1/dask.pdf', $1)`, [ID.L]);
  await q(`update public.documents set tenancy_id = null where id = 'd-genel'`);
  await q(`insert into storage.objects (bucket_id, name, owner, created_at) values ('evim', 'p1/dask.pdf', $1, '2024-12-01')`, [ID.L]);
});

test('dönem kaydı: kiracı eklenince açık dönem (sözleşme başlangıcıyla); belge açık döneme bağlanır', async () => {
  await reset();
  const [t] = await q(`select started_on::text s, status, rent_start::float8 r from public.tenancies where property_id = 'p1'`);
  expect(t).toEqual({ s: '2025-01-01', status: 'open', r: 30000 });
  expect(await count(`select count(*) n from public.tenancy_members where user_id = $1`, [ID.T])).toBe(1);
  expect((await q(`select tenancy_id is not null b from public.documents where id = 'd-eski'`))[0].b).toBe(true);
  // Kiracı kendi dönemini görür; başkası görmez.
  await as(ID.T);
  expect(await count(`select count(*) n from public.tenancies`)).toBe(1);
  await as(ID.X);
  expect(await count(`select count(*) n from public.tenancies`)).toBe(0);
});

test('kiracı çıkınca dönem kapanır; yeni kiracı yeni dönemle başlar ve eskinin hiçbir kaydını görmez', async () => {
  await reset();
  await q(`delete from public.memberships where property_id = 'p1' and user_id = $1`, [ID.T]);
  const [old] = await q(`select status, ended_on is not null e from public.tenancies where property_id = 'p1'`);
  expect(old).toEqual({ status: 'closed', e: true });
  // Mülk sahibi yeni sözleşme başlangıcını bugün yapar, yeni kiracı (X) davetle bağlanır.
  await as(ID.L);
  await q(`update public.properties set start_date = current_date where id = 'p1'`);
  const [{ code }] = await q(`insert into public.invites (property_id, created_by) values ('p1', $1) returning code`, [ID.L]);
  await as(ID.X);
  await q(`select public.accept_invite($1)`, [code]);
  await reset();
  expect(await count(`select count(*) n from public.tenancies where property_id = 'p1' and status = 'open'`)).toBe(1);
  await as(ID.X);
  expect(await count(`select count(*) n from public.payments where property_id = 'p1' and month = '2025-06'`)).toBe(0);
  expect(await count(`select count(*) n from public.messages where id = 'm-eski'`)).toBe(0);
  expect(await count(`select count(*) n from public.requests where id = 'r-eski'`)).toBe(0);
  expect(await count(`select count(*) n from public.documents where id = 'd-eski'`)).toBe(0);
  expect(await count(`select count(*) n from storage.objects where name in ('p1/eski-kimlik.pdf', 'p1/eski-dekont.jpg')`)).toBe(0);
  // Mülke ait belge ve dosyası görünür.
  expect(await count(`select count(*) n from public.documents where id = 'd-genel'`)).toBe(1);
  expect(await count(`select count(*) n from storage.objects where name = 'p1/dask.pdf'`)).toBe(1);
  // Eski aya dekont yükleyemez, eski talebi değiştiremez.
  expect(await tryCall(db, `insert into public.payments (property_id, month, kind, status, amount) values ('p1', '2025-07', 'kira', 'review', 1)`)).toMatch(/row-level security/);
  await q(`update public.requests set title = 'değişti' where id = 'r-eski'`);
  await reset();
  expect((await q(`select title from public.requests where id = 'r-eski'`))[0].title).toBe('Eski talep');
});

test('yeni kiracının kayıtları: kendisi ve mülk sahibi görür; eski kiracı (artık üye değil) görmez', async () => {
  await as(ID.X);
  const mon = (await q(`select to_char(current_date, 'YYYY-MM') m`))[0].m;
  await q(`insert into public.payments (property_id, month, kind, status, amount) values ('p1', $1, 'kira', 'review', 30000)`, [mon]);
  await q(`insert into public.messages (id, property_id, from_role, body) values ('m-yeni', 'p1', 'tenant', 'Yeni kiracının mesajı')`);
  await q(`insert into public.documents (id, property_id, cat, name, path) values ('d-yeni', 'p1', 'Sözleşme', 'Yeni sözleşme', 'p1/yeni.pdf')`);
  expect(await count(`select count(*) n from public.payments where property_id = 'p1' and month = $1`, [mon])).toBe(1);
  expect(await count(`select count(*) n from public.documents where id = 'd-yeni'`)).toBe(1);
  await as(ID.T);
  expect(await count(`select count(*) n from public.messages where id = 'm-yeni'`)).toBe(0);
  expect(await count(`select count(*) n from public.documents where id = 'd-yeni'`)).toBe(0);
  // Mülk sahibi bütün dönemleri görür.
  await as(ID.L);
  expect(await count(`select count(*) n from public.messages where id in ('m-eski', 'm-yeni')`)).toBe(2);
  expect(await count(`select count(*) n from public.documents where id in ('d-eski', 'd-yeni', 'd-genel')`)).toBe(3);
  expect(await count(`select count(*) n from public.payments where property_id = 'p1'`)).toBe(2);
  expect(await count(`select count(*) n from public.tenancies where property_id = 'p1'`)).toBe(2);
});

test('belgeyi mülke ait yapma: yalnız karar yetkili; sonra yeni kiracı görür', async () => {
  await as(ID.X);
  expect(await tryCall(db, `select public.document_set_general('d-eski', true)`)).toMatch(/yetkin yok/);
  await as(ID.L);
  await q(`select public.document_set_general('d-eski', true)`);
  await as(ID.X);
  expect(await count(`select count(*) n from public.documents where id = 'd-eski'`)).toBe(1);
  await as(ID.L);
  await q(`select public.document_set_general('d-eski', false)`);
  await reset();
  // Geri bağlanınca açık (X'in) dönemine bağlanır.
  expect((await q(`select d.tenancy_id = t.id b from public.documents d, public.tenancies t where d.id = 'd-eski' and t.property_id = 'p1' and t.status = 'open'`))[0].b).toBe(true);
});

test('kira geçmişi belgesi yalnız kiracının dönemini içerir; ortak kiracı aynı döneme katılır', async () => {
  await reset();
  await q(`update public.payments set status = 'approved' where property_id = 'p1'`);
  await as(ID.X);
  const [{ create_rent_certificate: c }] = await q(`select public.create_rent_certificate('p1', '2025-01', '2030-12')`);
  expect(c.data.months).toBe(1);
  expect(c.data.from >= (await q(`select to_char(current_date, 'YYYY-MM') m`))[0].m).toBe(true);
  // Ortak kiracı: ikinci kiracı aynı açık döneme katılır (yeni dönem açılmaz).
  await reset();
  await q(`insert into public.memberships (property_id, user_id, role) values ('p1', $1, 'tenant')`, [ID.T]);
  expect(await count(`select count(*) n from public.tenancies where property_id = 'p1' and status = 'open'`)).toBe(1);
  expect(await count(`select count(*) n from public.tenancy_members m join public.tenancies t on t.id = m.tenancy_id where t.status = 'open' and t.property_id = 'p1'`)).toBe(2);
  // Biri çıkınca dönem açık kalır.
  await q(`delete from public.memberships where property_id = 'p1' and user_id = $1`, [ID.T]);
  expect(await count(`select count(*) n from public.tenancies where property_id = 'p1' and status = 'open'`)).toBe(1);
});
