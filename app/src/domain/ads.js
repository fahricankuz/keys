/* Web: kayıt tamamlanınca Google Ads "anahtar Kayit" dönüşümünü bildirir. Gerçek iş public/cerez.js içindedir ve yalnız ziyaretçi çerez onayı verdiyse
   Google'a istek gönderir. Mobil uygulamada window.anahtarCerez yoktur: çağrı hiçbir şey yapmaz (uygulama reklam ya da takip SDK'sı kullanmaz).
   Kişisel bilgi (ad, e-posta, telefon) gönderilmez; yalnız "kayıt oldu" bilgisi ve sabit değer. */
export function trackSignup() {
  try {
    const c = typeof window !== 'undefined' ? window.anahtarCerez : null;
    return !!(c && typeof c.donusum === 'function' && c.donusum());
  } catch {
    return false;
  }
}
