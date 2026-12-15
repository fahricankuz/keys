// anahtar — WhatsApp Cloud API (Meta) ortak yardımcıları: ayar denetimi, Graph çağrısı, numara ve şablon işleme, hata metinleri.
// Gizli değişkenler (yalnız adları; değerler Supabase function secrets'ta): WA_ACCESS_TOKEN (sistem kullanıcısı kalıcı jetonu),
// WA_PHONE_NUMBER_ID, WA_BUSINESS_ACCOUNT_ID, WA_APP_SECRET (webhook imzası), WA_VERIFY_TOKEN (webhook doğrulama); isteğe bağlı WA_GRAPH_VERSION.
// Kural: jeton ve müşteri numarası log'a yazılmaz.

const env = (k: string) => Deno.env.get(k) ?? '';

export const waConfigured = () => !!(env('WA_ACCESS_TOKEN') && env('WA_PHONE_NUMBER_ID') && env('WA_BUSINESS_ACCOUNT_ID'));
export const waMissing = () => ['WA_ACCESS_TOKEN', 'WA_PHONE_NUMBER_ID', 'WA_BUSINESS_ACCOUNT_ID'].filter((k) => !env(k)).join(' / ') + ' eksik';
export const waPhoneId = () => env('WA_PHONE_NUMBER_ID');
const GRAPH = () => `https://graph.facebook.com/${env('WA_GRAPH_VERSION') || 'v23.0'}`;

export type GraphResult = { ok: boolean; status: number; data: any; code?: number; message?: string };

/** Graph API çağrısı (jeton Authorization başlığında; adrese yazılmaz). Ağ hatası ve zaman aşımı ok:false döner. */
export async function graph(path: string, init: { method?: string; body?: unknown } = {}): Promise<GraphResult> {
  try {
    const res = await fetch(GRAPH() + path, {
      method: init.method ?? 'GET',
      headers: { authorization: `Bearer ${env('WA_ACCESS_TOKEN')}`, ...(init.body ? { 'content-type': 'application/json' } : {}) },
      body: init.body ? JSON.stringify(init.body) : undefined,
      signal: AbortSignal.timeout(15000)
    });
    const data = await res.json().catch(() => ({}));
    return { ok: res.ok, status: res.status, data, code: data?.error?.code, message: data?.error?.message };
  } catch (e) {
    return { ok: false, status: 0, data: {}, message: (e as Error).message };
  }
}

/** Telefonu uluslararası rakam dizisine çevirir (public.wa_norm ve app/src/domain/wa.js ile aynı kural); geçersizse boş. */
export function waNumber(phone: unknown): string {
  let n = String(phone ?? '').replace(/\D/g, '');
  if (n.startsWith('00')) n = n.slice(2);
  if (n.length === 11 && n.startsWith('0')) n = '9' + n;
  else if (n.length === 10 && n.startsWith('5')) n = '90' + n;
  return n.length >= 11 && n.length <= 15 ? n : '';
}

/** Meta hata kodunu yöneticinin anlayacağı Türkçe metne çevirir (ham hata metni arayüze gitmez). */
export function errorText(code?: number): string {
  switch (code) {
    case 131047: case 131051: return '24 saatlik yanıt süresi dolmuş: serbest metin gönderilemez, onaylı şablon kullan.';
    case 131026: return 'Mesaj ulaştırılamadı: numara WhatsApp kullanmıyor ya da engellemiş olabilir.';
    case 131049: return 'Meta bu kişiye pazarlama mesajı göndermeyi şimdilik sınırladı.';
    case 130429: case 131056: case 80007: return 'Gönderim hız sınırına takıldı; biraz sonra yeniden dene.';
    case 132000: case 132001: case 132005: case 132007: case 132012: case 132015: case 132016: return 'Şablon bulunamadı, onaylı değil ya da değişken sayısı uyuşmuyor.';
    case 190: case 102: case 10: case 200: return 'WhatsApp bağlantısı yetkisiz: erişim jetonunu kontrol et.';
    case 133010: return 'WhatsApp numarası henüz Cloud API’ye kayıtlı değil.';
    default: return 'Mesaj gönderilemedi.';
  }
}

/** Şablon gövdesindeki {{1}}, {{2}} değişkenlerinin sayısı. */
export function varCount(text: string): number {
  return Math.max(0, ...[...String(text ?? '').matchAll(/\{\{(\d+)\}\}/g)].map((m) => Number(m[1])));
}
/** Şablon gövdesini değişken değerleriyle doldurur (arayüzde ve kayıtta gösterilen metin). */
export function renderBody(text: string, params: string[]): string {
  return String(text ?? '').replace(/\{\{(\d+)\}\}/g, (_m, i) => params[Number(i) - 1] ?? '');
}
/** Şablon değişkeni: Meta satır sonu, sekme ve 4+ ardışık boşluğa izin vermez; boş değer geçersizdir. */
export const cleanParam = (v: unknown) => String(v ?? '').replace(/[\r\n\t]+/g, ' ').replace(/ {2,}/g, ' ').trim().slice(0, 500) || '-';

export type Tpl = { name: string; language: string; category: string; body: string; vars: number };

/** Meta şablon listesini (yalnız ONAYLI) bu uygulamanın gönderebildiği biçime indirger:
    gövde metni değişkenli olabilir; üst bilgi yalnız değişkensiz metinse, düğmeler yalnız sabit/hızlı yanıtsa desteklenir. */
export function usableTemplates(list: any[]): Tpl[] {
  const out: Tpl[] = [];
  for (const t of list ?? []) {
    if (t?.status !== 'APPROVED') continue;
    const comps: any[] = t.components ?? [];
    const body = comps.find((c) => c.type === 'BODY');
    if (!body?.text) continue;
    const header = comps.find((c) => c.type === 'HEADER');
    if (header && (header.format !== 'TEXT' || varCount(header.text) > 0)) continue;
    const urlVar = (comps.find((c) => c.type === 'BUTTONS')?.buttons ?? []).some((b: any) => /\{\{\d+\}\}/.test(b.url ?? ''));
    if (urlVar) continue;
    out.push({ name: String(t.name), language: String(t.language), category: String(t.category ?? ''), body: String(body.text), vars: varCount(body.text) });
  }
  return out;
}
