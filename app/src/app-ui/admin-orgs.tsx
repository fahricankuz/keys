/* Yönetici paneli → Kurumlar: kurumsal müşteriyi açma, sektör ve modüller, sözleşme ve fatura bilgisi,
   master yönetici atama, askıya alma; kurumun yöneticileri ve rolleri (OrgManage). */
import { useEffect, useState } from 'react';
import { Share, View } from 'react-native';
import * as Clipboard from 'expo-clipboard';
import { t, locale } from '../domain/i18n';
import { humanError } from '../domain/admin';
import { inviteLink } from '../domain/backend';
import { MODULES, PORTFOLIO_SECTORS, SECTORS, adminDeleteOrg, adminOrgs, adminSaveOrg, adminSetMaster, sectorModules, sectorOf } from '../domain/org';
import { Button, Chip, Field, Text } from '../ui/kit';
import { Loader } from '../ui/Loader';
import { fonts, radius, useColors } from '../ui/theme';
import { Card, Empty, H2, Muted, Row, Seg, Stack } from './blocks';
import { OrgManage, Pill } from './org';
import { AddProperty } from './admin-property';
import { PayResult } from './admin-pay';
import { orgAutoPay, orgPayRequest, payPeriodNow, posLink, posStatus } from '../domain/admin-pay';
import { tl } from '../domain/util';

/** Yeni kurumun ön bilgisi: Talepler → "Kuruma çevir" ya da Hesaplar → Kurumsal paketli hesapta "Bu kişi için kurum oluştur".
    master: kurum açılınca master yönetici olarak atanacak kayıtlı hesabın e-postası. */
export type OrgDraft = { name?: string; sector?: string; units?: number | null; lead_id?: string; email?: string; note?: string; master?: string };

const day = (v: any) => (v ? new Date(v).toLocaleDateString(locale(), { day: 'numeric', month: 'short', year: 'numeric' }) : '—');
/** Başvuru formundaki "Seni en iyi ne tanımlar?" cevabından sektör tahmini. */
export const sectorFromRole = (role?: string) => ({ 'Site / bina yönetimi': 'site', AVM: 'avm', GYO: 'gyo', 'Emlak ofisi': 'emlak', Şirket: 'depo', 'Mülk sahibi / yatırımcı': 'family' } as Record<string, string>)[role || ''] || 'diger';

function OrgForm({ org, draft, done }: { org?: any; draft?: OrgDraft | null; done: (id?: string) => void }) {
  const c = useColors();
  const init = org || {};
  const [name, setName] = useState<string>(init.name || draft?.name || '');
  const [sector, setSector] = useState<string>(init.sector || draft?.sector || 'site');
  const [mods, setMods] = useState<string[]>(init.modules || sectorModules(init.sector || draft?.sector || 'site'));
  const [units, setUnits] = useState<string>(init.units != null ? String(init.units) : draft?.units ? String(draft.units) : '');
  const [until, setUntil] = useState<string>(init.contract_until || '');
  const [title, setTitle] = useState<string>(init.billing?.title || '');
  const [tax, setTax] = useState<string>(init.billing?.tax_no || '');
  const [mail, setMail] = useState<string>(init.billing?.email || draft?.email || '');
  const [fee, setFee] = useState<string>(init.billing?.monthly_fee != null ? String(init.billing.monthly_fee) : '');
  const [note, setNote] = useState<string>(init.note || draft?.note || '');
  const [fxCur, setFxCur] = useState<string>(init.report_currency === 'EUR' ? 'EUR' : 'USD');
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const pickSector = (s: string) => { setSector(s); if (!org) setMods(sectorModules(s)); };
  const save = async () => {
    setErr(null);
    if (until && !/^\d{4}-\d{2}-\d{2}$/.test(until)) { setErr(t('Sözleşme bitişini YYYY-AA-GG biçiminde yaz.')); return; }
    setBusy(true);
    try {
      const id = await adminSaveOrg({ id: org?.id, name, sector, modules: mods, units: units.replace(/\D/g, '') || null, contract_until: until || null,
        billing: { title, tax_no: tax, email: mail, monthly_fee: Number(String(fee).replace(',', '.')) || null }, note, lead_id: org ? undefined : draft?.lead_id, report_currency: fxCur });
      // Kurumsal paketli hesaptan açılan kurum: o hesap master olur. Atanamazsa kurum yine açıktır; kartta "Master belirle" ile elle atanır.
      if (!org && id && draft?.master) { try { await adminSetMaster(id, draft.master); } catch {} }
      done(id);
    } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  return (
    <Card gap={12}>
      <H2>{org ? t('Kurumu düzenle') : t('Yeni kurum')}</H2>
      {!org && draft?.master ? <Muted>{t('Bilgiler hesabın Kurumsal paketinden geldi. Kurum açılınca {mail} master yönetici olur.', { mail: draft.master })}</Muted> : null}
      <Field label={t('Kurum adı')} value={name} onChangeText={setName} maxLength={160} />
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Sektör')}</Text>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }} accessibilityRole="radiogroup">
        {SECTORS().map((s) => <Pill key={s.key} label={s.label} on={sector === s.key} onPress={() => pickSector(s.key)} />)}
      </View>
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Modüller')}</Text>
      <Muted>{t('Sektörün varsayılanları seçili gelir. “Yol planında” olanlar geliştirildikçe bu kurumda kendiliğinden açılır.')}</Muted>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }}>
        {MODULES().map((m) => (
          <Pill key={m.key} label={m.label + (m.ready ? '' : ' · ' + t('Yol planında'))} on={mods.includes(m.key)}
            onPress={() => setMods((x) => (x.includes(m.key) ? x.filter((y) => y !== m.key) : [...x, m.key]))} />
        ))}
      </View>
      {mods.includes('yatirimci') ? (
        <View style={{ gap: 6 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Yatırımcı raporu para birimi')}</Text>
          <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 6 }} accessibilityRole="radiogroup">
            <Pill label={t('Dolar ($)')} on={fxCur === 'USD'} onPress={() => setFxCur('USD')} />
            <Pill label={t('Avro (€)')} on={fxCur === 'EUR'} onPress={() => setFxCur('EUR')} />
          </View>
          <Muted>{t('Rapordaki tutarlar bu para biriminde, her işlem kendi gününün TCMB döviz satış kuruyla gösterilir.')}</Muted>
        </View>
      ) : null}
      <Row gap={10} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 160 }}><Field label={t('Birim sayısı (sözleşme)')} value={units} onChangeText={(x) => setUnits(x.replace(/\D/g, ''))} keyboardType="number-pad" placeholder={t('ör. 240')} /></View>
        <View style={{ flexGrow: 1, flexBasis: 160 }}><Field label={t('Sözleşme bitişi (YYYY-AA-GG)')} value={until} onChangeText={setUntil} maxLength={10} placeholder="2027-12-31" /></View>
      </Row>
      <Row gap={10} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 200 }}><Field label={t('Fatura unvanı')} value={title} onChangeText={setTitle} maxLength={160} /></View>
        <View style={{ flexGrow: 1, flexBasis: 140 }}><Field label={t('Vergi no')} value={tax} onChangeText={setTax} maxLength={20} /></View>
        <View style={{ flexGrow: 1, flexBasis: 160 }}><Field label={t('Aylık sözleşme bedeli (₺, yalnız panelde)')} value={fee} onChangeText={(x) => setFee(x.replace(/[^\d.,]/g, ''))} keyboardType="decimal-pad" placeholder={t('ör. 12000')} /></View>
        <View style={{ flexGrow: 1, flexBasis: 200 }}><Field label={t('Fatura e-postası')} value={mail} onChangeText={setMail} keyboardType="email-address" autoCapitalize="none" maxLength={200} /></View>
      </Row>
      <Field label={t('Not (yalnızca anahtar ekibi görür)')} value={note} onChangeText={setNote} multiline maxLength={4000} />
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      <Row wrap>
        <Button title={org ? t('Kaydet') : t('Kurumu aç')} onPress={save} loading={busy} disabled={name.trim().length < 2} />
        <Button kind="quiet" title={t('Vazgeç')} onPress={() => done()} />
      </Row>
    </Card>
  );
}

function MasterForm({ org, done }: { org: any; done: () => void }) {
  const c = useColors();
  const [mail, setMail] = useState('');
  const [msg, setMsg] = useState<string | null>(null);
  const [code, setCode] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const submit = async () => {
    setBusy(true); setMsg(null); setCode(null);
    try {
      const r = await adminSetMaster(org.id, mail);
      if (r.status === 'set') { setMsg(t('Master yönetici atandı.')); done(); } else setCode(r.code);
    } catch (e) { setMsg(humanError(e)); }
    setBusy(false);
  };
  return (
    <Stack gap={8}>
      <Muted>{t('Kayıtlı bir hesabın e-postasını yazarsan doğrudan atanır. Hesabı yoksa davet kodu oluşur; kişi kayıt olup kodu girince master olur.')}</Muted>
      <Row gap={10} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 240 }}><Field label={t('Master yöneticinin e-postası')} value={mail} onChangeText={setMail} keyboardType="email-address" autoCapitalize="none" /></View>
        <Button title={t('Ata')} onPress={submit} loading={busy} disabled={!mail.trim()} style={{ minHeight: 52 }} />
      </Row>
      {msg ? <Text v="small" color={msg === t('Master yönetici atandı.') ? c.okInk : c.badInk}>{msg}</Text> : null}
      {code ? <InviteCode code={code} org={org.name} /> : null}
    </Stack>
  );
}

function InviteCode({ code, org }: { code: string; org: string }) {
  const c = useColors();
  const share = async () => {
    const msg = t('anahtar’da {org} kurumunun master yöneticisi olarak davet edildin. Bağlantıdan hesabını aç ve katıl: {url} (davet kodu: {code})', { org, url: inviteLink(code), code });
    try { await Share.share({ message: msg }); } catch { try { await Clipboard.setStringAsync(code); } catch {} }
  };
  return (
    <Row between wrap style={{ backgroundColor: c.surface2, borderRadius: radius.md, padding: 14 }}>
      <View style={{ gap: 2 }}>
        <Muted>{t('Master davet kodu')}</Muted>
        <Text v="h3" selectable style={{ letterSpacing: 2, fontFamily: fonts.bodyXBold }}>{code}</Text>
      </View>
      <Button kind="ghost" title={t('Gönder')} onPress={share} />
    </Row>
  );
}

/** Kurumdan ödeme iste: tutar sözleşme bedelinden, adet birim sayısından, sektör kurumdan dolar; istek master yöneticiye gider.
    Açıklama kodu kurumun kalıcı kodudur (her ay aynı). Sanal POS yalnız bağlıysa seçilir. */
function OrgPayForm({ o, done }: { o: any; done: (msg?: string) => void }) {
  const c = useColors();
  const now = payPeriodNow();
  const [method, setMethod] = useState('havale');
  const [amount, setAmount] = useState<string>(o.billing?.monthly_fee != null ? String(o.billing.monthly_fee) : '');
  const [units, setUnits] = useState<string>(String(o.units || o.unit_count || 1));
  const [period, setPeriod] = useState(now.period);
  const [due, setDue] = useState(now.due);
  const [posOn, setPosOn] = useState(false);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [res, setRes] = useState<any>(null);
  useEffect(() => { posStatus().then((x: any) => setPosOn(!!x?.configured)); }, []);
  const amt = Number(String(amount).replace(',', '.')) || 0;
  const submit = async () => {
    setErr(null);
    if (!/^\d{4}-\d{2}$/.test(period)) { setErr(t('Dönemi YYYY-AA biçiminde yaz.')); return; }
    if (due && !/^\d{4}-\d{2}-\d{2}$/.test(due)) { setErr(t('Son ödeme tarihini YYYY-AA-GG biçiminde yaz.')); return; }
    setBusy(true);
    try {
      const r = await orgPayRequest(o.id, { method, amount: amt, units: Number(units) || null, sector: o.sector, period, due_on: due || null });
      if (method === 'pos') { try { r.url = await posLink(r.id); } catch (e) { setErr(humanError(e)); } }
      setRes({ ...r, ref: r.code || r.ref });
    } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  if (res) return <PayResult r={res} amount={amt} done={() => done(t('Ödeme isteği gönderildi.'))} />;
  return (
    <View style={{ gap: 8, padding: 14, borderRadius: radius.md, backgroundColor: c.surface2 }}>
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Ödeme iste')}</Text>
      <Muted>{t('İstek master yöneticiye gider: e-posta, bildirim ve uygulamada "Ödeme bekliyor" kartı. Açıklama kodu: {code} (her ay aynı).', { code: o.pay_code || '—' })}</Muted>
      {posOn ? <Seg value={method} onChange={setMethod} options={[['havale', t('Havale/EFT')], ['pos', t('Sanal POS')]]} /> : null}
      <Row gap={10} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 140 }}><Field label={t('Tutar (₺)')} value={amount} onChangeText={(x) => setAmount(x.replace(/[^\d.,]/g, ''))} keyboardType="decimal-pad" /></View>
        <View style={{ flexGrow: 1, flexBasis: 120 }}><Field label={t('Birim sayısı')} value={units} onChangeText={(x) => setUnits(x.replace(/\D/g, ''))} keyboardType="number-pad" /></View>
        <View style={{ flexGrow: 1, flexBasis: 120 }}><Field label={t('Dönem (YYYY-AA)')} value={period} onChangeText={setPeriod} maxLength={7} /></View>
        <View style={{ flexGrow: 1, flexBasis: 150 }}><Field label={t('Son ödeme (YYYY-AA-GG)')} value={due} onChangeText={setDue} maxLength={10} /></View>
      </Row>
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      <Row wrap>
        <Button title={t('İsteği gönder')} loading={busy} disabled={amt <= 0 || !o.master} onPress={submit} />
        <Button kind="quiet" title={t('Vazgeç')} onPress={() => done()} />
      </Row>
      {!o.master ? <Muted>{t('Önce master yönetici belirle; istek ona gider.')}</Muted> : null}
    </View>
  );
}

/** Kurum kartındaki son ödeme isteğinin kısa durumu (Hesaplar → Kurum kutusu da kullanır). */
export function lastPayLine(p: any) {
  if (!p) return t('Henüz ödeme isteği yok');
  return p.status === 'paid'
    ? t('Son ödeme {d} · ödendi · {sum}', { d: day(p.paid_at), sum: tl(p.amount) })
    : t('Ödeme bekliyor · {sum} · {ref}', { sum: tl(p.amount), ref: p.ref }) + (p.receipt ? ' · ' + t('dekont yüklendi') : '');
}

function OrgCard({ o, reload }: { o: any; reload: () => void }) {
  const c = useColors();
  const [mode, setMode] = useState<'' | 'edit' | 'master' | 'manage' | 'property' | 'pay'>('');
  const [err, setErr] = useState<string | null>(null);
  const [info, setInfo] = useState<string | null>(null);
  const [confirmDel, setConfirmDel] = useState(false);
  const [busyDel, setBusyDel] = useState(false);
  const sec = sectorOf(o.sector);
  // Sözleşmedeki adet aşıldıysa uyarı kalıcıdır; sözleşme güncellenince adet bir tıkla yeni sayıya çekilir.
  const over = o.units != null && (o.unit_count || 0) > o.units;
  const raise = async () => {
    setErr(null);
    try { await adminSaveOrg({ ...o, units: o.unit_count }); setInfo(null); reload(); } catch (e) { setErr(humanError(e)); }
  };
  const toggleStatus = async () => {
    setErr(null);
    try { await adminSaveOrg({ ...o, status: o.status === 'active' ? 'paused' : 'active' }); reload(); } catch (e) { setErr(humanError(e)); }
  };
  const doDelete = async () => {
    setBusyDel(true); setErr(null);
    try { await adminDeleteOrg(o.id); reload(); } catch (e) { setErr(humanError(e)); setBusyDel(false); }
  };
  if (mode === 'edit') return <OrgForm org={o} done={() => { setMode(''); reload(); }} />;
  return (
    <Card gap={8}>
      <Row between wrap>
        <View style={{ flex: 1, minWidth: 200 }}>
          <H2>{o.name}</H2>
          <Muted>{o.master ? t('Master: {name}', { name: [o.master.name, o.master.email].filter(Boolean).join(' · ') }) : o.master_invite ? t('Master daveti bekliyor: {code}', { code: o.master_invite }) : t('Master yönetici yok')}</Muted>
        </View>
        <Row gap={8} wrap>
          <Chip tone="accent" label={sec.label} />
          <Chip tone={o.status === 'active' ? 'ok' : 'bad'} label={o.status === 'active' ? t('Etkin') : t('Askıda')} />
        </Row>
      </Row>
      <Muted>{[t('{n} yönetici', { n: o.members }), o.units ? t('{n} birim (sözleşme)', { n: o.units }) : '', t('{n} mülk ekli', { n: o.unit_count || 0 }), o.contract_until ? t('Sözleşme bitişi {d}', { d: day(o.contract_until) }) : '',
        (o.modules || []).length + ' ' + t('modül')].filter(Boolean).join(' · ')}</Muted>
      <Muted>{[t('Açıklama kodu {code}', { code: o.pay_code || '—' }), lastPayLine(o.last_pay)].join(' · ')}</Muted>
      {over ? (
        <View style={{ backgroundColor: c.warnBg, borderRadius: radius.md, padding: 14, gap: 8 }}>
          <Text v="small" color={c.warnInk} style={{ fontFamily: fonts.bodyBold }}>{t('Sözleşmedeki adet aşıldı: {count} mülk var, sözleşme {limit} mülk için.', { count: o.unit_count, limit: o.units })}</Text>
          <Text v="small" color={c.warnInk}>{t('Müşteriyle sözleşmeyi güncelleyin; sonra adedi aşağıdan yeni sayıya çekin. Güncellenene kadar müşteri kendisi mülk ekleyemez.')}</Text>
          <Row><Button title={t('Sözleşme adedini {count} yap', { count: o.unit_count })} onPress={raise} /></Row>
        </View>
      ) : null}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      {info ? <Text v="small" color={c.okInk}>{info}</Text> : null}
      <Row wrap>
        {/* GYO, AVM, depo ve site kurumlarının portföyü birimlerdedir: birimleri kurumun yöneticisi Portföy/Site yöneticisi ekranından ekler. */}
        {o.master && !PORTFOLIO_SECTORS.includes(o.sector) ? <Button kind={mode === 'property' ? 'primary' : 'ghost'} title={t('Mülk ekle')} onPress={() => { setInfo(null); setMode(mode === 'property' ? '' : 'property'); }} /> : null}
        <Button kind={mode === 'manage' ? 'primary' : 'ghost'} title={t('Yöneticiler ve roller')} onPress={() => setMode(mode === 'manage' ? '' : 'manage')} />
        <Button kind={mode === 'master' ? 'primary' : 'ghost'} title={t('Master belirle')} onPress={() => setMode(mode === 'master' ? '' : 'master')} />
        <Button kind={mode === 'pay' ? 'primary' : 'ghost'} title={t('Ödeme iste')} onPress={() => { setInfo(null); setMode(mode === 'pay' ? '' : 'pay'); }} />
        <Button kind="ghost" title={t('Düzenle')} onPress={() => setMode('edit')} />
        <Button kind="quiet" title={o.status === 'active' ? t('Askıya al') : t('Etkinleştir')} onPress={toggleStatus} />
        {o.status !== 'active' ? <Button kind="ghost" title={t('Kurumu sil')} onPress={() => setConfirmDel(true)} style={{ borderColor: c.badInk }} /> : null}
      </Row>
      {confirmDel ? (
        <View style={{ gap: 8, padding: 14, borderRadius: radius.md, backgroundColor: c.badBg }}>
          <Text v="small" color={c.badInk} style={{ fontFamily: fonts.bodyXBold }}>{t('Bu kurumu silmek istediğine emin misin?')}</Text>
          <Text v="small" color={c.badInk}>{t('{name} kalıcı olarak silinir: yöneticileri, rolleri ve davetleri kaldırılır. Bu işlem geri alınamaz ve kayda yazılır.', { name: o.name })}{(o.unit_count || 0) > 0 ? ' ' + t('Kuruma bağlı {n} mülk silinmez; sahibinin hesabında bireysel mülk olarak kalır.', { n: o.unit_count }) : ''}</Text>
          <Row wrap>
            <Button kind="ghost" title={t('Vazgeç')} onPress={() => setConfirmDel(false)} />
            <Button title={t('Evet, sil')} loading={busyDel} onPress={doDelete} />
          </Row>
        </View>
      ) : null}
      {mode === 'pay' ? <OrgPayForm o={o} done={(m) => { setMode(''); if (m) { setInfo(m); reload(); } }} /> : null}
      <Row gap={8} align="center" wrap>
        <Seg value={o.auto_pay ? '1' : '0'} onChange={(v) => { setErr(null); orgAutoPay(o.id, v === '1').then(reload).catch((e) => setErr(humanError(e))); }}
          options={[['1', t('Aylık otomatik istek açık')], ['0', t('Kapalı')]]} />
        <Muted>{o.billing?.monthly_fee ? t('Her ayın 1’inde {sum} için istek açılır (son ödeme ayın 10’u).', { sum: tl(o.billing.monthly_fee) }) : t('Otomatik istek için kurumda aylık sözleşme bedeli girilmeli.')}</Muted>
      </Row>
      {mode === 'master' ? <MasterForm org={o} done={reload} /> : null}
      {mode === 'property' && o.master ? <AddProperty owner={{ id: o.master.id, name: o.master.name || o.name }} count={o.unit_count || 0} limit={o.units}
        done={(m) => { setMode(''); if (m) { setInfo(m); reload(); } }} /> : null}
      {mode === 'manage' ? <OrgManage oid={o.id} power={{ master: true, members: true, admin: true }} /> : null}
    </Card>
  );
}

/** Kurumlar bölümü. draft: "Talepler"deki kurumsal başvurudan "Kuruma çevir" ile gelen ön bilgi. */
export function Orgs({ draft, clearDraft, focus, clearFocus }: { draft?: OrgDraft | null; clearDraft?: () => void; focus?: string | null; clearFocus?: () => void }) {
  const c = useColors();
  const [list, setList] = useState<any[] | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [adding, setAdding] = useState(!!draft);
  const [f, setF] = useState('all');
  const reload = async () => { try { setList(await adminOrgs()); setErr(null); } catch (e) { setErr(humanError(e)); } };
  useEffect(() => { reload(); }, []);
  useEffect(() => { if (draft) setAdding(true); }, [draft]);
  // Hesaplar → Kurum kutusu → "Kurumda aç": yalnız o kurum gösterilir.
  const shown = (list || []).filter((o) => (focus ? o.id === focus : f === 'all' || o.sector === f));
  // Tüm sektörler her zaman görünür (kurumu olmayan sektör de: ör. henüz emlak ofisi yoksa "Emlak ofisi 0").
  const count = (k: string) => (list || []).filter((o) => o.sector === k).length;
  return (
    <Stack>
      {adding ? <OrgForm key={draft?.lead_id || draft?.master || 'new'} draft={draft} done={() => { setAdding(false); clearDraft && clearDraft(); reload(); }} />
        : <Button title={t('Yeni kurum')} onPress={() => setAdding(true)} style={{ alignSelf: 'flex-start' }} />}
      <Seg scroll value={f} onChange={setF} options={[['all', t('Hepsi') + ' ' + (list || []).length], ...SECTORS().map((s) => [s.key, s.label + ' ' + count(s.key)] as [string, string])]} />
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      {list || err ? null : <View style={{ alignItems: 'center', paddingVertical: 20 }}><Loader size={64} /></View>}
      {list && !list.length ? <Empty>{t('Henüz kurum yok. Kurumsal başvurudan “Kuruma çevir” ile ya da “Yeni kurum” ile açabilirsin.')}</Empty> : null}
      {list && list.length && !shown.length ? <Empty>{t('Bu sektörde henüz kurum yok.')}</Empty> : null}
      {focus ? <Button kind="ghost" title={t('Tüm kurumları göster')} onPress={() => clearFocus && clearFocus()} style={{ alignSelf: 'flex-start' }} /> : null}
      {shown.map((o) => <OrgCard key={o.id} o={o} reload={reload} />)}
    </Stack>
  );
}
