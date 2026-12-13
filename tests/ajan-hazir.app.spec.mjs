// Yapay zekâ ajanlarına hazır site: WebMCP araçları (ana sayfa, salt okunur), Markdown karşılığı ve içerik pazarlığı (.htaccess, index.md),
// Link başlığı, Content-Signal, kuruluş verisinde telefon ve adres, Hakkımızda ve İletişim sayfaları ve ana sayfadan bağlantıları.
import { test, expect } from '@playwright/test';
import { readFileSync } from 'node:fs';
import { serveDist, ensureDist } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';
import { ORG, COMPANY } from '../app/scripts/org.mjs';
import { CONFIG } from '../app/src/domain/config.js';

const oku = (p) => readFileSync(new URL('../' + p, import.meta.url), 'utf8');
const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8338;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => { errors = watchErrors(page); });
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;

/** navigator.modelContext taklidi: kaydedilen araçları toplar. */
const stub = () => {
  const tools = {};
  window.__tools = tools;
  Object.defineProperty(navigator, 'modelContext', { configurable: true, value: {
    registerTool: (t, o) => { if (tools[t.name]) throw new Error('aynı ad'); tools[t.name] = t; window.__signals = (window.__signals || 0) + (o?.signal instanceof AbortSignal ? 1 : 0);
      o?.signal?.addEventListener('abort', () => { delete tools[t.name]; }); },
    unregisterTool: (n) => { delete tools[n]; }
  } });
};
const call = (page, name, input) => page.evaluate(async ([n, i]) => {
  const r = await window.__tools[n].execute(i);
  return { error: !!r.isError, body: r.isError ? r.content[0].text : JSON.parse(r.content[0].text) };
}, [name, input]);

test('ana sayfa tarayıcı ajanlarına üç salt okunur araç açar; hesaplar sitedeki hesaplayıcılarla aynı', async ({ page }) => {
  await page.addInitScript(stub);
  await page.goto(url('/'));
  await expect.poll(() => page.evaluate(() => Object.keys(window.__tools).sort())).toEqual(['calculate_deposit_refund', 'calculate_rent_increase', 'get_anahtar_plans']);
  const meta = await page.evaluate(() => Object.values(window.__tools).map((t) => ({ d: t.description.length > 40, s: t.inputSchema.type, ro: t.annotations?.readOnlyHint })));
  for (const m of meta) expect(m).toEqual({ d: true, s: 'object', ro: true });

  // Kira artışı: sözleşmedeki oran düşükse o uygulanır; resmî oran yoksa açıkça oran istenir.
  const k = await call(page, 'calculate_rent_increase', { current_rent: 20000, renewal_month: '2027-03', cpi_rate: 35, contract_rate: 25 });
  expect(k.body).toMatchObject({ cpi_data_month: '2027-02', legal_cap_percent: 35, applied_percent: 25, new_rent_max_try: 25000, monthly_increase_try: 5000, yearly_increase_try: 60000 });
  expect((await call(page, 'calculate_rent_increase', { current_rent: 20000, renewal_month: '2027-03', cpi_rate: 35 })).body.new_rent_max_try).toBe(27000);
  expect((await call(page, 'calculate_rent_increase', { current_rent: 20000, renewal_month: '2027-03' })).body).toMatch(/cpi_rate/);
  expect((await call(page, 'calculate_rent_increase', { current_rent: -5 })).error).toBe(true);
  expect((await call(page, 'calculate_rent_increase', { current_rent: 20000, cpi_rate: 35, contract_rate: -10 })).error).toBe(true);
  expect((await call(page, 'calculate_rent_increase', { current_rent: 20000, renewal_month: '2027-03', cpi_rate: 35, contract_rate: 35 })).body.applied_basis).toMatch(/legal cap/);

  // Depozito: depozitonun karşıladığı kira adedi güncel kirayla çarpılır (sayfadaki örnekle aynı), faiz eklenir, kesinti düşülür.
  const d = await call(page, 'calculate_deposit_refund', { deposit: 60000, rent_at_start: 30000, rent_now: 45000, interest: 1500, deductions: 6500 });
  expect(d.body).toMatchObject({ method: 'oran', months_of_rent: 2, updated_deposit_try: 90000, total_try: 91500, refund_try: 85000, exceeds_three_months_rent: false });
  expect((await call(page, 'calculate_deposit_refund', { deposit: 60000, method: 'aynen' })).body.refund_try).toBe(60000);

  // Paketler tek kaynaktan (config.js).
  const p = (await call(page, 'get_anahtar_plans', {})).body;
  const paid = CONFIG.billing.tiers.filter((x) => x.price != null);
  expect(p.plans.filter((x) => x.monthly_try_per_property).map((x) => [x.monthly_try_per_property, x.yearly_try_per_property])).toEqual(paid.map((x) => [x.price, x.yearly]));
  expect(p.plans.at(-1)).toMatchObject({ id: 'kurumsal', price: 'quote' });
});

test('WebMCP desteklemeyen tarayıcıda ana sayfa hatasız açılır', async ({ page }) => {
  await page.addInitScript(() => Object.defineProperty(navigator, 'modelContext', { configurable: true, value: undefined }));
  await page.goto(url('/'));
  await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
});

test('araçlar kaldırılabilir kaydedilir: her araç bir AbortSignal ile (sayfadan ayrılınca kaldırılır)', async ({ page }) => {
  await page.addInitScript(stub);
  await page.goto(url('/'));
  await expect.poll(() => page.evaluate(() => Object.keys(window.__tools).length)).toBe(3);
  expect(await page.evaluate(() => window.__signals)).toBe(3);
});

test('ana sayfa alt bilgisi Hakkımızda, İletişim ve Kullanım koşullarına bağlanır; İngilizce karşılıkları var', async ({ page }) => {
  await page.goto(url('/'));
  for (const href of ['/hakkimizda/', '/iletisim/', '/kosullar/']) await expect(page.locator(`a[href="${href}"]`).first()).toBeAttached();
  const en = oku('app/src/domain/en-extra.js');
  expect(en).toContain("'Hakkımızda': 'About us'");
  expect(en).toContain("'İletişim': 'Contact'");
});

test('Hakkımızda ve İletişim sayfaları şirket kimliğini, telefonu ve adresi taşır; site haritasında, llms.txt\'de ve blog alt bilgisinde', () => {
  for (const [p, type] of [['hakkimizda', 'AboutPage'], ['iletisim', 'ContactPage']]) {
    const h = oku(`app/public/${p}/index.html`);
    for (const v of [COMPANY.legalName, COMPANY.address, COMPANY.phone, COMPANY.email, COMPANY.kep, COMPANY.mersis]) expect(h, `${p}: ${v}`).toContain(v);
    expect(h).toContain(`"@type":"${type}"`);
    expect(h).toContain(`<link rel="canonical" href="https://anahtar.io/${p}/"/>`);
    expect(oku('app/public/sitemap.xml')).toContain(`<loc>https://anahtar.io/${p}/</loc>`);
    expect(oku('app/public/llms.txt')).toContain(`https://anahtar.io/${p}/`);
    expect(oku('app/public/blog/index.html')).toContain(`<a href="/${p}/">`);
  }
});

test('kuruluş verisi telefon, e-posta ve posta adresini içerir; destek sayfası aynı kaynaktan', () => {
  expect(ORG).toMatchObject({ telephone: '+905449574474', email: 'info@anahtar.io',
    address: { '@type': 'PostalAddress', addressLocality: 'Beyoğlu', addressRegion: 'İstanbul', postalCode: '34435', addressCountry: 'TR' } });
  expect(ORG.contactPoint.telephone).toBe('+905449574474');
  expect(oku('app/scripts/blog/destek.mjs')).toContain("import { COMPANY } from '../org.mjs'");
  expect(oku('app/public/destek/index.html')).toContain(COMPANY.address);
});

test('ana sayfanın Markdown karşılığı: index.md fiyatları config.js\'ten, şirket bilgisi org.mjs\'ten; ana sayfa onu duyurur', () => {
  const md = oku('app/public/index.md');
  expect(md.startsWith('# anahtar')).toBe(true);
  const tl = (n) => n.toLocaleString('tr-TR', { minimumFractionDigits: 2, maximumFractionDigits: 2 }) + ' ₺';
  for (const x of CONFIG.billing.tiers.filter((t) => t.price != null)) { expect(md).toContain(tl(x.price)); expect(md).toContain(tl(x.yearly)); }
  for (const v of [COMPANY.address, COMPANY.phone, 'https://anahtar.io/hakkimizda/', 'https://anahtar.io/iletisim/', 'https://anahtar.io/kosullar/']) expect(md).toContain(v);
  expect(oku('app/scripts/harden-html.mjs')).toContain('<link rel="alternate" type="text/markdown" href="${base}/index.md"/>');
});

test('.htaccess: text/markdown isteyen ajana index.md, sayfalarda llms.txt Link başlığı ve Vary: Accept; robots.txt içerik izni', () => {
  const h = oku('app/public/.htaccess');
  const md = h.indexOf('RewriteCond %{HTTP_ACCEPT} text/markdown');
  expect(md).toBeGreaterThan(h.indexOf('RewriteCond %{HTTPS} !=on'));          // https yönlendirmesinden sonra
  expect(h.slice(md)).toMatch(/^RewriteCond %\{HTTP_ACCEPT\} text\/markdown\(\?!\\s\*;\\s\*q=0[^\n]*\[NC\]\nRewriteRule \^\(index\\\.html\)\?\$ index\.md \[L\]/);
  expect(h).toContain('Header set Link "</llms.txt>; rel=describedby"');
  expect(h).not.toMatch(/Header set Link [^\n]*\\"/);   // LiteSpeed kaçışlı tırnağı ters eğik çizgisiyle gönderir
  expect(h).toMatch(/<FilesMatch "\^index\\\.\(html\|md\)\$">\s*Header merge Vary "Accept"/);
  expect(h).toContain('AddType text/markdown .md');
  expect(h).toMatch(/<FilesMatch "\\\.md\$">\s*Header set Cache-Control "private, no-cache"\s*Header set X-Robots-Tag "noindex"/);   // CDN saklamaz, arama dizinine girmez
  const r = oku('app/public/robots.txt');
  expect(r).toMatch(/User-agent: \*\nContent-Signal: search=yes, ai-input=yes, ai-train=no\n/);
  expect(r).toContain('Disallow: /uygulama');
});
