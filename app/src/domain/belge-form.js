/* Doldurulan belge formları: kira artış bildirimi, genel kurul çağrı mektubu, karar defteri sayfası.

   Belge kısa ve nötr bir iskelettir: kullanıcının girdiği bilgileri düzenli bir sayfaya koyar. Hukuki madde, süre ya da yöntem kuralı
   YAZMAZ; uygulama hesapladığı değeri belgeye kesin diye koymaz (TÜFE yalnız ekranda "öneri" olarak gösterilir, belgeye kullanıcının
   onayladığı değer girer). Belge oluşturulmadan önce kişi bilgilerin doğruluğundan ve yasal uygunluktan kendisinin sorumlu olduğunu onaylar;
   aynı uyarı belgenin altında yazar. Belge kullanıcının cihazında üretilir, sunucuya kayıt gitmez.
   Belge PDF olarak üretilir (belge-form-pdf.js): masaüstünde yeni sekmede açılır, telefonda dosya olarak kaydedilir. */

import { t, locale } from './i18n.js';
import { tl } from './util.js';

/** Çok satırlı metin: kaçışlanır, satır sonları korunur. */
export const lines = (s) => String(s ?? '').split(/\r?\n/).map((x) => x.trim()).filter(Boolean);
const loc = () => (locale() === 'en-GB' ? 'en-GB' : 'tr-TR');
/** "2026-11-30" → "30 Kasım 2026"; geçersiz ya da boşsa "—". */
export const day = (v) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(v || ''));
  if (!m) return '—';
  const d = new Date(Date.UTC(+m[1], +m[2] - 1, +m[3], 12));
  return isNaN(d.getTime()) ? '—' : d.toLocaleDateString(loc(), { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC' });
};
export const num = (v) => { const n = Number(String(v ?? '').replace(',', '.')); return isFinite(n) && String(v ?? '').trim() !== '' ? n : null; };
export const pct = (n) => (n == null ? '—' : loc() === 'en-GB' ? n.toLocaleString(loc(), { maximumFractionDigits: 2 }) + '%' : '%' + n.toLocaleString(loc(), { maximumFractionDigits: 2 }));

/** Belge türleri ve alanları. Metinler okunurken çevrilir (modül yüklenirken t() çağrılmaz). */
export const FORM_KINDS = ['artis', 'cagri', 'karar'];
export function formDef(kind){
  const yontem = () => [t('Elden imza karşılığı'), t('Noter aracılığıyla'), t('Taahhütlü mektup'), t('E-posta'), t('Diğer')];
  const defs = {
    artis: {
      title: t('Kira bedeli artış bildirimi'), button: t('Bildirim belgesi hazırla'),
      fields: [
        { k: 'property', label: t('Mülk / adres'), req: true },
        { k: 'landlord', label: t('Mülk sahibi (ad soyad ya da unvan)'), req: true },
        { k: 'tenant', label: t('Kiracı (ad soyad ya da unvan)'), req: true },
        { k: 'rent', label: t('Mevcut kira (₺)'), type: 'money', req: true },
        { k: 'rate', label: t('Artış oranı (%)'), type: 'percent', req: true },
        { k: 'newRent', label: t('Yeni kira (₺)'), type: 'money', req: true, hint: t('Orana göre hesaplanır; istersen değiştir. Belgeye bu tutar yazılır.') },
        { k: 'effective', label: t('Yeni kiranın geçerli olacağı tarih'), type: 'date', req: true },
        { k: 'method', label: t('Bildirim yöntemi'), type: 'choice', options: yontem, req: true },
        { k: 'date', label: t('Belge tarihi'), type: 'date', req: true },
        { k: 'note', label: t('Ek not (isteğe bağlı)'), type: 'area' }
      ]
    },
    cagri: {
      title: t('Genel kurul çağrı mektubu'), button: t('Çağrı mektubu hazırla'),
      fields: [
        { k: 'org', label: t('Site / bina adı'), req: true },
        { k: 'kind', label: t('Toplantı türü'), type: 'choice', options: () => [t('Olağan genel kurul'), t('Olağanüstü genel kurul')], req: true },
        { k: 'date', label: t('Toplantı tarihi'), type: 'date', req: true },
        { k: 'time', label: t('Saat (ör. 19:00)'), req: true },
        { k: 'place', label: t('Toplantı yeri'), req: true },
        { k: 'agenda', label: t('Gündem (her satıra bir madde)'), type: 'area', req: true },
        { k: 'date2', label: t('İkinci toplantı tarihi (isteğe bağlı)'), type: 'date' },
        { k: 'time2', label: t('İkinci toplantı saati (isteğe bağlı)') },
        { k: 'method', label: t('Çağrı yöntemi'), type: 'choice', options: yontem, req: true },
        { k: 'manager', label: t('Yönetici (ad soyad)'), req: true },
        { k: 'sent', label: t('Belge tarihi'), type: 'date', req: true }
      ]
    },
    karar: {
      title: t('Karar defteri sayfası'), button: t('Karar defteri sayfası hazırla'),
      fields: [
        { k: 'org', label: t('Site / bina adı'), req: true },
        { k: 'kind', label: t('Toplantı türü'), type: 'choice', options: () => [t('Olağan genel kurul'), t('Olağanüstü genel kurul')], req: true },
        { k: 'date', label: t('Toplantı tarihi'), type: 'date', req: true },
        { k: 'place', label: t('Toplantı yeri'), req: true },
        { k: 'present', label: t('Toplantıya katılan daire sayısı (isteğe bağlı)'), type: 'number' },
        { k: 'total', label: t('Toplam daire sayısı (isteğe bağlı)'), type: 'number' },
        { k: 'decisions', label: t('Kararlar (her satıra bir karar)'), type: 'area', req: true },
        { k: 'votes', label: t('Oylama sonucu (isteğe bağlı)') },
        { k: 'chair', label: t('Toplantı başkanı (ad soyad)'), req: true },
        { k: 'clerk', label: t('Katip (ad soyad)'), req: true }
      ]
    }
  };
  return defs[kind] || null;
}

/** Zorunlu alanlar dolu mu? Eksik alanların anahtarlarını döner. */
export function missingFields(kind, v){
  const def = formDef(kind);
  if (!def) return [];
  return def.fields.filter((f) => f.req && !String(v?.[f.k] ?? '').trim()).map((f) => f.k);
}

/** Oran ve mevcut kiradan yeni kira önerisi (yalnız ekranda öneri; belgeye kullanıcının onayladığı tutar girer). */
export function suggestNewRent(rent, rate){
  const r = num(rent), p = num(rate);
  return r == null || p == null ? null : Math.round(r * (1 + p / 100));
}

/** Mevcut kira ve yeni kiradan artış oranı (%, iki ondalık). Hesaplanamazsa null. */
export function rateFromRent(rent, newRent){
  const r = num(rent), n = num(newRent);
  return r == null || n == null || r <= 0 ? null : Math.round((n / r - 1) * 10000) / 100;
}

/** Belgenin altındaki sabit uyarı. */
export const disclaimer = () => t('Bu belge, kullanıcı tarafından girilen bilgilerle düzenlenmiş bir taslaktır. anahtar hukuki danışmanlık vermez ve belgenin içeriğinden ya da yasal şartlara uygunluğundan sorumlu değildir. Bilgilerin doğruluğundan ve belgenin yasal şartlara uygunluğundan belgeyi hazırlayan kişi sorumludur.');
/** Belge oluşturmadan önce işaretlenen onay. */
export const consentText = () => t('Girdiğim bilgilerin doğruluğundan ve belgenin yasal şartlara uygunluğundan ben sorumluyum. anahtar hukuki danışmanlık vermez.');
