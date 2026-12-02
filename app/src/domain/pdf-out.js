/* PDF çıktısı (web ve telefon): masaüstünde yeni sekmede açılır, telefonda ve dar ekranda dosya olarak kaydedilir / paylaşılır.
   HTML yedeği yoktur: PDF hazırlanamazsa kullanıcıya açık bir hata gösterilir (ve kaydedilir), yarım bir belge verilmez. */

import { t } from './i18n.js';
import { host } from './host.js';
import { logCaught } from './logs.js';

/** Masaüstü: sekme tıklama anında açılır (açılır pencere engelini aşar), PDF hazır olunca içine yüklenir. */
const wideWeb = () => typeof document !== 'undefined' && typeof window !== 'undefined' && typeof window.open === 'function' && (window.innerWidth || 0) >= 900;

/**
 * build: () => Promise<Uint8Array> (PDF baytları). Döner: yapıldı mı.
 * Masaüstünde sekme açılamazsa (açılır pencere engeli) dosya olarak kaydeder.
 */
export async function outputPdf(name, title, build) {
  let w = null;
  if (wideWeb()) {
    w = window.open('', '_blank');
    try { if (w) { w.document.title = title; w.document.body.textContent = t('Hazırlanıyor…'); } } catch { /* yoksay */ }
  }
  try {
    const bytes = await build();
    if (w) {
      const url = URL.createObjectURL(new Blob([bytes], { type: 'application/pdf' }));
      w.location.href = url;
      setTimeout(() => URL.revokeObjectURL(url), 120000);
      return true;
    }
    return (await host.saveFile(name, bytes, 'application/pdf')) !== false;
  } catch (e) {
    logCaught('PDF hazırlanamadı', e);
    try { if (w) w.close(); } catch { /* yoksay */ }
    host.notify({ title: t('PDF hazırlanamadı'), body: t('İnternet bağlantını kontrol edip yeniden dene.'), icon: 'doc' });
    return false;
  }
}
