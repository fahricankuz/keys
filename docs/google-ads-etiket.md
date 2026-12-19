# Google Ads dönüşüm etiketi (web sitesi)

Amaç: Google Ads reklamlarından gelen kayıtları ölçmek ("anahtar Kayit" dönüşümü). **Yalnız web sitesi**; mobil uygulama (iPhone, Android) etkilenmez, mağaza sürümü ya da OTA gerekmez.

## Nasıl çalışır
- `app/public/cerez.js`: çerez bandı ve Google etiketi. Ziyaretçi **"Tümünü Kabul Et" demeden Google'a hiçbir istek gitmez**; "Reddet" ya da tarayıcının Global Privacy Control sinyali varsa hiç yüklenmez.
  Tercih yerel depolamada (`anahtar_cerez`) saklanır; gizlilik sayfasındaki "çerez tercihlerini değiştir" bağlantısı (`data-cerez-ac`) bandı yeniden açar.
- `app/scripts/harden-html.mjs`: betiği **yalnız** tanıtım, yasal ve kayıt sayfalarına ekler (`ADS_PAGES`) ve CSP'yi yalnız o sayfalarda genişletir. Panel (`/uygulama`), yönetici, giriş, şifre, davet ve belge sayfalarına eklenmez.
- `app/src/domain/ads.js` → `trackSignup()`: kayıt tamamlanınca (`SignupForm.tsx`) `window.anahtarCerez.donusum()` çağrılır; yalnız onay varsa Google'a `conversion` gider. Kişisel bilgi gönderilmez.
- Kimlikler (Google Ads'ten gelen, gizli değil): etiket `GTM-WJ2H39XD`, hesap `AW-18586124217`, dönüşüm `AW-18586124217/2eb_CNXi9sMdELn_xp5F`. Değişirse `cerez.js` başındaki sabitler güncellenir.

## Gizlilik
- Gizlilik politikası (Bölüm 1, 10, tablo ve İngilizce bölüm) yeni duruma göre güncellendi: reklam ölçümü yalnız web sitesinde ve onayla; uygulamada reklam/takip çerezi ya da SDK yok. Hukuki metindir; yayından önce sahibi onaylar.
- Mağaza gizlilik formları (App Store "izleme yok", Play veri güvenliği) uygulamayı kapsar ve değişmez.
- Çerez onayı kaydı ziyaretçinin tarayıcısındadır; sunucuya kayıt gitmez.

## Doğrulama
- `tests/google-ads-etiket.spec.mjs`: onaysız istek yok, Reddet, Tümünü Kabul Et (etiket ve dönüşüm), GPC, tercih değiştirme, sayfa seçimi ve CSP, kayıt çağrısı, politika metni.
- Yayından sonra: Google Ads → Araçlar → Dönüşümler → "anahtar Kayit" durumu ("Etkin" olması birkaç saat/gün sürebilir) ve Tag Assistant ile kontrol.
