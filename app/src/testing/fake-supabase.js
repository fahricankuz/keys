// Testler için sahte supabase-js (yalnızca EXPO_PUBLIC_SUPABASE_URL=fake: iken yüklenir). Uygulamanın kullandığı API alt kümesini,
// localStorage'da tutulan bellek içi bir veritabanıyla taklit eder.
// Sunucu kuralları (RLS, tetikleyiciler) gerçek Postgres'te ayrıca sınanır
// (tests/sql.spec.mjs); burada yalnızca istemcinin akışları doğrulanır.

import { SYSTEM_KINDS } from '../domain/system-message.js';
import { dueIso } from '../domain/util.js';

const KEY = '__fakedb';
const TABLES = ['profiles','properties','property_shared','memberships','invites','payments','rent_history',
                'requests','messages','documents','expenses','notifications','push_subscriptions','subscriptions','device_tokens','admins','reviews','bans','admin_audit',
                'organizations','org_roles','org_members','org_invites',
                'site_units','site_residents','site_charges','site_expenses','site_announcements','site_requests','site_budgets','site_turnovers','site_rent_changes','site_auto','site_meetings','site_meeting_replies','site_polls','site_votes','site_documents','site_investor_notes','mail_outbox','site_cash','site_recurring_expenses',
                'site_projects','site_project_updates','site_request_messages','site_project_costs','site_contracts','site_bank_txns','rent_bank_txns','site_unit_leases',
                'app_config','fx_rates','legal_requests','legal_notes','client_errors','function_logs','content_reports','user_blocks','customer_contacts','rent_certificates','admin_costs','admin_revenue_months','crm_leads','crm_notes','wa_messages','crm_templates','crm_assets','admin_emails','pay_accounts','corp_payments','mail_outbox','announcements','announcement_recipients','corp_bank_txns'];

/** Açıklama kodu (migration havale_bilgileri → gen_pay_code): 6 karakter, karışan harf/rakam yok. */
const payCode = () => Array.from({ length: 6 }, () => 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'[Math.floor(Math.random() * 32)]).join('');
function load(){
  try { const d = JSON.parse(localStorage.getItem(KEY)); if (d){ TABLES.forEach(t => d.tables[t] = d.tables[t] || []); if (!d.tables.app_config.length) d.tables.app_config.push({ key:'billing_paused', value:true }); d.tables.payments.forEach(r => { r.kind = r.kind || 'kira'; }); return d; } } catch(e){}
  const d = { users:[], session:null, storage:{}, tables:{} };
  TABLES.forEach(t => d.tables[t] = []);
  d.tables.app_config.push({ key:'billing_paused', value:true });      // migration abonelik_magaza: satın alma bayrağı (yedek değerle aynı)
  return d;
}
/** migration davet_kodlari: invite_norm (büyük harf; harf-rakam dışı atılır; O→0, I ve L→1). */
const inviteNorm = (c) => String(c == null ? '' : c).replace(/[^0-9A-Za-z]/g, '').toUpperCase().slice(0, 40).replace(/O/g, '0').replace(/[IL]/g, '1');
/** Davet bir e-postaya bağlıysa yalnız o e-postalı hesap kabul eder. */
const emailOk = (bound, mine) => !String(bound || '').trim() || String(bound).trim().toLowerCase() === String(mine || '').trim().toLowerCase();
/** mask_name: her sözcüğün ilk harfi ve *** ("Ayşe Yılmaz" → "A*** Y***"). */
const maskName = (n) => String(n || '').trim().replace(/(\S)\S*/g, '$1***');
function persist(d){ localStorage.setItem(KEY, JSON.stringify(d)); }
const uuid = () => crypto.randomUUID();
const now = () => new Date().toISOString();
const today = () => new Date().toISOString().slice(0, 10);

const KEYS = {
  profiles:['id'], properties:['id'], property_shared:['property_id'], memberships:['property_id','user_id'],
  invites:['code'], payments:['property_id','month','kind'], rent_history:['id'], requests:['id'], messages:['id'],
  documents:['id'], expenses:['id'], notifications:['id'], push_subscriptions:['endpoint'], subscriptions:['user_id'], device_tokens:['token'], app_config:['key'],
  site_meeting_replies:['meeting_id','unit_id','role'], site_votes:['poll_id','unit_id'], site_investor_notes:['org_id','period'], site_cash:['org_id'],
  site_budgets:['org_id','year'], site_auto:['org_id'], site_turnovers:['unit_id','month'], legal_notes:['request_id'], user_blocks:['user_id','blocked'],
  admins:['user_id'], reviews:['kind','property_id','ref_id'], bans:['user_id'], admin_audit:['id'], crm_templates:['segment']
};

function defaults(table, row, db){
  const r = Object.assign({}, row);
  if (table === 'properties'){ r.id = r.id || uuid(); r.created_at = r.created_at || now(); r.pay_code = r.pay_code || payCode(); }
  if (table === 'payments'){ r.kind = r.kind || 'kira'; r.method = r.method || 'dekont'; }
  if (table.startsWith('site_')){ r.id = r.id || uuid(); r.created_at = r.created_at || now(); }
  if (table === 'customer_contacts'){ r.id = r.id || uuid(); r.created_at = r.created_at || now(); }
  // schema.sql (migration crm): kimlik, aşama ve zamanlar; not eklenince kişinin son teması güncellenir (crm_touch).
  if (table === 'crm_leads'){ r.id = r.id || uuid(); r.stage = r.stage || 'yeni'; r.created_at = r.created_at || now(); r.updated_at = now(); r.units = r.units || 1; }
  if (table === 'wa_messages'){ r.id = r.id || uuid(); r.created_at = r.created_at || now(); r.read_at = r.read_at ?? null; r.status = r.status || 'queued'; }
  if (table === 'crm_assets'){ r.id = r.id || uuid(); r.created_at = r.created_at || now(); }
  if (table === 'crm_notes'){ r.id = r.id || uuid(); r.created_at = r.created_at || now();
    const l = (db.tables.crm_leads || []).find(x => x.id === r.lead_id); if (l){ l.last_contact_at = r.created_at; l.updated_at = now(); } }
  if (table === 'site_residents'){ r.code = r.code || 'S' + Math.random().toString(16).slice(2, 9).toUpperCase().padEnd(7, '0'); r.user_id = r.user_id || null; r.lives_here = r.lives_here !== false; }
  if (table === 'site_budgets'){ r.updated_at = now(); }
  if (table === 'site_turnovers'){ r.status = r.status || 'reported'; r.reported_by = r.reported_by || db.session?.user.id || null; }
  if (table === 'site_contracts'){ r.id = r.id || uuid(); r.created_at = r.created_at || now(); r.kind = r.kind || 'diger'; r.period = r.period || 'yillik'; r.phone = r.phone || ''; r.note = r.note || ''; r.remind_days = r.remind_days || [30, 15, 7]; }
  if (table === 'site_units'){ r.pay_code = r.pay_code || payCode(); r.payer = r.payer || 'kiraci'; r.block = r.block || ''; r.currency = r.currency || 'TRY'; r.index_kind = r.index_kind || 'tufe'; r.vat = !!r.vat; r.stopaj = !!r.stopaj; }
  if (table === 'site_charges'){ r.status = r.status || 'open'; r.paid_amount = r.paid_amount || 0; r.title = r.title || ''; r.method = r.method || 'dekont'; r.currency = r.currency || 'TRY'; }
  if (table === 'site_requests'){ r.status = r.status || 0; r.reply = r.reply || ''; }
  if (table === 'site_meetings'){ r.status = r.status || 'cagrildi'; r.minutes = r.minutes || ''; r.agenda = r.agenda || []; r.kind = r.kind || 'olagan'; r.place = r.place || ''; }
  if (table === 'site_documents'){ r.audience = r.audience || 'herkes'; r.unit_id = r.unit_id || null; r.uploaded_by = r.uploaded_by || db.session?.user.id || null; }
  if (table === 'site_polls'){ r.weighted = !!r.weighted; r.voters = r.voters || 'malik'; }
  // Site projeleri ve talep yazışması (migration site_projeleri, site_talep_yazisma).
  // guard_site_project_insert: yeni proje her zaman "Proje açıldı" aşamasında başlar.
  if (table === 'site_projects'){ r.status = 'acildi'; r.progress = r.progress ?? 0; r.updated_at = now(); r.created_by = r.created_by || db.session?.user.id || null; }
  if (table === 'site_project_updates'){ r.photos = r.photos || []; r.status = r.status ?? null; r.progress = r.progress ?? null; }
  if (table === 'site_projects'){ r.poll_id = r.poll_id ?? null; r.approve_pct = r.approve_pct ?? 50; r.kind = r.kind || 'proje'; r.year = r.year ?? null; r.parent_id = r.parent_id ?? null; r.cat = r.cat ?? null; }
  if (table === 'site_project_costs'){ r.chosen = !!r.chosen; r.file = r.file || null; r.file_name = r.file_name || ''; r.note = r.note || ''; r.spent_on = r.spent_on || now().slice(0, 10); r.created_by = r.created_by || db.session?.user.id || null; }
  if (table === 'site_request_messages'){
    // guard_site_request_message: gönderen oturumdaki kişi; talebin sahibi değilse yönetim.
    const req = db.tables.site_requests.find(x => x.id === r.request_id) || {};
    r.user_id = db.session?.user.id || null; r.from_mgmt = req.user_id !== r.user_id;
  }
  if (table === 'invites'){ r.code = r.code || Math.random().toString(36).slice(2, 10).toUpperCase(); r.created_at = now(); r.accepted_by = null; }
  if (table === 'messages'){ r.at = r.at || now(); if (r.by_user === undefined) r.by_user = db.session?.user.id || null; }
  if (table === 'legal_requests'){
    // schema.sql 22. bölüm → guard_legal: numara, fiyat, durum ve iletişim sunucuda belirlenir.
    const u = db.users.find(x => x.id === r.user_id) || {}, pr = db.tables.profiles.find(x => x.id === r.user_id) || {};
    Object.assign(r, { id: uuid(), no: (db.tables.legal_requests.reduce((m, x) => Math.max(m, x.no || 0), 0) || 0) + 1, price: 3000, status: 'received', reply: '',
      paid_at: null, forwarded_at: null, closed_at: null, created_at: now(), updated_at: now(), consent_at: now(), scope_at: now(),
      files: r.files || [], context: r.context || {}, contact: { name: pr.name || '', phone: pr.phone || '', email: u.email || '' } });
  }
  if (table === 'content_reports'){ r.id = r.id || uuid(); r.status = 'open'; r.resolution = ''; r.created_at = now(); }
  if (table === 'user_blocks'){ r.created_at = now(); }
  if (table === 'notifications'){ r.id = (db.tables.notifications.reduce((m, x) => Math.max(m, x.id), 0) || 0) + 1; r.created_at = now(); r.read_at = null; }
  return r;
}

function afterInsert(table, row, db){
  if (table === 'properties'){
    const prof = db.tables.profiles.find(p => p.id === row.owner_id) || {};
    db.tables.memberships.push({ property_id:row.id, user_id:row.owner_id, role:'landlord', display_name:prof.name || '', phone:'', email:'' });
    db.tables.property_shared.push({ property_id:row.id, inspect:{ tenantOk:false, landlordOk:false, rooms:[] }, move_out:null, renewal:null });
    if (!db.tables.rent_history.some(h => h.id === row.id + ':' + row.start_date))
      db.tables.rent_history.push({ id:row.id + ':' + row.start_date, property_id:row.id, from_date:row.start_date, amount:row.rent, note:'Sözleşme başlangıcı' });
  }
  // on_site_project_update: güncelleme projenin durumunu ve yüzdesini taşır ("tamam" yüzdeyi 100 yapar).
  if (table === 'site_project_updates'){
    const p = db.tables.site_projects.find(x => x.id === row.project_id);
    if (p){ const was = p.status; if (row.status) p.status = row.status; p.progress = row.status === 'tamam' ? 100 : (row.progress ?? p.progress); p.updated_at = now();
      if (p.status === 'onay' && was !== 'onay' && p.kind !== 'proje') projectApproved(db, p); }
  }
  // on_site_project_cost (migration site_proje_oylama_maliyet): seçili teklif tekil; fatura gider defterine yazılır, harcanan faturaların toplamı olur.
  if (table === 'site_project_costs'){
    const T = db.tables, p = T.site_projects.find(x => x.id === row.project_id) || {};
    if (row.kind === 'teklif' && row.chosen) T.site_project_costs.forEach(c => { if (c.id !== row.id && c.project_id === row.project_id && c.kind === 'teklif') c.chosen = false; });
    if (row.kind === 'fatura'){
      T.site_expenses.push({ id:uuid(), org_id:row.org_id, cat:'Onarım ve tadilat', amount:row.amount, spent_on:row.spent_on, note:('Proje: ' + p.title + ' · ' + row.vendor).slice(0, 500),
        receipt_path:row.file, receipt_name:row.file_name, project_cost_id:row.id, kind:'isletme', created_at:now() });
      p.spent = T.site_project_costs.filter(c => c.project_id === row.project_id && c.kind === 'fatura').reduce((a, c) => a + Number(c.amount), 0);
    }
    const tr = n => Math.round(n).toLocaleString('tr-TR');
    T.site_project_updates.push({ id:uuid(), project_id:row.project_id, org_id:row.org_id, body:(row.kind === 'teklif' ? 'Teklif eklendi: ' : 'Fatura eklendi: ') + row.vendor + ' · ₺' + tr(row.amount), status:null, progress:null, photos:[], created_by:row.created_by, created_at:now() });
  }
  // on_site_request_message: talebin sahibi çözülmüş talebe yazınca talep yeniden "İşlemde".
  if (table === 'site_request_messages' && !row.from_mgmt){
    const q = db.tables.site_requests.find(x => x.id === row.request_id);
    if (q && q.status === 3) q.status = 2;
  }
}

/* Denetim: schema.sql → track_*_review / upsert_review / on_review_change ile aynı kural. */
/** Kişinin site daireleri: doğrudan kaydı ve bağlı mülkünün kiracısı olarak (schema.sql → site_links). */
function siteLinks(db, uid){
  const T = db.tables, out = (T.site_residents || []).filter(r => r.user_id === uid).map(r => ({ unit_id:r.unit_id, org_id:r.org_id, role:r.role }));
  T.properties.filter(p => p.site_unit_id && T.memberships.some(m => m.property_id === p.id && m.user_id === uid && m.role === 'tenant')).forEach(p => {
    const u = (T.site_units || []).find(x => x.id === p.site_unit_id);
    if (u) out.push({ unit_id:u.id, org_id:u.org_id, role:'kiraci' });
  });
  return out;
}
/** Denetim anahtarı (schema.sql → pay_ref): kira için ay, aidat için "aidat:ay". */
const payRef = (row) => ((row.kind || 'kira') === 'kira' ? row.month : row.kind + ':' + row.month);
const isAdmin = (db, uid) => db.tables.admins.some(a => a.user_id === uid);
const roleIn = (db, uid, pid) => (db.tables.memberships.find(m => m.property_id === pid && m.user_id === uid) || {}).role;
const reviewOk = (db, kind, pid, ref) => { const r = db.tables.reviews.find(x => x.kind === kind && x.property_id === pid && x.ref_id === ref); return !r || r.status === 'approved'; };


function notify(db, uid, title, body){
  db.tables.notifications.push({ id:(db.tables.notifications.reduce((m, x) => Math.max(m, x.id), 0) || 0) + 1, user_id:uid, title, body, url:'', created_at:now(), read_at:null });
}

function trackReviews(db, table, row, before, actor){
  if (!actor || isAdmin(db, actor)) return;
  // Dekont anahtar denetimine düşmez (migration 20261103231123): yüklendiği anda mülk sahibine "dekont geldi" bildirimi gider.
  if (table === 'payments' && roleIn(db, actor, row.property_id) !== 'landlord' && ['review','partial'].includes(row.status)){
    if (!before || before.status !== row.status || before.receipt_path !== row.receipt_path || before.receipt_name !== row.receipt_name || before.amount !== row.amount)
      db.tables.memberships.filter(m => m.property_id === row.property_id && m.role === 'landlord').forEach(m => notify(db, m.user_id, 'Dekont geldi', payRef(row) + ' kirası için ödeme yapıldı.'));
  }
  // Belge ve fatura da denetime düşmez (migration 20261104065604): dosya değişince eski denetim kaydı silinir, diğer üyelere bildirim gider.
  const others = (pid) => db.tables.memberships.filter(m => m.property_id === pid && m.user_id !== actor);
  if (table === 'documents' && (!before || before.path !== row.path || before.name !== row.name)){
    db.tables.reviews = db.tables.reviews.filter(r => !(r.kind === 'document' && r.property_id === row.property_id && r.ref_id === row.id));
    others(row.property_id).forEach(m => notify(db, m.user_id, 'Yeni belge', row.name));
  }
  if (table === 'requests' && row.invoice && (!before || !before.invoice || before.invoice.path !== row.invoice.path || before.invoice.amount !== row.invoice.amount)){
    db.tables.reviews = db.tables.reviews.filter(r => !(r.kind === 'invoice' && r.property_id === row.property_id && r.ref_id === row.id));
    others(row.property_id).forEach(m => notify(db, m.user_id, 'Fatura eklendi', row.invoice.name || 'fatura'));
  }
}

/* Okuma kuralı: belge ve faturada karşı taraf, yönetici onaylayana kadar yüklemeyi görmez (dekont denetime düşmez). */
function visible(db, table, row, actor){
  if (!actor || isAdmin(db, actor)) return true;
  if (table === 'payments') return roleIn(db, actor, row.property_id) === 'tenant' || reviewOk(db, 'payment', row.property_id, payRef(row));
  if (table === 'documents') return row.uploaded_by === actor || reviewOk(db, 'document', row.property_id, row.id);
  if (table === 'reviews') return row.uploader === actor;
  // Site: yönetim (kurum üyesi) hepsini, sakin yalnız kendi dairesini ve kendi taleplerini görür (schema.sql 17. bölüm).
  if (table.startsWith('site_') && row.org_id){
    if ((db.tables.org_members || []).some(m => m.org_id === row.org_id && m.user_id === actor)) return true;
    const mine = siteLinks(db, actor);
    if (table === 'site_budgets') return mine.some(r => r.org_id === row.org_id);
    if (table === 'site_units') return mine.some(r => r.unit_id === row.id);
    if (table === 'site_charges' || table === 'site_turnovers' || table === 'site_rent_changes') return mine.some(r => r.unit_id === row.unit_id);
    if (table === 'site_residents') return row.user_id === actor;
    if (table === 'site_announcements' || table === 'site_meetings' || table === 'site_polls') return mine.some(r => r.org_id === row.org_id);
    if (table === 'site_meeting_replies' || table === 'site_votes') return mine.some(r => r.unit_id === row.unit_id);
    if (table === 'site_documents') return row.uploaded_by === actor || (row.audience === 'herkes' && mine.some(r => r.org_id === row.org_id))
      || (row.audience === 'daire' && mine.some(r => r.unit_id === row.unit_id));
    if (table === 'site_requests') return row.user_id === actor;
    if (table === 'site_projects') return mine.some(r => r.org_id === row.org_id) && !(row.kind !== 'proje' && row.status === 'acildi');
    if (table === 'site_project_updates' || table === 'site_project_costs') return mine.some(r => r.org_id === row.org_id);
    if (table === 'site_request_messages') return db.tables.site_requests.some(q => q.id === row.request_id && q.user_id === actor);
    return false;
  }
  if (table === 'legal_requests') return row.user_id === actor;
  // schema.sql 26. bölüm: engellenen kişinin mesajları görünmez (sistem mesajları hariç).
  if (table === 'messages') return row.from_role === 'system' || !row.by_user || !(db.tables.user_blocks || []).some(b => b.user_id === actor && b.blocked === row.by_user);
  if (table === 'legal_notes' || table === 'client_errors' || table === 'function_logs' || table === 'customer_contacts' || table === 'admin_costs' || table === 'admin_emails' || table === 'mail_outbox') return false;
  if (table === 'content_reports') return row.reporter === actor;
  if (table === 'rent_certificates') return row.tenant_id === actor;
  if (table === 'user_blocks') return row.user_id === actor;
  return true;
}

function decideEffects(db, r, was){
  if (r.status === was || r.status === 'pending') return;
  if (r.kind === 'payment'){
    if (r.status === 'approved') db.tables.memberships.filter(m => m.property_id === r.property_id && m.role === 'landlord').forEach(m => notify(db, m.user_id, 'Dekont geldi', r.ref_id + ' kirası için ödeme yapıldı.'));
    else { const p = db.tables.payments.find(x => x.property_id === r.property_id && payRef(x) === r.ref_id && ['review','partial'].includes(x.status)); if (p){ p.status = 'rejected'; p.reject_reason = 'Denetim: ' + r.note; } }
  } else if (r.status === 'rejected' && r.uploader){
    notify(db, r.uploader, r.kind === 'invoice' ? 'Faturan kabul edilmedi' : 'Belgen kabul edilmedi', r.label + ': ' + r.note);
  }
}

/* Abonelik: schema.sql → access_state / require_access ile aynı kural. */
const TRIAL_DAYS = 30;
/** signup_code_ok: kullanılmamış, süresi dolmamış kiracı daveti ya da kullanılmamış site dairesi kodu. */
function signupCodeOk(db, code){
  const k = inviteNorm(code);
  if (k.length < 6 || k.length > 24) return false;
  return (db.tables.invites || []).some(i => inviteNorm(i.code) === k && (i.role || 'tenant') === 'tenant' && !i.accepted_by && (!i.expires_at || new Date(i.expires_at) > new Date()))
    || (db.tables.site_residents || []).some(r => inviteNorm(r.code) === k && !r.user_id);
}
function accessOf(db, uid){
  const p = db.tables.profiles.find(x => x.id === uid);
  if (!p) return { access:false };
  const s = db.tables.subscriptions.find(x => x.user_id === uid);
  const subscribed = !!(s && s.active && (!s.expires_at || Date.parse(s.expires_at) > Date.now()));
  const trialEnds = new Date(Date.parse(p.landlord_since || p.created_at || now()) + TRIAL_DAYS * 86400000).toISOString();
  const inTrial = !subscribed && Date.now() < Date.parse(trialEnds);
  const org = (db.tables.org_members || []).some(m => m.user_id === uid && (db.tables.organizations.find(o => o.id === m.org_id) || {}).status === 'active');
  // schema.sql §21 ile aynı: paket ürün kimliğinden, mülk sınırı ürün kimliğindeki adetten.
  const pid = s?.product_id || '', pm = /^(tek|bes)_([1-9])_(aylik|yillik)$/.exec(pid);
  const plan = subscribed ? (/kurumsal/i.test(pid) ? 'kurumsal' : /(^|[._-])bes/.test(pid) ? 'bes' : /(^|[._-])tek/.test(pid) ? 'tek' : 'pro') : inTrial ? 'trial' : null;
  const units = subscribed && pm ? Number(pm[2]) : ({ tek:9, bes:9, trial:5 }[plan] ?? null);
  return { role:p.role, plan, units, trialPeriod: !!(subscribed && ['trial','intro'].includes(s?.period_type)), cardTrial:false,
    access: p.role === 'tenant' || p.role === 'team' || subscribed || inTrial || org, subscribed, inTrial, trialEnds, trialDays:TRIAL_DAYS,
    expiresAt: s?.expires_at || null, store: s?.store || null, productId: s?.product_id || null, willRenew: !!s?.will_renew, billingIssue: !!s?.billing_issue };
}
/* site_budgets → işletme projesi (migration isletme_projesi_birlesik): bütçe satırı bir "işletme projesi" satırı açar, tutar eşitlenir. */
function budgetProjectSync(db, b){
  const T = db.tables, tot = (b.items || []).reduce((a, i) => a + (Number(i.amount) || 0), 0);
  let p = T.site_projects.find(x => x.org_id === b.org_id && x.kind === 'isletme' && x.year === b.year);
  if (!p){
    p = { id:uuid(), org_id:b.org_id, title:b.year + ' işletme projesi', body:'', kind:'isletme', year:b.year, budget:tot, status: b.approved_on ? 'yapim' : 'acildi', progress:0,
      spent:null, start_on:b.year + '-01-01', end_on:b.year + '-12-31', cover:null, poll_id:null, approve_pct:50, parent_id:null, cat:null, created_by:null, created_at:now(), updated_at:now() };
    T.site_projects.push(p);
  } else { p.budget = tot; p.updated_at = now(); }
}
/* on_site_project_approved: işletme projesi onaylanınca kurul onay tarihi yazılır; ek ödenek onaylanınca kalem tutarına eklenir. */
function projectApproved(db, p){
  const T = db.tables;
  if (p.kind === 'isletme'){ const b = T.site_budgets.find(x => x.org_id === p.org_id && x.year === p.year); if (b && !b.approved_on) b.approved_on = now().slice(0, 10); }
  if (p.kind === 'ek'){
    const par = T.site_projects.find(x => x.id === p.parent_id), b = par && T.site_budgets.find(x => x.org_id === par.org_id && x.year === par.year);
    if (!b) return;
    const it = (b.items || []).find(x => String(x.cat).toLowerCase() === String(p.cat).toLowerCase());
    if (it) it.amount = Number(it.amount) + Number(p.budget); else b.items = [...(b.items || []), { cat:p.cat, amount:Number(p.budget) }];
    budgetProjectSync(db, b);
    T.site_project_updates.push({ id:uuid(), project_id:par.id, org_id:par.org_id, body:'Ek ödenek onaylandı: ' + p.cat + ' · ₺' + Math.round(p.budget).toLocaleString('tr-TR') + '. Yıllık tutar güncellendi; daire aidatlarını yeniden hesaplayabilirsin.', status:null, progress:null, photos:[], created_by:p.created_by, created_at:now() });
  }
}
const GATED = ['properties','payments','rent_history','requests','documents','expenses','property_shared','invites'];

const matchKey = (table, a, b) => (KEYS[table] || ['id']).every(k => a[k] === b[k]);

class Query {
  constructor(client, table){ this.c = client; this.t = table; this.op = null; this.filters = []; this.opts = {}; }
  select(cols){ this.cols = cols; if (!this.op) this.op = 'select'; else this.returning = true; return this; }
  insert(rows){ this.op = 'insert'; this.rows = [].concat(rows); return this; }
  upsert(rows, o){ this.op = 'upsert'; this.rows = [].concat(rows); this.opts = o || {}; return this; }
  update(v){ this.op = 'update'; this.values = v; return this; }
  delete(){ this.op = 'delete'; return this; }
  eq(k, v){ this.filters.push(r => r[k] === v); return this; }
  in(k, v){ this.filters.push(r => v.includes(r[k])); return this; }
  lt(k, v){ this.filters.push(r => r[k] < v); return this; }
  gte(k, v){ this.filters.push(r => r[k] >= v); return this; }
  neq(k, v){ this.filters.push(r => r[k] !== v); return this; }
  range(a, b){ this.rng = [a, b]; return this; }
  gt(k, v){ this.filters.push(r => r[k] > v); return this; }
  is(k, v){ this.filters.push(r => (r[k] ?? null) === v); return this; }
  order(k, o){ this.orderBy = [k, o?.ascending !== false]; return this; }
  limit(n){ this.lim = n; return this; }
  single(){ this.one = true; return this; }
  maybeSingle(){ this.one = 'maybe'; return this; }
  then(res, rej){ return Promise.resolve().then(() => this.run()).then(res, rej); }

  // migration davet_kodlari: site_residents.code istemciye kapalı (sütun yetkisi). "select *" ve "returning *" reddedilir, sütun listesinde
  // code olamaz; dönen satırlarda code yoktur. Kod yalnız rpc('site_resident_code') ile okunur.
  run(){
    const reading = this.op === 'select' || this.returning;
    if (this.t === 'site_residents' && reading){
      const cols = typeof this.cols === 'string' ? this.cols.split(',').map(x => x.trim()) : null;
      if (!cols || cols.includes('*') || cols.includes('code')) return { data:null, error:{ message:'permission denied for table site_residents', code:'42501' } };
    }
    if (this.t === 'site_residents' && ['insert', 'upsert', 'update'].includes(this.op)){
      const rows = this.op === 'update' ? [this.values || {}] : this.rows || [];
      if (rows.some(r => 'code' in r)) return { data:null, error:{ message:'permission denied for table site_residents', code:'42501' } };
    }
    const res = this.run0();
    if (this.t === 'site_residents' && reading && res && res.data){
      const strip = (r) => { const { code, ...rest } = r; return rest; };
      res.data = Array.isArray(res.data) ? res.data.map(strip) : strip(res.data);
    }
    return res;
  }

  run0(){
    const db = load();
    this.c._calls.push({ table:this.t, op:this.op });
    // Kesinti benzetimi (testler): __fakefail=1 yazmalar, =2 her şey "Failed to fetch" verir; =3 yazmalar sunucu hatası verir (ağ değil).
    const ff = localStorage.getItem('__fakefail');
    if (ff === '2' || (ff === '1' && this.op !== 'select')) return { data:null, error:{ message:'Failed to fetch' } };
    if (ff === '3' && this.op !== 'select') return { data:null, error:{ message:'Sahte sunucu reddi kiraci@ornek.com', code:'XX000' } };
    if (this.c._fail && this.c._fail(this.t, this.op)) return { data:null, error:{ message:'Sahte sunucu hatası', code:'XX000' } };
    const actor = db.session?.user.id;
    if (actor && GATED.includes(this.t) && ['insert','upsert','update'].includes(this.op)){
      const a = accessOf(db, actor);
      if (a.role === 'landlord' && !a.access) return { data:null, error:{ message:'Abonelik gerekli: deneme süren bitti', code:'EV402' } };
    }
    const list = db.tables[this.t];
    const pass = r => this.filters.every(f => f(r));
    let out;

    if (this.op === 'select'){
      out = list.filter(r => pass(r) && visible(db, this.t, r, actor)).map(r => JSON.parse(JSON.stringify(r)));
      if (this.orderBy){ const [k, asc] = this.orderBy; out.sort((a, b) => (a[k] < b[k] ? -1 : a[k] > b[k] ? 1 : 0) * (asc ? 1 : -1)); }
      if (this.rng) out = out.slice(this.rng[0], this.rng[1] + 1);
      if (this.lim) out = out.slice(0, this.lim);
    } else if (this.op === 'insert' || this.op === 'upsert'){
      // guard_site_charge_insert (migration site_tahakkuk_koruma): sıfır ya da eksi tutarlı tahakkuk yazılmaz; toplu yazım bütünüyle reddedilir.
      if (this.t === 'site_charges' && this.op === 'insert' && this.rows.some(r => !(Number(r.amount) > 0)))
        return { data:null, error:{ message:'Tutar sıfırdan büyük olmalı', code:'22023' } };
      // Bitmiş şema (specs/followup-migrations → sistem_mesaji_kapat dahil): system satırı istemciden doğrudan yazılmaz (yalnız post_system_message). Yeni istemci hiç doğrudan yazmaz.
      if (this.t === 'messages' && actor && this.rows.some(r => r.from_role === 'system'))
        return { data:null, error:{ message:'new row violates row-level security policy for table "messages"', code:'42501' } };
      out = [];
      for (const raw of this.rows){
        const existing = this.op === 'upsert' ? list.find(r => matchKey(this.t, r, raw)) : null;
        if (existing && this.opts.ignoreDuplicates) continue;     // ON CONFLICT DO NOTHING
        if (existing){
          const before = JSON.parse(JSON.stringify(existing));
          // guard_site_budget: onaylı işletme projesinin kalemleri ve paylaştırması doğrudan değişmez.
          if (this.t === 'site_budgets' && before.approved_on && (JSON.stringify(raw.items ?? before.items) !== JSON.stringify(before.items) || (raw.method ?? before.method) !== before.method))
            return { data:null, error:{ message:'Onaylı işletme projesi değiştirilemez; yıl ortasındaki ek maliyet için ek ödenek aç ve oylamaya sun', code:'22023' } };
          Object.assign(existing, raw); trackReviews(db, this.t, existing, before, actor);
          if (this.t === 'site_budgets') budgetProjectSync(db, existing);
          out.push(existing); continue;
        }
        if (this.op === 'insert' && list.some(r => matchKey(this.t, r, raw) && KEYS[this.t].every(k => raw[k] != null)))
          return { data:null, error:{ message:'duplicate key', code:'23505' } };
        // guard_site_project_insert: ek ödenek yalnız onaylı (ya da yürürlükteki) işletme projesine açılır.
        if (this.t === 'site_projects' && raw.kind === 'ek'){
          const par = db.tables.site_projects.find(x => x.id === raw.parent_id);
          if (!par || par.org_id !== raw.org_id || par.kind !== 'isletme' || !['onay', 'yapim'].includes(par.status))
            return { data:null, error:{ message:'Ek ödenek yalnız onaylı işletme projesine açılır', code:'22023' } };
          raw.year = par.year;
        }
        const row = defaults(this.t, raw, db);
        list.push(row);
        afterInsert(this.t, row, db);
        if (this.t === 'site_budgets') budgetProjectSync(db, row);
        trackReviews(db, this.t, row, null, actor);
        out.push(row);
      }
    } else if (this.op === 'update'){
      out = list.filter(pass);
      if (this.t === 'property_shared' && actor && this.values.inspect){
        // guard_shared (tutanak_kilidi): iki onaydan sonra tutanak değişmez; onay zamanı/adı sunucuda yazılır; kilitte lockedAt + hash.
        for (const r of out){
          const old = r.inspect || {}, ins = JSON.parse(JSON.stringify(this.values.inspect));
          const both = x => !!(x.tenantOk && x.landlordOk);
          if (both(old) && JSON.stringify(old) !== JSON.stringify(ins))
            return { data:null, error:{ message:'Giriş tutanağı iki tarafın onayıyla kilitlendi; değiştirilemez', code:'42501' } };
          if (!both(old)){
            const m = db.tables.memberships.find(x => x.property_id === r.property_id && x.user_id === actor);
            const me = m && m.role === 'tenant' ? 'tenant' : 'landlord';
            for (const side of ['tenant','landlord']){
              delete ins[side + 'At']; delete ins[side + 'By'];
              if (!ins[side + 'Ok']) continue;
              if (old[side + 'Ok']){ if (old[side + 'At']) ins[side + 'At'] = old[side + 'At']; if (old[side + 'By']) ins[side + 'By'] = old[side + 'By']; }
              else if (side === me){ ins[side + 'At'] = now(); ins[side + 'By'] = (m && m.display_name) || ''; }
            }
            delete ins.lockedAt; delete ins.hash;
            if (both(ins)){ ins.lockedAt = now(); ins.hash = 'f'.repeat(64); }
            this.values = Object.assign({}, this.values, { inspect: ins });
          }
        }
      }
      if (this.t === 'reviews'){
        if (!isAdmin(db, actor)) return { data:null, error:{ message:'Denetim kararını yalnızca yönetici verebilir', code:'42501' } };
        if (this.values.status === 'rejected' && !String(this.values.note || '').trim()) return { data:null, error:{ message:'Red için gerekçe yazılmalı', code:'22023' } };
      }
      if (this.t === 'legal_requests'){
        // guard_legal / legal_after: kişi yalnız kendi "alındı" talebini iptal eder; yönetici değiştirince kişiye bildirim.
        const adm = isAdmin(db, actor);
        out = out.filter(r => adm || r.user_id === actor);
        if (!adm && (out.some(r => r.status !== 'received') || Object.keys(this.values).some(k => k !== 'status') || this.values.status !== 'cancelled'))
          return { data:null, error:{ message:'Talebi yalnız ekibimiz güncelleyebilir; inceleme başlamadan iptal edebilirsin.', code:'P0001' } };
        const LBL = { received:'Talebin alındı', paid:'Ödemen alındı', forwarded:'Hukuk bürosuna iletildi', closed:'Sonuçlandı', cancelled:'İptal edildi' };
        out.forEach(r => {
          const was = { status: r.status, reply: r.reply };
          Object.assign(r, this.values, { updated_at: now() });
          if (r.status !== was.status){
            if (['paid','forwarded','closed'].includes(r.status) && !r.paid_at) r.paid_at = now();
            if (['forwarded','closed'].includes(r.status) && !r.forwarded_at) r.forwarded_at = now();
            if (['closed','cancelled'].includes(r.status)) r.closed_at = now();
          }
          if (adm && (r.status !== was.status || r.reply !== was.reply))
            notify(db, r.user_id, 'Hukuki destek H-' + String(r.no).padStart(4, '0') + ': ' + LBL[r.status], r.reply || 'Talebinin durumu güncellendi.');
        });
        persist(db);
        return { data: this.one ? out[0] || null : out, error: null };
      }
      // guard_site_project: doğrudan düzenleme projenin aşamasını değiştirmez (aşama yalnız güncelleme kaydıyla ilerler).
      if (this.t === 'site_projects' && 'status' in this.values){ const { status, ...rest } = this.values; this.values = rest; }
      out.forEach(r => {
        const before = JSON.parse(JSON.stringify(r));
        Object.assign(r, this.values);
        if (this.t === 'reviews'){ if (r.status !== before.status){ r.reviewed_by = actor; r.reviewed_at = now(); } decideEffects(db, r, before.status); }
        else trackReviews(db, this.t, r, before, actor);
      });
    } else if (this.op === 'delete'){
      out = list.filter(pass);
      db.tables[this.t] = list.filter(r => !pass(r));
      if (this.t === 'site_project_costs'){        // fatura silinince gider kaydı gider, harcanan yeniden hesaplanır
        out.forEach(c => {
          db.tables.site_expenses = db.tables.site_expenses.filter(e => e.project_cost_id !== c.id);
          const left = db.tables.site_project_costs.filter(x => x.project_id === c.project_id && x.kind === 'fatura');
          const p = db.tables.site_projects.find(x => x.id === c.project_id);
          if (c.kind === 'fatura' && p && left.length) p.spent = left.reduce((a, x) => a + Number(x.amount), 0);
        });
      }
    }
    persist(db);
    if (this.one){
      if (!out.length) return this.one === 'maybe' ? { data:null, error:null } : { data:null, error:{ message:'Kayıt bulunamadı', code:'PGRST116' } };
      return { data:out[0], error:null };
    }
    return { data:out, error:null };
  }
}

export function createClient(url, key, opts){
  const listeners = [];
  const emit = (evt, session) => listeners.forEach(cb => setTimeout(() => cb(evt, session), 0));
  // Testler: sunucunun oturumu kapatmasını taklit eder (yenileme anahtarı geçersiz, başka cihazda şifre değişti).
  if (typeof window !== 'undefined') window.__fakeExpire = () => { const d = load(); d.session = null; persist(d); emit('SIGNED_OUT', null); };

  const client = {
    _calls: [],
    _fail: null,
    _opts: opts,
    auth: {
      async getSession(){ return { data:{ session: load().session }, error:null }; },
      onAuthStateChange(cb){
        listeners.push(cb);
        setTimeout(() => cb('INITIAL_SESSION', load().session), 0);
        return { data:{ subscription:{ unsubscribe(){} } } };
      },
      async signUp({ email, password, options }){
        const db = load();
        if (db.users.some(u => u.email === email)) return { data:{}, error:{ message:'User already registered' } };
        const meta = (options && options.data) || {};
        // Sunucudaki kural (handle_new_user): kiracı / site sakini hesabı yalnız geçerli davet koduyla açılır.
        if (meta.role !== 'landlord' && meta.role !== 'team' && !signupCodeOk(db, meta.invite))
          return { data:{}, error:{ message:'Database error saving new user' } };
        const user = { id: uuid(), email };
        db.users.push({ ...user, password, meta });
        db.tables.profiles.push({ id:user.id, role: meta.role === 'landlord' ? 'landlord' : 'tenant', name: meta.name || email, phone: meta.phone || '', lang:'tr', settings:{}, created_at: now() });
        // Doğrulama gerektiren kayıt: e-posta 'dogrula' ile başlıyorsa oturum açılmaz.
        if (/^dogrula/.test(email)){ persist(db); return { data:{ user, session:null }, error:null }; }
        db.session = { user, access_token:'fake' };
        persist(db);
        emit('SIGNED_IN', db.session);
        return { data:{ user, session: db.session }, error:null };
      },
      async signInWithPassword({ email, password }){
        const db = load();
        const u = db.users.find(x => x.email === email && x.password === password);
        if (!u) return { data:{}, error:{ message:'Invalid login credentials' } };
        db.session = { user:{ id:u.id, email:u.email }, access_token:'fake' };
        persist(db);
        emit('SIGNED_IN', db.session);
        return { data:{ session: db.session, user: db.session.user }, error:null };
      },
      async signOut(){ const db = load(); db.session = null; persist(db); emit('SIGNED_OUT', null); return { error:null }; },
      async resetPasswordForEmail(email, o){ client._calls.push({ reset:email, redirectTo:o && o.redirectTo }); return { data:{}, error:null }; },
      async exchangeCodeForSession(code){
        client._calls.push({ exchange:code });
        // PKCE: "noverifier" = bağlantı isteğin yapıldığı cihazda açılmadı; "tok-<e-posta>" o kişinin oturumunu açar; diğer kodlar ilk kullanıcıyı.
        if (code === 'noverifier') return { data:{}, error:Object.assign(new Error('PKCE code verifier not found in storage'), { name:'AuthPKCECodeVerifierMissingError' }) };
        if (code === 'bad') return { data:{}, error:{ message:'invalid code' } };
        const db = load();
        const u = db.users.find(x => code === 'tok-' + x.email) || db.users[0];
        if (!u) return { data:{}, error:{ message:'invalid code' } };
        db.session = { user:{ id:u.id, email:u.email }, access_token:'fake' };
        persist(db);
        emit('SIGNED_IN', db.session);
        return { data:{ session:db.session, user:db.session.user, redirectType: code.startsWith('recovery') ? 'recovery' : null }, error:null };
      },
      async setSession({ access_token, refresh_token }){
        client._calls.push({ setSession:access_token });
        if (access_token === 'bad') return { data:{}, error:{ message:'invalid token' } };
        // "tok-<e-posta>" jetonu o kişinin oturumunu açar; diğerleri ilk kullanıcıyı.
        const db = load(); const u = db.users.find(x => access_token === 'tok-' + x.email) || db.users[0];
        db.session = { user:{ id:u.id, email:u.email }, access_token };
        persist(db); emit('SIGNED_IN', db.session);
        return { data:{ session:db.session, user:db.session.user }, error:null };
      },
      async verifyOtp({ token_hash, type }){
        client._calls.push({ verifyOtp:token_hash, type });
        return this.setSession({ access_token: token_hash, refresh_token:'r' });
      },
      async updateUser({ password, email }, o){
        const db = load();
        const u = db.users.find(x => x.id === db.session?.user.id);
        if (u && password) u.password = password;
        // Gerçek sunucu gibi: yeni e-posta onay bağlantısına tıklanınca geçerli olur.
        if (email) client._calls.push({ emailChange:email, redirectTo:o && o.emailRedirectTo });
        persist(db);
        return { data:{ user: db.session?.user }, error:null };
      }
    },
    from(t){ return new Query(client, t); },
    async rpc(name, args){
      if (localStorage.getItem('__fakefail') === '2') return { data:null, error:{ message:'Failed to fetch' } };
      const db = load();
      const me = db.session?.user.id;
      // schema.sql 24. bölüm: mülk başına son `lim` mesaj (üyelik kuralıyla), eskiden yeniye.
      if (name === 'report_error'){
        const p = args.p || {};
        db.tables.client_errors.push({ id: db.tables.client_errors.length + 1, at: now(), user_id: me || null, route: p.route || '', message: p.message || '',
          stack: p.stack || '', kind: p.kind || 'error', platform: p.platform || '', version: p.version || '', agent: '' });
        persist(db);
        return { data: null, error: null };
      }
      if (name === 'recent_messages'){
        const mine = new Set(db.tables.memberships.filter(m => m.user_id === me).map(m => m.property_id));
        const out = [];
        for (const pid of args.pids || []){
          if (!mine.has(pid)) continue;
          out.push(...db.tables.messages.filter(m => m.property_id === pid && visible(db, 'messages', m, me)).sort((a, b) => (a.at < b.at ? 1 : -1)).slice(0, args.lim || 200));
        }
        return { data: out.sort((a, b) => (a.at < b.at ? -1 : 1)).map(r => JSON.parse(JSON.stringify(r))), error: null };
      }
      if (name === 'accept_invite'){
        // migration davet_kodlari: kod yok, kullanılmış, süresi dolmuş ya da başka e-postaya bağlı → hata değil NULL (tek biçimli ret).
        const inv = db.tables.invites.find(i => inviteNorm(i.code) === inviteNorm(args.invite_code));
        const prof = db.tables.profiles.find(p => p.id === me);
        if (!inv || inv.accepted_by || (inv.expires_at && new Date(inv.expires_at) < new Date()) || !emailOk(inv.email, db.session.user.email)) return { data:null, error:null };
        // Aynı hesap birden çok rol taşır: mülk sahibi de başka bir mülkte kiracı olabilir; kendi mülkünün davetini kullanamaz.
        if (inv.created_by === me || db.tables.properties.some(p => p.id === inv.property_id && p.owner_id === me)) return { data:null, error:{ message:'Kendi davetini kullanamazsın', code:'22023' } };
        if (!db.tables.memberships.some(m => m.property_id === inv.property_id && m.user_id === me))
          db.tables.memberships.push({ property_id:inv.property_id, user_id:me, role:'tenant', display_name:prof.name, phone:'', email:db.session.user.email });
        inv.accepted_by = me;
        db.tables.messages.push({ id:uuid(), property_id:inv.property_id, from_role:'system', by_user:null, body:prof.name + ' eve katıldı', at:now() });
        persist(db);
        return { data:inv.property_id, error:null };
      }
      if (name === 'admin_monthly' || name === 'admin_revenue_save'){
        // schema.sql (migration panel_aylik_veri): yalnız yönetici; 12 ay için hacimler, kartla ödeme, hukuki ücret, yeni kayıt, üyelik kaydı.
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const T = db.tables;
        T.admin_revenue_months = T.admin_revenue_months || [];
        if (name === 'admin_revenue_save'){
          const m = new Date().toISOString().slice(0, 7);
          T.admin_revenue_months = T.admin_revenue_months.filter(x => x.month !== m).concat([{ month:m, mrr:Number(args.mrr) || 0, payers:Number(args.payers) || 0 }]);
          persist(db); return { data:null, error:null };
        }
        const ok = (x) => ['approved','partial'].includes(x.status);
        const coll = (kinds, m) => (T.site_charges || []).filter(x => kinds.includes(x.kind) && x.month === m && ['paid','partial'].includes(x.status)).reduce((a, x) => a + Number(x.status === 'paid' ? x.amount : x.paid_amount || 0), 0);
        const rows = Array.from({ length: 12 }, (_, i) => {
          const m = args.y + '-' + String(i + 1).padStart(2, '0');
          const pay = (k) => T.payments.filter(x => (x.kind || 'kira') === k && ok(x) && x.month === m).reduce((a, x) => a + Number(x.amount || 0), 0);
          const card = T.payments.filter(x => x.method === 'pos' && ok(x) && x.month === m).reduce((a, x) => a + Number(x.amount || 0), 0)
            + (T.site_charges || []).filter(x => x.method === 'pos' && ['paid','partial'].includes(x.status) && x.month === m).reduce((a, x) => a + Number(x.status === 'paid' ? x.amount : x.paid_amount || 0), 0);
          const legal = (T.legal_requests || []).filter(x => x.paid_at && String(x.paid_at).slice(0, 7) === m).reduce((a, x) => a + Number(x.price || 0), 0);
          const r = T.admin_revenue_months.find(x => x.month === m);
          return { month:m, rent:pay('kira'), orgRent:coll(['kira','ciro'], m), aidat:pay('aidat'), siteAidat:coll(['aidat','yakit','demirbas','ozel'], m), card, legal,
                   signups:T.profiles.filter(p => String(p.created_at || '').slice(0, 7) === m).length, mrr: r ? r.mrr : null, payers: r ? r.payers : null };
        });
        return { data:rows, error:null };
      }
      if (name === 'admin_cost_save' || name === 'admin_cost_delete'){
        // schema.sql (migration panel_gelir_gider): yalnız yönetici; her işlem İşlem kaydı'na.
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const T = db.tables;
        if (name === 'admin_cost_delete'){
          const x = T.admin_costs.find(r => r.id === args.cid);
          if (!x) return { data:null, error:{ message:'Gider bulunamadı', code:'P0002' } };
          T.admin_costs = T.admin_costs.filter(r => r.id !== args.cid);
          T.admin_audit.push({ id:T.admin_audit.length + 1, admin_id:me, action:'cost.delete', target:x.id, detail:{ title:x.title }, at:now() });
          persist(db); return { data:null, error:null };
        }
        const p = args.p || {};
        if (!String(p.title || '').trim()) return { data:null, error:{ message:'Başlık yaz.', code:'22023' } };
        if (!(Number(p.amount) > 0)) return { data:null, error:{ message:'Tutar sıfırdan büyük olmalı.', code:'22023' } };
        const row = { title:String(p.title).trim(), category:p.category || 'diger', amount:Number(p.amount), currency:p.currency || 'TRY', vat_included:p.vat_included !== false,
          vat_rate:p.vat_rate === '' || p.vat_rate == null ? 20 : Number(p.vat_rate), recurrence:p.recurrence || 'once', start_on:p.start_on || now().slice(0, 10), end_on:p.end_on || null, note:p.note || '', updated_at:now() };
        let id = p.id;
        const x = id && T.admin_costs.find(r => r.id === id);
        if (x) Object.assign(x, row); else { id = uuid(); T.admin_costs.push({ id, ...row, created_by:me, created_at:now() }); }
        T.admin_audit.push({ id:T.admin_audit.length + 1, admin_id:me, action:x ? 'cost.update' : 'cost.create', target:id, detail:{ title:row.title, amount:row.amount, currency:row.currency }, at:now() });
        persist(db); return { data:id, error:null };
      }
      if (name === 'admin_send_email'){
        // schema.sql (migration panel_eposta): yalnız yönetici; kuyruğa admin_message, kayıt ve gerekirse "Son temas" notu.
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const p = args.p || {}, to = String(p.to || '').trim().toLowerCase();
        if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(to)) return { data:null, error:{ message:'Geçerli bir e-posta adresi yaz.', code:'22023' } };
        if (!String(p.subject || '').trim() || !String(p.body || '').trim()) return { data:null, error:{ message:'Konu ve mesaj yaz.', code:'22023' } };
        const id = uuid();
        db.tables.mail_outbox.push({ id:db.tables.mail_outbox.length + 1, kind:'admin_message', to_email:to, data:{ subject:p.subject, body:p.body }, created_at:now() });
        db.tables.admin_emails.push({ id, to_email:to, subject:p.subject, body:p.body, request_id:p.request_id || null, user_id:p.user_id || null, org_id:p.org_id || null, sent_by:me, created_at:now() });
        if (p.user_id || p.org_id) db.tables.customer_contacts.push({ id:uuid(), user_id:p.user_id || null, org_id:p.org_id || null, note:'E-posta gönderildi: ' + p.subject, created_by:me, created_at:now() });
        persist(db);
        return { data:id, error:null };
      }
      if (name === 'admin_set_cpi'){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        db.tables.cpi_rates = (db.tables.cpi_rates || []).filter(r => r.month !== args.m);
        if (args.rate != null) db.tables.cpi_rates.push({ month:args.m, avg12:Math.round(args.rate * 100) / 100, source:'manual', updated_at:now() });
        persist(db);
        return { data:null, error:null };
      }
      if (name === 'submit_lead'){
        const p = args.p || {};
        if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(p.email || '')) return { data:null, error:{ message:'Geçerli bir e-posta adresi yaz.' } };
        if (!p.consent) return { data:null, error:{ message:'Aydınlatma metnini onayla.' } };
        db.tables.support_requests = db.tables.support_requests || [];
        const id = uuid();
        db.tables.support_requests.push({ id, user_id:me || null, kind:'kurumsal', units: p.units ? Number(p.units) : null, name:p.name, email:p.email, phone:p.phone || '',
          message:p.message || '', company:p.company || '', source:'web', details:{ types:p.types || [], role:p.role || '', city:p.city || '', timeline:p.timeline || '' }, status:'open', created_at:now() });
        persist(db);
        return { data:id, error:null };
      }
      // Kurumlar: schema.sql 16. bölüm ile aynı kurallar (özet).
      if (/^(my_orgs|org_|accept_org_invite|admin_org|admin_add_property|investor_report_mail|site_bank_apply$|rent_bank_apply$)/.test(name)){
        const T = db.tables, A = args || {};
        const PERMS = ['org.settings','org.members','units.manage','residents.manage','charges.manage','payments.approve','expenses.manage','requests.manage','announce','documents.manage','reports.view'];
        const MODS = ['kira','aidat','gider_dagitim','duyuru','ciro_kira','ortak_gider','endeksleme','doluluk','onay_akisi','rapor','api','yatirimci'];
        const SECMOD = { site:['aidat','gider_dagitim','duyuru','rapor'], avm:['kira','ortak_gider','ciro_kira','doluluk','rapor'], depo:['kira','ortak_gider','endeksleme','rapor'], gyo:['kira','ortak_gider','endeksleme','doluluk','duyuru','rapor','yatirimci'] };
        const err = (message, code = '42501') => ({ data:null, error:{ message, code } });
        const ok = (data) => { persist(db); return { data, error:null }; };
        const adm = isAdmin(db, me);
        const mem = (oid, uid = me) => T.org_members.find(m => m.org_id === oid && m.user_id === uid);
        const master = (oid) => !!(mem(oid) || {}).is_master;
        const can = (oid, perm) => { const m = mem(oid), o = T.organizations.find(x => x.id === oid); if (!m || !o || o.status !== 'active') return false;
          return m.is_master || ((T.org_roles.find(r => r.id === m.role_id) || {}).perms || []).includes(perm); };
        const code = () => 'K' + Math.random().toString(16).slice(2, 9).toUpperCase().padEnd(7, '0');
        const pname = id => (T.profiles.find(p => p.id === id) || {}).name || '';
        const pmail = id => (db.users.find(u => u.id === id) || {}).email || '';
        const setMaster = (oid, uid) => { T.org_members.forEach(m => { if (m.org_id === oid && m.is_master && m.user_id !== uid) m.is_master = false; });
          // schema.sql → org_master_landlord: kiracı (eve kiracı olarak bağlı değilse) ve ekip (kimsenin ekibinde değilse) hesabı mülk sahibi olur.
          // portfoy_master_rol: site, GYO, AVM ve depo master'ı mülk sahibine çevrilmez.
          { const pr = T.profiles.find(x => x.id === uid), osec = (T.organizations.find(o => o.id === oid) || {}).sector;
            if (pr && !['site','avm','depo','gyo'].includes(osec) && ((pr.role === 'tenant' && !T.memberships.some(m => m.user_id === uid && m.role === 'tenant'))
                    || (pr.role === 'team' && !(T.team_members || []).some(m => m.member_id === uid)))) { pr.role = 'landlord'; pr.landlord_since = pr.landlord_since || now(); } }
          const m = mem(oid, uid); if (m) Object.assign(m, { is_master:true, role_id:null }); else T.org_members.push({ org_id:oid, user_id:uid, role_id:null, is_master:true, created_at:now() }); };
        if (name === 'investor_report_mail'){
          if (!can(A.oid, 'reports.view')) return err('Rapor yetkin yok');
          const o = T.organizations.find(x => x.id === A.oid);
          if (!o || !(o.modules || []).includes('yatirimci')) return err('Yatırımcı raporu bu kurumda kapalı');
          const u = db.users.find(x => x.id === me) || {};
          T.mail_outbox.push({ id:T.mail_outbox.length + 1, kind:'investor_report', to_email:u.email || '', data:{ ...(A.summary || {}), org:o.name, oid:o.id, period:A.period, uid:me }, created_at:now() });
          return ok(null);
        }
        if (name === 'my_orgs') return ok(T.org_members.filter(m => m.user_id === me).map(m => {
          const o = T.organizations.find(x => x.id === m.org_id), r = T.org_roles.find(x => x.id === m.role_id);
          return { id:o.id, name:o.name, sector:o.sector, modules:o.modules, status:o.status, units:o.units ?? null, report_currency:o.report_currency || 'USD', master:m.is_master,
                   role: r ? { id:r.id, name:r.name } : null, perms: m.is_master ? PERMS : (r ? r.perms : []) };
        }).sort((a, b) => a.name.localeCompare(b.name)));
        if (name === 'org_detail'){
          if (!mem(A.oid) && !adm) return err('Bu kurumda yetkin yok');
          const o = T.organizations.find(x => x.id === A.oid);
          return ok({ org:o, roles: T.org_roles.filter(r => r.org_id === A.oid).sort((a, b) => a.position - b.position).map(r => ({ id:r.id, name:r.name, perms:r.perms, count:T.org_members.filter(m => m.role_id === r.id).length })),
            members: T.org_members.filter(m => m.org_id === A.oid).map(m => ({ user_id:m.user_id, name:pname(m.user_id), email:pmail(m.user_id), role_id:m.role_id, master:m.is_master, since:m.created_at }))
              .sort((a, b) => (b.master - a.master) || a.name.localeCompare(b.name)),
            invites: (adm || can(A.oid, 'org.members')) ? T.org_invites.filter(i => i.org_id === A.oid && !i.accepted_by).map(i => ({ code:i.code, role_id:i.role_id, master:i.master, email:i.email, expires_at:i.expires_at })) : [] });
        }
        if (name === 'rent_bank_apply'){   // migration ekstre_kira
          const pr = T.properties.find(x => x.id === A.pid);
          const mrole = (T.memberships.find(m => m.property_id === A.pid && m.user_id === me) || {}).role;
          if (!pr || !(pr.owner_id === me || mrole === 'agent')) return err('Bu işlem için yetkin yok');
          const n = (A.months || []).length;
          if (!n) return err('Eşleşen ay yok', '22023');
          if (A.amounts.reduce((s, x) => s + Number(x), 0) > Number(A.amount) + 0.005) return err('Dağıtılan tutar ödemeyi aşıyor', '22023');
          T.rent_bank_txns = T.rent_bank_txns || [];
          if (T.rent_bank_txns.some(x => x.owner_id === pr.owner_id && x.fp === A.fp)) return ok(false);
          for (let i = 0; i < n; i++){
            const cur = T.payments.find(x => x.property_id === A.pid && x.month === A.months[i] && (x.kind || 'kira') === A.kinds[i]);
            if (cur && cur.status === 'approved') return err('Bu ay zaten onaylanmış', '22023');
          }
          T.rent_bank_txns.push({ id: uuid(), owner_id: pr.owner_id, property_id: A.pid, fp: A.fp, txn_date: A.txn_date, amount: A.amount, bank: A.bank || '', refs: A.months.map((m, i) => A.kinds[i] + ':' + m), created_at: now() });
          for (let i = 0; i < n; i++){
            let cur = T.payments.find(x => x.property_id === A.pid && x.month === A.months[i] && (x.kind || 'kira') === A.kinds[i]);
            const base = cur && cur.status === 'partial' ? Number(cur.amount) || 0 : 0;
            if (!cur){ cur = { property_id: A.pid, month: A.months[i], kind: A.kinds[i], receipt_name: '' }; T.payments.push(cur); }
            Object.assign(cur, { status: A.complete[i] ? 'approved' : 'partial', amount: base + Number(A.amounts[i]), paid_on: A.txn_date, method: 'havale',
              approved_at: A.complete[i] ? now() : null, reject_reason: null, updated_at: now() });
          }
          return ok(true);
        }
        if (name === 'site_bank_apply'){   // migration ekstre_eslestirme
          if (!can(A.oid, 'payments.approve')) return err('Bu işlem için yetkin yok');
          const ids = A.charge_ids || [], amts = A.amounts || [];
          if (!ids.length || ids.length !== amts.length) return err('Eşleşen tahakkuk yok', '22023');
          if (amts.reduce((s, x) => s + Number(x), 0) > Number(A.amount) + 0.005) return err('Dağıtılan tutar ödemeyi aşıyor', '22023');
          T.site_bank_txns = T.site_bank_txns || [];
          if (T.site_bank_txns.some(x => x.org_id === A.oid && x.fp === A.fp)) return ok(false);
          const list = ids.map(id => T.site_charges.find(c => c.id === id && c.org_id === A.oid));
          if (list.some(c => !c || !['open','partial','rejected','review'].includes(c.status))) return err('Tahakkuk bulunamadı ya da zaten ödenmiş', '22023');
          T.site_bank_txns.push({ id: uuid(), org_id: A.oid, fp: A.fp, txn_date: A.txn_date, amount: A.amount, bank: A.bank || '', charge_ids: ids, created_at: now() });
          list.forEach((c, i) => { const paid = (c.status === 'partial' ? Number(c.paid_amount) || 0 : 0) + Number(amts[i]);
            Object.assign(c, { status: paid >= Number(c.amount) ? 'paid' : 'partial', paid_amount: paid, paid_on: A.txn_date, method: 'havale', reject_reason: null }); });
          return ok(true);
        }
        if (name === 'org_bank_save'){   // migration havale_bilgileri
          if (!can(A.oid, 'org.settings')) return err('Bu işlem için yetkin yok');
          const i = String(A.iban || '').replace(/\s+/g, '').toUpperCase();
          if (i && !/^TR\d{24}$/.test(i)) return err('IBAN geçersiz: TR ile başlayan 26 karakter olmalı', '22023');
          const o = T.organizations.find(x => x.id === A.oid); o.bank_iban = i || null; o.bank_holder = String(A.holder || '').trim() || null;
          return ok(null);
        }
        if (name === 'org_role_save'){
          if (!(master(A.oid) && can(A.oid, 'org.members')) && !adm) return err('Rolleri yalnızca master yönetici düzenler');
          const nm = String(A.nm || '').trim();
          if (!nm) return err('Rol adını yaz', '22023');
          if ((A.perms || []).some(x => !PERMS.includes(x))) return err('Geçersiz yetki', '22023');
          if (T.org_roles.some(r => r.org_id === A.oid && r.name.toLowerCase() === nm.toLowerCase() && r.id !== A.rid)) return err('Bu adla bir rol var', '23505');
          const perms = [...new Set(A.perms || [])].sort();
          if (A.rid){ const r = T.org_roles.find(x => x.id === A.rid && x.org_id === A.oid); if (!r) return err('Rol bulunamadı', 'P0002'); Object.assign(r, { name:nm, perms }); return ok(r.id); }
          const id = uuid(); T.org_roles.push({ id, org_id:A.oid, name:nm, perms, position:T.org_roles.filter(r => r.org_id === A.oid).length + 1 }); return ok(id);
        }
        if (name === 'org_role_delete'){
          const r = T.org_roles.find(x => x.id === A.rid); if (!r) return err('Rol bulunamadı', 'P0002');
          if (!(master(r.org_id) && can(r.org_id, 'org.members')) && !adm) return err('Rolleri yalnızca master yönetici düzenler');
          T.org_roles = T.org_roles.filter(x => x.id !== A.rid); T.org_members.forEach(m => { if (m.role_id === A.rid) m.role_id = null; }); return ok(null);
        }
        if (name === 'org_invite_create'){
          if (!can(A.oid, 'org.members') && !adm) return err('Yönetici davet etme yetkin yok');
          if (A.rid && !T.org_roles.some(r => r.id === A.rid && r.org_id === A.oid)) return err('Rol bu kuruma ait değil', '22023');
          const c = code(); T.org_invites.push({ code:c, org_id:A.oid, role_id:A.rid || null, master:false, email:A.mail || '', expires_at:new Date(Date.now() + 14 * 864e5).toISOString(), accepted_by:null }); return ok(c);
        }
        if (name === 'org_invite_delete'){ const i = T.org_invites.find(x => x.code === A.c); if (i && !can(i.org_id, 'org.members') && !adm) return err('Yetki yok'); T.org_invites = T.org_invites.filter(x => x.code !== A.c); return ok(null); }
        if (name === 'accept_org_invite'){
          const i = T.org_invites.find(x => inviteNorm(x.code) === inviteNorm(A.invite_code));
          if (!i || (i.accepted_by && i.accepted_by !== me) || (i.expires_at && new Date(i.expires_at) < new Date()) || !emailOk(i.email, db.session.user.email)) return { data:null, error:null };
          if (i.master) setMaster(i.org_id, me);
          else { const m = mem(i.org_id); if (m){ if (!m.is_master) m.role_id = i.role_id; } else T.org_members.push({ org_id:i.org_id, user_id:me, role_id:i.role_id, is_master:false, created_at:now() }); }
          i.accepted_by = me; return ok(i.org_id);
        }
        if (name === 'org_member_set'){
          if (!can(A.oid, 'org.members') && !adm) return err('Yönetici düzenleme yetkin yok');
          const m = mem(A.oid, A.member); if (!m) return err('Bu kişi kurumda değil', 'P0002');
          if (m.is_master) return err('Master yöneticinin rolü değiştirilemez', '22023');
          m.role_id = A.rid || null; return ok(null);
        }
        if (name === 'org_member_remove'){
          if (A.member !== me && !can(A.oid, 'org.members') && !adm) return err('Yönetici çıkarma yetkin yok');
          if ((mem(A.oid, A.member) || {}).is_master) return err('Master yönetici çıkarılamaz; önce master yetkisini devret', '22023');
          T.org_members = T.org_members.filter(m => !(m.org_id === A.oid && m.user_id === A.member)); return ok(null);
        }
        if (name === 'org_transfer_master'){
          if (!master(A.oid) && !adm) return err('Yalnızca master yönetici devredebilir');
          if (!mem(A.oid, A.member)) return err('Bu kişi kurumda değil', 'P0002');
          setMaster(A.oid, A.member); return ok(null);
        }
        if (!adm) return err('Yönetici yetkisi gerekli');
        const audit = (action, target, detail) => T.admin_audit.push({ id:T.admin_audit.length + 1, admin_id:me, action, target, detail:detail || {}, at:now() });
        if (name === 'admin_orgs') return ok(T.organizations.slice().reverse().map(o => {
          const mm = T.org_members.find(m => m.org_id === o.id && m.is_master), inv = T.org_invites.find(i => i.org_id === o.id && i.master && !i.accepted_by);
          return Object.assign({}, o, { members:T.org_members.filter(m => m.org_id === o.id).length, unit_count:T.properties.filter(p => p.org_id === o.id).length,
            master: mm ? { id:mm.user_id, name:pname(mm.user_id), email:pmail(mm.user_id) } : null, master_invite: inv ? inv.code : null,
            // migration kurumsal_odeme_kurum: kalıcı açıklama kodu ve son ödeme isteği.
            pay_code: o.pay_code || (o.pay_code = 'K' + String(o.id).replace(/[^0-9a-z]/gi, '').slice(-5).toUpperCase()), auto_pay: !!o.auto_pay,
            last_pay: (() => { const c = (T.corp_payments || []).filter(x => x.org_id === o.id && x.status !== 'cancelled').slice(-1)[0];
              return c ? { id:c.id, ref:c.ref, status:c.status, amount:c.amount, period:c.period, due_on:c.due_on, created_at:c.created_at, paid_at:c.paid_at, receipt:!!c.receipt } : null; })() });
        }));
        if (name === 'admin_org_save'){
          const p = A.p || {};
          if (!['site','avm','gyo','depo','emlak','family','diger'].includes(p.sector)) return err('Sektör seç', '22023');
          if (String(p.name || '').trim().length < 2) return err('Kurum adını yaz', '22023');
          const mods = p.modules ? [...new Set(p.modules)].sort() : (SECMOD[p.sector] || ['kira','rapor']);
          if (mods.some(x => !MODS.includes(x))) return err('Geçersiz modül', '22023');
          const fields = { name:String(p.name).trim(), sector:p.sector, modules:mods, units:p.units ? Number(p.units) : null, contract_until:p.contract_until || null, billing:p.billing || {}, note:p.note || '', report_currency:p.report_currency === 'EUR' ? 'EUR' : 'USD' };
          if (!p.id){
            const id = uuid();
            T.organizations.push(Object.assign({ id, status:p.status || 'active', lead_id:p.lead_id || null, created_at:now() }, fields));
            const site = p.sector === 'site';
            [[site ? 'Muhasebe' : 'Muhasebe ve finans', ['charges.manage','payments.approve','expenses.manage','reports.view']],
             [site ? 'Teknik ekip' : 'Operasyon ve teknik', ['requests.manage','documents.manage','units.manage']],
             [site ? 'Güvenlik ve resepsiyon' : 'Kiracı ilişkileri', ['requests.manage','announce','residents.manage']],
             [site ? 'Yönetim kurulu' : 'Salt okunur', ['reports.view']]].forEach(([n, pp], i) => T.org_roles.push({ id:uuid(), org_id:id, name:n, perms:pp, position:i + 1 }));
            if (p.lead_id){ const l = (T.support_requests || []).find(r => r.id === p.lead_id); if (l) l.status = 'done'; }
            audit('org.create', id, { name:fields.name, sector:p.sector });
            return ok(id);
          }
          const o = T.organizations.find(x => x.id === p.id); if (!o) return err('Kurum bulunamadı', 'P0002');
          Object.assign(o, fields, { status:p.status || o.status }); audit('org.update', o.id, { name:o.name }); return ok(o.id);
        }
        if (name === 'admin_org_delete'){
          // schema.sql → admin_org_delete ile aynı kural: yalnız askıdaki kurum; mülkler kalır (org_id boşalır).
          const o = T.organizations.find(x => x.id === A.oid); if (!o) return err('Kurum bulunamadı', 'P0002');
          if (o.status !== 'paused') return err('Önce kurumu askıya al, sonra sil', '22023');
          const props = T.properties.filter(p => p.org_id === o.id), mem = (T.org_members || []).filter(x => x.org_id === o.id);
          audit('org.delete', o.id, { name:o.name, sector:o.sector, members:mem.length, properties:props.length });
          props.forEach(p => { p.org_id = null; });
          T.organizations = T.organizations.filter(x => x.id !== o.id);
          ['org_members','org_roles','org_invites'].forEach(k => { if (T[k]) T[k] = T[k].filter(x => x.org_id !== o.id); });
          return ok(null);
        }
        if (name === 'admin_add_property'){
          // schema.sql §20 admin_add_property ile aynı kural (sınır aşılabilir, "over" bildirilir).
          const prof = T.profiles.find(x => x.id === A.owner_uid);
          if (!prof) return err('Hesap bulunamadı', 'P0002');
          if (prof.role !== 'landlord') return err('Bu hesap mülk sahibi hesabı değil', '22023');
          const q = A.p || {};
          if (String(q.name || '').trim().length < 2) return err('Mülk adını yaz', '22023');
          const mm = T.org_members.find(m => m.user_id === A.owner_uid && m.is_master);
          const org = mm ? T.organizations.find(o => o.id === mm.org_id && o.status === 'active') : null;
          const sd = q.start_date || today();
          const row = defaults('properties', { owner_id:A.owner_uid, name:String(q.name).trim(), addr:q.addr || '', prop_type:q.prop_type || 'Konut', rent:Number(q.rent || 0), due_day:Number(q.due_day || 1),
            deposit:Number(q.deposit || 0), start_date:sd, contract_end:q.contract_end || sd, org_id: org ? org.id : null }, db);
          T.properties.push(row); afterInsert('properties', row, db);
          const n = org ? T.properties.filter(x => x.org_id === org.id || x.owner_id === A.owner_uid).length : T.properties.filter(x => x.owner_id === A.owner_uid).length;
          const lim = org ? (org.units ?? null) : null;
          audit('property.add', row.id, { owner:A.owner_uid, name:row.name });
          return ok({ id:row.id, count:n, limit:lim, over: lim != null && n > lim });
        }
        if (name === 'admin_org_set_master'){
          const mail = String(A.mail || '').trim().toLowerCase();
          if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(mail)) return err('Geçerli bir e-posta adresi yaz.', '22023');
          const u = db.users.find(x => x.email.toLowerCase() === mail);
          if (u){
            const pr = T.profiles.find(x => x.id === u.id) || {};
            if (pr.role === 'team' && (T.team_members || []).some(m => m.member_id === u.id)) return err('Bu hesap başka bir mülk sahibinin ekibinde; kurum yöneticisi için mülk sahibi hesabı gerekir.', '22023');
            if (pr.role === 'tenant' && T.memberships.some(m => m.user_id === u.id && m.role === 'tenant')) return err('Bu hesap bir eve kiracı olarak bağlı; kurum yöneticisi için mülk sahibi hesabı gerekir.', '22023');
            setMaster(A.oid, u.id); audit('org.master', A.oid, { email:mail }); return ok({ status:'set', user:u.id });
          }
          T.org_invites = T.org_invites.filter(i => !(i.org_id === A.oid && i.master && !i.accepted_by));
          const c = code(); T.org_invites.push({ code:c, org_id:A.oid, role_id:null, master:true, email:mail, expires_at:new Date(Date.now() + 14 * 864e5).toISOString(), accepted_by:null });
          audit('org.master_invite', A.oid, { email:mail }); return ok({ status:'invited', code:c });
        }
      }
      if (name === 'my_site_units'){
        const T = db.tables, by = {};
        siteLinks(db, me).forEach(l => { by[l.unit_id] = by[l.unit_id] === 'malik' || l.role === 'malik' ? 'malik' : 'kiraci'; });
        return { data: Object.keys(by).map(id => {
          const u = T.site_units.find(x => x.id === id) || {}, o = (T.organizations || []).find(x => x.id === u.org_id) || {};
          const prop = T.properties.find(p => p.site_unit_id === id && (p.owner_id === me || T.memberships.some(m => m.property_id === p.id && m.user_id === me)));
          // Sunucudaki site_payer: seçilen rolde hesabı bağlı kimse yoksa (diğerinde varsa) diğer rol öder.
          const roles = new Set([...T.site_residents.filter(r => r.unit_id === id && r.user_id).map(r => r.role),
            ...T.properties.filter(p => p.site_unit_id === id && T.memberships.some(m => m.property_id === p.id && m.role === 'tenant')).map(() => 'kiraci')]);
          const payer = u.payer || 'kiraci', eff = roles.has(payer) || !roles.size ? payer : (payer === 'kiraci' ? 'malik' : 'kiraci');
          return { unit_id:u.id, org_id:o.id, org:o.name, sector:o.sector, block:u.block || '', no:u.no, area:u.area ?? null, aidat:u.aidat ?? null, payer, role:by[id],
                   payer_effective:eff, pays: eff === by[id],
                   rent:u.rent ?? null, currency:u.currency || 'TRY', turnover_rate:u.turnover_rate ?? null, lease_start:u.lease_start || null, lease_end:u.lease_end || null, property_id: prop ? prop.id : null,
                   bank_iban:o.bank_iban || null, bank_holder:o.bank_holder || o.name, pay_code:u.pay_code || null,
                   deposit: u.deposit_amount == null ? null : { amount:u.deposit_amount, currency:u.deposit_currency || 'TRY', kind:u.deposit_kind || 'nakit', on:u.deposit_on || null,
                     bank:u.deposit_bank || '', until:u.deposit_until || null, returned_on:u.deposit_returned_on || null, returned:u.deposit_returned ?? null, cut_reason:u.deposit_cut_reason || '' } };
        }), error:null };
      }
      if (name === 'link_site_unit'){
        const T = db.tables, p = T.properties.find(x => x.id === args.pid);
        if (!p || p.owner_id !== me) return { data:null, error:{ message:'Yalnızca mülk sahibi bağlayabilir', code:'42501' } };
        if (args.unit && !T.site_residents.some(r => r.unit_id === args.unit && r.user_id === me && r.role === 'malik')) return { data:null, error:{ message:'Bu dairenin maliki olarak kayıtlı değilsin', code:'42501' } };
        p.site_unit_id = args.unit || null; persist(db);
        return { data:null, error:null };
      }
      if (name === 'site_cash_summary'){
        // schema.sql (migration duzenli_gider_seffaflik): yönetim her zaman; sakin yalnız yönetim paylaştıysa.
        const T = db.tables, oid = args.oid, m = args.m;
        const c = (T.site_cash || []).find(x => x.org_id === oid);
        const staff = (T.org_members || []).some(x => x.org_id === oid && x.user_id === me);
        const resident = siteLinks(db, me).some(x => x.org_id === oid);
        if (!staff && !(resident && c && c.share_summary)) return { data:null, error:{ message:'Kasa özeti paylaşılmıyor', code:'42501' } };
        const start = c && c.opening_on ? String(c.opening_on).slice(0, 10) : '0000-00-00', d0 = m + '-01';
        const next = (() => { const [y, mo] = m.split('-').map(Number); return new Date(Date.UTC(y, mo, 1)).toISOString().slice(0, 10); })();
        const last = (mm) => { const [y, mo] = mm.split('-').map(Number); return new Date(Date.UTC(y, mo, 0)).toISOString().slice(0, 10); };
        const col = (T.site_charges || []).filter(x => x.org_id === oid && ['aidat','yakit','demirbas','ozel'].includes(x.kind) && ['paid','partial'].includes(x.status))
          .map(x => ({ day: x.paid_on ? String(x.paid_on).slice(0, 10) : last(x.month), v: x.status === 'paid' ? Number(x.amount) : Number(x.paid_amount) || 0 }));
        const ex = (T.site_expenses || []).filter(x => x.org_id === oid).map(x => ({ day: String(x.spent_on).slice(0, 10), v: Number(x.amount), cat: x.cat, x }));
        const sum = (l, f) => l.filter(f).reduce((a, x) => a + x.v, 0);
        const carry = (Number(c?.opening) || 0) + sum(col, x => x.day >= start && x.day < d0) - sum(ex, x => x.day >= start && x.day < d0);
        const inM = x => x.day >= start && x.day >= d0 && x.day < next;
        const income = sum(col, inM), spent = sum(ex, inM);
        const byCat = Object.entries(ex.filter(inM).reduce((a, x) => { a[x.cat] = (a[x.cat] || 0) + x.v; return a; }, {})).map(([cat, total]) => ({ cat, total })).sort((a, b) => b.total - a.total);
        const receipts = staff || (c && c.share_receipts) ? ex.filter(x => inM(x) && x.x.receipt_path).map(x => ({ cat:x.cat, amount:x.v, day:x.day, name:x.x.receipt_name, path:x.x.receipt_path })) : null;
        return { data:{ month:m, carry, income, spent, left: carry + income - spent, byCat, receipts }, error:null };
      }
      if (name === 'site_linked_tenants'){
        const T = db.tables;
        return { data: T.properties.filter(p => p.site_unit_id && (T.site_units.find(u => u.id === p.site_unit_id) || {}).org_id === args.oid)
          .flatMap(p => T.memberships.filter(m => m.property_id === p.id && m.role === 'tenant').map(m => ({ unit_id:p.site_unit_id, name:m.display_name }))), error:null };
      }
      // Kira geçmişi belgesi (migration kira_gecmisi_belgesi ile aynı kural).
      if (name === 'create_rent_certificate'){
        const T = db.tables, p = T.properties.find(x => x.id === args.pid);
        if (!p || roleIn(db, me, args.pid) !== 'tenant') return { data:null, error:{ message:'Yalnız mülkün kiracısı belge alabilir', code:'42501' } };
        if (args.from_month > args.to_month) return { data:null, error:{ message:'Dönem geçersiz', code:'22023' } };
        const onTime = (r) => !!r.paid_on && r.paid_on <= dueIso(r.month, p.due_day);   // public.due_in: gün o ayda yoksa ay sonu
        const rows = T.payments.filter(y => y.property_id === p.id && (y.kind || 'kira') === 'kira' && y.status === 'approved' && y.month >= args.from_month && y.month <= args.to_month)
          .sort((a, b) => a.month.localeCompare(b.month)).map(y => ({ month:y.month, amount:Number(y.amount), paid_on:y.paid_on || null, on_time:onTime(y) }));
        const pr = T.profiles.find(x => x.id === me) || {}, lp = T.profiles.find(x => x.id === p.owner_id) || {};
        const short = (n) => { const w = String(n || '').trim().split(/\s+/); return w.length > 1 ? w.slice(0, -1).join(' ') + ' ' + w[w.length - 1][0] + '.' : w[0] || ''; };
        const data = { tenant:pr.name, property:p.name, addr:p.addr, landlord:short(lp.name), from:args.from_month, to:args.to_month, rows,
          months:rows.length, on_time:rows.filter(r => r.on_time).length, total:rows.reduce((a, r) => a + r.amount, 0), issued_at:now() };
        const code = Math.random().toString(16).slice(2, 12).toUpperCase().padEnd(10, '0');
        T.rent_certificates.push({ code, property_id:p.id, tenant_id:me, from_month:args.from_month, to_month:args.to_month, data, created_at:now() });
        persist(db);
        return { data:{ code, data }, error:null };
      }
      if (name === 'verify_rent_certificate'){
        const r = db.tables.rent_certificates.find(x => x.code === String(args.cert || '').trim().toUpperCase());
        return { data: r ? Object.assign({}, r.data, { code:r.code }) : null, error:null };
      }
      // Genel kurul ve yoklama (migration genel_kurul_yoklama ile aynı kural).
      if (name === 'site_meeting_reply' || name === 'site_poll_vote'){
        const T = db.tables, links = siteLinks(db, me).filter(l => l.unit_id === args.unit);
        const role = links.some(l => l.role === 'malik') ? 'malik' : links.length ? 'kiraci' : null;
        if (name === 'site_meeting_reply'){
          const m = T.site_meetings.find(x => x.id === args.mid);
          if (!m) return { data:null, error:{ message:'Toplantı bulunamadı', code:'P0002' } };
          if (!role) return { data:null, error:{ message:'Yalnız dairenin sakini yanıt verebilir', code:'42501' } };
          if (args.answer === 'vekalet' && role !== 'malik') return { data:null, error:{ message:'Vekâlet yalnız malik içindir', code:'22023' } };
          if (m.status !== 'cagrildi') return { data:null, error:{ message:'Toplantı kapandı', code:'22023' } };
          if (args.answer === 'vekalet' && String(args.proxy || '').trim().length < 2) return { data:null, error:{ message:'Vekilin adını yaz', code:'22023' } };
          T.site_meeting_replies = T.site_meeting_replies.filter(x => !(x.meeting_id === m.id && x.unit_id === args.unit && (x.role || 'malik') === role));
          T.site_meeting_replies.push({ meeting_id:m.id, unit_id:args.unit, org_id:m.org_id, user_id:me, role, answer:args.answer, proxy_name: args.answer === 'vekalet' ? String(args.proxy).trim() : '', updated_at:now() });
        } else {
          const p = T.site_polls.find(x => x.id === args.pid);
          if (!p) return { data:null, error:{ message:'Yoklama bulunamadı', code:'P0002' } };
          if (!role || (p.voters === 'malik' && role !== 'malik')) return { data:null, error:{ message:'Bu daire adına oy veremezsin', code:'42501' } };
          if (Date.now() >= Date.parse(p.ends_at)) return { data:null, error:{ message:'Yoklama bitti', code:'22023' } };
          if (!(args.choice >= 0 && args.choice < p.options.length)) return { data:null, error:{ message:'Seçenek geçersiz', code:'22023' } };
          T.site_votes = T.site_votes.filter(x => !(x.poll_id === p.id && x.unit_id === args.unit));
          T.site_votes.push({ poll_id:p.id, unit_id:args.unit, org_id:p.org_id, user_id:me, choice:args.choice, updated_at:now() });
        }
        persist(db);
        return { data:null, error:null };
      }
      if (name === 'site_project_vote_open' || name === 'site_project_vote_close' || name === 'site_project_vote_sync'){
        // site_proje_oylama_maliyet: oylamaya sun / erken bitir / süresi dolanları uygula.
        const T = db.tables, mgr = (oid) => (T.org_members || []).some(m => m.org_id === oid && m.user_id === me && m.is_master);
        const post = (p, status, body) => { T.site_project_updates.push({ id:uuid(), project_id:p.id, org_id:p.org_id, body, status, progress:null, photos:[], created_by:p.created_by, created_at:now() }); const was = p.status; p.status = status; p.updated_at = now(); if (status === 'onay' && was !== 'onay' && p.kind !== 'proje') projectApproved(db, p); };
        const closeVote = (p) => {
          if (p.status !== 'oylama' || !p.poll_id) return false;
          const units = T.site_units.filter(u => u.org_id === p.org_id), sh = id => Number((units.find(u => u.id === id) || {}).share) || 0;
          const votes = T.site_votes.filter(v => v.poll_id === p.poll_id), total = units.reduce((a, u) => a + (Number(u.share) || 0), 0);
          const yes = votes.filter(v => v.choice === 0).reduce((a, v) => a + sh(v.unit_id), 0), no = votes.filter(v => v.choice === 1).reduce((a, v) => a + sh(v.unit_id), 0);
          const ok = total > 0 && (p.approve_pct === 50 ? yes * 100 > 50 * total : yes * 100 >= p.approve_pct * total);
          const r1 = x => Math.round(x * 10) / 10;
          post(p, ok ? 'onay' : 'red', 'Oylama sonuçlandı: ' + (p.kind === 'isletme' ? 'işletme projesi' : p.kind === 'ek' ? 'ek ödenek' : 'proje') + (ok ? ' onaylandı' : ' onaylanmadı') + '. Kabul %' + r1(yes * 100 / total) + ', ret %' + r1(no * 100 / total) + ' (arsa payına göre); ' + votes.length + ' / ' + units.length + ' daire katıldı.');
          return true;
        };
        if (name === 'site_project_vote_open'){
          const p = T.site_projects.find(x => x.id === args.pid);
          if (!p) return { data:null, error:{ message:'Proje bulunamadı', code:'P0002' } };
          if (!mgr(p.org_id)) return { data:null, error:{ message:'Yetkin yok', code:'42501' } };
          if (!['acildi','teklif','red'].includes(p.status)) return { data:null, error:{ message:'Proje bu aşamada oylamaya sunulamaz', code:'22023' } };
          if (p.kind !== 'proje' && !(Number(p.budget) > 0)) return { data:null, error:{ message:'Önce gider kalemlerini ve tutarlarını gir', code:'22023' } };
          const poll = { id:uuid(), org_id:p.org_id, meeting_id:null, question:((p.kind === 'isletme' ? 'İşletme projesi onaylansın mı: ' : p.kind === 'ek' ? 'Ek ödenek onaylansın mı: ' : 'Proje yapılsın mı: ') + p.title).slice(0, 300), options:['Kabul','Ret'], weighted:true, voters:args.voters || 'malik',
            ends_at:new Date(Date.now() + (args.days || 5) * 864e5).toISOString(), created_by:me, created_at:now() };
          T.site_polls.push(poll); p.poll_id = poll.id; p.approve_pct = args.pct || 50;
          post(p, 'oylama', 'Oylamaya sunuldu: kabul için tüm arsa payının ' + (p.approve_pct === 50 ? '%50\'sinden fazlası' : '%' + p.approve_pct + ' ve üzeri') + ' gerekir; süre ' + (args.days || 5) + ' gün.');
          persist(db); return { data:poll.id, error:null };
        }
        if (name === 'site_project_vote_close'){
          const p = T.site_projects.find(x => x.id === args.pid);
          if (!p) return { data:null, error:{ message:'Proje bulunamadı', code:'P0002' } };
          if (!mgr(p.org_id)) return { data:null, error:{ message:'Yetkin yok', code:'42501' } };
          closeVote(p); persist(db); return { data:null, error:null };
        }
        let n = 0;
        T.site_projects.filter(p => p.org_id === args.oid && p.status === 'oylama').forEach(p => {
          const poll = T.site_polls.find(x => x.id === p.poll_id);
          if (poll && Date.parse(poll.ends_at) <= Date.now() && closeVote(p)) n++;
        });
        persist(db); return { data:n, error:null };
      }
      if (name === 'site_poll_results'){
        const T = db.tables, p = T.site_polls.find(x => x.id === args.pid);
        if (!p) return { data:null, error:null };
        const units = T.site_units.filter(u => u.org_id === p.org_id), share = (id) => Number((units.find(u => u.id === id) || {}).share) || 0;
        const votes = T.site_votes.filter(v => v.poll_id === p.id);
        return { data:{ units:units.length, share:units.reduce((a, u) => a + (Number(u.share) || 0), 0), voted:votes.length,
          voted_share:votes.reduce((a, v) => a + share(v.unit_id), 0), closed: Date.now() >= Date.parse(p.ends_at),
          options:p.options.map((label, i) => { const vs = votes.filter(v => v.choice === i); return { label, count:vs.length, share:vs.reduce((a, v) => a + share(v.unit_id), 0) }; }) }, error:null };
      }
      if (name === 'signup_code_ok') return { data: signupCodeOk(db, args.invite_code), error:null };
      if (name === 'add_landlord_role'){
        const p = db.tables.profiles.find(x => x.id === me);
        if (!p) return { data:null, error:{ message:'Oturum açılmamış', code:'42501' } };
        if (p.role === 'team' && (db.tables.team_members || []).some(m => m.member_id === p.id)) return { data:null, error:{ message:'Ekip hesabı mülk sahibi hesabına dönüştürülemez', code:'22023' } };
        if (p.role !== 'landlord'){ p.role = 'landlord'; p.landlord_since = p.landlord_since || now(); persist(db); }
        return { data:'landlord', error:null };
      }
      if (name === 'invite_preview'){
        // migration davet_kodlari: geçerli koddan başka bir şey dönmez (kullanılmış / süresi dolmuş kod → NULL); e-posta bilgisi yok, yalnız bağlı mı.
        const i = db.tables.invites.find(x => inviteNorm(x.code) === inviteNorm(args.invite_code));
        if (!i || i.accepted_by || (i.expires_at && new Date(i.expires_at) < new Date())) return { data:null, error:null };
        const p = db.tables.properties.find(x => x.id === i.property_id) || {}, o = db.tables.profiles.find(x => x.id === i.created_by) || {};
        return { data:{ role:i.role || 'tenant', scope:i.scope, owner:o.name, property:p.name, valid:true, email_bound:!!String(i.email || '').trim(),
          invitee:{ name:i.name || '', email:i.email || '', phone:i.phone || '' } }, error:null };   // davet_bilgi_dolu
      }
      if (name === 'org_invite_info'){
        const i = (db.tables.org_invites || []).find(x => inviteNorm(x.code) === inviteNorm(args.invite_code));
        if (!i || i.accepted_by || (i.expires_at && new Date(i.expires_at) < new Date())) return { data:null, error:null };
        const o = (db.tables.organizations || []).find(x => x.id === i.org_id) || {};
        return { data:{ org:o.name, sector:o.sector, master:!!i.master, invitee:{ email:i.email || '' } }, error:null };
      }
      if (name === 'site_invite_info'){
        const T = db.tables, r = T.site_residents.find(x => inviteNorm(x.code) === inviteNorm(args.invite_code));
        if (!r || r.user_id) return { data:null, error:null };
        const u = T.site_units.find(x => x.id === r.unit_id) || {}, o = (T.organizations || []).find(x => x.id === r.org_id) || {};
        const unit = o.sector === 'site' ? (u.block ? u.block + (/(^|\s)(blok|bloğu|block)$/i.test(u.block) ? ' ' : ' Blok ') : '') + (/^\d/.test(String(u.no)) ? 'No ' : '') + u.no : (u.block ? u.block + ' · ' : '') + u.no;
        // migration davet_kodlari: ad maskeli (mask_name), telefon ve e-posta yok.
        return { data:{ org:o.name, sector:o.sector, unit, role:r.role, name:maskName(r.name), email_bound:!!String(r.email || '').trim(), used:false,
          invitee:{ name:r.name || '', email:r.email || '', phone:r.phone || '' } }, error:null };   // davet_bilgi_dolu
      }
      if (name === 'accept_site_invite'){
        const r = db.tables.site_residents.find(x => inviteNorm(x.code) === inviteNorm(args.invite_code));
        if (r && r.user_id === me) return { data:r.unit_id, error:null };
        if (!r || r.user_id || !emailOk(r.email, db.session.user.email)) return { data:null, error:null };
        r.user_id = me; persist(db);
        return { data:r.unit_id, error:null };
      }
      // migration davet_kodlari: sakinin davet kodu yalnız "Malik ve kiracılar" yetkisine (kurum yöneticisi master'ı ya da yetkili rol).
      if (name === 'site_resident_code'){
        const T = db.tables, r = T.site_residents.find(x => x.id === args.p_resident);
        if (!r) return { data:null, error:{ message:'Kişi bulunamadı', code:'P0002' } };
        const m = (T.org_members || []).find(x => x.org_id === r.org_id && x.user_id === me);
        const role = m && !m.is_master ? (T.org_roles || []).find(x => x.id === m.role_id) : null;
        if (!m || (!m.is_master && !(role && (role.perms || []).includes('residents.manage')))) return { data:null, error:{ message:'Davet yetkin yok', code:'42501' } };
        return { data:r.code, error:null };
      }
      // migration borc_devri + malik_degisimi (sadeleştirilmiş): ayrılan sakinin ödenmemiş borcu, seçim ('eski' / 'yeni') ve ayrılış;
      // malik değişiminde aynı borç kararı, eski malikin bağlı mülkü çözülür ve yeni malik kaydı açılır. Dönem başlangıcı yok sayılır.
      // + migration ticari_cikis: birimin son kiracısı ayrılırken sözleşme ve depozito site_unit_leases'e yazılır, birimde tarihler ve depozito boşalır.
      if (name === 'site_leave_preview' || name === 'site_resident_leave' || name === 'site_owner_change' || name === 'site_tenant_moveout'){
        const T = db.tables, r = T.site_residents.find(x => x.id === args.rid);
        if (!r) return { data:null, error:{ message:'Bu işlem için yetkin yok', code:'42501' } };
        const m = (T.org_members || []).find(x => x.org_id === r.org_id && x.user_id === me);
        const role = m && !m.is_master ? (T.org_roles || []).find(x => x.id === m.role_id) : null;
        if (!m || (!m.is_master && !(role && (role.perms || []).includes('residents.manage')))) return { data:null, error:{ message:'Bu işlem için yetkin yok', code:'42501' } };
        if (name === 'site_owner_change' && r.role !== 'malik') return { data:null, error:{ message:'Yalnız malik kaydı için', code:'22023' } };
        if (name === 'site_owner_change' && !String(args.new_name || '').trim()) return { data:null, error:{ message:'Yeni malikin adı gerekli', code:'22023' } };
        const u = (T.site_units || []).find(x => x.id === r.unit_id) || {};
        const rent = (k) => ['kira', 'ortak_gider', 'ciro'].includes(k);
        const debts = (T.site_charges || []).filter(c => c.unit_id === r.unit_id && ['open', 'partial', 'rejected'].includes(c.status || 'open') && !c.owed_by_period
          && (rent(c.kind) ? r.role === 'kiraci' : (u.payer || 'kiraci') === r.role))
          .map(c => ({ id:c.id, month:c.month, kind:c.kind || 'aidat', title:c.title || '', due:Number(c.amount) - (c.status === 'partial' ? Number(c.paid_amount) || 0 : 0) }))
          .sort((a, b) => a.month.localeCompare(b.month));
        const others = T.site_residents.filter(x => x.unit_id === r.unit_id && x.role === 'kiraci' && x.id !== r.id).length;
        const lease = r.role === 'kiraci' && (u.lease_start || u.lease_end || u.deposit_amount != null)
          ? { rent:u.rent ?? null, currency:u.currency || 'TRY', turnover_rate:u.turnover_rate ?? null, lease_start:u.lease_start || null, lease_end:u.lease_end || null,
              deposit_amount:u.deposit_amount ?? null, deposit_currency:u.deposit_currency || 'TRY', deposit_kind:u.deposit_kind || 'nakit', deposit_on:u.deposit_on || null,
              deposit_bank:u.deposit_bank || '', deposit_until:u.deposit_until || null, deposit_returned_on:u.deposit_returned_on || null, deposit_returned:u.deposit_returned ?? null,
              deposit_cut_reason:u.deposit_cut_reason || '', rent_start:(u.lease_start || u.deposit_on) ? u.rent ?? null : null, others } : null;
        if (name === 'site_leave_preview') return { data:{ role:r.role, debts, total:debts.reduce((a, d) => a + d.due, 0), lease }, error:null };
        if (name === 'site_tenant_moveout' && r.role !== 'kiraci') return { data:null, error:{ message:'Çıkış yalnız kiracı kaydı için', code:'22023' } };
        if (debts.length && !['eski', 'yeni'].includes(args.debt)) return { data:null, error:{ message:'Ödenmemiş borç var: eski sakinde mi kalsın, yeni sakine mi geçsin? Seçim gerekli', code:'22023' } };
        for (const d of debts){ const c = T.site_charges.find(x => x.id === d.id); if (args.debt === 'eski') c.owed_by_period = 'p-' + r.id; else c.carried = true; }
        let lid = null;
        if (name === 'site_tenant_moveout' && lease){
          const i = args.info || {}, cash = u.deposit_amount != null && (u.deposit_kind || 'nakit') === 'nakit';
          T.site_unit_leases = T.site_unit_leases || [];
          lid = uuid();
          const { others: _o, ...snap } = lease;
          T.site_unit_leases.push({ id:lid, org_id:r.org_id, unit_id:r.unit_id, period_id:'p-' + r.id, tenant:r.name, ...snap, aidat:u.aidat ?? null,
            deposit_method:cash ? (i.deposit_method || null) : null, deposit_interest:cash ? Number(i.deposit_interest) || 0 : 0, deposit_deducted:Number(i.deposit_deducted) || 0,
            deposit_refund:cash ? ('deposit_refund' in i ? i.deposit_refund : u.deposit_returned ?? null) : null,
            deposit_returned_on:'deposit_returned_on' in i ? i.deposit_returned_on || null : u.deposit_returned_on || null,
            deposit_cut_reason:'deposit_cut_reason' in i ? i.deposit_cut_reason || '' : u.deposit_cut_reason || '', handover_on:i.handover_on || null, handover_note:i.handover_note || '', ended_at:now(), created_at:now() });
          Object.assign(u, { lease_start:null, lease_end:null, deposit_amount:null, deposit_currency:'TRY', deposit_kind:'nakit', deposit_on:null, deposit_bank:'',
            deposit_until:null, deposit_returned_on:null, deposit_returned:null, deposit_cut_reason:'' });
        }
        T.site_residents = T.site_residents.filter(x => x.id !== r.id);
        if (name === 'site_resident_leave' || name === 'site_tenant_moveout'){ persist(db); return { data:{ charges:debts.length, debt:args.debt || null, ...(name === 'site_tenant_moveout' ? { lease:lid } : {}) }, error:null }; }
        let un = 0;
        for (const p of T.properties) if (r.user_id && p.owner_id === r.user_id && p.site_unit_id === r.unit_id){ p.site_unit_id = null; un++; }
        const nr = { id:uuid(), org_id:r.org_id, unit_id:r.unit_id, user_id:null, role:'malik', name:String(args.new_name).trim(), phone:String(args.new_phone || '').trim(),
          email:String(args.new_email || '').trim().toLowerCase(), lives_here:true, code:'S' + Math.random().toString(16).slice(2, 9).toUpperCase(), created_at:now() };
        T.site_residents.push(nr); persist(db);
        return { data:{ new_id:nr.id, charges:debts.length, unlinked:un }, error:null };
      }
      // migration kimlik_bicimi / native push: cihaz anahtarı çağıranın hesabına yazılır (başka hesaptaki aynı anahtar taşınır); çıkışta silinir.
      if (name === 'register_device_token'){
        if (!me) return { data:null, error:{ message:'Oturum açılmamış', code:'42501' } };
        const tok = String(args.p_token || '').trim();
        if (tok.length < 8 || tok.length > 4096) return { data:null, error:{ message:'Geçersiz cihaz anahtarı', code:'22023' } };
        const row = db.tables.device_tokens.find(x => x.token === tok);
        if (row){ row.user_id = me; row.platform = args.p_platform; row.updated_at = now(); }
        else db.tables.device_tokens.push({ token:tok, user_id:me, platform:args.p_platform, created_at:now(), updated_at:now() });
        persist(db);
        return { data:null, error:null };
      }
      if (name === 'unregister_device_token'){
        if (!me) return { data:null, error:{ message:'Oturum açılmamış', code:'42501' } };
        db.tables.device_tokens = db.tables.device_tokens.filter(x => !(x.token === args.p_token && x.user_id === me));
        persist(db);
        return { data:null, error:null };
      }
      // migration sistem_mesaji: sohbet olay satırları yalnız bu işlevle yazılır (üyelik, tür, taraf ve metin kalıbı denetlenir).
      if (name === 'post_system_message'){
        if (!me) return { data:null, error:{ message:'Oturum açılmamış', code:'42501' } };
        const pid = args.p_property, mem = db.tables.memberships.find(m => m.property_id === pid && m.user_id === me);
        const owner = db.tables.properties.find(x => x.id === pid && x.owner_id === me);
        if (!mem && !owner) return { data:null, error:{ message:'Bu mülkte mesaj yazma yetkin yok', code:'42501' } };
        const side = (mem && mem.role === 'tenant') ? 'tenant' : 'landlord';
        const k = SYSTEM_KINDS[args.p_kind];
        if (!k) return { data:null, error:{ message:'Bilinmeyen sistem mesajı türü', code:'22023' } };
        if (k.side && k.side !== side) return { data:null, error:{ message:'Bu olayı bu taraf yapamaz', code:'42501' } };
        const pl = args.p_payload || {};
        if (typeof pl.text !== 'string' || !new RegExp(k.pattern).test(pl.text)) return { data:null, error:{ message:'Sistem mesajı metni türüne uymuyor', code:'22023' } };
        const id = pl.id || uuid();
        if (!db.tables.messages.some(m => m.id === id)){
          db.tables.messages.push({ id, property_id:pid, from_role:'system', by_user:me, body:pl.text, at:pl.at || now(), ...(pl.req && db.tables.requests.some(r => r.id === pl.req && r.property_id === pid) ? { req_id:pl.req } : {}) });
          persist(db);
        }
        return { data:id, error:null };
      }
      if (name === 'is_admin') return { data: !!me && isAdmin(db, me), error:null };
      // schema.sql (migration hesap_rolleri): her hesabın tüm rolleri.
      if (name === 'admin_user_roles'){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const T = db.tables, out = {};
        const add = (uid, k, org = null, m = null) => { if (!uid) return; const o = org ? (T.organizations || []).find(x => x.id === org) : null;
          const r = { k, org: o ? o.name : null, sector: o ? o.sector : null, org_id: k === 'org' && o ? o.id : null, master: !!(m && m.is_master),
            role: m && m.role_id ? ((T.org_roles || []).find(x => x.id === m.role_id) || {}).name || null : null };
          const l = out[uid] || (out[uid] = []); if (!l.some(x => x.k === r.k && x.org === r.org)) l.push(r); };
        (T.admins || []).forEach(a => add(a.user_id, 'admin'));
        T.profiles.forEach(p => { if (p.role === 'landlord' || T.properties.some(x => x.owner_id === p.id)) add(p.id, 'landlord'); if (p.role === 'team') add(p.id, 'team'); });
        (T.memberships || []).filter(m => m.role === 'tenant').forEach(m => add(m.user_id, 'tenant'));
        (T.site_residents || []).filter(r => r.user_id).forEach(r => add(r.user_id, r.role === 'malik' ? 'site_malik' : 'site_kiraci', r.org_id));
        (T.org_members || []).forEach(m => add(m.user_id, 'org', m.org_id, m));
        (T.team_members || []).forEach(m => add(m.member_id, 'team'));
        return { data: out, error:null };
      }
      if (name === 'admin_users'){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        return { data: db.tables.profiles.map(p => {
          const u = db.users.find(x => x.id === p.id) || {};
          const s = db.tables.subscriptions.find(x => x.user_id === p.id);
          const b = db.tables.bans.find(x => x.user_id === p.id);
          return { id:p.id, email:u.email || '', name:p.name, role:p.role, phone:p.phone || '', created_at:p.created_at, is_admin:isAdmin(db, p.id),
                   subscribed: !!(s && s.active && (!s.expires_at || Date.parse(s.expires_at) > Date.now())), expires_at: s ? s.expires_at : null,
                   banned: !!b, ban_reason: b ? b.reason : null, banned_at: b ? b.banned_at : null };
        }), error:null };
      }
      // schema.sql (migration abonelik_gecmisi): abonelik olayları ve etkinlik kohortu; yalnız yönetici.
      if (name === 'admin_subscription_events' || name === 'admin_cohorts'){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        if (name === 'admin_subscription_events') return { data: [...(db.tables.subscription_events || [])].sort((a, b) => String(a.at).localeCompare(String(b.at))), error:null };
        const ym = v => new Date(new Date(v).getTime() + 3 * 36e5).toISOString().slice(0, 7);
        const admins = new Set((db.tables.admins || []).map(a => a.user_id));
        const groups = {};
        db.tables.profiles.filter(p => !admins.has(p.id) && p.created_at).forEach(p => {
          const k = ym(p.created_at) + '|' + p.role;
          const g = groups[k] || (groups[k] = { cohort: ym(p.created_at), role: p.role, size: 0, ids: new Set(), active: {} });
          g.size++; g.ids.add(p.id);
        });
        (db.tables.activity || []).forEach(a => Object.values(groups).forEach(g => {
          if (!g.ids.has(a.actor)) return;
          const m = ym(a.at); (g.seen || (g.seen = {}))[m] = (g.seen[m] || new Set()).add(a.actor);
        }));
        return { data: Object.values(groups).map(g => ({ cohort: g.cohort, role: g.role, size: g.size,
          active: Object.fromEntries(Object.entries(g.seen || {}).map(([m, set]) => [m, set.size])) })), error:null };
      }
      // schema.sql → duyurular (migration duyurular): kitle (rol), gece uyarısı (__fakequiet), kart/şerit, gördü/kapattı/tıkladı.
      if (name.startsWith('admin_announcement') && !isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
      if (name === 'admin_announcement_save' || name === 'admin_announcement_count' || name === 'admin_announcement_send' || name === 'admin_announcement_test'
          || name === 'admin_announcement_cancel' || name === 'admin_announcements' || name === 'my_announcements' || name === 'announcement_mark'){
        const T = db.tables, A = args || {};
        T.announcements = T.announcements || []; T.announcement_recipients = T.announcement_recipients || [];
        const ok = (x) => { persist(db); return { data:x, error:null }; };
        const audience = (aud) => {
          const roles = (aud && aud.roles) || [];
          return T.profiles.filter(p => !roles.length || (roles.includes('landlord') && p.role === 'landlord')
            || (roles.includes('tenant') && T.memberships.some(m => m.user_id === p.id && m.role === 'tenant'))).map(p => p.id);
        };
        const R = (aid) => T.announcement_recipients.filter(r => r.announcement_id === aid && !r.test);
        if (name === 'admin_announcement_count') return ok(audience(A.aud).length);
        if (name === 'admin_announcement_save'){
          const p = A.p || {};
          if (p.id){ const a = T.announcements.find(x => x.id === p.id); Object.assign(a, p, { status:'draft' }); return ok(a.id); }
          const id = T.announcements.reduce((m, x) => Math.max(m, x.id), 0) + 1;
          T.announcements.push({ kind:'info', view:'card', body:'', title_en:'', body_en:'', cta:'', cta_en:'', url:'', audience:{}, ch_app:true, ch_push:false, ch_email:false, ...p, id, status:'draft', recipients:0, created_at: now(), sent_at:null });
          return ok(id);
        }
        if (name === 'admin_announcement_test'){
          if (!T.announcement_recipients.some(r => r.announcement_id === A.aid && r.user_id === me)) T.announcement_recipients.push({ announcement_id:A.aid, user_id:me, test:true });
          return ok(null);
        }
        if (name === 'admin_announcement_send'){
          const a = T.announcements.find(x => x.id === A.aid);
          if (!['draft','scheduled'].includes(a.status)) return { data:null, error:{ message:'Bu duyuru zaten gönderildi', code:'22023' } };
          if (a.ch_push && !A.force && localStorage.getItem('__fakequiet') === '1') return ok({ quiet:true });
          for (const u of audience(a.audience)) if (!T.announcement_recipients.some(r => r.announcement_id === a.id && r.user_id === u))
            T.announcement_recipients.push({ announcement_id:a.id, user_id:u, push_at: a.ch_push ? now() : null, mail_at: a.ch_email ? now() : null });
          Object.assign(a, { status:'sent', sent_at: now(), recipients: R(a.id).length });
          return ok({ sent:true, recipients: a.recipients });
        }
        if (name === 'admin_announcement_cancel'){ T.announcements.find(x => x.id === A.aid).status = 'cancelled'; return ok(null); }
        if (name === 'admin_announcements') return ok(T.announcements.slice().reverse().map(a => ({ ...a,
          reached: R(a.id).filter(r => r.push_at || r.mail_at).length, seen: R(a.id).filter(r => r.seen_at).length, clicked: R(a.id).filter(r => r.clicked_at).length })));
        if (name === 'my_announcements') return ok(T.announcement_recipients.filter(r => r.user_id === me && !r.dismissed_at).map(r => [r, T.announcements.find(a => a.id === r.announcement_id)])
          .filter(([r, a]) => a && a.ch_app && (['sending','sent'].includes(a.status) || (r.test && ['draft','scheduled'].includes(a.status))))
          .map(([r, a]) => ({ id:a.id, kind:a.kind, view:a.view, title:a.title, body:a.body, title_en:a.title_en, body_en:a.body_en, cta:a.cta, cta_en:a.cta_en, url:a.url, seen: !!r.seen_at })));
        if (name === 'announcement_mark'){
          const r = T.announcement_recipients.find(x => x.announcement_id === A.aid && x.user_id === me);
          if (r){ r.seen_at = r.seen_at || now(); if (A.what === 'dismiss') r.dismissed_at = now(); if (A.what === 'click') r.clicked_at = now(); }
          return ok(null);
        }
      }
      // migration kurumsal_odeme_kurum: Kurumlar → "Ödeme iste", aylık otomatik istek, müşterinin bekleyen istekleri ve dekont.
      if (name === 'my_corp_payments'){
        const T = db.tables;
        return { data: (T.corp_payments || []).filter(c => c.user_id === me && c.status === 'pending' && c.org_id).map(c => {
          const o = (T.organizations || []).find(x => x.id === c.org_id) || {};
          return { id:c.id, org:o.name, amount:c.amount, method:c.method, period:c.period, due_on:c.due_on, code:o.pay_code, bank:c.account?.bank, holder:c.account?.holder,
            iban:c.account?.iban, pay_url:c.pay_url || null, receipt:!!c.receipt, receipt_name:c.receipt?.name || null, created_at:c.created_at };
        }), error:null };
      }
      if (name === 'corp_pay_receipt'){
        const r = (db.tables.corp_payments || []).find(x => x.id === args.pid && x.user_id === me && x.org_id);
        if (!r) return { data:null, error:{ message:'Ödeme bulunamadı', code:'P0002' } };
        if (!String(args.path || '').startsWith('odeme-' + me + '/')) return { data:null, error:{ message:'Geçersiz dosya', code:'22023' } };
        r.receipt = { path:args.path, name:args.name || 'Dekont', at:now() }; persist(db);
        return { data:null, error:null };
      }
      // migration donemi_kapat: kiracılığı bitir, önceki dönemler ve arşiv (sadeleştirilmiş: dönem kaydı burada tutulur).
      if (['tenancy_close','property_tenancies','my_past_tenancies','my_past_site_periods','tenancy_archive','site_period_archive','tenancy_karne'].includes(name)){
        const T = db.tables; T.tenancies = T.tenancies || [];
        const ok = (x) => { persist(db); return { data:x, error:null }; }, err = (m, code = '42501') => ({ data:null, error:{ message:m, code } });
        if (name === 'tenancy_close'){
          const p = T.properties.find(x => x.id === args.pid);
          if (!p || p.owner_id !== me) return err('Bu işlem için yetkin yok');
          const tenants = T.memberships.filter(m => m.property_id === p.id && m.role === 'tenant');
          if (!tenants.length) return err('Bu mülkte açık kiracılık yok', '22023');
          const sh = (T.property_shared || []).find(x => x.property_id === p.id) || {};
          const id = uuid(), ended = args.ended || sh.move_out?.date || now().slice(0, 10);
          T.tenancies.push({ id, property_id:p.id, started_on:p.start_date || ended, ended_on:ended, status:'closed', closed_at:now(), tenants:tenants.map(m => m.user_id),
            move_out:sh.move_out || null, inspect:sh.inspect || null, deposit:p.deposit });
          if (sh.property_id){ sh.move_out = null; sh.renewal = null; sh.inspect = { tenantOk:false, landlordOk:false, rooms:[] }; }
          p.deposit = 0;
          T.memberships = T.memberships.filter(m => !(m.property_id === p.id && m.role === 'tenant'));
          T.invites = (T.invites || []).filter(i => !(i.property_id === p.id && !i.accepted_by && (i.role || 'tenant') === 'tenant'));
          return ok(id);
        }
        const name_ = (uid) => (T.profiles.find(x => x.id === uid) || {}).name || 'Kiracı';
        if (name === 'property_tenancies')
          return ok(T.tenancies.filter(x => x.property_id === args.pid).map(x => ({ id:x.id, started_on:x.started_on, ended_on:x.ended_on, closed_at:x.closed_at, archive_deleted:false, tenants:x.tenants.map(name_) })));
        if (name === 'my_past_tenancies')
          return ok(T.tenancies.filter(x => x.tenants.includes(me)).map(x => ({ id:x.id, property_id:x.property_id, property:(T.properties.find(p => p.id === x.property_id) || {}).name, started_on:x.started_on, ended_on:x.ended_on })));
        if (name === 'my_past_site_periods') return ok([]);
        if (name === 'tenancy_archive'){
          const x = T.tenancies.find(y => y.id === args.tid);
          const p = x && T.properties.find(y => y.id === x.property_id);
          if (!x || !(x.tenants.includes(me) || (p && p.owner_id === me))) return err('Arşiv bulunamadı', 'P0002');
          return ok({ tenancy:{ id:x.id, property_id:x.property_id, property:p.name, started_on:x.started_on, ended_on:x.ended_on, deposit:x.deposit },
            payments:T.payments.filter(y => y.property_id === x.property_id).map(y => ({ month:y.month, kind:y.kind || 'kira', status:y.status, amount:y.amount, paid_on:y.paid_on || null, receipt_path:null })),
            messages:[], requests:[], documents:[], inspect:x.inspect, move_out:x.move_out });
        }
        if (name === 'tenancy_karne'){
          // migration kira_karnesi: yalnız dönemin kiracısı; kapalı dönemde karne (yoksa oluşur). Başkasına null.
          const x = T.tenancies.find(y => y.id === args.tid);
          if (!x || !x.tenants.includes(me) || x.status !== 'closed') return ok(null);
          T.rent_certificates = T.rent_certificates || [];
          let c = T.rent_certificates.find(r => r.kind === 'karne' && r.tenancy_id === x.id && r.tenant_id === me);
          if (!c){
            const p = T.properties.find(y => y.id === x.property_id) || {}, lp = T.profiles.find(y => y.id === p.owner_id) || {};
            const fm = String(x.started_on).slice(0, 7), um = String(x.ended_on).slice(0, 7);
            const delay = (y) => (y.paid_on ? Math.round((Date.parse(y.paid_on) - Date.parse(dueIso(y.month, p.due_day))) / 86400000) : 0);
            const rows = T.payments.filter(y => y.property_id === p.id && (y.kind || 'kira') === 'kira' && y.status === 'approved' && y.month >= fm && y.month <= um)
              .sort((a, b) => a.month.localeCompare(b.month)).map(y => ({ month:y.month, amount:Number(y.amount), paid_on:y.paid_on || null, on_time:!!y.paid_on && delay(y) <= 0, delay:Math.max(0, delay(y)) }));
            const late = rows.filter(r => r.delay > 0), ontime = rows.filter(r => r.on_time).length;
            const taken = Number(x.deposit) || null, mo = x.move_out || {}, refunded = mo.refunded ? Number(mo.refunded.amount) : null;
            const deducted = (mo.deductions || []).reduce((a, d) => a + (Number(d.amount) || 0), 0);
            const short = (n) => { const w = String(n || '').trim().split(/\s+/); return w.length > 1 ? w.slice(0, -1).join(' ') + ' ' + w[w.length - 1][0] + '.' : w[0] || ''; };
            const data = { type:'karne', tenant:name_(me), property:p.name, addr:p.addr, landlord:short(lp.name), started_on:x.started_on, ended_on:x.ended_on, from:fm, to:um,
              rows, months:rows.length, on_time:ontime, on_time_rate:rows.length ? Math.round(100 * ontime / rows.length) : null, late:late.length,
              avg_delay:late.length ? Math.round(10 * late.reduce((a, r) => a + r.delay, 0) / late.length) / 10 : null, total:rows.reduce((a, r) => a + r.amount, 0),
              deposit:{ status: !taken ? 'yok' : refunded == null ? 'kayit_yok' : deducted > 0 ? 'kesinti' : 'iade', taken, refunded, refunded_on:mo.refunded ? mo.refunded.date : null, deducted },
              issued_at:now() };
            c = { code:Math.random().toString(16).slice(2, 12).toUpperCase().padEnd(10, '0'), kind:'karne', tenancy_id:x.id, property_id:p.id, tenant_id:me, from_month:fm, to_month:um, data, created_at:now() };
            T.rent_certificates.push(c);
          }
          return ok(Object.assign({}, c.data, { code:c.code }));
        }
        return err('Arşiv bulunamadı', 'P0002');
      }
      // migration kiracilik_donemi: belgeyi mülke ait yapar ya da açık döneme bağlar (yalnız mülk sahibi).
      if (name === 'document_set_general'){
        const d = (db.tables.documents || []).find(x => x.id === args.doc);
        if (!d) return { data:null, error:{ message:'Belge bulunamadı', code:'P0002' } };
        const p = db.tables.properties.find(x => x.id === d.property_id);
        if (!p || p.owner_id !== me) return { data:null, error:{ message:'Bu işlem için yetkin yok', code:'42501' } };
        d.tenancy_id = args.general ? null : 'acik-donem'; persist(db);
        return { data:null, error:null };
      }
      // migration kurumsal_ekstre_paket: ekstreden kurum ödemesi (aynı hareket bir kez).
      if (name === 'admin_corp_bank_apply'){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const T = db.tables; T.corp_bank_txns = T.corp_bank_txns || [];
        const r = (T.corp_payments || []).find(x => x.id === args.pid);
        if (!r) return { data:null, error:{ message:'Ödeme bulunamadı', code:'P0002' } };
        if (r.status !== 'pending') return { data:null, error:{ message:'Bu ödeme zaten sonuçlandı', code:'22023' } };
        if (T.corp_bank_txns.some(x => x.fp === args.fp)) return { data:false, error:null };
        T.corp_bank_txns.push({ id:uuid(), fp:args.fp, txn_date:args.txn_date, amount:args.amount, bank:args.bank || '', payment_id:r.id, created_at:now() });
        r.status = 'paid'; r.paid_at = now(); r.provider_ref = 'ekstre:' + args.fp;
        const o = r.org_id && r.period ? (T.organizations || []).find(x => x.id === r.org_id) : null;
        if (o){ const d = new Date(r.period + 'T12:00:00Z'); const pe = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).toISOString().slice(0, 10);
          if (!o.contract_until || o.contract_until < pe) o.contract_until = pe; }
        persist(db);
        return { data:true, error:null };
      }
      if (name === 'admin_org_pay_request' || name === 'admin_org_auto_pay'){
        const err = (m, code = '42501') => ({ data:null, error:{ message:m, code } }), T = db.tables, A = args;
        if (!isAdmin(db, me)) return err('Yönetici yetkisi gerekli');
        const o = (T.organizations || []).find(x => x.id === A.oid);
        if (!o) return err('Kurum bulunamadı', 'P0002');
        if (name === 'admin_org_auto_pay'){ o.auto_pay = !!A.on_; persist(db); return { data:null, error:null }; }
        const p = A.p || {}, mm = (T.org_members || []).find(m => m.org_id === o.id && m.is_master);
        if (!/^\d{4}-\d{2}$/.test(p.period || '')) return err('Dönemi YYYY-AA biçiminde yaz', '22023');
        if (!mm) return err('Kurumun master yöneticisi yok', '22023');
        if (!(Number(p.amount) > 0)) return err('Tutarı yaz', '22023');
        const per = p.period + '-01';
        if (T.corp_payments.some(c => c.org_id === o.id && c.period === per && c.status !== 'cancelled')) return err('Bu dönem için zaten ödeme isteği var', '23505');
        const acc = p.method === 'havale' ? (T.pay_accounts.find(a => a.is_default) || T.pay_accounts[0]) : null;
        if (p.method === 'havale' && !acc) return err('Önce Ödeme ayarlarından banka hesabı ekle', '22023');
        o.pay_code = o.pay_code || ('K' + String(o.id).replace(/[^0-9a-z]/gi, '').slice(-5).toUpperCase());
        const u = db.users.find(x => x.id === mm.user_id) || {}, pr = T.profiles.find(x => x.id === mm.user_id) || {};
        const r = { id:uuid(), user_id:mm.user_id, org_id:o.id, method:p.method, plan:'kurumsal', units:Number(p.units) || o.units || 1, sector:o.sector, until:null,
          amount:Number(p.amount), ref:'ANH-' + uuid().replace(/-/g, '').slice(0, 6).toUpperCase(), status:'pending', period:per, due_on:p.due_on || null, auto:false,
          account: acc ? { bank:acc.bank, holder:acc.holder, iban:acc.iban, note:acc.note || '' } : null, why:o.name, created_at:now(), paid_at:null };
        T.corp_payments.push(r);
        if (acc) T.mail_outbox.push({ kind:'havale_bilgi', to_email:u.email, data:{ amount:r.amount, ref:o.pay_code, iban:acc.iban }, dedupe:'havale-' + r.ref });
        persist(db);
        return { data:{ id:r.id, ref:r.ref, code:o.pay_code, email:u.email, phone:pr.phone || '', name:pr.name || '', account:r.account }, error:null };
      }
      // schema.sql → admin_pay_request / admin_pay_set (migration kurumsal_odeme) ile aynı kurallar.
      if (name === 'admin_pay_request' || name === 'admin_pay_set'){
        const err = (m, code = '42501') => ({ data:null, error:{ message:m, code } }), ok = (x) => { persist(db); return { data:x, error:null }; }, A = args;
        if (!isAdmin(db, me)) return err('Yönetici yetkisi gerekli');
      }
      if (name === 'admin_pay_request'){
        const err = (m, code = '42501') => ({ data:null, error:{ message:m, code } }), ok = (x) => { persist(db); return { data:x, error:null }; }, A = args;
        const p = A.p || {}, T = db.tables;
        if (!['havale','pos'].includes(p.method)) return err('Ödeme yöntemi seç', '22023');
        if (!(Number(p.amount) > 0)) return err('Tutarı yaz', '22023');
        const acc = p.method === 'havale' ? (T.pay_accounts.find(a => a.id === p.account_id) || T.pay_accounts.find(a => a.is_default) || T.pay_accounts[0]) : null;
        if (p.method === 'havale' && !acc) return err('Önce Ödeme ayarlarından banka hesabı ekle', '22023');
        const u = db.users.find(x => x.id === A.uid) || {}, pr = T.profiles.find(x => x.id === A.uid) || {};
        const r = { id:uuid(), user_id:A.uid, method:p.method, plan:p.plan, units:Number(p.units), sector:p.plan === 'kurumsal' ? p.sector : null, until:p.until || null,
          amount:Number(p.amount), ref:'ANH-' + uuid().replace(/-/g, '').slice(0, 6).toUpperCase(), status:'pending',
          account: acc ? { bank:acc.bank, holder:acc.holder, iban:acc.iban, note:acc.note || '' } : null, why:p.why || '', created_at:now(), paid_at:null };
        T.corp_payments.push(r);
        if (acc) T.mail_outbox.push({ kind:'havale_bilgi', to_email:u.email, data:{ amount:r.amount, ref:r.ref, iban:acc.iban }, dedupe:'havale-' + r.ref });
        persist(db);
        return ok({ id:r.id, ref:r.ref, email:u.email, phone:pr.phone || '', name:pr.name || '', account:r.account });
      }
      if (name === 'admin_pay_set'){
        const err = (m, code = '42501') => ({ data:null, error:{ message:m, code } }), ok = (x) => { persist(db); return { data:x, error:null }; }, A = args;
        const r = db.tables.corp_payments.find(x => x.id === A.pid);
        if (!r) return err('Ödeme bulunamadı', 'P0002');
        if (r.status !== 'pending') return err('Bu ödeme zaten sonuçlandı', '22023');
        if (A.st === 'paid'){
          r.status = 'paid'; r.paid_at = now();
          db.tables.subscriptions = db.tables.subscriptions.filter(x => !(x.user_id === r.user_id && x.store === 'admin'));
          db.tables.subscriptions.push({ user_id:r.user_id, entitlement:'pro', product_id:r.plan === 'kurumsal' ? 'kurumsal' : r.plan + '_' + r.units + '_aylik', store:'admin',
            expires_at:r.until, active:true, will_renew:false, units:r.units, sector:r.sector, updated_at:now() });
          // Kurum isteği: sözleşme bitişi ödenen dönemin sonuna uzar (daha ileriyse değişmez).
          const o = r.org_id && r.period ? (db.tables.organizations || []).find(x => x.id === r.org_id) : null;
          if (o){ const d = new Date(r.period + 'T12:00:00Z'); const pe = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).toISOString().slice(0, 10);
            if (!o.contract_until || o.contract_until < pe) o.contract_until = pe; }
        } else r.status = 'cancelled';
        persist(db);
        return ok(null);
      }
      if (name === 'admin_subscriptions'){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        return { data: db.tables.profiles.filter(p => p.role === 'landlord').map(p => {
          const u = db.users.find(x => x.id === p.id) || {};
          const a = accessOf(db, p.id);
          const s = db.tables.subscriptions.find(x => x.user_id === p.id);
          return { id:p.id, name:p.name, email:u.email || '', created_at:p.created_at, subscribed:!!a.subscribed, in_trial:!!a.inTrial, trial_ends:a.trialEnds,
                   extra_days:0, plan:a.plan, store:s ? s.store : null, expires_at:s ? s.expires_at : null, will_renew:s ? s.will_renew !== false : false, billing_issue:!!(s && s.billing_issue),
                   banned:db.tables.bans.some(b => b.user_id === p.id), units:db.tables.properties.filter(x => x.owner_id === p.id).length, tenants:0,
                   choice:null, plan_units:s ? s.units || null : null, plan_sector:s ? s.sector || null : null };
        }), error:null };
      }
      if (name === 'admin_set_plan'){
        // schema.sql → admin_set_plan ile aynı doğrulama ve kayıt.
        const bad = m => ({ data:null, error:{ message:m, code:'22023' } });
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const plan = args.plan || '', n = args.unit_count, sec = args.sec;
        if (!plan) db.tables.subscriptions = db.tables.subscriptions.filter(x => !(x.user_id === args.uid && x.store === 'admin'));
        else {
          if (!['tek','bes','kurumsal'].includes(plan)) return bad('Geçersiz paket');
          let pid = 'kurumsal', sector = sec;
          if (plan !== 'kurumsal'){
            if (!n || n < 1 || n > 9) return bad('Mülk adedi 1-9 olmalı');
            sector = null; pid = plan + '_' + n + '_aylik';
          } else {
            if (!n || n < 1) return bad('Mülk adedi gerekli');
            if (!['site','avm','gyo','depo','emlak','family','diger'].includes(sec)) return bad('Sektör gerekli');
          }
          db.tables.subscriptions = db.tables.subscriptions.filter(x => x.user_id !== args.uid);
          db.tables.subscriptions.push({ user_id:args.uid, entitlement:'pro', product_id:pid, store:'admin', expires_at:args.until || null, active:true, will_renew:false,
                                         billing_issue:false, units:n, sector:sector || null, updated_at:now() });
        }
        db.tables.admin_audit.push({ id:db.tables.admin_audit.length + 1, admin_id:me, action:'plan.set', target:args.uid, detail:{ plan:plan || null, until:args.until || null, reason:args.why, units:n || null, sector:sec || null }, at:now() });
        persist(db);
        return { data:null, error:null };
      }
      if (/^admin_(set_ban|delete_user|threads|messages|delete_message|audit_log)$/.test(name)){
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const audit = (action, target, detail) => db.tables.admin_audit.push({ id:db.tables.admin_audit.length + 1, admin_id:me, action, target, detail:detail || {}, at:now() });
        const nameOfUser = id => (db.tables.profiles.find(p => p.id === id) || {}).name || null;
        if (name === 'admin_set_ban'){
          if (args.uid === me) return { data:null, error:{ message:'Kendini yasaklayamazsın', code:'22023' } };
          if (isAdmin(db, args.uid)) return { data:null, error:{ message:'Yönetici yasaklanamaz', code:'22023' } };
          if (args.ban){
            if (!String(args.why || '').trim()) return { data:null, error:{ message:'Yasaklama için gerekçe yaz', code:'22023' } };
            db.tables.bans = db.tables.bans.filter(b => b.user_id !== args.uid);
            db.tables.bans.push({ user_id:args.uid, reason:String(args.why).trim(), banned_by:me, banned_at:now() });
          } else db.tables.bans = db.tables.bans.filter(b => b.user_id !== args.uid);
          audit(args.ban ? 'user.ban' : 'user.unban', args.uid, { reason: args.why || '' });
          persist(db);
          return { data:null, error:null };
        }
        if (name === 'admin_delete_user'){
          if (args.uid === me) return { data:null, error:{ message:'Kendi hesabını buradan silemezsin', code:'22023' } };
          if (isAdmin(db, args.uid)) return { data:null, error:{ message:'Yönetici silinemez', code:'22023' } };
          if (!db.tables.bans.some(b => b.user_id === args.uid)) return { data:null, error:{ message:'Önce hesabı yasakla, sonra sil', code:'22023' } };
          const gone = db.users.find(u => u.id === args.uid);
          audit('user.delete', args.uid, { email: gone ? gone.email : '', reason: args.why || '' });
          const ownedIds = db.tables.properties.filter(p => p.owner_id === args.uid).map(p => p.id);
          db.users = db.users.filter(u => u.id !== args.uid);
          db.tables.profiles = db.tables.profiles.filter(p => p.id !== args.uid);
          db.tables.bans = db.tables.bans.filter(b => b.user_id !== args.uid);
          db.tables.memberships = db.tables.memberships.filter(m => m.user_id !== args.uid && !ownedIds.includes(m.property_id));
          db.tables.properties = db.tables.properties.filter(p => p.owner_id !== args.uid);
          persist(db);
          return { data:null, error:null };
        }
        if (name === 'admin_threads'){
          const out = db.tables.properties.map(p => {
            const ms = db.tables.messages.filter(m => m.property_id === p.id).sort((a, b) => String(b.at).localeCompare(String(a.at)));
            if (!ms.length) return null;
            return { property_id:p.id, name:p.name, owner_id:p.owner_id, owner_name:nameOfUser(p.owner_id) || '',
                     tenants: db.tables.memberships.filter(m => m.property_id === p.id && m.role === 'tenant').map(m => m.display_name || nameOfUser(m.user_id)).join(', '),
                     msg_count:ms.length, last_at:ms[0].at, last_body:ms[0].body };
          }).filter(Boolean).sort((a, b) => String(b.last_at).localeCompare(String(a.last_at)));
          return { data: out, error:null };
        }
        if (name === 'admin_messages'){
          audit('messages.view', args.pid); persist(db);
          const ms = db.tables.messages.filter(m => m.property_id === args.pid).sort((a, b) => String(b.at).localeCompare(String(a.at)))
            .map(m => ({ id:m.id, at:m.at, from_role:m.from_role, by_user:m.by_user, by_name:nameOfUser(m.by_user), body:m.body, image_path:m.image_path || null }));
          return { data: ms, error:null };
        }
        if (name === 'admin_delete_message'){
          const m = db.tables.messages.find(x => x.id === args.mid);
          if (!m) return { data:null, error:{ message:'Mesaj bulunamadı', code:'P0002' } };
          db.tables.messages = db.tables.messages.filter(x => x.id !== args.mid);
          audit('message.delete', m.property_id, { message:args.mid, by:m.by_user }); persist(db);
          return { data:null, error:null };
        }
        if (name === 'admin_audit_log')
          return { data: db.tables.admin_audit.slice().reverse().map(a => ({ id:a.id, at:a.at, admin_name:nameOfUser(a.admin_id), action:a.action, target:a.target, detail:a.detail })), error:null };
      }
      if (name === 'admin_kpis'){
        // Yalnızca testler: supabase/schema.sql → admin_kpis ile aynı biçimde, sahte tablolardan hesaplanır.
        if (!isAdmin(db, me)) return { data:null, error:{ message:'Yönetici yetkisi gerekli', code:'42501' } };
        const T = db.tables, d = Math.min(Math.max(Number(args?.days) || 30, 1), 365), day = 864e5, t0 = Date.now();
        const within = (v, n) => v && t0 - Date.parse(v) < n * day;
        const owners = T.profiles.filter(p => p.role === 'landlord');
        const ownsWith = (o, f) => T.properties.some(pr => pr.owner_id === o.id && f(pr));
        const month = new Date().toISOString().slice(0, 7), prev = new Date(new Date().setMonth(new Date().getMonth() - 1)).toISOString().slice(0, 7);
        const sum = m => T.payments.filter(x => (x.kind || 'kira') === 'kira' && ['approved','partial'].includes(x.status) && x.month === m).reduce((a, x) => a + Number(x.amount || 0), 0);
        const paying = owners.filter(o => accessOf(db, o.id).subscribed).length;
        const sumK = (k, m) => T.payments.filter(x => (x.kind || 'kira') === k && ['approved','partial'].includes(x.status) && x.month === m).reduce((a, x) => a + Number(x.amount || 0), 0);
        const coll = (kinds, m) => (T.site_charges || []).filter(x => kinds.includes(x.kind) && x.month === m && ['paid','partial'].includes(x.status))
          .reduce((a, x) => a + Number(x.status === 'paid' ? x.amount : x.paid_amount || 0), 0);
        const series = Array.from({ length: d }, (_, i) => {
          const dd = new Date(t0 - (d - 1 - i) * day).toISOString().slice(0, 10);
          const on = p => String(p.created_at || '').slice(0, 10) === dd;
          return { d: dd, landlords: T.profiles.filter(p => p.role === 'landlord' && on(p)).length, tenants: T.profiles.filter(p => p.role !== 'landlord' && on(p)).length };
        });
        return { data: {
          days: d,
          users: { total: T.profiles.length, landlords: owners.length, tenants: T.profiles.filter(p => p.role === 'tenant').length, team: T.profiles.filter(p => p.role === 'team').length },
          signups: { period: T.profiles.filter(p => within(p.created_at, d)).length, prev: 0 },
          owners: { total: owners.length, paying, trial: owners.length - paying, expiring: 0, active: owners.length, lapsed: 0 },
          plans: {}, billingIssues: 0, cancelling: 0,
          units: { total: T.properties.length, connected: new Set(T.memberships.filter(m => m.role === 'tenant').map(m => m.property_id)).size },
          rent: { month: sum(month), prevMonth: sum(prev) },
          supportOpen: T.support_requests.filter(r => r.status === 'open').length,
          funnel: { owners: owners.length,
                    withProperty: owners.filter(o => ownsWith(o, () => true)).length,
                    withTenant: owners.filter(o => ownsWith(o, pr => T.memberships.some(m => m.property_id === pr.id && m.role === 'tenant'))).length,
                    withPayment: owners.filter(o => ownsWith(o, pr => T.payments.some(x => x.property_id === pr.id && ['approved','partial'].includes(x.status)))).length },
          activeUsers: { week: T.profiles.length, month: T.profiles.length },
          invites: { created: T.invites.length, accepted: T.invites.filter(i => i.accepted_by).length },
          requests: { open: T.requests.filter(r => r.status < 3).length, done: T.requests.filter(r => r.status === 3).length, period: T.requests.length },
          punctuality: { onTime: 0, late: 0 },
          series,
          // migration panel_gelir_gider: kurum kirası, aidat hacmi, tahmini gelir tabanı, kurum özeti.
          orgRent: { month: coll(['kira','ciro'], month), prevMonth: coll(['kira','ciro'], prev) },
          aidat: { month: sumK('aidat', month), prevMonth: sumK('aidat', prev), siteMonth: coll(['aidat','yakit','demirbas','ozel'], month), sitePrev: coll(['aidat','yakit','demirbas','ozel'], prev) },
          revenueBase: Object.values(owners.reduce((acc, o) => {
            const a = accessOf(db, o.id); if (!a.subscribed) return acc;
            const sb = T.subscriptions.find(x => x.user_id === o.id) || {};
            const yearly = /(yillik|yearly|annual)/i.test(sb.product_id || ''), k = a.plan + ':' + yearly;
            const units = Math.max(1, Number(sb.units) || Number((/_(\d+)_(aylik|yillik)/.exec(sb.product_id || '') || [])[1]) || 1);
            acc[k] = acc[k] || { plan:a.plan, yearly, owners:0, units:0 }; acc[k].owners++; acc[k].units += units; return acc;
          }, {})),
          orgs: { total: (T.organizations || []).length, active: (T.organizations || []).filter(o => o.status === 'active').length,
                  bySector: (T.organizations || []).reduce((a, o) => { a[o.sector] = (a[o.sector] || 0) + 1; return a; }, {}),
                  units: (T.site_units || []).length, contracted: (T.organizations || []).reduce((a, o) => a + (Number(o.units) || 0), 0), ending: 0 }
        }, error:null };
      }
      if (name === 'my_access') return { data: accessOf(db, me), error:null };
      if (name === 'delete_my_account'){
        db.users = db.users.filter(u => u.id !== me);
        db.tables.profiles = db.tables.profiles.filter(p => p.id !== me);
        const owned = db.tables.properties.filter(p => p.owner_id === me).map(p => p.id);
        TABLES.forEach(t => { db.tables[t] = db.tables[t].filter(r => !owned.includes(r.property_id) && !owned.includes(t === 'properties' ? r.id : null)); });
        db.tables.memberships = db.tables.memberships.filter(m => m.user_id !== me);
        persist(db);
        return { data:null, error:null };
      }
      return { data:null, error:{ message:'Bilinmeyen rpc ' + name } };
    },
    functions: {
      // Gerçekte billing fonksiyonu RevenueCat'ten okur; testte satırı db.nextSubscription belirler.
      async invoke(name, opts){
        const db = load();
        client._calls.push({ fn:name });
        const me = db.session?.user.id;
        db.invoked = [...(db.invoked || []), name];          // testler hangi fonksiyonun çağrıldığını buradan okur
        db.invokedBodies = [...(db.invokedBodies || []), { name, body: (opts && opts.body) || null }];
        persist(db);
        if (name === 'billing' && me && db.nextSubscription){
          db.tables.subscriptions = db.tables.subscriptions.filter(x => x.user_id !== me);
          db.tables.subscriptions.push(Object.assign({ user_id:me }, db.nextSubscription));
          persist(db);
        }
        // Sanal POS (supabase/functions/pos): testte db.posConfigured ile açılır; bağlantı sahte adres.
        if (name === 'pos'){
          const b = (opts && opts.body) || {};
          if (b.action === 'status') return { data:{ configured: !!db.posConfigured, provider:'moka' }, error:null };
          if (b.action === 'link'){
            const p = db.tables.corp_payments.find(x => x.id === b.id && x.method === 'pos' && x.status === 'pending');
            if (!db.posConfigured || !p) return { data:null, error:{ message:'Sanal POS henüz bağlı değil' } };
            p.provider = 'moka'; p.pay_url = 'https://odeme.example/' + p.ref; persist(db);
            return { data:{ url:p.pay_url }, error:null };
          }
        }
        // WhatsApp (supabase/functions/whatsapp): testte db.waConfigured = false ile kapatılır; Meta'ya gidilmez, satır wa_messages'a yazılır.
        if (name === 'whatsapp'){
          const b = (opts && opts.body) || {};
          if (db.waConfigured === false && b.action !== 'status') return { data:null, error:{ message:'503', context:{ json: async () => ({ error:'not_configured' }) } } };
          const TPL = db.waTemplates || [{ name:'tanitim', language:'tr', category:'MARKETING', body:'Merhaba {{1}}, {{2}} için anahtar tanıtımı.', vars:2 }];
          const num = (v) => { const n = String(v || '').replace(/\D/g, ''); return n.length === 10 && n[0] === '5' ? '90' + n : n.length === 11 && n[0] === '0' ? '9' + n : n; };
          const put = (row) => { db.tables.wa_messages.push(Object.assign({ id:uuid(), created_at:now(), direction:'out', status:'sent', error:'', read_at:null, sender_name:'', template:'', wamid:'wamid.' + uuid() }, row)); };
          if (b.action === 'status') return { data:{ ok:true, configured: db.waConfigured !== false, webhook:true }, error:null };
          if (b.action === 'templates') return { data:{ ok:true, templates: TPL }, error:null };
          if (b.action === 'send'){
            const to = num(b.to), last = db.tables.wa_messages.filter(m => m.wa_id === to && m.direction === 'in').pop();
            if (!last || Date.now() - Date.parse(last.created_at) > 864e5){ persist(db); return { data:{ ok:false, reason:'24 saatlik yanıt süresi dolmuş: serbest metin gönderilemez, onaylı şablon kullan.' }, error:null }; }
            put({ lead_id:b.lead_id || null, wa_id:to, kind:'text', body:b.text }); persist(db); return { data:{ ok:true }, error:null };
          }
          if (b.action === 'template'){
            const t = TPL.find(x => x.name === b.template); if (!t) return { data:{ ok:false, reason:'Şablon bulunamadı, onaylı değil ya da değişken sayısı uyuşmuyor.' }, error:null };
            put({ lead_id:b.lead_id || null, wa_id:num(b.to), kind:'template', template:t.name, body:t.body.replace(/\{\{(\d+)\}\}/g, (_m, i) => b.params[i - 1] ?? '') }); persist(db); return { data:{ ok:true }, error:null };
          }
          if (b.action === 'bulk'){
            const t = TPL.find(x => x.name === b.template), out = { ok:true, sent:0, failed:0, skipped:[] };
            db.tables.crm_leads.filter(l => b.lead_ids.includes(l.id)).forEach(l => {
              if (!num(l.phone)) return out.skipped.push({ id:l.id, reason:'numara' });
              if (!l.wa_consent_at) return out.skipped.push({ id:l.id, reason:'izin' });
              if (l.wa_stop_at) return out.skipped.push({ id:l.id, reason:'vazgecti' });
              put({ lead_id:l.id, wa_id:num(l.phone), kind:'template', template:t.name, body:t.body }); out.sent++;
            });
            persist(db); return { data:out, error:null };
          }
        }
        return { data:{ ok:true }, error:null };
      }
    },
    storage: {
      from(){
        const GIF = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==';
        return {
          async upload(path, blob, o){
            if (localStorage.getItem('__fakefail')) return { data:null, error:{ message:'Failed to fetch' } };
            const db = load();
            db.storage[path] = { size: blob.size || blob.byteLength || 0, type: (o && o.contentType) || blob.type || '' };
            // Testler için görselin yüklenen boyutu (px): küçültmenin işe yaradığı buradan doğrulanır.
            try { const bm = await createImageBitmap(new Blob([blob], { type: db.storage[path].type })); db.storage[path].w = bm.width; db.storage[path].h = bm.height; } catch(e){}
            persist(db);
            return { data:{ path }, error:null };
          },
          async download(path){ const db = load(); if (!db.storage[path]) return { data:null, error:{ message:'Object not found' } };
            return { data:new Blob([new TextEncoder().encode('sahte dosya ' + path)], { type: db.storage[path].type || 'application/octet-stream' }), error:null }; },
          getPublicUrl(path){ return { data:{ publicUrl:'https://fake.supabase.co/storage/v1/object/public/crm-icerik/' + path } }; },
          async remove(paths){ const db = load(); [].concat(paths).forEach(p => { delete db.storage[p]; }); persist(db); return { data:[], error:null }; },
          async createSignedUrl(path){ return { data:{ signedUrl:GIF }, error:null }; },
          async createSignedUrls(paths){ return { data: paths.map(p => ({ path:p, signedUrl:GIF })), error:null }; }
        };
      }
    },
    // Anlık kanal: testler karşı tarafın değişikliğini window.__fakeRealtime.emit(tablo, olay, satır) ile gönderir,
    // bağlantı durumunu window.__fakeRealtime.status('CHANNEL_ERROR' | 'SUBSCRIBED' | …) ile değiştirir.
    channel(name){
      const ch = { name, _h: [], _cb: null,
        on(type, f, cb){ ch._h.push({ type, f, cb }); return ch; },
        send(msg){ window.__fakeSent = [...(window.__fakeSent || []), { channel: name, ...msg }]; return Promise.resolve('ok'); },
        subscribe(cb){ ch._cb = cb; if (/^evim-/.test(name)){ (client._chs = client._chs || {})[name] = ch; } else client._rt = ch; setTimeout(() => cb && cb('SUBSCRIBED'), 0); return ch; } };
      return ch;
    },
    removeChannel(ch){ if (client._rt === ch) client._rt = null; if (client._chs && ch && client._chs[ch.name] === ch) delete client._chs[ch.name]; }
  };
  globalThis.__fakeClient = client;
  if (typeof window !== 'undefined') window.__fakeRealtime = {
    emit(table, eventType, row){ const ch = client._rt; if (ch) ch._h.filter(h => h.type === 'postgres_changes' && h.f && h.f.table === table).forEach(h => h.cb({ eventType, new: row, old: {} })); },
    status(st){ const ch = client._rt; if (ch && ch._cb) ch._cb(st); },
    // Karşı tarafın "dürtmesi" (Broadcast): kanal evim-<ev kimliği>
    nudge(pid, payload){ const ch = client._chs && client._chs['evim-' + pid]; if (ch) ch._h.filter(h => h.type === 'broadcast').forEach(h => h.cb({ payload })); },
    channels(){ return client._rt ? 1 : 0; }
  };
  return client;
}
