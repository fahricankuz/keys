// Sosyal medya hesapları tek yerde (app/src/domain/config.js → CONFIG.social); web altbilgisi, uygulamadaki Yardım sekmesi,
// yapılandırılmış veri (sameAs) ve bio sayfası aynı adresleri kullanır.
import { test, expect } from '@playwright/test';
import { readFileSync } from 'node:fs';

const read = (p) => readFileSync(new URL('../' + p, import.meta.url), 'utf8');
const config = read('app/src/domain/config.js');
const URLS = ['https://www.instagram.com/anahtar_io/', 'https://www.tiktok.com/@anahtar.io', 'https://www.facebook.com/people/Anahtario/61595793942054/', 'https://x.com/anahtar_io'];

test('hesap adresleri yapılandırmada, bio sayfasında ve sameAs’ta aynı', () => {
  expect(read('app/scripts/harden-html.mjs')).toContain("import { ORG } from './org.mjs';");
  const bio = read('app/public/merhaba/index.html');
  const org = read('app/scripts/org.mjs');   // ana sayfa (harden-html) ve blog aynı Organization kaydını kullanır
  for (const u of URLS) {
    expect(config, u).toContain(`url: '${u}'`);
    expect(bio, u).toContain(`href="${u}"`);
    expect(org, u).toContain(`'${u}'`);
  }
});

test('web altbilgisi ve mobil Yardım sekmesi yapılandırmadan okur, İngilizce başlık var', () => {
  expect(read('app/src/site/Landing.tsx')).toContain('CONFIG.social');
  expect(read('app/src/app-ui/sheets.tsx')).toContain('CONFIG.social');
  expect(read('app/src/domain/en-extra.js')).toContain("'Bizi takip et': 'Follow us'");
});

test('web altbilgisi mağaza rozetleri doğru mağaza adreslerine gider', () => {
  expect(config).toContain("ios: 'https://apps.apple.com/tr/app/id6834434284'");
  expect(config).toContain("android: 'https://play.google.com/store/apps/details?id=io.anahtar.app'");
  const landing = read('app/src/site/Landing.tsx');
  expect(landing).toContain('CONFIG.stores.ios');
  expect(landing).toContain('CONFIG.stores.android');
});

test('sosyal medya ve mağaza bağlantıları web’de yalnızca yeni sekmede açılır (onPress ile href birlikte olmaz)', () => {
  const landing = read('app/src/site/Landing.tsx');
  expect(landing).toContain("hrefAttrs: { target: '_blank', rel: 'noopener noreferrer' }");
  const social = landing.slice(landing.indexOf('CONFIG.social.map((so)'), landing.indexOf('CONFIG.social.map((so)') + 400);
  expect(social).toContain('extLink(so.url)');
  expect(social).not.toContain('onPress=');
  const badge = landing.slice(landing.indexOf('function StoreBadge'), landing.indexOf('export function Footer'));
  expect(badge).toContain('extLink(url)');
  expect(badge).not.toMatch(/onPress=\{open\}|webHref\(url\)/);
});

test('altbilgideki iç sayfa bağlantıları web’de yalnızca href ile (aynı sekmede) gider, openURL ile ikinci sekme açılmaz', () => {
  const landing = read('app/src/site/Landing.tsx');
  expect(landing).toContain("onPress={href && Platform.OS === 'web' ? undefined : run}");
});
