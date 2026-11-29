/* Kiracılık dönemi (migration kiracilik_donemi): belgeyi "mülke ait" yapma (sonraki kiracılar da görür) ya da açık döneme bağlama.
   Kiracı yalnız kendi döneminin kayıtlarını görür; bu kural sunucuda (RLS) uygulanır. */
import { client } from './backend.js';

/** Mülk sahibi ya da karar yetkili ekip: belgeyi mülke ait yapar (general=true) ya da açık kiracılık dönemine bağlar. */
export async function setDocGeneral(id, general){
  const c = await client();
  const { error } = await c.rpc('document_set_general', { doc: id, general: !!general });
  if (error) throw error;
}

function must(res){ if (res.error) throw res.error; return res.data; }

/* ---- Aşama 2a: dönemi kapat ve arşiv (migration donemi_kapat) ---- */

/** Mülk sahibi / karar yetkili ekip: kiracılığı bitirir (dönem çıkış tarihiyle kapanır, mülk yeni kiracı için temizlenir). */
export async function closeTenancy(pid, ended){
  const c = await client();
  return must(await c.rpc('tenancy_close', { pid, ended: ended || null }));
}
/** Eski kiracı: kapanmış kiracılıklarım. */
export async function myPastTenancies(){
  try { const c = await client(); return must(await c.rpc('my_past_tenancies')) || []; } catch { return []; }
}
/** Ayrılan site / AVM / depo sakini: kapanmış dönemlerim. */
export async function myPastSitePeriods(){
  try { const c = await client(); return must(await c.rpc('my_past_site_periods')) || []; } catch { return []; }
}
/** Mülk sahibi / ekip: mülkün önceki kiracılık dönemleri. */
export async function propertyTenancies(pid){
  try { const c = await client(); return must(await c.rpc('property_tenancies', { pid })) || []; } catch { return []; }
}
/** Dönemin salt okunur arşivi. */
export async function tenancyArchive(id){ const c = await client(); return must(await c.rpc('tenancy_archive', { tid: id })); }
/** Sakin döneminin salt okunur arşivi. */
export async function sitePeriodArchive(id){ const c = await client(); return must(await c.rpc('site_period_archive', { spid: id })); }
