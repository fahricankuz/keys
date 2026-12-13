import { test, expect } from '@playwright/test';
import { readFileSync, statSync } from 'node:fs';

const oku = (p) => readFileSync(new URL('../' + p, import.meta.url), 'utf8');
const VIDEOLAR = ['kira-yonetimi', 'emlak-ofisi', 'site-yonetimi'];

test('video dosyaları ve kapak görselleri var, web için küçük (6 MB altı)', () => {
  for (const v of VIDEOLAR) {
    expect(statSync(new URL(`../app/public/video/${v}.mp4`, import.meta.url)).size).toBeGreaterThan(200_000);
    expect(statSync(new URL(`../app/public/video/${v}.mp4`, import.meta.url)).size).toBeLessThan(6_000_000);
    expect(statSync(new URL(`../app/public/video/${v}.jpg`, import.meta.url)).size).toBeGreaterThan(1000);
  }
});

test('destek sayfası üç videoyu kategori sekmeleriyle gösterir ve ilgili çözüm sayfalarına bağlanır', () => {
  const h = oku('app/public/destek/index.html');
  for (const v of VIDEOLAR) { expect(h).toContain(`/video/${v}.mp4`); expect(h).toContain(`/video/${v}.jpg`); }
  expect(h).toContain('id="videolar"');
  expect(h).toContain('href="/cozumler/mulk-sahibi/"');
  expect(h).toContain('href="/cozumler/site-yonetimi/"');
  expect(h).toContain('href="/cozumler/emlak-ofisi/"');
  for (const k of ['kira', 'emlak', 'site']) { expect(h).toContain(`id="vk-${k}"`); expect(h).toContain(`data-cat="${k}"`); }
  expect(h).toContain('preload="metadata"');   // açılışta videoyu indirmez
});

test('merhaba sayfasından iki videoya yönlendirme var', () => {
  const h = oku('app/public/merhaba/index.html');
  expect(h).toContain('href="/cozumler/mulk-sahibi/#video"');
  expect(h).toContain('href="/cozumler/site-yonetimi/#video"');
});

test('çözüm sayfaları: mülk sahibi ve kiracı kira videosunu, site yönetimi site videosunu gösterir; İngilizce karşılıkları var', () => {
  const s = oku('app/src/site/segments.ts');
  expect(s).toMatch(/slug: 'mulk-sahibi'[^\n]*video: 'kira-yonetimi'/);
  expect(s).toMatch(/slug: 'kiraci'[^\n]*video: 'kira-yonetimi'/);
  expect(s).toMatch(/slug: 'site-yonetimi'[^\n]*video: 'site-yonetimi'/);
  const en = oku('app/src/domain/en-extra.js');
  for (const k of ['Videoyla anlatım', 'tanıtım videosu']) expect(en).toContain(`'${k}':`);
});
