// PDF'ten metin çıkarma yardımcısı (dış araç gerekmez; pdf.js çıktısını okur).
import { inflateSync } from 'node:zlib';

/** PDF'ten metin çıkarır: nesneleri okur, içerik akışlarındaki gösterim işleçlerini ToUnicode tablosuyla çözer. */
export function extract(bytes) {
  const s = Buffer.from(bytes).toString('latin1');
  const objs = {};
  for (const m of s.matchAll(/(\d+) 0 obj\n([\s\S]*?)\nendobj\n/g)) objs[m[1]] = m[2];
  const stream = (body) => { const i = body.indexOf('stream\n'); if (i < 0) return null; const j = body.lastIndexOf('\nendstream'); return inflateSync(Buffer.from(body.slice(i + 7, j), 'latin1')); };
  const uni = {};                                                                    // yazı tipi anahtarı → { gid → karakter }
  for (const [id, body] of Object.entries(objs)) {
    if (!/\/Subtype \/Type0/.test(body)) continue;
    const cm = stream(objs[/\/ToUnicode (\d+) 0 R/.exec(body)[1]]).toString('latin1');
    const map = {};
    for (const m of cm.matchAll(/<([0-9a-f]{4})> <([0-9a-f]{4,8})>/g)) map[parseInt(m[1], 16)] = String.fromCodePoint(...(m[2].length === 8 ? [((parseInt(m[2].slice(0, 4), 16) - 0xd800) << 10) + (parseInt(m[2].slice(4), 16) - 0xdc00) + 0x10000] : [parseInt(m[2], 16)]));
    uni[id] = map;
  }
  const keyToObj = {};
  for (const m of s.matchAll(/\/(F\d) (\d+) 0 R/g)) keyToObj[m[1]] = m[2];
  const pages = [];
  for (const body of Object.values(objs)) {
    if (!/\/Type \/Page /.test(body)) continue;
    const content = stream(objs[/\/Contents (\d+) 0 R/.exec(body)[1]]).toString('latin1');
    const lines = [...content.matchAll(/\/(F\d) [\d.]+ Tf [\d. -]+ Td <([0-9a-f]*)> Tj/g)].map((m) => (m[2].match(/.{4}/g) || []).map((h) => uni[keyToObj[m[1]]][parseInt(h, 16)] ?? '?').join(''));
    pages.push(lines);
  }
  return { raw: s, pages, text: pages.flat().join('\n') };
}

/** Marka yazı tipleri ve logo (app/public): Inter normal ve kalın, Inter Tight ExtraBold, PDF logosu PNG'si. */
import { readFileSync } from 'node:fs';
export function markaFonts(logo = true) {
  const P = new URL('../app/public/', import.meta.url).pathname;
  return {
    regular: { name: 'Inter-Regular', bytes: readFileSync(P + 'fonts/inter-400.ttf') }, bold: { name: 'Inter-Bold', bytes: readFileSync(P + 'fonts/inter-700.ttf') },
    display: { name: 'InterTight-ExtraBold', bytes: readFileSync(P + 'fonts/intertight-800.ttf') },
    logo: logo ? new Uint8Array(readFileSync(P + 'marka/anahtar-logo-pdf.png')) : null
  };
}
