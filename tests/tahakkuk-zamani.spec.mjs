// Sonraki otomatik tahakkuk (istemci, domain/site.js nextAuto): ekran sunucudaki site_auto_run kuralını gösterir: ayın kaydı önceki ayın
// 25'inde yazılır; o ay yazıldıysa sonraki ay; başlangıç ayından önce yazılmaz; vade ayın son günü kuralına uyar.
// Ciro farkının vadesi (ciroDue): onaydan en az 5 gün sonraki ilk kira günü; yazıldığı anda gecikmiş görünmez.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const D = new URL('../app/src/domain/', import.meta.url).pathname;
const STUBS = new URL('./stubs/', import.meta.url).pathname;
let M;
test.beforeAll(async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'tahakkuk-')), 'm.mjs');
  buildSync({ stdin: { contents: `export { nextAuto, ciroDue } from '${D}site.js';`, resolveDir: D, loader: 'js' }, bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent',
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' } });
  M = await import(pathToFileURL(out).href);
});

const on = (y, m, d) => new Date(y, m - 1, d, 12);
const a = (x) => ({ enabled: true, run_day: 1, due_day: 2, start_month: null, last_month: null, ...x });

test('25inden önce bu ay (bugün yazılır), 25i ve sonrası gelecek ay', () => {
  expect(M.nextAuto(a({ last_month: '2026-03' }), on(2026, 3, 10))).toEqual({ month: '2026-04', date: '2026-03-25', due: '2026-04-02' });
  expect(M.nextAuto(a({ last_month: '2026-02' }), on(2026, 2, 24))).toEqual({ month: '2026-03', date: '2026-02-25', due: '2026-03-02' });
  expect(M.nextAuto(a({ last_month: '2026-02' }), on(2026, 2, 26))).toEqual({ month: '2026-03', date: '2026-02-26', due: '2026-03-02' });
  expect(M.nextAuto(a({ last_month: '2026-01' }), on(2026, 2, 3))).toEqual({ month: '2026-02', date: '2026-02-03', due: '2026-02-02' });   // kaçırılan ay bugün yazılır
});

test('başlangıç ayı ve ay sonu; kapalıysa yok', () => {
  expect(M.nextAuto(a({ start_month: '2026-06', due_day: 31 }), on(2026, 3, 10))).toEqual({ month: '2026-06', date: '2026-05-25', due: '2026-06-30' });
  expect(M.nextAuto(a({ last_month: '2026-12', due_day: 31 }), on(2026, 12, 28))).toEqual({ month: '2027-01', date: '2026-12-28', due: '2027-01-31' });
  expect(M.nextAuto(a({ enabled: false }), on(2026, 3, 10))).toBeNull();
});

test('ciro farkı: onaydan en az 5 gün sonraki ilk kira günü; gün yoksa 10 gün sonra', () => {
  expect(M.ciroDue({ due_day: 5 }, null, on(2026, 12, 3))).toBe('2027-01-05');      // 5 Aralık 2 gün sonra: ocak
  expect(M.ciroDue({ due_day: 20 }, null, on(2026, 12, 3))).toBe('2026-12-20');
  expect(M.ciroDue({}, { rent_due_day: 31 }, on(2027, 2, 10))).toBe('2027-02-28');   // kurumun günü, ay sonu
  expect(M.ciroDue({}, null, on(2026, 12, 25))).toBe('2027-01-04');
});
