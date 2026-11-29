// Migration kurumsal_ekstre_paket: (1) yönetici ekstreden kurum ödemesini onaylar; aynı hareket ikinci kez işlenmez, yönetici olmayan
// çağıramaz, parmak izi tablosu yalnız yöneticide; (2) bireysel ekstreden tahsilat Başlangıç paketinde (ve denemede Başlangıç seçiliyse) kapalı,
// Profesyonel / Kurumsal ve normal denemede açık. Gerçek Postgres'te (PGlite). newDb: p1 (sahibi L), p2 (sahibi L2).
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

let db, as, q, org, req;
const reset = () => db.exec('reset role');
const rent = (pid, fp) => `select public.rent_bank_apply('${pid}', '${fp}', '2026-11-05', 100, 'Banka', '{kira}', '{2026-09}', '{100}', '{false}') ok`;

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await as(ID.A);
  [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Örnek Emlak', sector: 'emlak', units: 5, billing: { monthly_fee: 500 } }]);
  await reset();
  await q(`insert into public.org_members (org_id, user_id, is_master) values ($1, $2, true)`, [org, ID.X]);
  await q(`insert into public.pay_accounts (bank, holder, iban, is_default) values ('Örnek Bank', 'Anahtar A.Ş.', $1, true)`, ['TR' + '2'.repeat(24)]);
  await as(ID.A);
  [{ admin_org_pay_request: req }] = await q(`select public.admin_org_pay_request($1, $2)`, [org, { method: 'havale', amount: 500, period: '2026-12' }]);
});

test('yönetici ekstreden onaylar: ödendi, paket ve sözleşme; aynı hareket ikinci kez işlenmez', async () => {
  await as(ID.L);
  expect(await tryCall(db, `select public.admin_corp_bank_apply($1, 'abcdefabcdef0001', '2026-12-03', 500, 'Banka')`, [req.id])).toMatch(/Yönetici yetkisi/);
  expect(await q(`select * from public.corp_bank_txns`)).toHaveLength(0);
  await as(ID.A);
  expect((await q(`select public.admin_corp_bank_apply($1, 'abcdefabcdef0001', '2026-12-03', 500, 'Banka') ok`, [req.id]))[0].ok).toBe(true);
  expect(await tryCall(db, `select public.admin_corp_bank_apply($1, 'abcdefabcdef0001', '2026-12-03', 500, 'Banka')`, [req.id])).toMatch(/zaten sonuçlandı/);
  await reset();
  const [r] = await q(`select status, provider_ref from public.corp_payments where id = $1`, [req.id]);
  expect(r).toEqual({ status: 'paid', provider_ref: 'ekstre:abcdefabcdef0001' });
  expect((await q(`select contract_until::text c from public.organizations where id = $1`, [org]))[0].c).toBe('2026-12-31');
  expect(await q(`select 1 from public.subscriptions where user_id = $1 and product_id = 'kurumsal'`, [ID.X])).toHaveLength(1);
  // Aynı parmak izi başka bir istekte de işlenmez.
  await as(ID.A);
  const [{ admin_org_pay_request: r2 }] = await q(`select public.admin_org_pay_request($1, $2)`, [org, { method: 'havale', amount: 500, period: '2027-01' }]);
  expect((await q(`select public.admin_corp_bank_apply($1, 'abcdefabcdef0001', '2027-01-03', 500, 'Banka') ok`, [r2.id]))[0].ok).toBe(false);
  await reset();
  expect((await q(`select status from public.corp_payments where id = $1`, [r2.id]))[0].status).toBe('pending');
});

test('bireysel ekstre: denemede açık; denemede Başlangıç seçiliyse ve Başlangıç paketinde kapalı; Profesyonel ve Kurumsal açık', async () => {
  await as(ID.L);
  expect((await q(rent('p1', '1000000000000001')))[0].ok).toBe(true);                       // deneme, seçim yok
  await reset();
  await q(`update public.profiles set settings = settings || '{"planChoice":{"plan":"tek","units":1}}'::jsonb where id = $1`, [ID.L]);
  await as(ID.L);
  expect(await tryCall(db, rent('p1', '1000000000000002'))).toMatch(/Profesyonel ve Kurumsal/);
  await reset();
  await q(`update public.profiles set settings = settings || '{"planChoice":{"plan":"bes","units":2}}'::jsonb where id = $1`, [ID.L]);
  await as(ID.L);
  expect((await q(rent('p1', '1000000000000003')))[0].ok).toBe(true);
  for (const [plan, ok] of [['tek', false], ['bes', true], ['kurumsal', true]]) {
    await as(ID.A);
    await q(`select public.admin_set_plan($1, $2, null, 'test', $3, $4)`, [ID.L, plan, plan === 'kurumsal' ? 20 : 1, plan === 'kurumsal' ? 'emlak' : null]);
    await as(ID.L);
    const fp = '20000000000000' + (plan === 'tek' ? '01' : plan === 'bes' ? '02' : '03');
    if (ok) expect((await q(rent('p1', fp)))[0].ok).toBe(true);
    else expect(await tryCall(db, rent('p1', fp))).toMatch(/Profesyonel ve Kurumsal/);
  }
});
