// Alt sayfalar (arama, bildirimler...): aşağıdan yavaşça yükselir, kapanırken aşağı iner. iPhone'da Modal içinde Reanimated giriş animasyonu
// oynamıyor, sayfa bir anda beliriyordu; artık React Native Animated ile sürülüyor (app-ui/overlays.tsx). Burada web emülasyonunda ölçülür;
// gerçek iPhone'da titreşimsiz oynadığı cihazda ayrıca denenir (docs/gercek-cihaz-kontrol.md).
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8323;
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

/** Aramadaki alanın üstündeki, kayan (transform'lu) sayfa katmanının dikey kayması ve ekran içindeki alt kenarı. */
const sheetState = (page) => page.evaluate(() => {
  const input = document.querySelector('[aria-label="Daire, kişi, talep ya da duyuru ara"]');
  if (!input) return null;
  let y = 0;
  for (let e = input; e; e = e.parentElement) {
    const tr = getComputedStyle(e).transform;
    if (tr && tr !== 'none') y = Math.max(y, Math.round(new DOMMatrixReadOnly(tr).m42));
  }
  return { y, vh: innerHeight };
});

test('telefon: arama sayfası aşağıdan yavaşça yükselir ve kapanırken aşağı iner', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(url('/giris/mulk-sahibi'));
  await page.evaluate(() => { const d = JSON.parse(localStorage.getItem('__fakedb')); d.session = null; localStorage.setItem('__fakedb', JSON.stringify(d)); });
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await page.goto(url('/uygulama/site'));
  const ara = page.getByRole('button', { name: 'Ara', exact: true });
  await expect(ara).toBeVisible({ timeout: 15000 });

  await ara.click();
  const samples = [];
  for (let i = 0; i < 12; i++) { samples.push(await sheetState(page)); await page.waitForTimeout(60); }
  console.log('AÇILIŞ ' + JSON.stringify(samples.map((s) => s && s.y)));
  const ys = samples.filter(Boolean).map((s) => s.y);
  expect(ys.length).toBeGreaterThan(3);
  expect(Math.max(...ys), 'sayfa ekranın altından başlar').toBeGreaterThan(200);
  await page.waitForTimeout(700);
  expect((await sheetState(page)).y, 'sayfa yerine oturur').toBe(0);
  // Yavaşça: kayma bir anda değil, en az 3 ara konumdan geçer.
  expect(ys.filter((y) => y > 5 && y < 600).length, 'ara konumlar').toBeGreaterThanOrEqual(3);
  // İniş yönü: kayma azalarak sıfıra gider (yukarıdan aşağı sıçrama yok).
  for (let i = 1; i < ys.length; i++) expect(ys[i]).toBeLessThanOrEqual(ys[i - 1] + 1);

  // Kapat düğmesi sayfanın sol üstündedir (ortada ya da altta değil).
  const kapat = await page.getByRole('button', { name: 'Kapat', exact: true }).first().boundingBox();
  expect(kapat.x, 'sol kenara yakın').toBeLessThan(60);
  expect(kapat.x + kapat.width, 'ekranın ortasına gelmez').toBeLessThan(195);
  expect(kapat.y, 'sayfanın üst kenarında (alt sayfa ekranın alt yarısında başlar)').toBeGreaterThan(300);

  // Kapanış: sayfa hemen yok olmaz, aşağı iner, sonra kaldırılır.
  await page.mouse.click(195, 40);   // karartılmış arka alana dokun
  await page.waitForTimeout(80);
  const mid = await sheetState(page);
  expect(mid, 'kapanış başlar başlamaz sayfa durur').not.toBeNull();
  expect(mid.y, 'kapanırken aşağı iner').toBeGreaterThan(0);
  await expect.poll(() => sheetState(page), { timeout: 3000 }).toBeNull();
});
