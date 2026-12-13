/* Tarayıcıdaki yapay zekâ ajanlarına (WebMCP, navigator.modelContext) ana sayfada açılan araçlar.
   Yalnız herkese açık ve salt okunur bilgi verir: kira artış hesabı, depozito iade hesabı ve paketler.
   Hesap açma, giriş, kayıt değiştirme ya da kişisel veri yoktur. Hesaplar sitedeki hesaplayıcılarla aynı koddur
   (domain/cpi.js, domain/deposit.js); fiyatlar tek kaynaktan (config.js → billing.tiers).
   API desteklenmeyen tarayıcıda hiçbir şey yapılmaz. Araç açıklamaları ajanlar içindir (kullanıcıya görünmez). */
import { CONFIG } from '../domain/config';
import { loadRates } from '../domain/cpi';
import { depositRefund } from '../domain/deposit';

type Tool = { name: string; description: string; inputSchema: object; annotations?: object; execute: (input: any) => Promise<any> };

const SITE = 'https://anahtar.io';
const r2 = (n: number) => Math.round(n * 100) / 100;
const text = (v: unknown) => ({ content: [{ type: 'text', text: JSON.stringify(v) }] });
const fail = (message: string) => ({ content: [{ type: 'text', text: message }], isError: true });
const pos = (v: unknown) => typeof v === 'number' && isFinite(v) && v > 0;
const ym = (d: Date) => d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0');

const cpiSource = (given: unknown, official: number | null) => (typeof given === 'number' ? 'provided by caller' : official != null ? 'TÜİK 12-month average CPI' : 'unknown');

async function rentIncrease(x: any) {
  if (!pos(x?.current_rent)) return fail('current_rent must be a positive number (TRY per month).');
  const now = new Date();
  const month = typeof x.renewal_month === 'string' && /^\d{4}-(0[1-9]|1[0-2])$/.test(x.renewal_month) ? x.renewal_month : ym(now);
  const [y, m] = month.split('-').map(Number);
  const dataMonth = ym(new Date(y, m - 2, 1));          // yenilemeden önceki ayın verisi (sayfadaki kural)
  const rates: Record<string, number> = (await loadRates()) || {};
  const official = rates[dataMonth] ?? null;
  const rate = (v: unknown) => typeof v === 'number' && isFinite(v) && v >= 0 && v <= 1000;
  if ((x.cpi_rate != null && !rate(x.cpi_rate)) || (x.contract_rate != null && !rate(x.contract_rate))) return fail('cpi_rate and contract_rate must be percentages between 0 and 1000.');
  const cap = x.cpi_rate != null ? x.cpi_rate : official;
  if (cap == null) return fail(`No TÜİK 12-month average CPI rate is available for ${dataMonth} yet. Pass cpi_rate (%) from the TÜİK bulletin.`);
  const contract = x.contract_rate != null ? x.contract_rate : null;
  const byContract = contract != null && contract < cap;
  const applied = byContract ? contract : cap;
  const next = r2(x.current_rent * (1 + applied / 100));
  return text({
    renewal_month: month, cpi_data_month: dataMonth, legal_cap_percent: cap, cap_source: cpiSource(x.cpi_rate, official),
    applied_percent: applied, applied_basis: byContract ? 'contract rate (below the legal cap)' : 'legal cap (TBK 344)',
    current_rent_try: x.current_rent, new_rent_max_try: next, monthly_increase_try: r2(next - x.current_rent), yearly_increase_try: r2((next - x.current_rent) * 12),
    note: 'Informational only; not legal advice. Applies to residential and commercial leases in Türkiye.', calculator: SITE + '/kira-artis-hesaplama/'
  });
}

async function deposit(x: any) {
  if (!pos(x?.deposit)) return fail('deposit must be a positive number (TRY).');
  const method = x.method === 'aynen' ? 'aynen' : 'oran';
  const r = depositRefund({ deposit: x.deposit, rentStart: pos(x.rent_at_start) ? x.rent_at_start : null, rentNow: pos(x.rent_now) ? x.rent_now : null,
    method, interest: pos(x.interest) ? x.interest : 0, deductions: pos(x.deductions) ? x.deductions : 0 });
  return text({
    method: r.method, deposit_try: r.deposit, months_of_rent: r.months, updated_deposit_try: r.base, interest_try: r.interest, deductions_try: r.deducted,
    total_try: r.total, refund_try: r.refund, tenant_owes_extra_try: r.extra, exceeds_three_months_rent: r.overCap, three_months_rent_try: r.capAmount,
    note: 'Informational only; check the lease and a lawyer. TBK 342: a deposit may not exceed three months of rent.', calculator: SITE + '/depozito-hesaplama/'
  });
}

async function plans() {
  const names: Record<string, string> = { tek: 'Başlangıç (Start)', bes: 'Profesyonel (Professional)', kurumsal: 'Kurumsal (Enterprise)' };
  const b = CONFIG.billing;
  return text({
    free: 'Tenant and team accounts are free.',
    trial: `Landlords get a 30-day free trial for up to ${b.trialUnits} properties; no card required.`,
    pricing_basis: 'Per property, VAT included, TRY. Subscriptions start on iPhone/Android via in-app purchase; the web takes no payment.',
    plans: b.tiers.map((x: any) => x.price != null
      ? { id: x.id, name: names[x.id], properties: `1-${x.units}`, monthly_try_per_property: x.price, yearly_try_per_property: x.yearly }
      : { id: x.id, name: names[x.id], properties: `${x.minUnits}+, building (site) management, commercial portfolios`, price: 'quote', contact: SITE + '/kurumsal/' }),
    terms: SITE + '/kosullar/#abonelik'
  });
}

const READ_ONLY = { readOnlyHint: true };
export const TOOLS: Tool[] = [
  {
    name: 'calculate_rent_increase',
    description: 'Calculate the maximum legal rent increase in Türkiye (TBK 344) for a lease renewal, using the official TÜİK 12-month average CPI rate of the month before renewal. If the lease states a lower rate, that rate applies.',
    inputSchema: { type: 'object', properties: {
      current_rent: { type: 'number', description: 'Current monthly rent in TRY.' },
      renewal_month: { type: 'string', description: 'Renewal month as YYYY-MM. Defaults to the current month.' },
      contract_rate: { type: 'number', description: 'Increase rate written in the lease (%), optional.' },
      cpi_rate: { type: 'number', description: 'Override the CPI rate (%), optional; use when no official rate is available yet.' }
    }, required: ['current_rent'] },
    annotations: READ_ONLY, execute: rentIncrease
  },
  {
    name: 'calculate_deposit_refund',
    description: 'Calculate the refundable rental deposit in Türkiye at move-out. Method "oran" (default, Court of Cassation practice) updates the deposit by the number of months of rent it represented; "aynen" refunds the amount received as is. Adds bank interest and subtracts deductions.',
    inputSchema: { type: 'object', properties: {
      deposit: { type: 'number', description: 'Deposit received at move-in, TRY.' },
      rent_at_start: { type: 'number', description: 'Monthly rent at move-in, TRY (needed for method "oran").' },
      rent_now: { type: 'number', description: 'Monthly rent at move-out, TRY.' },
      method: { type: 'string', enum: ['oran', 'aynen'], description: '"oran" (default) or "aynen".' },
      interest: { type: 'number', description: 'Interest earned in the bank account, TRY, optional.' },
      deductions: { type: 'number', description: 'Damages or unpaid amounts to subtract, TRY, optional.' }
    }, required: ['deposit'] },
    annotations: READ_ONLY, execute: deposit
  },
  {
    name: 'get_anahtar_plans',
    description: 'List anahtar plans and prices (rent and building management app): free accounts, landlord trial, per-property monthly and yearly prices, and the enterprise plan.',
    inputSchema: { type: 'object', properties: {} },
    annotations: READ_ONLY, execute: plans
  }
];

/** Araçları kaydeder; dönen işlev kaldırır. API yoksa (çoğu tarayıcı) hiçbir şey yapmaz. */
export function registerWebTools(): () => void {
  const mc: any = typeof navigator !== 'undefined' ? (navigator as any).modelContext : null;
  if (!mc || typeof mc.registerTool !== 'function') return () => {};
  // Taslaklar kaldırmayı farklı yollarla tanımlıyor: AbortSignal, dönen { unregister } ya da unregisterTool(ad). Üçü de denenir.
  const ac = typeof AbortController !== 'undefined' ? new AbortController() : null;
  const undo: (() => void)[] = [() => ac?.abort()];
  for (const tool of TOOLS) {
    try {
      const h = ac ? mc.registerTool(tool, { signal: ac.signal }) : mc.registerTool(tool);
      undo.push(() => { try { if (h && typeof h.unregister === 'function') h.unregister(); else mc.unregisterTool?.(tool.name); } catch { /* zaten kaldırılmış */ } });
    } catch { /* aynı adla kayıtlı ya da API değişti: sayfa etkilenmez */ }
  }
  return () => undo.forEach((f) => f());
}
