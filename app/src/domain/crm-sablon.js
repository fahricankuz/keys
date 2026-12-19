/* CRM mesaj şablonları (yönetici paneli): kişinin sektörüne göre hazır WhatsApp / e-posta metni ve ona bağlı anahtar.io sayfa bağlantısı
   (migration crm_sablonlar). Mesajdaki {sayfa}, kitleye uygun site sayfasının bağlantısına dönüşür (video ve ayrıntılar orada izlenir);
   böylece önizlemede anahtar.io görünür. Yerleşik metinler her zaman vardır; yönetici bir kitle için metni değiştirince crm_templates'a yazılır.
   Tablo henüz yoksa (site migration'dan önce yayınlanır) yerleşik metinlerle çalışır.
   Müşteriye giden metin Türkçedir (çeviri anahtarı değildir); yalnız ekran etiketleri t() ile çevrilir. */
import { t } from './i18n.js';
import { SECTORS } from './org.js';
import { planLabel } from './plans';

export const VARIABLES = ['{ad}', '{kurum}', '{paket}', '{sayfa}'];

/** Kitleler: genel, bireysel (tek/5'li paket) ve sektörler. */
export const SEGMENTS = () => [
  { key: 'genel', label: t('Genel') },
  { key: 'bireysel', label: t('Bireysel') },
  ...SECTORS().map((s) => ({ key: s.key, label: s.label }))
];
export const SEGMENT_KEYS = ['genel', 'bireysel', 'site', 'avm', 'gyo', 'depo', 'emlak', 'family', 'diger'];

const SITE = 'https://anahtar.io';
/** Kitleye uygun anahtar.io sayfası; video: sayfada tanıtım videosu var mı (yoksa metin videodan söz etmez). */
export const PAGES = {
  genel: { path: '/destek/#videolar', video: true },
  bireysel: { path: '/cozumler/mulk-sahibi/#video', video: true },
  site: { path: '/cozumler/site-yonetimi/#video', video: true },
  avm: { path: '/cozumler/avm/', video: false },
  gyo: { path: '/cozumler/gyo/', video: false },
  depo: { path: '/cozumler/depo-lojistik/', video: false },
  emlak: { path: '/cozumler/emlak-ofisi/', video: false },
  family: { path: '/cozumler/family-office/', video: false },
  diger: { path: '/', video: false }
};
export const pageFor = (segment) => { const p = PAGES[segment] || PAGES.genel; return { url: SITE + p.path, video: p.video }; };

/** Kişinin kitlesi: sektörü varsa o; bireysel pakette bireysel; yoksa genel. */
export function segmentOf(lead){
  const s = lead && lead.sector;
  if (s && SEGMENT_KEYS.includes(s) && s !== 'genel' && s !== 'bireysel') return s;
  if (lead && (lead.plan === 'tek' || lead.plan === 'bes') && !s) return 'bireysel';
  return 'genel';
}

const sign = 'Anahtar ekibi';
/** Bağlantı cümlesi: sayfada video varsa video, yoksa ayrıntılar için. */
const look = (seg) => (PAGES[seg].video ? 'Kısa tanıtım videosunu şu sayfadan izleyebilirsiniz.' : 'Ayrıntıları şu sayfadan inceleyebilirsiniz.');
const mk = (seg, wa, subject, intro, ask) => ({
  wa_text: `Merhaba {ad}, ben Anahtar ekibinden. ${wa} ${look(seg)}\n\n{sayfa}`,
  mail_subject: subject,
  mail_body: `Merhaba {ad},\n\n${intro} ${look(seg)}\n\n{sayfa}\n\n${ask}\n\n${sign}\nhttps://anahtar.io`
});
/** Yerleşik (önerilen) metinler. */
export const DEFAULTS = {
  genel: mk('genel', 'Kira ve bina yönetimini tek ekranda toplayan bir uygulamamız var.',
    'Anahtar: kira ve bina yönetimi tek ekranda',
    'Anahtar, kira ve bina yönetimini tek ekranda toplar: tahsilat, talepler, belgeler ve raporlar herkes için aynı veriden görünür.',
    'Uygun olduğunuz bir zamanda 15 dakikalık bir görüşmeyle ihtiyacınıza göre gösterebilirim.'),
  bireysel: mk('bireysel', 'Kiranızı, kiracınızı ve belgelerinizi tek yerden takip etmeniz için hazırladığımız uygulamayı denemenizi isterim.',
    'Kiranızı tek yerden takip edin: Anahtar',
    'Anahtar ile kira tahsilatı, depozito, talepler ve belgeler tek yerde. Kiracınız da ücretsiz katılır.',
    'Kurulumda yardımcı olmamı isterseniz yazmanız yeterli.'),
  site: mk('site', '{kurum} için aidat takibi, sakin talepleri, gider ve genel kurul işlerini tek panelde toplayan site yönetimi çözümümüzü tanıtmak isterim.',
    '{kurum} için site yönetimi: aidat, talep ve genel kurul tek panelde',
    '{kurum} için aidat tahsilatı, sakin talepleri, giderler, genel kurul ve yatırımcı raporu tek panelde. Sakinler de kendi daireleri için aynı veriyi görür.',
    'Yönetiminize 15 dakikalık bir tanıtım yapabilirim; uygun olduğunuz günü yazmanız yeterli.'),
  avm: mk('avm', '{kurum} için mağaza kirası, ortak gider ve talep takibini tek panelde toplayan çözümümüzü tanıtmak isterim.',
    '{kurum} için kira ve ortak gider takibi: Anahtar',
    'Mağaza kiraları, ortak giderler, sözleşmeler ve talepler {kurum} için tek panelde. Yönetim, mağaza ve muhasebe aynı veriye bakar.',
    'Kısa bir görüşmede kendi mağaza listenizle gösterebilirim.'),
  gyo: mk('gyo', 'Portföydeki kira, sözleşme ve tahsilatı tek yerden izleyen ve yatırımcı raporu hazırlayan çözümümüzü tanıtmak isterim.',
    'Portföy kira takibi ve yatırımcı raporu: Anahtar',
    'Portföyünüzdeki kira, sözleşme ve tahsilat tek panelde izlenir; yatırımcı raporu aynı veriden çıkar.',
    'Portföyünüze göre bir demo hazırlayabilirim.'),
  depo: mk('depo', 'Depo ve lojistik kiralarını, sözleşme sürelerini ve tahsilatı tek panelde izleyen çözümümüzü tanıtmak isterim.',
    'Depo kiraları ve sözleşme takibi: Anahtar',
    'Depo kiraları, sözleşme bitiş tarihleri ve tahsilat tek panelde; geciken ödemeler için otomatik hatırlatma gider.',
    'Depolarınızın sayısına göre bir teklif hazırlayabilirim.'),
  emlak: mk('emlak', 'Emlak ofisi olarak yönettiğiniz kiralar için ev sahibi ve kiracıya aynı veriyi gösteren, tahsilat ve talepleri toplayan çözümümüzü tanıtmak isterim.',
    'Emlak ofisiniz için kira yönetimi: Anahtar',
    'Yönettiğiniz kiralar için tahsilat, talepler, belgeler ve çıkış raporu tek yerde; ev sahibi ve kiracı aynı veriyi kendi tarafından görür.',
    'Portföyünüzü birlikte yüklemek için kısa bir görüşme yapabiliriz.'),
  family: mk('family', 'Ailenizin gayrimenkullerinin kira, gider ve belgelerini tek yerden izleyip düzenli rapor alabileceğiniz çözümümüzü tanıtmak isterim.',
    'Aile gayrimenkulleri için tek ekran: Anahtar',
    'Ailenizin gayrimenkullerindeki kira, gider ve belgeler tek yerde; düzenli rapor ilgili kişilere gider.',
    'Size uygun kurulumu birlikte konuşabiliriz.'),
  diger: mk('diger', '{kurum} için kira ve bina yönetimini tek ekranda toplayan çözümümüzü tanıtmak isterim.',
    '{kurum} için kira ve bina yönetimi: Anahtar',
    '{kurum} için kira, tahsilat, talepler ve belgeler tek panelde.',
    'İhtiyacınıza göre kısa bir demo yapabilirim.')
};

/** Metindeki değişkenleri doldurur. {sayfa}, kitleye uygun anahtar.io sayfasıdır; eski metinlerdeki {video} onunla aynıdır, {sunum} boş kalır. */
export function fillTemplate(tpl, lead = {}, segment = 'genel'){
  const first = String(lead.name || '').trim().split(/\s+/)[0] || '';
  const company = String(lead.company || '').trim();
  const url = pageFor(segment).url;
  const sub = (txt) => String(txt || '')
    .replace(/\s?\{ad\}/g, first ? ' ' + first : '')
    .replace(/\{kurum\}/g, company || 'kurumunuz')
    .replace(/\{paket\}/g, lead.plan ? planLabel(lead.plan) : '')
    .replace(/\{(sayfa|video)\}/g, url).replace(/\{sunum\}/g, '')
    .replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  const tp = tpl || DEFAULTS.genel;
  return { wa: sub(tp.wa_text), subject: sub(tp.mail_subject), body: sub(tp.mail_body) };
}

/* ---- sunucu ---- */
async function db(){ const { client } = await import('./backend.js'); return client(); }
const missing = (e) => !!e && (e.code === '42P01' || e.code === 'PGRST205' || /crm_templates/.test(e.message || ''));

/** Kaydedilmiş şablonlar. Tablo yoksa unavailable: true ile yerleşik metinler döner. */
export async function loadTemplates(){
  const tp = await (await db()).from('crm_templates').select('*');
  if (missing(tp.error)) return { templates: {}, unavailable: true };
  if (tp.error) throw tp.error;
  return { templates: Object.fromEntries((tp.data || []).map((r) => [r.segment, r])), unavailable: false };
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
