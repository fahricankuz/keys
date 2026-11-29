// Kurumsal ödeme kuruma bağlı (migration kurumsal_odeme_kurum): kurumun kalıcı açıklama kodu (benzersiz), Kurumlar → "Ödeme iste"
// (yalnız yönetici, master yöneticiye gider, aynı dönem için ikinci istek yok), müşteri yalnız kendi kurum isteğini görür,
// dekont yükleme, ödendiğinde paket ve sözleşme bitişinin uzaması, aylık otomatik istek ve müşteri hatırlatmaları. Gerçek Postgres'te (PGlite).
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

let db, as, q, org, org2, req;
const IBAN = 'TR' + '1'.repeat(24);
const reset = () => db.exec('reset role');

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await as(ID.A);
  [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Örnek Sitesi', sector: 'site', units: 50, contract_until: '2026-01-31', billing: { monthly_fee: 500 } }]);
  [{ admin_org_save: org2 }] = await q(`select public.admin_org_save($1)`, [{ name: 'Örnek Emlak', sector: 'emlak', units: 10 }]);
});

test('her kurumun kalıcı, benzersiz açıklama kodu var', async () => {
  await reset();
  const rows = await q(`select id, pay_code from public.organizations where id in ($1, $2)`, [org, org2]);
  expect(rows).toHaveLength(2);
  for (const r of rows) expect(r.pay_code).toMatch(/^[A-HJ-NP-Z2-9]{6}$/);
  expect(rows[0].pay_code).not.toBe(rows[1].pay_code);
  expect(await tryCall(db, `update public.organizations set pay_code = (select pay_code from public.organizations where id = $1) where id = $2`, [org, org2]))
    .toMatch(/organizations_pay_code_key/);
});

test('ödeme isteği: yalnız yönetici; master yoksa hata; master yöneticiye e-posta ve bildirim; aynı dönem ikinci kez açılmaz', async () => {
  const p = { method: 'havale', amount: 500, period: '2026-12', due_on: '2026-12-10' };
  await as(ID.L);
  expect(await tryCall(db, `select public.admin_org_pay_request($1, $2)`, [org, p])).toMatch(/Yönetici yetkisi/);
  await as(ID.A);
  expect(await tryCall(db, `select public.admin_org_pay_request($1, $2)`, [org, p])).toMatch(/master yöneticisi yok/);
  await reset();
  await q(`insert into public.org_members (org_id, user_id, is_master) values ($1, $2, true)`, [org, ID.L2]);
  await as(ID.A);
  expect(await tryCall(db, `select public.admin_org_pay_request($1, $2)`, [org, p])).toMatch(/banka hesabı ekle/);
  await q(`insert into public.pay_accounts (bank, holder, iban, is_default) values ('Örnek Bank', 'Anahtar A.Ş.', $1, true)`, [IBAN]);
  expect(await tryCall(db, `select public.admin_org_pay_request($1, $2)`, [org, { ...p, period: '12-2026' }])).toMatch(/YYYY-AA/);
  [{ admin_org_pay_request: req }] = await q(`select public.admin_org_pay_request($1, $2)`, [org, p]);
  await reset();
  const [{ pay_code: code }] = await q(`select pay_code from public.organizations where id = $1`, [org]);
  expect(req.code).toBe(code);
  const [row] = await q(`select user_id, org_id, plan, units, sector, period, due_on from public.corp_payments where id = $1`, [req.id]);
  expect(row).toMatchObject({ user_id: ID.L2, org_id: org, plan: 'kurumsal', units: 50, sector: 'site' });
  const [m] = await q(`select to_email, data from public.mail_outbox where dedupe = $1`, ['havale-' + req.ref]);
  expect(m.to_email).toBe('ev2@ornek.com');
  expect(m.data).toMatchObject({ ref: code, amount: 500, iban: IBAN });
  const [n] = await q(`select title, url from public.notifications where user_id = $1 and tag = $2`, [ID.L2, 'corp-req-' + req.id]);
  expect(n.title).toMatch(/Ödeme isteğiniz var/);
  expect(n.url).toBe('/uygulama?odeme=' + req.id);
  await as(ID.A);
  expect(await tryCall(db, `select public.admin_org_pay_request($1, $2)`, [org, p])).toMatch(/zaten ödeme isteği var/);
});

test('müşteri yalnız kendi kurum isteğini görür; bireysel istek ve başkası görünmez; dekont yalnız kendi klasöründen', async () => {
  await as(ID.A);
  await q(`select public.admin_pay_request($1, $2)`, [ID.L, { method: 'havale', plan: 'tek', units: 1, amount: 100, why: 'bireysel' }]);
  await as(ID.L);
  expect((await q(`select public.my_corp_payments() m`))[0].m).toEqual([]);
  await as(ID.L2);
  const [{ m: mine }] = await q(`select public.my_corp_payments() m`);
  expect(mine).toHaveLength(1);
  expect(mine[0]).toMatchObject({ id: req.id, org: 'Örnek Sitesi', code: req.code, iban: IBAN, receipt: false });
  expect(await tryCall(db, `select public.corp_pay_receipt($1, $2, 'dekont.pdf')`, [req.id, 'odeme-' + ID.L + '/x.pdf'])).toMatch(/Geçersiz dosya/);
  await q(`select public.corp_pay_receipt($1, $2, 'dekont.pdf')`, [req.id, 'odeme-' + ID.L2 + '/x.pdf']);
  expect((await q(`select public.my_corp_payments() m`))[0].m[0].receipt).toBe(true);
  await as(ID.L);
  expect(await tryCall(db, `select public.corp_pay_receipt($1, $2, 'd.pdf')`, [req.id, 'odeme-' + ID.L + '/y.pdf'])).toMatch(/bulunamadı/);
  await as(null, true);
  expect(await tryCall(db, `select public.my_corp_payments()`)).toBeTruthy();
  await reset();
  expect(await q(`select 1 from public.notifications where tag like 'corp-rcpt-' || $1 || '%'`, [req.id])).toHaveLength(1);
});

test('ödendi: paket master yöneticiye tanımlanır, sözleşme bitişi dönem sonuna uzar, kart kaybolur', async () => {
  await as(ID.A);
  await q(`select public.admin_pay_set($1, 'paid')`, [req.id]);
  await reset();
  const [s] = await q(`select product_id, units, sector from public.subscriptions where user_id = $1 and store = 'admin'`, [ID.L2]);
  expect(s).toMatchObject({ product_id: 'kurumsal', units: 50, sector: 'site' });
  const [o] = await q(`select contract_until::text c from public.organizations where id = $1`, [org]);
  expect(o.c).toBe('2026-12-31');
  await as(ID.L2);
  expect((await q(`select public.my_corp_payments() m`))[0].m).toEqual([]);
  // Daha ileri tarihli sözleşme kısalmaz.
  await reset();
  await q(`update public.organizations set contract_until = '2027-12-31' where id = $1`, [org]);
  await as(ID.A);
  const [{ admin_org_pay_request: r2 }] = await q(`select public.admin_org_pay_request($1, $2)`, [org, { method: 'havale', amount: 500, period: '2026-11' }]);
  await q(`select public.admin_pay_set($1, 'paid')`, [r2.id]);
  await reset();
  expect((await q(`select contract_until::text c from public.organizations where id = $1`, [org]))[0].c).toBe('2027-12-31');
});

test('aylık otomatik istek: ayın 1\'inde bir kez; kapalı kuruma açılmaz; müşteriye 3 gün kala ve gecikince birer hatırlatma', async () => {
  await reset();
  expect((await q(`select public.org_pay_daily('2027-01-01') r`))[0].r.created).toBe(0);   // auto_pay kapalı (varsayılan)
  await as(ID.L);
  expect(await tryCall(db, `select public.admin_org_auto_pay($1, true)`, [org])).toMatch(/Yönetici yetkisi/);
  expect(await tryCall(db, `select public.org_pay_daily()`)).toBeTruthy();
  await as(ID.A);
  await q(`select public.admin_org_auto_pay($1, true)`, [org]);
  await reset();
  expect((await q(`select public.org_pay_daily('2027-01-02') r`))[0].r.created).toBe(0);   // ayın 1'i değil
  expect((await q(`select public.org_pay_daily('2027-01-01') r`))[0].r.created).toBe(1);
  expect((await q(`select public.org_pay_daily('2027-01-01') r`))[0].r.created).toBe(0);   // tekrar engeli
  const [a] = await q(`select id, amount::float8 amount, method, due_on::text due, auto from public.corp_payments where org_id = $1 and period = '2027-01-01'`, [org]);
  expect(a).toMatchObject({ amount: 500, method: 'havale', due: '2027-01-10', auto: true });
  await q(`select public.org_pay_daily('2027-01-06')`);
  expect(await q(`select 1 from public.notifications where tag = $1`, ['corp-rem3-' + a.id])).toHaveLength(0);
  await q(`select public.org_pay_daily('2027-01-07')`);
  await q(`select public.org_pay_daily('2027-01-08')`);
  expect(await q(`select 1 from public.notifications where user_id = $1 and tag = $2`, [ID.L2, 'corp-rem3-' + a.id])).toHaveLength(1);
  await q(`select public.org_pay_daily('2027-01-11')`);
  await q(`select public.org_pay_daily('2027-01-12')`);
  expect(await q(`select 1 from public.notifications where user_id = $1 and tag = $2`, [ID.L2, 'corp-late-' + a.id])).toHaveLength(1);
});

test('Hesaplar: kurum rolünde kurum kimliği, master ve son ödeme bilgisi döner', async () => {
  await as(ID.A);
  const [{ r }] = await q(`select public.admin_user_roles() r`);
  expect(r[ID.L2]).toEqual(expect.arrayContaining([expect.objectContaining({ k: 'org', org_id: org, master: true, org: 'Örnek Sitesi' })]));
  const [{ o }] = await q(`select public.admin_orgs() o`);
  const mine = o.find((x) => x.id === org);
  expect(mine.pay_code).toMatch(/^[A-HJ-NP-Z2-9]{6}$/);
  expect(mine.auto_pay).toBe(true);
  expect(mine.last_pay).toMatchObject({ status: 'pending', amount: 500 });
});
