# WhatsApp: CRM gelen kutusu (Meta Cloud API)

Yönetici paneli → **CRM → Gelen kutusu**. Kişiye WhatsApp'tan mesaj ve şablon gönderirsin, gelen yanıtları okursun, geri bildirimi kişinin notuna kaydedersin.
Kişi panelinde ayrıca **WhatsApp** sekmesi vardır (o kişiyle sohbet). Eski "WhatsApp Business'ta aç" (wa.me) yolu İletişim sekmesinde durur.

> **Durum (2026-12-15): kod hazır, canlıya alınmadı.** Aşağıdaki "Kurulum" adımlarını Erdem yapmadan ekran "bağlantı henüz kurulmadı" der. Hiçbir mesaj kendiliğinden gitmez.

## Ne yapar

| Özellik | Nasıl |
|---|---|
| Gelen mesajlar | Meta → `whatsapp-hook` (imzalı webhook) → `wa_ingest` → `wa_messages`. Numara kişinin telefonuyla eşleşir; eşleşmezse "tanınmayan numara" olarak (profil adıyla) görünür. Yöneticilere bildirim düşer. Medya (görsel, ses, belge) indirilmez; `[Görsel]` gibi yer tutucu görünür. |
| Serbest metin | Yalnız kişi **son 24 saatte yazdıysa** (Meta kuralı). Değilse kutu kapalı, şablon açık. |
| Şablon (tek kişi) | Meta'da **onaylı** şablon seçilir; `{{1}}` ad, `{{2}}` kurum, `{{3}}` paket kişiden önerilir, göndermeden düzenlenir. |
| Toplu şablon | Yalnız **WhatsApp izni işaretli**, "DUR" yazmamış, geçerli numaralı kişilere. Gönderimden önce sayı ve şablon onaylatılır. Aynı şablon aynı numaraya 7 günde bir gider. En çok 100 kişi/istek. |
| Vazgeçme | Kişi `DUR`, `STOP`, `İPTAL`, `ÇIKIŞ`, `VAZGEÇ` vb. yazarsa `crm_leads.wa_stop_at` dolar, toplu gönderim kapanır. Yeniden izin verirse Bilgiler'den "İzin var" seçilir. |
| Geri bildirim | Gelen mesajda **Nota ekle** → kişinin Notlar sekmesine `WhatsApp: …` olarak yazılır. |
| Durum | Gönderildi / İletildi / Okundu / Gönderilemedi (Türkçe neden) konuşmada görünür. |
| Silme | Konuşma **Sil** ile ya da kişi silinince (cascade) silinir (KVKK). |

Ekran 8 sn'de bir yenilenir (CRM sekmesi dışındayken 30 sn); gerçek zamanlı kanal kullanılmaz.

## Mimari

- Migration `20261215193013_whatsapp_crm.sql`: `wa_messages` (yalnız yönetici okur/okundu işaretler/siler; yazma yalnız sunucu), `crm_leads.wa_consent_at` / `wa_stop_at`,
  `wa_ingest`, `wa_status` (yalnız sunucu anahtarı; `anon`/`authenticated` kapalı), `wa_norm`. Eski kodla uyumlu (yalnız ekleme).
- `supabase/functions/whatsapp` (**JWT doğrulamalı**, ayrıca `admins` kaydı aranır): `status`, `templates`, `send`, `template`, `bulk`. Meta jetonu yalnız burada.
- `supabase/functions/whatsapp-hook` (**`verify_jwt = false`**, Meta `X-Hub-Signature-256` imzasıyla korunur): doğrulama (GET) ve olaylar (POST).
- `supabase/functions/_shared/whatsapp.ts`: Graph çağrısı, numara, şablon ve hata metinleri. Ham Meta hata metni arayüze gitmez; log'da müşteri numarası ve mesaj metni yoktur.
- Arayüz: `app/src/app-ui/admin-crm-mesaj.tsx`, `app/src/domain/wa-inbox.js`.

## Kurulum (Erdem; her adım açık onay ister)

Meta tarafında bugün: Business hesabı "Anahtar.io", WhatsApp Business hesabı "Anahtar" (onaylı), numara `+90 538 624 94 15` **WhatsApp Business uygulamasında** (platform `ON_PREMISE`,
doğrulanmamış), **onaylı şablon yok**, uygulama webhook'a abone değil. (Meta'ya read-only sorguyla 2026-12-15'te bakıldı.)

1. **Numarayı Cloud API'ye al** (Meta Business Suite / WhatsApp Manager). Seçenekler: (a) Meta'nın *birlikte kullanım* (coexistence) akışıyla numara hem telefondaki Business uygulamasında hem API'de kalır;
   (b) numarayı uygulamadan silip API'ye kaydetmek (uygulamadaki eski sohbetler gider); (c) CRM için ayrı yeni numara. **Karar Erdem'in**; (b) geri dönüşsüzdür.
2. **Sistem kullanıcısı ve kalıcı jeton:** Business ayarları → Sistem kullanıcıları → `whatsapp_business_messaging` + `whatsapp_business_management` izinli jeton. Jeton **sohbete yazılmaz**.
3. **Şablon oluştur ve onaylat** (WhatsApp Manager → Mesaj şablonları, dil `tr`). Önerilen ilk şablon (`tanitim`, kategori MARKETING):
   `Merhaba {{1}}, {{2}} için anahtar ile kira ve site yönetimini tek yerden yapabilirsiniz. Kısa bir tanıtım için uygun olduğunuzda yazmanız yeterli. Mesaj almak istemezseniz DUR yazın.`
   Üst bilgisi değişkensiz metin olabilir; görsel/video üst bilgisi ve değişkenli düğme bağlantısı bu ekranda desteklenmez (listeden elenir).
4. **Function secrets** (`supabase secrets set`, değerler sohbete yazılmaz): `WA_ACCESS_TOKEN`, `WA_PHONE_NUMBER_ID`, `WA_BUSINESS_ACCOUNT_ID`, `WA_APP_SECRET` (Meta uygulaması → Ayarlar → Temel → Uygulama sırrı),
   `WA_VERIFY_TOKEN` (kendi seçtiğin uzun rastgele değer). İsteğe bağlı `WA_GRAPH_VERSION` (varsayılan `v23.0`). Bilinen kimlikler (sır değil): WABA `1466275938991952`, telefon numarası kimliği `1517479748112785`.
5. **Yayın sırası:** PR birleşir → **migration** (Actions → "Veritabanı migration": staging `plan` → `apply` → production `plan` → `apply`; plan çıktısı gösterilip açık onay alınır) →
   `supabase functions deploy whatsapp --project-ref nfpefnrgtnwvclwbriaw` ve `supabase functions deploy whatsapp-hook --project-ref nfpefnrgtnwvclwbriaw`.
   (Bu özellikte migration önce: yeni fonksiyonlar `wa_messages`/`wa_ingest` olmadan çalışmaz; migration eski site ve eski kodla zaten uyumlu.)
6. **Webhook:** Meta uygulaması → WhatsApp → Yapılandırma → Geri çağırma URL'si `https://nfpefnrgtnwvclwbriaw.supabase.co/functions/v1/whatsapp-hook`, doğrulama jetonu = `WA_VERIFY_TOKEN`, `messages` alanına abone ol.
   Uygulamayı WABA'ya abone et: `POST /{WABA}/subscribed_apps` (Meta konsolu ya da Graph).
7. **Deneme:** yalnız Erdem'in kendi numarasına şablon gönder, yanıt yaz, mesajın Gelen kutusunda göründüğünü ve Sentry `anahtar-edge`'de hata olmadığını kontrol et. Gerçek müşteriye ilk gönderim ayrıca onay ister.

## Kurallar ve dikkat

- **Ticari ileti izni (KVKK / İYS):** toplu şablon yalnız izin işaretli kişilere gider; izin kaydı (İYS ya da yazılı onay) **dışarıda sende** tutulur, uygulama yalnız işareti saklar. Şablonda "DUR yazın" cümlesi bulunmalı.
- **Maliyet:** Meta şablon mesajlarını ücretlendirir (kategoriye göre); güncel fiyat Meta'nın WhatsApp Business fiyat sayfasındadır. Yeni ücretli kalem: kullanımdan önce Erdem'in onayı gerekir (`AGENTS.md` 4.5).
- Meta pazarlama mesajı sınırı ve kalite puanı vardır; çok "DUR"/engelleme numaranın kalitesini düşürür.
- Gizlilik: mesaj metni ve numara `wa_messages`'ta tutulur (yalnız yönetici). Push bildiriminde mesajın ilk 120 karakteri gider. Saklama süresi için ayrı karar yok; konuşmalar elle silinir.
- Mağaza/gizlilik formu etkisi yok: veri yalnız yönetici panelinde, uygulamada yeni veri türü toplanmaz.
- Yapılmayanlar: medya indirme/gönderme, grup, otomatik yanıt, Meta'ya "okundu" bildirimi, gerçek zamanlı kanal.

## Test

`tests/whatsapp.sql.spec.mjs` (migration), `tests/whatsapp-handler.spec.mjs` (iki fonksiyon: yetki, 24 saat, şablon, toplu, imza, gelen mesaj, durum),
`tests/whatsapp.app.spec.mjs` (ekran), `tests/function-keys.spec.mjs` ve `tests/functions-deploy.spec.mjs` (fonksiyon listesi, JWT düzeni).
