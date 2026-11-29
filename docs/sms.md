# SMS hatırlatmaları (şu an kapalı)

SMS hatırlatmaları kodda hazır ama **uygulamada görünmüyor** (2026-11-29 kararı). Tanıtım ve yardım metinlerinden kaldırıldı.
Kullanım koşulları ve gizlilik politikasındaki SMS ifadeleri **bilerek bırakıldı**, çünkü ileride açılacak.

## Nasıl kapalı tutuluyor

| Katman | Ne yapıyor | Kapalıyken |
|---|---|---|
| Uygulama | `app/src/domain/app-config.js` içindeki `useSmsOn()`, `public.app_config` tablosundaki `sms_enabled` anahtarını okur | Satır yok ya da `false`: Ayarlar → Bildirimler'de SMS düğmesi ve "telefon numaranı ekle" notu hiç görünmez |
| Gönderim | `supabase/functions/push/sms.ts` içindeki `smsEnabled()`, `SMS_PROVIDER` gizli değerine bakar | Gizli değer yok: hiçbir SMS gitmez |
| Paket | `plans.FEATURES.sms` ve sunucudaki `sms_allowed`: SMS yalnızca Profesyonel ve Kurumsal'da | Değişmez; açıldığında da Başlangıç'ta kilitli kalır |

Düğmeyi açmak ile gönderimi açmak iki ayrı adım. Biri açık, diğeri kapalı olabilir. Örneğin önce yalnızca sunucuda deneme yapılabilir.

## Netgsm ile açma (sırayla, her adım onayla)

1. Netgsm hesabı açılır. Onaylı gönderici başlığı alınır (ör. `ANAHTAR`) ve API kullanıcısı oluşturulur.
2. Supabase → Edge Functions → Secrets ekranına şunlar girilir (değerler hiçbir dosyaya yazılmaz):
   - `SMS_PROVIDER=netgsm`
   - `NETGSM_USER`
   - `NETGSM_PASS`
   - `NETGSM_HEADER`
3. Kendi telefon numarasıyla deneme yapılır: Profesyonel paketli bir test hesabına tarihli bir hatırlatma bildirimi düşürülür (ör. `rent-soon-…` etiketiyle). SMS'in geldiği ve function loglarında `netgsm hatası` olmadığı kontrol edilir.
4. Uygulamada görünür hale getirilir (yeni sürüm ya da OTA gerekmez):
   ```sql
   insert into public.app_config (key, value) values ('sms_enabled', 'true'::jsonb)
   on conflict (key) do update set value = excluded.value;
   ```
   Bu yazma migration akışıyla ya da yönetici SQL'iyle yapılır. Uygulamalar değeri en geç 5 dakikada okur.
5. Metinler geri eklenir: Profesyonel paket kartı (`plans.tierPoints`), SSS cevapları (`site/content.ts`, `scripts/blog/destek.mjs`, `public/destek`).
6. Gizlilik politikasındaki "sağlayıcı seçildiğinde bu listeye eklenir" cümlesine Netgsm adı yazılır ve yürürlük tarihi güncellenir.

Kapatmak için: `sms_enabled` false yapılır, gerekirse `SMS_PROVIDER` gizli değeri silinir.

## Neler SMS ile gider
Yalnızca tarihli hatırlatmalar: kira günü yaklaşıyor, kira günü, kira gecikti, sözleşme yenileme, DASK, tahliye ve site aidatı (`push/index.ts`).
Bunlar işlem bildirimidir, ticari ileti değildir. İYS onayı gerekmez; Netgsm isteğinde `iysfilter: '0'` gönderilir.
Kullanıcı SMS'i Ayarlar'dan kapatabilir (`settings.sms = false`).
