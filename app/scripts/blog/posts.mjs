// anahtar blog yazıları. Her yazı app/content/blog/<slug>.md dosyasıdır: üstte YAML ön bilgi, altta Markdown gövde.
// `node scripts/blog/build.mjs` (app/ klasöründe) yazıları okur, kalite kapısından geçirir (validate) ve public/blog altındaki
// sayfaları, kategori sayfalarını, blog/rss.xml'i, site haritasını ve llms.txt'yi üretir. Kapak görselleri: `node scripts/blog/og.mjs`.
//
// Ön bilgi: title (≤ 50 karakter; sayfada " | anahtar" eklenir), h1, description (120-160 karakter), category (CATEGORIES anahtarı),
// keywords, date / updated (YYYY-MM-DD; updated = son içerik kontrolü), summary (kartlarda), short ("Kısa cevap", 30-70 kelime),
// sources ([{ name, url }], resmî kaynak), faq ([{ q, a }], sayfada görünür ve FAQPage verisine girer), related (3 yazı slug'ı).
// Gövde: "## Başlık {#kimlik}" h2 olur (içindekiler bunlardan çıkar), "> metin" vurgulu kutu (callout) olur, GFM tabloları desteklenir.
// Site içi bağlantılar sondaki eğik çizgiyle yazılır (/blog/depozito-kurallari/); kapı yazım hatasını ve kırık bağlantıyı durdurur.
import { readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Marked } from 'marked';
import YAML from 'yaml';

const HERE = dirname(fileURLToPath(import.meta.url));
export const CONTENT = join(HERE, '../../content/blog');

// slug: kategori sayfasının adresi (/blog/<slug>/); intro: kategori sayfasının giriş cümlesi.
export const CATEGORIES = {
  hukuk: { name: 'Kira hukuku', tone: 'gul', slug: 'kira-hukuku', intro: 'Kira artışı, depozito, tahliye ve sözleşme: Türk Borçlar Kanunu\'na dayanan, kaynaklı ve örnek hesaplı kira hukuku rehberleri; kiracı ve mülk sahibi için.' },
  vergi: { name: 'Vergi', tone: 'bal', slug: 'vergi', intro: 'Kira geliri beyannamesi, işyeri stopajı, konut istisnası ve gider yöntemi: mülk sahipleri için resmî kaynaklı, örnekli vergi rehberleri.' },
  rehber: { name: 'Rehber', tone: 'fes', slug: 'rehber', intro: 'Kira sözleşmesi, teslim tutanağı, aidat paylaşımı ve kira takibi: kiracı ve mülk sahibinin günlük işleri için adım adım, kontrol listeli rehberler.' },
  odeme: { name: 'Ödeme', tone: 'kil', slug: 'odeme', intro: 'Kira ödemesi, banka dekontu, geç ödeme ve ödeme kaydı: kiranın doğru, zamanında ve ispatlanabilir şekilde ödenmesi için kiracı ve mülk sahibi rehberleri.' }
};

/** Kalite kapısı sınırları (docs/seo-geo.md bölüm 4). */
export const RULES = { titleMax: 50, descMin: 120, descMax: 160, shortMin: 30, shortMax: 70, bodyMin: 200, linksMin: 3, faqMin: 3, related: 3 };

// Bağlantı verilebilen site sayfaları (blog yazıları ve kategori sayfaları ayrıca eklenir). Uygulama: src/site/segments.ts.
export const SEGMENTS = ['mulk-sahibi', 'kiraci', 'emlak-ofisi', 'site-yonetimi', 'avm', 'gyo', 'depo-lojistik', 'family-office'];
const PAGES = ['/', '/cozumler/', ...SEGMENTS.map((s) => `/cozumler/${s}/`), '/kira-artis-hesaplama/', '/depozito-hesaplama/', '/kurumsal/',
  '/kayit/', '/kayit/mulk-sahibi/', '/kayit/kiraci/', '/kayit/site-sakini/', '/giris/', '/destek/', '/gizlilik/', '/kosullar/', '/hesap-silme/', '/blog/'];

/** Site içi adres: sondaki eğik çizgiyi ekler (/blog/x → /blog/x/, /blog/x#a → /blog/x/#a); dosya ve dış adreslere dokunmaz. */
export function slash(href) {
  if (!href.startsWith('/') || href.startsWith('//')) return href;
  const [path, hash = ''] = href.split('#');
  const p = path === '' || path.endsWith('/') || /\.[a-z0-9]+$/i.test(path) ? path : path + '/';
  return p + (href.includes('#') ? '#' + hash : '');
}

const marked = new Marked({ gfm: true });
marked.use({
  renderer: {
    heading({ tokens, depth, text }) {
      const m = text.match(/\s*\{#([a-z0-9-]+)\}\s*$/);
      const inner = this.parser.parseInline(tokens).replace(/\s*\{#[a-z0-9-]+\}\s*$/, '');
      return `<h${depth}${m ? ` id="${m[1]}"` : ''}>${inner}</h${depth}>\n`;
    },
    blockquote({ tokens }) { return `<div class="callout">${this.parser.parse(tokens).trim()}</div>\n`; },
    link({ href, title, tokens }) {
      const ext = /^https?:/.test(href);
      const q = (x) => x.replace(/&/g, '&amp;').replace(/"/g, '&quot;');
      return `<a href="${q(slash(href))}"${title ? ` title="${q(title)}"` : ''}${ext ? ' rel="noopener" target="_blank"' : ''}>${this.parser.parseInline(tokens)}</a>`;
    }
  }
});

/** Markdown gövdeyi HTML'e çevirir. */
export const render = (md) => marked.parse(md).trim();

/** Bir .md dosyasını yazı nesnesine çevirir (build.mjs ve og.mjs bu biçimi bekler). */
export function parse(slug, text) {
  const m = text.match(/^---\n([\s\S]*?)\n---\n([\s\S]*)$/);
  if (!m) throw new Error(`${slug}.md: ön bilgi (--- ile başlayan YAML) yok`);
  const fm = YAML.parse(m[1]);
  return {
    slug, ...fm,
    keywords: fm.keywords || [], related: fm.related || [],
    sources: (fm.sources || []).map((s) => [s.name, s.url]),
    faq: (fm.faq || []).map((f) => [f.q, f.a]),
    md: m[2], body: render(m[2])
  };
}

export function load(dir = CONTENT) {
  return readdirSync(dir).filter((f) => f.endsWith('.md')).sort()
    .map((f) => parse(f.slice(0, -3), readFileSync(join(dir, f), 'utf8')))
    .sort((a, b) => (a.date === b.date ? (a.slug < b.slug ? -1 : 1) : a.date < b.date ? 1 : -1));   // yeniden eskiye
}

const words = (html) => html.replace(/<[^>]+>/g, ' ').split(/\s+/).filter(Boolean).length;
const DATE = /^\d{4}-\d{2}-\d{2}$/;

/** Kalite kapısı: yazı listesindeki hataları döner (boş liste = geçti). today: YYYY-MM-DD (gelecek tarihli yazıyı durdurur). */
export function validate(posts, today = new Date().toLocaleDateString('sv-SE', { timeZone: 'Europe/Istanbul' })) {
  const errs = [];
  const slugs = new Set(posts.map((p) => p.slug));
  const known = new Set([...PAGES, ...posts.map((p) => `/blog/${p.slug}/`), ...Object.values(CATEGORIES).map((c) => `/blog/${c.slug}/`)]);
  for (const [k, c] of Object.entries(CATEGORIES)) if (c.intro.length < RULES.descMin || c.intro.length > RULES.descMax) errs.push(`kategori ${k}: intro ${c.intro.length} karakter (${RULES.descMin}-${RULES.descMax}, sayfa açıklaması olur)`);
  const seen = { title: new Map(), h1: new Map(), description: new Map() };
  for (const p of posts) {
    const e = (msg) => errs.push(`${p.slug}: ${msg}`);
    if (!/^[a-z0-9]+(-[a-z0-9]+)*$/.test(p.slug)) e('slug yalnız küçük harf, rakam ve tire içerir');
    if (Object.values(CATEGORIES).some((c) => c.slug === p.slug)) e('slug bir kategori adresiyle çakışıyor');
    for (const k of ['title', 'h1', 'description', 'category', 'date', 'updated', 'summary', 'short']) if (!p[k] || typeof p[k] !== 'string') e(`${k} eksik`);
    if (p.title && p.title.length > RULES.titleMax) e(`title ${p.title.length} karakter (en çok ${RULES.titleMax})`);
    if (p.description && (p.description.length < RULES.descMin || p.description.length > RULES.descMax)) e(`description ${p.description.length} karakter (${RULES.descMin}-${RULES.descMax})`);
    if (p.short) { const n = p.short.split(/\s+/).length; if (n < RULES.shortMin || n > RULES.shortMax) e(`Kısa cevap ${n} kelime (${RULES.shortMin}-${RULES.shortMax})`); }
    if (p.category && !CATEGORIES[p.category]) e(`bilinmeyen kategori "${p.category}"`);
    for (const k of ['date', 'updated']) if (p[k] && !DATE.test(p[k])) e(`${k} YYYY-MM-DD biçiminde değil`);
    if (p.updated < p.date) e('updated, date\'ten önce olamaz');
    if (p.date > today || p.updated > today) e('tarih gelecekte');
    if (!p.keywords.length) e('keywords boş');
    if (['hukuk', 'vergi'].includes(p.category) && !p.sources.length) e('hukuk ve vergi yazısında en az bir resmî kaynak gerekir');
    for (const [name, url] of p.sources) if (!name || !/^https:\/\//.test(url || '')) e(`kaynak adı ve https adresi gerekir: ${name || url}`);
    if (p.faq.length < RULES.faqMin) e(`en az ${RULES.faqMin} sık sorulan soru gerekir`);
    for (const [q, a] of p.faq) if (!q || !a) e('soru ya da cevabı boş');
    if (p.related.length !== RULES.related) e(`related ${RULES.related} yazı olmalı`);
    for (const r of p.related) if (!slugs.has(r) || r === p.slug) e(`related "${r}" geçersiz`);
    const n = words(p.body);
    if (n < RULES.bodyMin) e(`gövde ${n} kelime (en az ${RULES.bodyMin})`);
    if (/^#\s/m.test(p.md)) e('gövdede h1 (# ) olmaz; sayfa başlığı h1 alanından gelir');
    if ((p.body.match(/<h2/g) || []).length < 2) e('en az iki ## ara başlık gerekir');
    const ids = [...p.body.matchAll(/<h2 id="([^"]+)"/g)].map((x) => x[1]);
    if (new Set(ids).size !== ids.length) e('aynı başlık kimliği iki kez');
    if (ids.some((id) => id === 'sss' || id === 'kaynaklar')) e('sss ve kaynaklar kimlikleri ayrılmış');
    const raw = [...p.md.matchAll(/\]\((\/[^)\s]*)\)/g)].map((x) => x[1]);
    for (const h of raw) {
      const path = h.split('#')[0];
      if (path !== slash(path)) e(`site içi bağlantı eğik çizgiyle bitmeli: ${h}`);
      if (!known.has(slash(path))) e(`kırık site içi bağlantı: ${h}`);
    }
    const internal = new Set(raw.map((h) => slash(h.split('#')[0])).filter((h) => !/^\/(kayit|giris)\//.test(h)));
    if (internal.size < RULES.linksMin) e(`gövdede en az ${RULES.linksMin} farklı site içi sayfaya bağlantı gerekir (şu an ${internal.size})`);
    if (/\]\(http:\/\//.test(p.md)) e('dış bağlantılar https olmalı');
    if (/<script|<iframe|<a\s|on\w+=|\]\(\s*javascript:/i.test(p.md)) e('gövdede betik, iframe, HTML bağlantı, javascript: ya da olay özniteliği olmaz');
    for (const k of Object.keys(seen)) {
      if (!p[k]) continue;
      if (seen[k].has(p[k])) e(`${k} "${seen[k].get(p[k])}" ile aynı`);
      seen[k].set(p[k], p.slug);
    }
  }
  return errs;
}

export const POSTS = load();
