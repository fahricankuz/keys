# CRM: şablonlar ve sade ekran

Yönetici paneli → CRM. Telefonda liste, webde aşama sütunları ve yanda kişi paneli.

## Kişi paneli
- **İletişim:** kişinin kitlesine (sektör; sektör yoksa bireysel paketlerde "Bireysel", diğerinde "Genel") göre hazır mesaj gelir. Ad, kurum, paket ve
  o kitleye yüklenmiş video/sunum bağlantıları otomatik doldurulur. Mesaj düzenlenebilir. "WhatsApp Business'ta aç" mesajı dolu açar (wa.me),
  "E-posta" panel içi yazma penceresini (`MailComposer`) hazır konu ve metinle açar. Kendiliğinden gönderim yoktur; kişiye hiçbir şey otomatik gitmez.
  WhatsApp açılınca kişiye "WhatsApp şablonu açıldı" notu düşer (son temas güncellenir).
- **Bilgiler:** eski form (ad, telefon, e-posta, kurum, sektör, paket, adet, aşama, kaynak, not). Yeni kişi kaydedilince İletişim açılır.
- **Notlar:** görüşme notu ve geçmişi.

- **WhatsApp:** kişi panelindeki WhatsApp sekmesi ve CRM → Gelen kutusu: Cloud API ile gönderme, okuma, toplu şablon. Ayrıntı ve kurulum: [whatsapp.md](whatsapp.md).

## Şablonlar sekmesi
Kitle seçilir (Genel, Bireysel, Site ve bina yönetimi, AVM, GYO, Depo ve lojistik, Emlak ofisi, Aile ofisi, Diğer).
- Metin: WhatsApp mesajı, e-posta konusu ve metni. Yer tutucular: `{ad}`, `{kurum}`, `{paket}`, `{video}`, `{sunum}`.
  `{video}` / `{sunum}` yazılmazsa bağlantılar metnin sonuna eklenir. "Önerilen metne dön" yerleşik metni geri getirir.
- Dosyalar: video (mp4, mov), PDF ve sunum (ppt, pptx); dosya başına en çok 40 MB, kitle başına en çok 6. İstenince silinip yenisi yüklenir.

## Teknik
- Migration `crm_sablonlar`: `crm_templates` (kitle başına bir kayıt), `crm_assets` (dosya kaydı), herkese açık okunan `crm-icerik` kovası.
  Tablolar ve yükleme/silme yalnız yönetici (`is_admin()`); kova okuması herkese açık (müşteriye giden bağlantı açılabilsin).
  Test: `tests/crm-sablonlar.sql.spec.mjs`.
- Yerleşik metinler `app/src/domain/crm-sablon.js` içindedir; `crm_templates` yalnız yöneticinin değiştirdiği metni tutar. Site migration'dan önce
  yayınlanırsa tablolar yoktur: ekran yerleşik metinlerle çalışır, metin kaydı ve dosya yükleme kapalı kalır (uyarı gösterilir).
- Dosya yükleme sınırı Storage genel sınırından (varsayılan 50 MB) küçük olmalıdır; kova sınırı 40 MB.
- Testler: `tests/crm-sablon.spec.mjs` (doldurma, kitle, dosya denetimi), `tests/crm.app.spec.mjs` (ekran akışı).
