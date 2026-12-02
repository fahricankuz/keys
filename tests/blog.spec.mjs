// Blog: yazılar app/content/blog/*.md, kalite kapısı (posts.mjs validate) ve üretilen sayfalar (build.mjs). Tarayıcı gerekmez.
// Kapı yazım hatalarını yayından önce durdurur: başlık/açıklama uzunluğu, Kısa cevap, hukuk/vergi kaynağı, en az 3 site içi
// bağlantı, eğik çizgili ve kırık olmayan bağlantılar, tekil başlıklar. Çıktı kaynağın güncel hâli olmalı (node scripts/blog/build.mjs).
import { test, expect } from '@playwright/test';
import { existsSync, readFileSync } from 'node:fs';
import { POSTS, CATEGORIES, validate, render, parse, slash } from '../app/scripts/blog/posts.mjs';

const root = (p) => new URL('../' + p, import.meta.url).pathname;
const read = (p) => readFileSync(root(p), 'utf8');
const TODAY = '2026-12-02';

test('mevcut yazılar kalite kapısından geçer; Markdown dosyaları tek kaynak', () => {
  expect(POSTS.length).toBeGreaterThanOrEqual(10);
  expect(validate(POSTS, TODAY)).toEqual([]);
  expect(read('app/scripts/blog/posts.mjs')).not.toContain('body: `');   // gövde artık JS içinde değil
});

test('Markdown dönüşümü: başlık kimliği, vurgulu kutu, tablo, eğik çizgili site içi ve güvenli dış bağlantı', () => {
  const h = render('## Kim öder? {#kim}\n\n> Not: [hesapla](/kira-artis-hesaplama)\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n[GİB](https://www.gib.gov.tr/) ve [yazı](/blog/aidat-kim-oder#tablo)');
  expect(h).toContain('<h2 id="kim">Kim öder?</h2>');
  expect(h).toContain('<div class="callout"><p>Not: <a href="/kira-artis-hesaplama/">hesapla</a></p></div>');
  expect(h).toMatch(/<table>\s*<thead>\s*<tr>\s*<th>A<\/th>/);
  expect(h).toContain('<a href="https://www.gib.gov.tr/" rel="noopener" target="_blank">GİB</a>');
  expect(h).toContain('<a href="/blog/aidat-kim-oder/#tablo">yazı</a>');
  expect(slash('/')).toBe('/');
  expect(slash('/#ozellikler')).toBe('/#ozellikler');
  expect(slash('/blog/rss.xml')).toBe('/blog/rss.xml');
  expect(slash('mailto:info@anahtar.io')).toBe('mailto:info@anahtar.io');
});

test('kalite kapısı hatalı yazıyı durdurur', () => {
  const good = POSTS.find((p) => p.category === 'hukuk');
  const md = (fm, body) => `---\n${fm}\n---\n\n${body}`;
  const fm = (o = {}) => Object.entries({
    title: 'Deneme yazısı', h1: 'Deneme yazısı nedir?', description: 'x'.repeat(130), category: 'hukuk', keywords: '[deneme]', date: '2026-11-01', updated: '2026-11-02',
    summary: 'Özet.', short: '"' + 'kelime '.repeat(40).trim() + '"', sources: '[{ name: TBK, url: "https://www.mevzuat.gov.tr/" }]',
    faq: '[{ q: S1, a: C1 }, { q: S2, a: C2 }, { q: S3, a: C3 }]', related: JSON.stringify(good.related), ...o
  }).map(([k, v]) => `${k}: ${v}`).join('\n');
  const body = (links) => '## Bir {#bir}\n\n' + 'metin '.repeat(220) + '\n\n## İki {#iki}\n\n' + links;
  const okLinks = '[a](/blog/aidat-kim-oder/) [b](/kira-artis-hesaplama/) [c](/cozumler/kiraci/)';
  const errs = (fmo, links = okLinks) => validate([...POSTS, parse('deneme-yazisi', md(fm(fmo), body(links)))], TODAY).filter((e) => e.startsWith('deneme-yazisi'));

  expect(errs({})).toEqual([]);
  expect(errs({ title: 'u'.repeat(51) }).join()).toContain('title 51 karakter');
  expect(errs({ description: 'kısa' }).join()).toContain('description 4 karakter');
  expect(errs({ sources: '[]' }).join()).toContain('resmî kaynak');
  expect(errs({ short: 'çok kısa' }).join()).toContain('Kısa cevap 2 kelime');
  expect(errs({ category: 'yok' }).join()).toContain('bilinmeyen kategori');
  expect(errs({ date: '2027-01-01', updated: '2027-01-01' }).join()).toContain('tarih gelecekte');
  expect(errs({ related: '[olmayan-yazi]' }).join()).toContain('related');
  expect(errs({ title: JSON.stringify(good.title) }).join()).toContain('ile aynı');
  expect(errs({}, '[a](/blog/aidat-kim-oder) [b](/kira-artis-hesaplama/) [c](/cozumler/kiraci/)').join()).toContain('eğik çizgiyle bitmeli: /blog/aidat-kim-oder');
  expect(errs({}, '[a](/blog/boyle-bir-yazi-yok/) [b](/kira-artis-hesaplama/) [c](/cozumler/kiraci/)').join()).toContain('kırık site içi bağlantı');
  expect(errs({}, '[a](/blog/aidat-kim-oder/) [b](/kayit/)').join()).toContain('en az 3 farklı site içi sayfaya');
  expect(errs({}, okLinks + ' [d](http://ornek.com)').join()).toContain('https');
});

test('üretilen sayfalar kaynakla güncel: gövde, tarih, eğik çizgili adres, yazar satırı, kategori yolu, tam kuruluş verisi', () => {
  for (const p of POSTS) {
    const html = read(`app/public/blog/${p.slug}.html`);
    for (const para of p.body.match(/<p>[\s\S]*?<\/p>/g)) expect(html, p.slug).toContain(para);
    expect(html).toContain(`<link rel="canonical" href="https://anahtar.io/blog/${p.slug}/"/>`);
    expect(html).toContain(`Hazırlayan: anahtar editör ekibi</span><span>Son kontrol: <time datetime="${p.updated}">`);
    expect(html).toContain(`<li><a href="/blog/${CATEGORIES[p.category].slug}/">${CATEGORIES[p.category].name}</a></li></ol>`);
    const ld = [...html.matchAll(/<script type="application\/ld\+json">(.*?)<\/script>/g)].map((m) => JSON.parse(m[1]));
    const post = ld.find((j) => j['@type'] === 'BlogPosting');
    expect(post.dateModified).toBe(p.updated);
    expect(post.publisher.legalName).toBe('DEVREDİN BİLGİ TEKNOLOJİLERİ YAZILIM VE TİCARET ANONİM ŞİRKETİ');
    expect(ld.find((j) => j['@type'] === 'BreadcrumbList').itemListElement.map((i) => i.item)).toEqual(
      ['https://anahtar.io/', 'https://anahtar.io/blog/', `https://anahtar.io/blog/${CATEGORIES[p.category].slug}/`, `https://anahtar.io/blog/${p.slug}/`]);
    if (p.faq.length) expect(ld.find((j) => j['@type'] === 'FAQPage').mainEntity).toHaveLength(p.faq.length);
  }
  const sitemap = read('app/public/sitemap.xml'), llms = read('app/public/llms.txt'), rss = read('app/public/blog/rss.xml');
  for (const c of Object.values(CATEGORIES)) {
    const html = read(`app/public/blog/${c.slug}.html`);
    expect(html).toContain(`<link rel="canonical" href="https://anahtar.io/blog/${c.slug}/"/>`);
    expect(html).toContain('"@type":"CollectionPage"');
    for (const p of POSTS.filter((x) => CATEGORIES[x.category] === c)) expect(html).toContain(`href="/blog/${p.slug}/"`);
    expect(sitemap).toContain(`<loc>https://anahtar.io/blog/${c.slug}/</loc>`);
    expect(llms).toContain(`https://anahtar.io/blog/${c.slug}/`);
  }
  for (const p of POSTS) {
    expect(sitemap).toContain(`<url><loc>https://anahtar.io/blog/${p.slug}/</loc><lastmod>${p.updated}</lastmod></url>`);
    expect(rss).toContain(`<link>https://anahtar.io/blog/${p.slug}/</link>`);
  }
});

test('blog ve destek sayfalarında site içi bağlantılar eğik çizgiyle biter ve var olan sayfaya gider', () => {
  const files = ['index', ...POSTS.map((p) => p.slug), ...Object.values(CATEGORIES).map((c) => c.slug)].map((s) => `app/public/blog/${s}.html`).concat('app/public/destek/index.html');
  const app = /^\/(giris|kayit)(\/[a-z-]+)?\/?$/;   // uygulama sayfaları (Expo); dizine girmez
  for (const f of files) {
    for (const [, href] of read(f).matchAll(/<a [^>]*href="(\/[^"#]*)[^"]*"/g)) {
      if (app.test(href) || /\.[a-z]+$/.test(href)) continue;
      expect(href, `${f}: ${href}`).toMatch(/\/$/);
      const blog = href.match(/^\/blog\/([a-z0-9-]+)\/$/);
      if (blog) expect(existsSync(root(`app/public/blog/${blog[1]}.html`)), `${f}: ${href}`).toBe(true);
    }
  }
});
