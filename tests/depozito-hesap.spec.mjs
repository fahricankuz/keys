// Depozito iade hesabı (domain/deposit.js, Aşama 3): kira adedi yöntemi (Yargıtay 6. HD 2014/2287 E. 2014/4118 K.), aynen iade
// (3. HD 2021/5500 E. 2021/10204 K.), banka faizi, kesintiler, 3 aylık kira sınırı uyarısı (TBK 342), girişteki kira.
import { test, expect } from '@playwright/test';

const M = await import(new URL('../app/src/domain/deposit.js', import.meta.url).href);

test('kira adedi: 2 kira verildiyse çıkışta güncel kiranın 2 katı', () => {
  const r = M.depositRefund({ deposit: 60000, rentStart: 30000, rentNow: 45000, method: 'oran' });
  expect(r).toMatchObject({ method: 'oran', months: 2, base: 90000, refund: 90000, overCap: false });
});

test('kira adedi: oran yuvarlanmadan uygulanır (50.000 / 30.000 × 36.000 = 60.000)', () => {
  expect(M.depositRefund({ deposit: 50000, rentStart: 30000, rentNow: 36000, method: 'oran' }).base).toBe(60000);
});

test('aynen iade: alınan tutar; girişteki kira bilinmiyorsa da aynen', () => {
  expect(M.depositRefund({ deposit: 60000, rentStart: 30000, rentNow: 45000, method: 'aynen' }).base).toBe(60000);
  expect(M.depositRefund({ deposit: 60000, rentStart: 0, rentNow: 45000, method: 'oran' })).toMatchObject({ method: 'aynen', base: 60000, months: null });
});

test('faiz eklenir, kesinti düşülür; kesinti fazlası ayrıca talep edilir', () => {
  const r = M.depositRefund({ deposit: 60000, rentStart: 30000, rentNow: 30000, method: 'oran', interest: 1500.5, deductions: 4000 });
  expect(r).toMatchObject({ base: 60000, interest: 1500.5, total: 61500.5, refund: 57500.5, extra: 0 });
  expect(M.depositRefund({ deposit: 10000, rentStart: 10000, rentNow: 10000, deductions: 12500 })).toMatchObject({ refund: 0, extra: 2500 });
});

test('3 aylık kira sınırı: aşan depozitoda uyarı', () => {
  expect(M.depositRefund({ deposit: 100000, rentStart: 30000, rentNow: 30000 })).toMatchObject({ overCap: true, capAmount: 90000 });
  expect(M.depositRefund({ deposit: 90000, rentStart: 30000, rentNow: 30000 }).overCap).toBe(false);
});

test('girişteki kira: sözleşme başında geçerli kayıt; geçmiş yoksa güncel kira', () => {
  const p = { rent: 45000, startDate: '2025-03-01', rentHistory: [{ from: '2024-03-01', amount: 20000 }, { from: '2025-03-01', amount: 30000 }, { from: '2026-03-01', amount: 45000 }] };
  expect(M.rentAtStart(p)).toBe(30000);
  expect(M.rentAtStart({ rent: 45000, rentHistory: [] })).toBe(45000);
});
