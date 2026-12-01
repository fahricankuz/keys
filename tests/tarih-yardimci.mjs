// Ortak takvimden tarih seçme yardımcısı (app-ui/datepick.tsx): alana tıkla, takvimde aya git, günü seç.
// Tarih alanı bir düğmedir (erişilebilir adı "Etiket: 25 Aralık 2026" ya da "Etiket: Tarih seç").
const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
export const tarihAdi = (iso) => { const [y, m, d] = iso.split('-').map(Number); return new Date(y, m - 1, d, 12).toLocaleDateString('tr-TR', { day: 'numeric', month: 'long', year: 'numeric' }); };

const AYLAR = ['ocak', 'şubat', 'mart', 'nisan', 'mayıs', 'haziran', 'temmuz', 'ağustos', 'eylül', 'ekim', 'kasım', 'aralık'];

export async function pickDate(page, label, iso, { exact = true } = {}) {
  const field = page.getByRole('button', { name: new RegExp('^' + esc(label) + (exact ? ': ' : '')) }).first();
  await field.click();
  const [ty, tm] = iso.split('-').map(Number);
  const day = page.getByRole('button', { name: tarihAdi(iso), exact: true });
  const header = page.getByRole('heading').filter({ hasText: /\d{4}$/ }).last();
  // Takvim seçili tarihin (yoksa bugünün) ayında açılır; başlıktaki aya bakıp hedefe yıl / ay düğmeleriyle gidilir.
  for (let i = 0; i < 200; i++) {
    const [mname, y] = ((await header.textContent()) || '').trim().toLocaleLowerCase('tr-TR').split(/\s+/);
    const diff = (ty - Number(y)) * 12 + (tm - (AYLAR.indexOf(mname) + 1));
    if (diff === 0) break;
    await page.getByRole('button', { name: Math.abs(diff) >= 12 ? (diff > 0 ? 'Sonraki yıl' : 'Önceki yıl') : (diff > 0 ? 'Sonraki ay' : 'Önceki ay'), exact: true }).click();
  }
  await day.click();
}
