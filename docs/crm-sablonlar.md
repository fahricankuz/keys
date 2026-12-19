# CRM: şablonlar ve sade ekran

Yönetici paneli → CRM. Telefonda liste, webde aşama sütunları ve yanda kişi paneli.

## Kişi paneli
- **İletişim:** kişinin kitlesine (sektör; sektör yoksa bireysel paketlerde "Bireysel", diğerinde "Genel") göre hazır mesaj gelir. Ad, kurum, paket ve
  kitleye uygun anahtar.io sayfasının bağlantısı otomatik doldurulur. Mesaj düzenlenebilir. "WhatsApp Business'ta aç" mesajı dolu açar (wa.me),
  "E-posta" panel içi yazma penceresini (`MailComposer`) hazır konu ve metinle açar. Kendiliğinden gönderim yoktur; kişiye hiçbir şey otomatik gitmez.
  WhatsApp açılınca kişiye "WhatsApp şablonu açıldı" notu düşer (son temas güncellenir).
- **Bilgiler:** eski form (ad, telefon, e-posta, kurum, sektör, paket, adet, aşama, kaynak, not). Yeni kişi kaydedilince İletişim açılır.
- **Notlar:** görüşme notu ve geçmişi.

## Şablonlar sekmesi
Kitle seçilir (Genel, Bireysel, Site ve bina yönetimi, AVM, GYO, Depo ve lojistik, Emlak ofisi, Aile ofisi, Diğer).
- Metin: WhatsApp mesajı, e-posta konusu ve metni. Yer tutucular: `{ad}`, `{kurum}`, `{paket}`, `{sayfa}`.
  "Önerilen metne dön" yerleşik metni geri getirir.
- `{sayfa}`, kitleye uygun anahtar.io sayfasıdır (`PAGES`, `app/src/domain/crm-sablon.js`). WhatsApp ve e-postada önizlemede anahtar.io görünür
  (dosya bağlantısı değil). Genel: `/destek/#videolar`, Bireysel: `/cozumler/mulk-sahibi/#video`, Site: `/cozumler/site-yonetimi/#video`,
  AVM, GYO, Depo, Emlak ofisi, Aile ofisi: kendi çözüm sayfası, Diğer: ana sayfa. Sayfasında video olmayan kitlelerde hazır metin videodan söz etmez.
  Sayfaya video eklenince `PAGES` içinde `video: true` yapılır. Eski kayıtlı metinlerdeki `{video}` aynı bağlantıya dönüşür, `{sunum}` boş kalır.
- Dosya yükleme yoktur (önceki sürümde vardı, kaldırıldı).

## Teknik
- Migration `crm_sablonlar`: `crm_templates` (kitle başına bir kayıt), `crm_assets` ve `crm-icerik` kovası. Uygulama artık yalnız `crm_templates`
  kullanır; `crm_assets` ve kova boş duruyor (zararsız, sonraki ayrı PR'da migration ile kaldırılabilir). Test: `tests/crm-sablonlar.sql.spec.mjs`.
- Yerleşik metinler `app/src/domain/crm-sablon.js` içindedir; `crm_templates` yalnız yöneticinin değiştirdiği metni tutar. Site migration'dan önce
  yayınlanırsa tablo yoktur: ekran yerleşik metinlerle çalışır, metin kaydı kapalı kalır (uyarı gösterilir).
- Testler: `tests/crm-sablon.spec.mjs` (doldurma, kitle, sayfa bağlantıları), `tests/crm.app.spec.mjs` (ekran akışı).
