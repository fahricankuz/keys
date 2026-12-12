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

/* Web: kayıt formundan gelen hesabın hangi reklamdan geldiğini (utm_source, utm_medium, utm_campaign) döndürür. Çerez onayı yoksa, mobilde ya da kayıt yoksa boş nesne.
   Değerler yalnız izin verilen anahtarlarla ve güvenli karakterlerle sınırlıdır; kişisel bilgi içermez. */
export function signupSource() {
  try {
    const c = typeof window !== 'undefined' ? window.anahtarCerez : null;
    const k = c && typeof c.kaynak === 'function' ? c.kaynak() : null;
    const out = {};
    for (const key of ['utm_source', 'utm_medium', 'utm_campaign']) {
      const v = k && k[key];
      if (typeof v === 'string' && /^[A-Za-z0-9_.-]{1,64}$/.test(v)) out[key] = v;
    }
    return out;
  } catch {
    return {};
  }
}
