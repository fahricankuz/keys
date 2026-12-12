import { test, expect } from '@playwright/test';
import { readFileSync } from 'node:fs';

const oku = (p) => readFileSync(new URL('../' + p, import.meta.url), 'utf8');
const WA = 'https://wa.me/message/LZ5DU4AQN2VSC1';

test('merhaba sayfasında WhatsApp kartı var ve işletme bağlantısına gider', () => {
  const h = oku('app/public/merhaba/index.html');
  expect(h).toContain(`href="${WA}"`);
  expect(h).toContain("WhatsApp'tan yaz");
});

test('destek sayfasının iletişim bandında WhatsApp düğmesi ve QR kod var', () => {
  const h = oku('app/public/destek/index.html');
  expect(h.split(`href="${WA}"`).length - 1).toBe(2);      // düğme + QR bağlantısı
  expect(h).toContain('src="/marka/whatsapp-qr.svg"');
  expect(h).toContain('alt="WhatsApp ile yazmak için QR kod"');
  expect(h).toContain('mailto:info@anahtar.io');           // e-posta yolu da duruyor
});

test('QR kod dosyası marka renkleriyle çizilmiş SVG (görsel metni var, harici kaynak yok)', () => {
  const s = oku('app/public/marka/whatsapp-qr.svg');
  expect(s).toContain('<svg');
  expect(s).toContain('#C8302E');
  expect(s).toContain("WhatsApp ile anahtar'a yaz");
  expect(s).not.toMatch(/https?:\/\/(?!www\.w3\.org)/);
});
