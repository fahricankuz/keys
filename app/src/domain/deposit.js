/* Depozito iade hesabı (Aşama 3): uygulamadaki çıkış süreci ve web sitesindeki ücretsiz hesaplayıcı aynı kuralı kullanır.
   Yöntemler:
     * 'oran' (kira adedi, varsayılan): girişte depozitonun kiraya oranı bulunur (ör. 2 kira), çıkıştaki güncel kirayla çarpılır.
       Dayanak: Yargıtay 6. HD, 2014/2287 E., 2014/4118 K. (depozitonun güncel değeri: oran × sona erme tarihindeki kira).
     * 'aynen': alınan tutar iade edilir. Sözleşmede "aynen iade" / "fazlası istenemez" maddesi varsa (Yargıtay 3. HD, 2021/5500 E., 2021/10204 K.).
   Bankada vadeli hesaptaki depozitonun faizi (TBK 342) iadeye eklenir. TBK 342: güvence 3 aylık kirayı aşamaz (aşan kısım için uyarı).
   Bilgilendirme amaçlıdır; kesin durum için sözleşmeye ve bir hukukçuya bakılmalıdır. */

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/**
 * @param {{ deposit:number, rentStart?:number|null, rentNow?:number|null, method?:'oran'|'aynen', interest?:number, deductions?:number }} x
 * @returns {{ method:string, deposit:number, months:number|null, base:number, interest:number, deducted:number, total:number, refund:number, extra:number, overCap:boolean, capAmount:number|null }}
 */
export function depositRefund(x){
  const deposit = r2(x.deposit), rentStart = Number(x.rentStart) || 0, rentNow = Number(x.rentNow) || rentStart;
  const method = x.method === 'aynen' || !(rentStart > 0) ? 'aynen' : 'oran';
  const months = rentStart > 0 ? Math.round((deposit / rentStart) * 100) / 100 : null;
  const base = method === 'oran' && rentStart > 0 ? r2(deposit * rentNow / rentStart) : deposit;   // oran yuvarlanmadan
  const interest = r2(Math.max(0, Number(x.interest) || 0));
  const deducted = r2(Math.max(0, Number(x.deductions) || 0));
  const total = r2(base + interest);
  return {
    method, deposit, months, base, interest, deducted, total,
    refund: r2(Math.max(0, total - deducted)),
    extra: r2(Math.max(0, deducted - total)),
    overCap: rentStart > 0 && deposit > rentStart * 3 + 0.005,
    capAmount: rentStart > 0 ? r2(rentStart * 3) : null
  };
}

/** Mülkte girişteki kira: sözleşme başlangıcında geçerli olan kira (kira geçmişinden), yoksa ilk kayıt, o da yoksa güncel kira. */
export function rentAtStart(p){
  const hist = (p.rentHistory || []).slice().sort((a, b) => (a.from < b.from ? -1 : 1));
  if (!hist.length) return Number(p.rent) || 0;
  const start = p.startDate || hist[0].from;
  const at = hist.filter((h) => h.from <= start).pop() || hist[0];
  return Number(at.amount) || Number(p.rent) || 0;
}
