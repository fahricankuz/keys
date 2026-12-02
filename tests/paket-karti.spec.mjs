// Paketler sayfası "Profesyonel'e geç" kartı (app-ui/store-purchase.tsx): kapatma sağ üstte ve 44 px dokunma alanlı, "Seç" kartın altında tam genişlikte;
// sayfanın Kapat düğmesi alt sayfa başlığında (sol üst) olduğu için alta bağımsız Kapat konmaz. Mağaza yalnız telefonda açıktır, bu yüzden kaynak düzeyinde korunur.
import { test, expect } from '@playwright/test';
import { readFileSync } from 'node:fs';

const s = readFileSync(new URL('../app/src/app-ui/store-purchase.tsx', import.meta.url), 'utf8');

test('öneri kartı: ✕ üst satırda 44 px alanda, Seç tam genişlikte altta (yan yana sıkışık değil)', () => {
  const kart = s.slice(s.indexOf('{showUp ? ('), s.indexOf('{timing ?'));
  expect(kart).toMatch(/width: 44, height: 44/);                                  // ✕ dokunma alanı
  expect(kart.indexOf('Öneriyi kapat')).toBeLessThan(kart.indexOf('Aylık ve yıllık konsolide raporlar'));   // ✕ başlık satırında, içeriğin üstünde
  expect(kart.indexOf('Profesyonel’i seç')).toBeGreaterThan(kart.indexOf('Ekip üyeleri'));                 // Seç en altta
  expect(kart).toMatch(/minHeight: 48/);
  expect(kart).not.toMatch(/flexDirection: 'row', alignItems: 'center', gap: 12 \}\}>\s*<View style=\{\{ flex: 1, gap: 4 \}\}>/);   // eski yan yana düzen
});

test('sayfada alttaki bağımsız Kapat düğmesi yok', () => {
  expect(s).not.toMatch(/title=\{t\('Kapat'\)\}/);
});
