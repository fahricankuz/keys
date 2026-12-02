/* Küçük PDF yazıcı (yerel modül ve ek bağımlılık yok; yalnız fflate sıkıştırması). Web, telefon ve testte aynı kod çalışır, bu yüzden
   belge her yerde aynı görünür ve telefonda dosya olarak kaydedilebilir.

   - Yazı tipi: TrueType (Inter) dosyası PDF'e gömülür (Type0 / CIDFontType2, Identity-H, ToUnicode): Türkçe harfler ve ₺ doğru çıkar,
     metin seçilebilir ve aranabilir. Yalnız kullanılan karakterlerin genişlikleri yazılır; yazı tipi dosyası bütün olarak gömülür.
   - Yerleşim: üstten başlayan koordinat (y aşağı artar), kelime sarma, tablo (hücre sarma, sayfa sonunda başlık tekrarı), sayfa altbilgisi.
   - Çizim: dikdörtgen, yuvarlatılmış dikdörtgen, çizgi, halka. Resim yok (logo vektör çizilir). */

import { zlibSync } from 'fflate';

export const A4 = { w: 595.28, h: 841.89 };
const enc = new TextEncoder();

/* ---------------- TrueType okuma ---------------- */

/** Bir TrueType dosyasından PDF için gereken bilgileri okur: ölçü, kutu, karakter → glif, glif genişliği. */
export function parseTtf(bytes) {
  const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
  const tag = (o) => String.fromCharCode(b[o], b[o + 1], b[o + 2], b[o + 3]);
  const n = dv.getUint16(4);
  const T = {};
  for (let i = 0; i < n; i++) { const o = 12 + i * 16; T[tag(o)] = { off: dv.getUint32(o + 8), len: dv.getUint32(o + 12) }; }
  for (const k of ['head', 'hhea', 'hmtx', 'maxp', 'cmap']) if (!T[k]) throw new Error('Yazı tipi dosyası okunamadı: ' + k);
  const upm = dv.getUint16(T.head.off + 18);
  const bbox = [dv.getInt16(T.head.off + 36), dv.getInt16(T.head.off + 38), dv.getInt16(T.head.off + 40), dv.getInt16(T.head.off + 42)];
  const ascent = dv.getInt16(T.hhea.off + 4), descent = dv.getInt16(T.hhea.off + 6), nh = dv.getUint16(T.hhea.off + 34);
  const advance = (gid) => dv.getUint16(T.hmtx.off + 4 * Math.min(gid, nh - 1));
  let capHeight = Math.round(ascent * 0.7);
  if (T['OS/2'] && T['OS/2'].len >= 90 && dv.getUint16(T['OS/2'].off) >= 2) capHeight = dv.getInt16(T['OS/2'].off + 88);

  // cmap: (3,10) biçim 12 → (3,1) biçim 4 → (0,*)
  const cm = T.cmap.off, nt = dv.getUint16(cm + 2);
  let pick = null;
  for (let i = 0; i < nt; i++) {
    const pl = dv.getUint16(cm + 4 + i * 8), en = dv.getUint16(cm + 6 + i * 8), off = cm + dv.getUint32(cm + 8 + i * 8);
    const fmt = dv.getUint16(off);
    const rank = pl === 3 && en === 10 && fmt === 12 ? 3 : pl === 3 && en === 1 && fmt === 4 ? 2 : pl === 0 && (fmt === 4 || fmt === 12) ? 1 : 0;
    if (rank && (!pick || rank > pick.rank)) pick = { rank, off, fmt };
  }
  if (!pick) throw new Error('Yazı tipinde karakter tablosu yok');
  const glyphOf = (cp) => {
    const base = pick.off;
    if (pick.fmt === 12) {
      const ng = dv.getUint32(base + 12);
      for (let i = 0; i < ng; i++) { const g = base + 16 + i * 12, s = dv.getUint32(g), e = dv.getUint32(g + 4); if (cp >= s && cp <= e) return dv.getUint32(g + 8) + (cp - s); }
      return 0;
    }
    const segX2 = dv.getUint16(base + 6), seg = segX2 / 2;
    const endO = base + 14, startO = endO + segX2 + 2, deltaO = startO + segX2, rangeO = deltaO + segX2;
    for (let i = 0; i < seg; i++) {
      if (cp > dv.getUint16(endO + i * 2)) continue;
      const s = dv.getUint16(startO + i * 2);
      if (cp < s) return 0;
      const delta = dv.getInt16(deltaO + i * 2), ro = dv.getUint16(rangeO + i * 2);
      if (ro === 0) return (cp + delta) & 0xffff;
      const g = dv.getUint16(rangeO + i * 2 + ro + (cp - s) * 2);
      return g === 0 ? 0 : (g + delta) & 0xffff;
    }
    return 0;
  };
  return { bytes: b, upm, bbox, ascent, descent, capHeight, glyphOf, advance, numGlyphs: dv.getUint16(T.maxp.off + 4) };
}

/* ---------------- PDF yazıcı ---------------- */

const num = (x) => (Math.round(x * 1000) / 1000).toString();
const hexColor = (c) => { const m = /^#?([0-9a-f]{6})$/i.exec(c || '#000000'); const v = m ? m[1] : '000000'; return [0, 2, 4].map((i) => num(parseInt(v.slice(i, i + 2), 16) / 255)).join(' '); };
const hex4 = (n) => n.toString(16).padStart(4, '0');
/** Metni karakter (kod noktası) dizisine böler; kontrol karakterleri atılır, NBSP boşluk olur. */
const points = (s) => [...String(s ?? '')].map((ch) => ch.codePointAt(0)).filter((cp) => cp >= 32 && cp !== 0x7f).map((cp) => (cp === 0xa0 ? 32 : cp));

class Font {
  constructor(key, name, bytes) {
    this.key = key; this.name = name; this.ttf = parseTtf(bytes); this.used = new Map();   // gid → kod noktası
  }
  gid(cp) { let g = this.ttf.glyphOf(cp); if (!g && cp !== 0x2007) g = this.ttf.glyphOf(0x3f) || 0; return g; }   // yoksa "?"
  /** Metnin genişliği (pt). */
  width(text, size) { let w = 0; for (const cp of points(text)) w += this.ttf.advance(this.gid(cp)); return (w * size) / this.ttf.upm; }
  /** Metin gösterme işleci için onaltılık dizge; kullanılan glifleri kaydeder. */
  hex(text) { let h = ''; for (const cp of points(text)) { const g = this.gid(cp); this.used.set(g, cp); h += hex4(g); } return '<' + h + '>'; }
}

export class Pdf {
  /** fonts: { regular: { name, bytes }, bold: { name, bytes } } */
  constructor({ title = '', author = 'anahtar', fonts }) {
    this.title = title; this.author = author;
    this.fonts = { regular: new Font('F1', fonts.regular.name, fonts.regular.bytes), bold: new Font('F2', fonts.bold.name, fonts.bold.bytes) };
    this.pages = [];
    this.margin = 42; this.top = 42; this.bottom = 54;
    this.newPage();
  }
  get page() { return this.pages[this.pages.length - 1]; }
  newPage() { this.pages.push({ ops: [] }); this.y = this.top; return this; }
  /** Bu kadar yükseklik sığmıyorsa yeni sayfa açar (true: açıldı). */
  ensure(h) { if (this.y + h > A4.h - this.bottom) { this.newPage(); return true; } return false; }
  get width() { return A4.w - 2 * this.margin; }
  font(weight) { return weight === 'bold' ? this.fonts.bold : this.fonts.regular; }
  op(s) { this.page.ops.push(s); }
  Y(y) { return A4.h - y; }

  /* -- çizim -- */
  rect(x, y, w, h, { fill, stroke, lineWidth = 0.6, radius = 0 } = {}) {
    const X = x, Yb = this.Y(y + h);
    let path;
    if (radius > 0) {
      const r = Math.min(radius, w / 2, h / 2), k = 0.5523 * r, x2 = X + w, y2 = Yb + h;
      path = `${num(X + r)} ${num(Yb)} m ${num(x2 - r)} ${num(Yb)} l ${num(x2 - r + k)} ${num(Yb)} ${num(x2)} ${num(Yb + r - k)} ${num(x2)} ${num(Yb + r)} c `
        + `${num(x2)} ${num(y2 - r)} l ${num(x2)} ${num(y2 - r + k)} ${num(x2 - r + k)} ${num(y2)} ${num(x2 - r)} ${num(y2)} c `
        + `${num(X + r)} ${num(y2)} l ${num(X + r - k)} ${num(y2)} ${num(X)} ${num(y2 - r + k)} ${num(X)} ${num(y2 - r)} c `
        + `${num(X)} ${num(Yb + r)} l ${num(X)} ${num(Yb + r - k)} ${num(X + r - k)} ${num(Yb)} ${num(X + r)} ${num(Yb)} c h`;
    } else path = `${num(X)} ${num(Yb)} ${num(w)} ${num(h)} re`;
    let s = '';
    if (fill) s += hexColor(fill) + ' rg ';
    if (stroke) s += hexColor(stroke) + ' RG ' + num(lineWidth) + ' w ';
    this.op(s + path + (fill && stroke ? ' B' : fill ? ' f' : ' S'));
  }
  line(x1, y1, x2, y2, { color = '#CFC7BF', width = 0.6 } = {}) { this.op(`${hexColor(color)} RG ${num(width)} w ${num(x1)} ${num(this.Y(y1))} m ${num(x2)} ${num(this.Y(y2))} l S`); }
  /** Halka (içi boş daire): marka imzası "Anahtar Noktası". */
  ring(cx, cy, r, { color = '#C8302E', width = 1.6 } = {}) {
    const k = 0.5523 * r, X = cx, Yc = this.Y(cy);
    this.op(`${hexColor(color)} RG ${num(width)} w ${num(X + r)} ${num(Yc)} m ${num(X + r)} ${num(Yc + k)} ${num(X + k)} ${num(Yc + r)} ${num(X)} ${num(Yc + r)} c `
      + `${num(X - k)} ${num(Yc + r)} ${num(X - r)} ${num(Yc + k)} ${num(X - r)} ${num(Yc)} c ${num(X - r)} ${num(Yc - k)} ${num(X - k)} ${num(Yc - r)} ${num(X)} ${num(Yc - r)} c `
      + `${num(X + k)} ${num(Yc - r)} ${num(X + r)} ${num(Yc - k)} ${num(X + r)} ${num(Yc)} c h S`);
  }

  /* -- metin -- */
  /** Tek satırı verilen konuma yazar (taban çizgisi y). */
  put(text, x, y, { weight = 'regular', size = 11, color = '#1D1A19' } = {}) {
    const f = this.font(weight);
    this.op(`BT ${hexColor(color)} rg /${f.key} ${num(size)} Tf ${num(x)} ${num(this.Y(y))} Td ${f.hex(text)} Tj ET`);
  }
  /** Genişliğe göre satırlara böler. */
  wrap(text, width, { weight = 'regular', size = 11 } = {}) {
    const f = this.font(weight), out = [];
    for (const para of String(text ?? '').split(/\r?\n/)) {
      let cur = '';
      for (const word of para.split(/\s+/).filter(Boolean)) {
        let w = word;
        while (f.width(w, size) > width && w.length > 1) {                    // çok uzun sözcük: karakter karakter böl
          let i = w.length - 1; while (i > 1 && f.width(w.slice(0, i), size) > width) i--;
          if (cur) { out.push(cur); cur = ''; }
          out.push(w.slice(0, i)); w = w.slice(i);
        }
        const next = cur ? cur + ' ' + w : w;
        if (cur && f.width(next, size) > width) { out.push(cur); cur = w; } else cur = next;
      }
      out.push(cur);
    }
    return out.length ? out : [''];
  }
  /** Paragraf: sararak yazar, sayfa sonunda yeni sayfa açar. Döner: yazılan yükseklik. */
  text(text, { x = this.margin, width = this.width, weight = 'regular', size = 11, color = '#1D1A19', lead = 1.45, align = 'left', gap = 0 } = {}) {
    const lines = this.wrap(text, width, { weight, size }), lh = size * lead, start = this.y;
    const f = this.font(weight);
    for (const ln of lines) {
      this.ensure(lh);
      const w = f.width(ln, size), px = align === 'right' ? x + width - w : align === 'center' ? x + (width - w) / 2 : x;
      this.put(ln, px, this.y + size, { weight, size, color });
      this.y += lh;
    }
    this.y += gap;
    return this.y - start;
  }

  /* -- tablo -- */
  /**
   * cols: [{ w: kesir ya da pt, align: 'left'|'right'|'center', head: 'Başlık' }]; rows: dizge dizileri.
   * opts: { size, pad, minRow, headFill, border, bold: [satır dizinleri], foot: son satır vurgulu }
   */
  table(cols, rows, { size = 10, pad = 5.5, minRow = 0, headFill = '#FAF5F0', headColor = '#5C4F4A', border = '#D9CFC6', footRow = false, head = true, firstBold = false, firstFill = null } = {}) {
    const total = cols.reduce((a, c) => a + c.w, 0), W = this.width;
    const ws = cols.map((c) => (c.w / total) * W);
    const xs = ws.reduce((acc, w, i) => (acc.push(i ? acc[i - 1] + ws[i - 1] : this.margin), acc), []);
    const lh = size * 1.35;
    const drawRow = (cells, { header = false, foot = false } = {}) => {
      const wtOf = (i) => (header || foot || (firstBold && i === 0) ? 'bold' : 'regular');
      const wrapped = cells.map((c, i) => this.wrap(c, ws[i] - 2 * pad, { weight: wtOf(i), size }));
      const h = Math.max(minRow, ...wrapped.map((l) => l.length * lh + 2 * pad - (lh - size) / 2));
      if (this.ensure(h + 1) && head && !header) drawRow(cols.map((c) => c.head ?? ''), { header: true });
      const y0 = this.y;
      if (header) this.rect(this.margin, y0, W, h, { fill: headFill });
      else if (foot) this.rect(this.margin, y0, W, h, { fill: headFill });
      else if (firstFill) this.rect(xs[0], y0, ws[0], h, { fill: firstFill });
      wrapped.forEach((ls, i) => ls.forEach((ln, j) => {
        const wt = wtOf(i), f = this.font(wt), w = f.width(ln, size), al = cols[i].align || 'left';
        const px = al === 'right' ? xs[i] + ws[i] - pad - w : al === 'center' ? xs[i] + (ws[i] - w) / 2 : xs[i] + pad;
        this.put(ln, px, y0 + pad + size * 0.92 + j * lh, { weight: wt, size, color: header ? headColor : firstBold && i === 0 ? '#5C4F4A' : '#1D1A19' });
      }));
      this.line(this.margin, y0 + h, this.margin + W, y0 + h, { color: border });
      [...xs, this.margin + W].forEach((vx) => this.line(vx, y0, vx, y0 + h, { color: border }));   // dikey çizgiler
      this.y = y0 + h;
    };
    this.line(this.margin, this.y, this.margin + W, this.y, { color: border });
    if (head) drawRow(cols.map((c) => c.head ?? ''), { header: true });
    rows.forEach((r, i) => drawRow(r, { foot: footRow && i === rows.length - 1 }));
    return this;
  }

  /* -- çıktı -- */
  /** Bütün sayfaların altına altbilgi (sol: marka, sağ: sayfa no) yazar ve PDF baytlarını döner. */
  finish({ footerLeft = 'anahtar.io', footerColor = '#8A807A' } = {}) {
    const N = this.pages.length, f = this.fonts.regular, size = 8.5, base = 26;           // taban çizgisi alttan 26 pt
    this.pages.forEach((p, i) => {
      const label = (i + 1) + ' / ' + N;
      p.ops.push(`${hexColor('#E8DDD5')} RG 0.5 w ${num(this.margin)} ${num(base + 14)} m ${num(A4.w - this.margin)} ${num(base + 14)} l S`);
      p.ops.push(`BT ${hexColor(footerColor)} rg /${f.key} ${size} Tf ${num(this.margin)} ${base} Td ${f.hex(footerLeft)} Tj ET`);
      p.ops.push(`BT ${hexColor(footerColor)} rg /${f.key} ${size} Tf ${num(A4.w - this.margin - f.width(label, size))} ${base} Td ${f.hex(label)} Tj ET`);
    });
    return this.serialize();
  }

  serialize() {
    const objs = [];                                  // 1'den başlar; her biri Uint8Array
    const add = (data) => { objs.push(typeof data === 'string' ? enc.encode(data) : data); return objs.length; };
    const reserve = () => { objs.push(null); return objs.length; };
    const set = (id, data) => { objs[id - 1] = typeof data === 'string' ? enc.encode(data) : data; };
    const stream = (dict, body) => {
      const z = zlibSync(body, { level: 6 });
      return concat([enc.encode(`<< ${dict} /Filter /FlateDecode /Length ${z.length} >>\nstream\n`), z, enc.encode('\nendstream')]);
    };
    const catalogId = reserve(), pagesId = reserve();
    // Yazı tipleri
    const fontRefs = {};
    for (const f of Object.values(this.fonts)) {
      const t = f.ttf, sc = 1000 / t.upm;
      const fileId = add(stream(`/Length1 ${t.bytes.length}`, t.bytes));
      const descId = add(`<< /Type /FontDescriptor /FontName /${f.name} /Flags 4 /FontBBox [${t.bbox.map((v) => Math.round(v * sc)).join(' ')}] /ItalicAngle 0 /Ascent ${Math.round(t.ascent * sc)} /Descent ${Math.round(t.descent * sc)} /CapHeight ${Math.round(t.capHeight * sc)} /StemV 80 /FontFile2 ${fileId} 0 R >>`);
      const gids = [...f.used.keys()].sort((a, b) => a - b);
      const W = gids.map((g) => `${g} [${Math.round(t.advance(g) * sc)}]`).join(' ');
      const cidId = add(`<< /Type /Font /Subtype /CIDFontType2 /BaseFont /${f.name} /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor ${descId} 0 R /DW 600 /W [${W}] /CIDToGIDMap /Identity >>`);
      let cmap = '/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def /CMapName /Adobe-Identity-UCS def /CMapType 2 def 1 begincodespacerange <0000> <FFFF> endcodespacerange\n';
      for (let i = 0; i < gids.length; i += 100) {
        const part = gids.slice(i, i + 100);
        cmap += `${part.length} beginbfchar\n` + part.map((g) => { const cp = f.used.get(g); const u = cp > 0xffff ? hex4(0xd800 + ((cp - 0x10000) >> 10)) + hex4(0xdc00 + ((cp - 0x10000) & 0x3ff)) : hex4(cp); return `<${hex4(g)}> <${u}>`; }).join('\n') + '\nendbfchar\n';
      }
      cmap += 'endcmap CMapName currentdict /CMap defineresource pop end end';
      const tuId = add(stream('', enc.encode(cmap)));
      fontRefs[f.key] = add(`<< /Type /Font /Subtype /Type0 /BaseFont /${f.name} /Encoding /Identity-H /DescendantFonts [${cidId} 0 R] /ToUnicode ${tuId} 0 R >>`);
    }
    const res = `<< /Font << ${Object.entries(fontRefs).map(([k, id]) => `/${k} ${id} 0 R`).join(' ')} >> >>`;
    const pageIds = this.pages.map((p) => {
      const cId = add(stream('', enc.encode(p.ops.join('\n'))));
      return add(`<< /Type /Page /Parent ${pagesId} 0 R /MediaBox [0 0 ${A4.w} ${A4.h}] /Resources ${res} /Contents ${cId} 0 R >>`);
    });
    const info = add(`<< /Title <${[...enc.encode(this.title)].length ? utf16hex(this.title) : 'FEFF'}> /Producer (anahtar) /Author <${utf16hex(this.author)}> >>`);
    set(pagesId, `<< /Type /Pages /Count ${pageIds.length} /Kids [${pageIds.map((i) => i + ' 0 R').join(' ')}] >>`);
    set(catalogId, `<< /Type /Catalog /Pages ${pagesId} 0 R /Lang (tr-TR) >>`);
    // Dosya gövdesi
    const parts = [enc.encode('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n')], offs = [];
    let pos = parts[0].length;
    objs.forEach((o, i) => {
      offs.push(pos);
      const head = enc.encode(`${i + 1} 0 obj\n`), tail = enc.encode('\nendobj\n');
      parts.push(head, o, tail); pos += head.length + o.length + tail.length;
    });
    const xref = ['xref', `0 ${objs.length + 1}`, '0000000000 65535 f '];
    offs.forEach((o) => xref.push(String(o).padStart(10, '0') + ' 00000 n '));
    const trailer = `trailer\n<< /Size ${objs.length + 1} /Root ${catalogId} 0 R /Info ${info} 0 R >>\nstartxref\n${pos}\n%%EOF\n`;
    parts.push(enc.encode(xref.join('\n') + '\n' + trailer));
    return concat(parts);
  }
}

function utf16hex(s) { let h = 'FEFF'; for (const ch of String(s ?? '')) { const cp = ch.codePointAt(0); h += cp > 0xffff ? hex4(0xd800 + ((cp - 0x10000) >> 10)) + hex4(0xdc00 + ((cp - 0x10000) & 0x3ff)) : hex4(cp); } return h; }
function concat(list) {
  const out = new Uint8Array(list.reduce((a, x) => a + x.length, 0));
  let o = 0; for (const x of list) { out.set(x, o); o += x.length; }
  return out;
}
