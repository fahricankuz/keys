/* Kiracılık dönemi (migration kiracilik_donemi): belgeyi "mülke ait" yapma (sonraki kiracılar da görür) ya da açık döneme bağlama.
   Kiracı yalnız kendi döneminin kayıtlarını görür; bu kural sunucuda (RLS) uygulanır. */
import { client } from './backend.js';

/** Mülk sahibi ya da karar yetkili ekip: belgeyi mülke ait yapar (general=true) ya da açık kiracılık dönemine bağlar. */
export async function setDocGeneral(id, general){
  const c = await client();
  const { error } = await c.rpc('document_set_general', { doc: id, general: !!general });
  if (error) throw error;
}
