// Yoklama sonucu (app/src/domain/meeting.js): sonuç oranı ağırlıklıysa arsa payına göre, değilse daire sayısına göre.
// (Toplantı paketi artık PDF: tests/toplanti-pdf.spec.mjs.)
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
  const out = join(mkdtempSync(join(tmpdir(), 'genelkurul-')), 'm.mjs');
  buildSync({ stdin: { contents: `export * from '${D}meeting.js';`, resolveDir: D, loader: 'js' }, bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent',
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' } });
  M = await import(pathToFileURL(out).href);
});

test('sonuç oranı: ağırlıklıda arsa payına, değilse daire sayısına göre', () => {
  const r = { units: 3, share: 6, voted: 2, voted_share: 4, options: [{ label: 'Evet', count: 1, share: 3 }, { label: 'Hayır', count: 1, share: 1 }] };
  expect(M.pollRows({ weighted: true }, r).map((x) => x.pct)).toEqual([75, 25]);
  expect(M.pollRows({ weighted: false }, r).map((x) => x.pct)).toEqual([50, 50]);
  expect(M.pollRows({ weighted: true }, null)).toEqual([]);
});
