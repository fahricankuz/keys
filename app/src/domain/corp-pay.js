/* Kurumsal ödeme: müşteri tarafı (kurum yöneticisi). Ana ekrandaki "Ödeme bekliyor" kartı yalnız kendisine açılmış, kuruma bağlı
   bekleyen istekleri gösterir (sunucu: my_corp_payments; bireysel mülk sahibi ve kiracıya hiç dönmez). Dekont "odeme-<kişi>/"
   klasörüne yüklenir (corp_pay_receipt). Sunucu: supabase/migrations/*_kurumsal_odeme_kurum.sql. */
import { client, live, storeFile } from './backend.js';
import { storedPath } from './mapping.js';
import { t } from './i18n.js';

function must(res){ if (res.error) throw res.error; return res.data; }

/** Bekleyen kurum ödeme istekleri (sunucuya ulaşılamazsa boş liste). */
export async function myCorpPayments(){
  try { const c = await client(); return must(await c.rpc('my_corp_payments')) || []; } catch { return []; }
}
/** Dekont yükler ve isteğe bağlar. file: media.pickDocument() sonucu. */
export async function uploadCorpReceipt(id, file){
  const uid = live.user?.id;
  if (!uid) throw new Error(t('Dekont yüklemek için hesabınla giriş yap.'));
  const stored = await storeFile('odeme-' + uid, file);
  const path = stored ? storedPath(stored) : null;
  if (!path) throw new Error(t('Dosya yüklenemedi'));
  const c = await client();
  must(await c.rpc('corp_pay_receipt', { pid: id, path, name: file.name || t('Dekont') }));
}

/* Pencereyi açma isteği (bildirime dokunma, şerit): /uygulama → /uygulama/site yönlendirmesi sorgu parametresini düşürdüğü için
   index.tsx ve AppShell bu olayı yayar; açık pencere bileşeni dinler. Bileşen henüz bağlı değilse istek saklanır. */
let wanted = null;
const openers = new Set();
export function askPayOpen(id){ wanted = id || '*'; openers.forEach((f) => f(wanted)); if (openers.size) wanted = null; }
export function onPayOpen(f){ openers.add(f); if (wanted) { const w = wanted; wanted = null; f(w); } return () => { openers.delete(f); }; }
