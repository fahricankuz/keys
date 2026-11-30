// Telefonda site yönetimi ekranları: sayfa sonunda gereksiz boşluk kalmaz ve içerik kısaysa sayfa kaydırılmaz.
// Eskiden her sayfanın altında 120 px boşluk vardı (alt çubuk akışın içinde olduğu hâlde).
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8322;
let server, errors;
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed();
  d.tables.organizations = [{ id: 'o1', name: 'Atakum Sitesi', sector: 'site', modules: ['aidat', 'duyuru', 'gider_dagitim', 'rapor'], status: 'active', units: null, created_at: new Date().toISOString() }];
  d.tables.org_roles = [];
  d.tables.org_members = [{ org_id: 'o1', user_id: ID.landlord, role_id: null, is_master: true, created_at: new Date().toISOString() }];
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
});
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;

/** Kaydırılan alanı bulur; sonuna iner. Döner: içerik kısa mı (kaydırılamaz), son öğe ile alan sonu arası boşluk (px). */
async function measure(page) {
  return page.evaluate(async () => {
    const els = [...document.querySelectorAll('*')].filter((e) => /(auto|scroll)/.test(getComputedStyle(e).overflowY) && e.clientHeight > 300);
    const sc = els.sort((a, b) => b.clientHeight - a.clientHeight)[0];
    if (!sc) return null;
    const scrollable = sc.scrollHeight - sc.clientHeight;
    sc.scrollTop = sc.scrollHeight;
    await new Promise((r) => setTimeout(r, 150));
    let last = 0;
    for (const e of sc.querySelectorAll('*')) { if (e.children.length) continue; const r = e.getBoundingClientRect(); if (r.height > 0 && r.width > 0) last = Math.max(last, r.bottom); }   // yaprak öğeler (kutuların kendi dolgusu sayılmaz)
    return { scrollable: Math.round(scrollable), gap: Math.round(sc.getBoundingClientRect().bottom - last) };
  });
}

test('telefon: site ekranlarında sayfa sonu boşluğu küçük, kısa sayfa kaydırılmaz', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(url('/giris/mulk-sahibi'));
  await page.evaluate(() => { const d = JSON.parse(localStorage.getItem('__fakedb')); d.session = null; localStorage.setItem('__fakedb', JSON.stringify(d)); });
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  const out = {};
  for (const p of ['/uygulama/site', '/uygulama/site/belgeler', '/uygulama/site/genelkurul', '/uygulama/site/giderler', '/uygulama/site/talepler', '/uygulama/site/duyurular']) {
    await page.goto(url(p));
    await page.waitForTimeout(1200);
    out[p] = await measure(page);
  }
  console.log('ÖLÇÜM ' + JSON.stringify(out));
  for (const [p, m] of Object.entries(out)) {
    if (!m || m.scrollable <= 0) continue;                          // kısa sayfa zaten kaydırılmaz
    expect(m.gap, p + ' sayfa sonu boşluğu').toBeLessThanOrEqual(64);
  }
});
