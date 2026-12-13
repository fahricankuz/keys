/* CRM mesaj şablonları (yönetici paneli): kişinin sektörüne göre hazır WhatsApp / e-posta metni ve ona bağlı video, sunum dosyaları
   (migration crm_sablonlar). Yerleşik metinler her zaman vardır; yönetici bir kitle için metni değiştirince crm_templates'a yazılır.
   Tablolar henüz yoksa (site migration'dan önce yayınlanır) yerleşik metinlerle çalışır, dosya ekleme kapalı kalır.
   Müşteriye giden metin Türkçedir (çeviri anahtarı değildir); yalnız ekran etiketleri t() ile çevrilir. */
import { t } from './i18n.js';
import { SECTORS } from './org.js';
import { planLabel } from './plans';

export const BUCKET = 'crm-icerik';
export const MAX_ASSET_BYTES = 40 * 1024 * 1024;
export const MAX_ASSETS = 6;
export const ASSET_MIMES = ['video/mp4', 'video/quicktime', 'video/x-m4v', 'application/pdf', 'application/vnd.ms-powerpoint',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation'];
export const VARIABLES = ['{ad}', '{kurum}', '{paket}', '{video}', '{sunum}'];

/** Kitleler: genel, bireysel (tek/5'li paket) ve sektörler. */
export const SEGMENTS = () => [
  { key: 'genel', label: t('Genel') },
  { key: 'bireysel', label: t('Bireysel') },
  ...SECTORS().map((s) => ({ key: s.key, label: s.label }))
];
export const SEGMENT_KEYS = ['genel', 'bireysel', 'site', 'avm', 'gyo', 'depo', 'emlak', 'family', 'diger'];

/** Kişinin kitlesi: sektörü varsa o; bireysel pakette bireysel; yoksa genel. */
export function segmentOf(lead){
  const s = lead && lead.sector;
  if (s && SEGMENT_KEYS.includes(s) && s !== 'genel' && s !== 'bireysel') return s;
  if (lead && (lead.plan === 'tek' || lead.plan === 'bes') && !s) return 'bireysel';
  return 'genel';
}

const sign = 'Anahtar ekibi';
const mk = (wa, subject, body) => ({ wa_text: wa, mail_subject: subject, mail_body: body });
const mail = (intro, ask) => `Merhaba {ad},\n\n${intro}\n\n{video}\n\n{sunum}\n\n${ask}\n\n${sign}\nhttps://anahtar.io`;
/** Yerleşik (önerilen) metinler. */
export const DEFAULTS = {
  genel: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. Kira ve bina yönetimini tek ekranda toplayan bir uygulamamız var. Kısa tanıtım videosu ve sunum aşağıda, uygun olduğunuzda sorularınızı yanıtlarım.\n\n{video}\n\n{sunum}',
    'Anahtar: kira ve bina yönetimi tek ekranda',
    mail('Anahtar, kira ve bina yönetimini tek ekranda toplar: tahsilat, talepler, belgeler ve raporlar herkes için aynı veriden görünür. Kısa tanıtım videosu ve sunum aşağıda.', 'Uygun olduğunuz bir zamanda 15 dakikalık bir görüşmeyle ihtiyacınıza göre gösterebilirim.')),
  bireysel: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. Kiranızı, kiracınızı ve belgelerinizi tek yerden takip etmeniz için hazırladığımız uygulamayı denemenizi isterim. Video aşağıda.\n\n{video}\n\n{sunum}',
    'Kiranızı tek yerden takip edin: Anahtar',
    mail('Anahtar ile kira tahsilatı, depozito, talepler ve belgeler tek yerde. Kiracınız da ücretsiz katılır. Kısa tanıtım videosu aşağıda.', 'Kurulumda yardımcı olmamı isterseniz yazmanız yeterli.')),
  site: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. {kurum} için aidat takibi, sakin talepleri, gider ve genel kurul işlerini tek panelde toplayan site yönetimi çözümümüzü tanıtmak isterim. Video ve sunum aşağıda.\n\n{video}\n\n{sunum}',
    '{kurum} için site yönetimi: aidat, talep ve genel kurul tek panelde',
    mail('{kurum} için aidat tahsilatı, sakin talepleri, giderler, genel kurul ve yatırımcı raporu tek panelde. Sakinler de kendi daireleri için aynı veriyi görür. Tanıtım videosu ve sunum aşağıda.', 'Yönetiminize 15 dakikalık bir tanıtım yapabilirim; uygun olduğunuz günü yazmanız yeterli.')),
  avm: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. {kurum} için mağaza kirası, ortak gider ve talep takibini tek panelde toplayan çözümümüzü tanıtmak isterim. Video ve sunum aşağıda.\n\n{video}\n\n{sunum}',
    '{kurum} için kira ve ortak gider takibi: Anahtar',
    mail('Mağaza kiraları, ortak giderler, sözleşmeler ve talepler {kurum} için tek panelde. Yönetim, mağaza ve muhasebe aynı veriye bakar. Tanıtım videosu ve sunum aşağıda.', 'Kısa bir görüşmede kendi mağaza listenizle gösterebilirim.')),
  gyo: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. Portföydeki kira, sözleşme ve tahsilatı tek yerden izleyen ve yatırımcı raporu hazırlayan çözümümüzü tanıtmak isterim. Sunum aşağıda.\n\n{video}\n\n{sunum}',
    'Portföy kira takibi ve yatırımcı raporu: Anahtar',
    mail('Portföyünüzdeki kira, sözleşme ve tahsilat tek panelde izlenir; yatırımcı raporu aynı veriden çıkar. Tanıtım videosu ve sunum aşağıda.', 'Portföyünüze göre bir demo hazırlayabilirim.')),
  depo: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. Depo ve lojistik kiralarını, sözleşme sürelerini ve tahsilatı tek panelde izleyen çözümümüzü tanıtmak isterim. Video aşağıda.\n\n{video}\n\n{sunum}',
    'Depo kiraları ve sözleşme takibi: Anahtar',
    mail('Depo kiraları, sözleşme bitiş tarihleri ve tahsilat tek panelde; geciken ödemeler için otomatik hatırlatma gider. Tanıtım videosu ve sunum aşağıda.', 'Depolarınızın sayısına göre bir teklif hazırlayabilirim.')),
  emlak: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. Emlak ofisi olarak yönettiğiniz kiralar için ev sahibi ve kiracıya aynı veriyi gösteren, tahsilat ve talepleri toplayan çözümümüzü tanıtmak isterim. Video aşağıda.\n\n{video}\n\n{sunum}',
    'Emlak ofisiniz için kira yönetimi: Anahtar',
    mail('Yönettiğiniz kiralar için tahsilat, talepler, belgeler ve çıkış raporu tek yerde; ev sahibi ve kiracı aynı veriyi kendi tarafından görür. Tanıtım videosu ve sunum aşağıda.', 'Portföyünüzü birlikte yüklemek için kısa bir görüşme yapabiliriz.')),
  family: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. Ailenizin gayrimenkullerinin kira, gider ve belgelerini tek yerden izleyip düzenli rapor alabileceğiniz çözümümüzü tanıtmak isterim. Video aşağıda.\n\n{video}\n\n{sunum}',
    'Aile gayrimenkulleri için tek ekran: Anahtar',
    mail('Ailenizin gayrimenkullerindeki kira, gider ve belgeler tek yerde; düzenli rapor ilgili kişilere gider. Tanıtım videosu ve sunum aşağıda.', 'Size uygun kurulumu birlikte konuşabiliriz.')),
  diger: mk(
    'Merhaba {ad}, ben Anahtar ekibinden. {kurum} için kira ve bina yönetimini tek ekranda toplayan çözümümüzü tanıtmak isterim. Video ve sunum aşağıda.\n\n{video}\n\n{sunum}',
    '{kurum} için kira ve bina yönetimi: Anahtar',
    mail('{kurum} için kira, tahsilat, talepler ve belgeler tek panelde. Tanıtım videosu ve sunum aşağıda.', 'İhtiyacınıza göre kısa bir demo yapabilirim.'))
};

const kindOf = (mime = '', name = '') => (/^video\//.test(mime) || /\.(mp4|mov|m4v)$/i.test(name) ? 'video' : 'sunum');
export const assetKind = kindOf;

/** Yüklenmeden önce dosya denetimi; hata iletisi ya da null. */
export function checkAsset(file, existing = 0){
  const name = file.name || '';
  const mime = file.mimeType || file.type || '';
  const ok = ASSET_MIMES.includes(mime) || /\.(mp4|mov|m4v|pdf|pptx?)$/i.test(name);
  if (!ok) return t('Yalnız video (mp4, mov), PDF ve sunum (ppt, pptx) yüklenebilir.');
  if ((file.size || 0) > MAX_ASSET_BYTES) return t('Dosya en çok {n} MB olabilir.', { n: 40 });
  if (existing >= MAX_ASSETS) return t('Bir kitle için en çok {n} dosya eklenebilir. Önce birini silin.', { n: MAX_ASSETS });
  return null;
}

/** Metindeki değişkenleri doldurur; {video}/{sunum} yoksa ama dosya varsa bağlantılar metnin sonuna eklenir. */
export function fillTemplate(tpl, lead = {}, assets = []){
  const first = String(lead.name || '').trim().split(/\s+/)[0] || '';
  const company = String(lead.company || '').trim();
  const list = (k) => assets.filter((a) => a.kind === k && a.url).map((a) => `${a.title}: ${a.url}`).join('\n');
  const v = list('video'), s = list('sunum');
  const sub = (txt) => String(txt || '')
    .replace(/\s?\{ad\}/g, first ? ' ' + first : '')
    .replace(/\{kurum\}/g, company || 'kurumunuz')
    .replace(/\{paket\}/g, lead.plan ? planLabel(lead.plan) : '')
    .replace(/\{video\}/g, v).replace(/\{sunum\}/g, s)
    .replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  const withLinks = (txt) => {
    const has = (k) => new RegExp('\\{' + k + '\\}').test(txt);
    let out = sub(txt);
    const extra = [!has('video') && v, !has('sunum') && s].filter(Boolean).join('\n\n');
    if (extra) out += '\n\n' + extra;
    return out;
  };
  const tp = tpl || DEFAULTS.genel;
  return { wa: withLinks(tp.wa_text), subject: sub(tp.mail_subject), body: withLinks(tp.mail_body) };
}

/* ---- sunucu ---- */
async function db(){ const { client } = await import('./backend.js'); return client(); }
const missing = (e) => !!e && (e.code === '42P01' || e.code === 'PGRST205' || /crm_(templates|assets)/.test(e.message || ''));
const publicUrl = (c, path) => ((c.storage.from(BUCKET).getPublicUrl(path) || {}).data || {}).publicUrl || '';

/** Şablonlar ve dosyalar. Tablo yoksa unavailable: true ile yerleşik metinler döner. */
export async function loadTemplates(){
  const c = await db();
  const [tp, as] = await Promise.all([
    c.from('crm_templates').select('*'),
    c.from('crm_assets').select('*').order('created_at', { ascending: true })
  ]);
  if (missing(tp.error) || missing(as.error)) return { templates: {}, assets: [], unavailable: true };
  if (tp.error) throw tp.error;
  if (as.error) throw as.error;
  return {
    templates: Object.fromEntries((tp.data || []).map((r) => [r.segment, r])),
    assets: (as.data || []).map((a) => ({ ...a, url: publicUrl(c, a.path) })),
    unavailable: false
  };
}

/** Kitle için geçerli metin: kayıt varsa o, yoksa yerleşik. */
export const templateFor = (templates, segment) => ({ ...(DEFAULTS[segment] || DEFAULTS.genel), ...(templates && templates[segment] ? {
  wa_text: templates[segment].wa_text, mail_subject: templates[segment].mail_subject, mail_body: templates[segment].mail_body } : {}) });

export async function saveTemplate(segment, tpl){
  const c = await db();
  const r = await c.from('crm_templates').upsert({ segment, wa_text: tpl.wa_text, mail_subject: tpl.mail_subject, mail_body: tpl.mail_body }, { onConflict: 'segment' });
  if (r.error) throw r.error;
}
export async function resetTemplate(segment){
  const r = await (await db()).from('crm_templates').delete().eq('segment', segment);
  if (r.error) throw r.error;
}

const slug = (s) => String(s || 'dosya').toLowerCase().replace(/\.[^.]+$/, '').normalize('NFKD').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 40) || 'dosya';
const extOf = (name) => ((String(name).match(/\.([a-z0-9]{2,5})$/i) || [])[1] || 'bin').toLowerCase();

/** Dosya yükler (file: { uri, name, size, mimeType } ya da web File). */
export async function addAsset(segment, file, title, existing = 0){
  const bad = checkAsset(file, existing);
  if (bad) throw new Error(bad);
  const c = await db();
  const id = Math.random().toString(36).slice(2, 10);
  const name = file.name || 'dosya';
  const path = `${segment}/${id}-${slug(name)}.${extOf(name)}`;
  const blob = file.uri ? await (await fetch(file.uri)).blob() : file;
  const mime = file.mimeType || file.type || blob.type || '';
  const up = await c.storage.from(BUCKET).upload(path, blob, { contentType: mime || undefined, upsert: false });
  if (up.error) throw up.error;
  const ins = await c.from('crm_assets').insert({ segment, kind: kindOf(mime, name), title: String(title || name).replace(/\.[^.]+$/, '').slice(0, 120), path, size_bytes: file.size || blob.size || 0, mime }).select().single();
  if (ins.error){ await c.storage.from(BUCKET).remove([path]); throw ins.error; }
  return { ...ins.data, url: publicUrl(c, path) };
}

export async function deleteAsset(asset){
  const c = await db();
  const r = await c.from('crm_assets').delete().eq('id', asset.id);
  if (r.error) throw r.error;
  await c.storage.from(BUCKET).remove([asset.path]);
}
