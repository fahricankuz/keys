// CRM şablonları (migration crm_sablonlar): yalnız yönetici okur/yazar; kitle başına en çok 6 dosya; kova ve politikalar.
import { test, expect } from '@playwright/test';
import { newDb, ID, tryCall } from './db-helpers.mjs';

let db, as, q;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { ({ db, as, q } = await newDb()); });

test('yönetici şablon yazar ve günceller; güncelleme zamanı ve yazan kaydedilir', async () => {
  await as(ID.A);
  await q(`insert into public.crm_templates (segment, wa_text, mail_subject, mail_body) values ('site', 'Merhaba {ad}', 'Konu', 'Gövde')`);
  await q(`update public.crm_templates set wa_text = 'Selam {ad}' where segment = 'site'`);
  const r = (await q(`select wa_text, updated_by from public.crm_templates where segment = 'site'`))[0];
  expect(r.wa_text).toBe('Selam {ad}');
  expect(r.updated_by).toBe(ID.A);
  expect(await tryCall(db, `insert into public.crm_templates (segment) values ('bilinmeyen')`)).toMatch(/check/);
});

test('dosya kaydı: tür denetimi, tekil yol, kitle başına en çok 6', async () => {
  await as(ID.A);
  for (let i = 0; i < 6; i++) await q(`insert into public.crm_assets (segment, kind, title, path) values ('site', 'video', 'V', $1)`, [`site/${i}.mp4`]);
  expect(await tryCall(db, `insert into public.crm_assets (segment, kind, title, path) values ('site', 'video', 'V', 'site/7.mp4')`)).toMatch(/en çok 6/);
  await q(`insert into public.crm_assets (segment, kind, title, path) values ('avm', 'sunum', 'S', 'avm/1.pdf')`);
  expect(await tryCall(db, `insert into public.crm_assets (segment, kind, title, path) values ('avm', 'sunum', 'S', 'avm/1.pdf')`)).toMatch(/unique|duplicate/);
  expect(await tryCall(db, `insert into public.crm_assets (segment, kind, title, path) values ('avm', 'resim', 'S', 'avm/2.png')`)).toMatch(/check/);
  await q(`delete from public.crm_assets where path = 'site/0.mp4'`);
  await q(`insert into public.crm_assets (segment, kind, title, path) values ('site', 'video', 'V', 'site/8.mp4')`);
});

test('yönetici olmayan kullanıcı şablon ve dosya kaydını göremez, yazamaz', async () => {
  await as(ID.L);
  expect(await q(`select 1 from public.crm_templates`)).toEqual([]);
  expect(await q(`select 1 from public.crm_assets`)).toEqual([]);
  expect(await tryCall(db, `insert into public.crm_templates (segment) values ('avm')`)).toMatch(/row-level|policy|denied|permission/i);
  expect(await tryCall(db, `insert into public.crm_assets (segment, kind, title, path) values ('avm', 'video', 'V', 'x/y.mp4')`)).toMatch(/row-level|policy|denied|permission/i);
});

test('kova herkese açık; yükleme ve silme politikası yalnız yönetici', async () => {
  await as(null);
  const b = (await q(`select public from storage.buckets where id = 'crm-icerik'`))[0];
  expect(b.public).toBe(true);
  await as(ID.L);
  expect(await tryCall(db, `insert into storage.objects (bucket_id, name, owner) values ('crm-icerik', 'site/a.mp4', $1)`, [ID.L])).toMatch(/row-level|policy/i);
  await as(ID.A);
  await q(`insert into storage.objects (bucket_id, name, owner) values ('crm-icerik', 'site/a.mp4', $1)`, [ID.A]);
  await q(`delete from storage.objects where bucket_id = 'crm-icerik' and name = 'site/a.mp4'`);
});
