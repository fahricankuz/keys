// Dönemi kapat (migration donemi_kapat, Aşama 2a): yalnız karar yetkili kiracılığı bitirir; tutanak / çıkış / yenileme döneme taşınır,
// mülk temizlenir, kiracının bağlantısı ve bekleyen davetler kalkar; eski kiracı kendi arşivini salt okunur görür ve dosyalarını okur;
// başkası görmez; mülk sahibi önceki dönemleri listeler. Site: ayrılan sakin kendi döneminin tahakkuk ve dekontlarını görür. PGlite.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

let db, as, q, tid;
const reset = () => as(null);   // rol ve oturum sıfırlanır (tetikleyiciler auth.uid() boş görür)
const n = async (sql, params) => Number((await q(sql, params))[0].n);

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await as(ID.T);
  await q(`insert into public.payments (property_id, month, kind, status, amount, receipt_path) values ('p1', '2025-03', 'kira', 'review', 30000, 'p1/dekont-mart.jpg')`);
  await q(`insert into public.messages (id, property_id, from_role, body) values ('m1', 'p1', 'tenant', 'Merhaba')`);
  await q(`insert into public.documents (id, property_id, cat, name, path) values ('d1', 'p1', 'Kimlik', 'Kimlik', 'p1/kimlik.pdf')`);
  await reset();
  await q(`insert into storage.objects (bucket_id, name, owner) values ('evim', 'p1/dekont-mart.jpg', $1), ('evim', 'p1/kimlik.pdf', $1)`, [ID.T]);
  await q(`update public.property_shared set inspect = '{"tenantOk":true,"landlordOk":true,"rooms":[{"n":"Salon"}]}'::jsonb,
           move_out = '{"date":"2026-11-20","deductions":[{"label":"Boya","amount":2000}],"tenantOk":true,"landlordOk":true,"refunded":{"amount":58000,"date":"2026-11-25"}}'::jsonb
           where property_id = 'p1'`);
  await q(`update public.properties set deposit = 60000, deposit_note = 'Nakit' where id = 'p1'`);
  await as(ID.L);
  await q(`insert into public.invites (property_id, created_by, name) values ('p1', $1, 'Bekleyen')`, [ID.L]);
});

test('kiracılığı bitir: yalnız karar yetkili; dönem çıkış tarihiyle kapanır, bilgiler döneme taşınır, mülk temizlenir', async () => {
  await as(ID.T);
  expect(await tryCall(db, `select public.tenancy_close('p1')`)).toMatch(/yetkin yok/);
  await as(ID.L2);
  expect(await tryCall(db, `select public.tenancy_close('p1')`)).toMatch(/yetkin yok/);
  await as(ID.L);
  [{ tenancy_close: tid }] = await q(`select public.tenancy_close('p1')`);
  expect(await tryCall(db, `select public.tenancy_close('p1')`)).toMatch(/açık kiracılık yok/);
  await reset();
  const [t] = await q(`select status, ended_on::text e, move_out->'refunded'->>'amount' r, inspect->'rooms'->0->>'n' room, deposit_start::int d from public.tenancies where id = $1`, [tid]);
  expect(t).toEqual({ status: 'closed', e: '2026-11-20', r: '58000', room: 'Salon', d: 60000 });
  const [sh] = await q(`select move_out, jsonb_array_length(inspect->'rooms') rooms from public.property_shared where property_id = 'p1'`);
  expect(sh).toEqual({ move_out: null, rooms: 0 });
  expect((await q(`select deposit::int d, rent::int r from public.properties where id = 'p1'`))[0]).toEqual({ d: 0, r: 30000 });
  expect(await n(`select count(*) n from public.memberships where property_id = 'p1' and role = 'tenant'`)).toBe(0);
  expect(await n(`select count(*) n from public.invites where property_id = 'p1' and accepted_by is null and role = 'tenant'`)).toBe(0);
});

test('eski kiracı: arşivini salt okunur görür ve dosyalarını okur; mülkün güncel kayıtlarını göremez; başkası arşive erişemez', async () => {
  await as(ID.T);
  const [{ l }] = await q(`select public.my_past_tenancies() l`);
  expect(l).toHaveLength(1);
  expect(l[0]).toMatchObject({ id: tid, property: 'Moda', ended_on: '2026-11-20' });
  expect(l[0].delete_at).toBeTruthy();
  const [{ a }] = await q(`select public.tenancy_archive($1) a`, [tid]);
  expect(a.payments.map((p) => p.month)).toContain('2025-03');
  expect(a.messages.some((m) => m.body === 'Merhaba')).toBe(true);
  expect(a.documents.map((d) => d.id)).toEqual(['d1']);
  expect(a.move_out.refunded.amount).toBe(58000);
  expect(await n(`select count(*) n from storage.objects where name in ('p1/dekont-mart.jpg', 'p1/kimlik.pdf')`)).toBe(2);
  // Güncel tablolar: artık üye değil.
  expect(await n(`select count(*) n from public.payments where property_id = 'p1'`)).toBe(0);
  expect(await n(`select count(*) n from public.messages where property_id = 'p1'`)).toBe(0);
  await as(ID.X);
  expect(await tryCall(db, `select public.tenancy_archive($1)`, [tid])).toMatch(/Arşiv bulunamadı/);
  expect((await q(`select public.my_past_tenancies() l`))[0].l).toEqual([]);
  expect(await n(`select count(*) n from storage.objects where name = 'p1/kimlik.pdf'`)).toBe(0);
});

test('mülk sahibi önceki dönemleri listeler ve arşivi açar; yeni kiracı eski arşivi göremez', async () => {
  await as(ID.L);
  const [{ l }] = await q(`select public.property_tenancies('p1') l`);
  expect(l).toHaveLength(1);
  expect(l[0]).toMatchObject({ id: tid, tenants: ['Kiracı'] });
  expect((await q(`select public.tenancy_archive($1) a`, [tid]))[0].a.documents).toHaveLength(1);
  await as(ID.X);
  expect(await tryCall(db, `select public.property_tenancies('p1')`)).toMatch(/yetkin yok/);
  // Yeni kiracı gelir: eski arşiv ona görünmez.
  await as(ID.L);
  const [{ code }] = await q(`insert into public.invites (property_id, created_by) values ('p1', $1) returning code`, [ID.L]);
  await as(ID.X);
  await q(`select public.accept_invite($1)`, [code]);
  expect(await tryCall(db, `select public.tenancy_archive($1)`, [tid])).toMatch(/Arşiv bulunamadı/);
  expect(await n(`select count(*) n from public.documents where id = 'd1'`)).toBe(0);
});

test('arşiv silinmişse eski kiracı göremez (Aşama 2b silme işaretini kullanır)', async () => {
  await reset();
  await q(`update public.tenancies set archive_deleted_at = now() where id = $1`, [tid]);
  await as(ID.T);
  expect((await q(`select public.my_past_tenancies() l`))[0].l).toEqual([]);
  expect(await tryCall(db, `select public.tenancy_archive($1)`, [tid])).toMatch(/Arşiv bulunamadı/);
  // Dosyaların kendisi Aşama 2b'deki silme işinde depodan kaldırılır (yükleyen her zaman kendi dosyasını okuyabildiği için).
});

test('site: ayrılan sakin kendi döneminin tahakkuk ve dekontlarını arşivde görür; başkası göremez', async () => {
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
  await as(ID.T);
  await q(`select public.accept_site_invite($1)`, [code]);
  await as(M);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, receipt_path) values ($1, $2, '2026-10', 'aidat', 1500, $3)`, [org, unit, 'site-' + org + '/aidat-ekim.jpg']);
  await q(`delete from public.site_residents where id = $1`, [rid]);
  await as(ID.T);
  const [{ l }] = await q(`select public.my_past_site_periods() l`);
  expect(l).toHaveLength(1);
  expect(l[0]).toMatchObject({ org: 'Örnek Sitesi', role: 'kiraci' });
  const [{ a }] = await q(`select public.site_period_archive($1) a`, [l[0].id]);
  expect(a.charges.map((c) => c.month)).toEqual(['2026-10']);
  expect((await q(`select public.site_archive_file_ok($1) ok`, ['site-' + org + '/aidat-ekim.jpg']))[0].ok).toBe(true);
  await as(ID.X);
  expect(await tryCall(db, `select public.site_period_archive($1)`, [l[0].id])).toMatch(/Arşiv bulunamadı/);
  expect((await q(`select public.site_archive_file_ok($1) ok`, ['site-' + org + '/aidat-ekim.jpg']))[0].ok).toBe(false);
});
