// Alt sayfa (app-ui/overlays.tsx) iPhone'da: klavye yüksekliği klavye olaylarından okunur ve sayfa onun üstünde durur; giriş/çıkış animasyonu
// React Native Animated ile sürülür. Eskiden KeyboardAvoidingView + Reanimated `entering` vardı: autoFocus'lu aramada klavye sayfanın üstüne biniyordu
// ve sayfa Modal içinde bir anda beliriyordu. Telefon yok; bu yüzden kaynak düzeyinde korunur, davranışı gerçek cihazda denenir.
import { test, expect } from '@playwright/test';
import { readFileSync } from 'node:fs';

const src = readFileSync(new URL('../app/src/app-ui/overlays.tsx', import.meta.url), 'utf8');

test('alt sayfa: klavye yüksekliği izlenir, sayfa klavyenin üstünde durur', () => {
  expect(src).toContain("'keyboardWillShow'");
  expect(src).toContain("'keyboardWillHide'");
  expect(src).toMatch(/bottom: kb/);
  expect(src).not.toContain('<KeyboardAvoidingView');
});

test('alt sayfa: giriş ve çıkış animasyonu React Native Animated ile (Modal içinde Reanimated entering kullanılmaz)', () => {
  expect(src).not.toContain('SlideInDown');
  expect(src).toMatch(/RNAnimated\.timing\(slide, \{ toValue: 1/);
  expect(src).toMatch(/RNAnimated\.timing\(slide, \{ toValue: 0/);
  // Kapanış animasyonu bitene kadar içerik yerinde kalır; Modal içerik yok olunca kapanır.
  expect(src).toMatch(/<Modal visible=\{!!shown\}/);
});
