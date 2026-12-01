/* Kurum panelinde kişi ekleme ve davet (alt sayfa "site-kisi"): malik ya da kiracı için ad soyad, telefon ve isteğe bağlı
   e-posta. "Davet gönder"e basınca e-posta girildiyse davet e-postası kendiliğinden gider (site-invite fonksiyonu) ve
   telefon girildiyse WhatsApp hazır mesajla (kayıt bağlantısı ve davet kodu) açılır. Bağlantı açılınca kayıt formunda
   yalnız davetin site ve daire bilgisi görünür (bkz. katil.tsx → site_invite_info); kod sütunu istemciye kapalıdır, kod residentCode() ile okunur. */
import { useEffect, useState } from 'react';
import { Linking, Platform, View } from 'react-native';
import * as Clipboard from 'expo-clipboard';
import { t } from '../domain/i18n';
import { humanError, inviteLink } from '../domain/backend';
import { changeOwner, deleteResident, inviteState, kindLabel, leavePreview, leaveResident, markInvited, moveOutTenant, inviteText, inviteWa, residentCode, saveResident, sendSiteInvite, unitLabel } from '../domain/site';
import { monthYear, tl } from '../domain/util';
import { host } from '../domain/host';
import { waLink } from '../domain/wa';
import { Button, Field, PressScale, Text } from '../ui/kit';
import { fonts, radius, useColors } from '../ui/theme';
import { Muted, Note, Row, Stack } from './blocks';
import { Title } from './forms';
import { Pill } from './org';
import { MoveOutFields, moveOutPayload, moveOutStart, type MoveOutInfo } from './site-moveout';

const WA_GREEN = '#1F8F4E';
const okMail = (v: string) => !v.trim() || /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v.trim());

/** WhatsApp'ı açar. Web'de açılır pencere engellenmesin diye pencere tıklama anında açılıp sonra adrese yönlendirilir. */
function openWa(url: string, pre?: Window | null) {
  if (pre) { try { pre.location.href = url; return; } catch {} }
  Linking.openURL(url).catch(() => {});
}

export function SitePersonSheet({ oid, org, unit, commercial, person, manage, reload, close }:
  { oid: string; org: string; unit: any; commercial: boolean; person?: any; manage: boolean; reload: () => void; close: () => void }) {
  const c = useColors();
  const [p, setP] = useState<any>(person || null);
  const [f, setF] = useState({ role: 'kiraci', name: '', phone: '', email: '' });
  const [mailed, setMailed] = useState<boolean | 'throttled' | null>(null);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const label = unitLabel(unit);
  // Davet kodu sütunu istemciye kapalı: sunucu işleviyle (yalnız "Malik ve kiracılar" yetkisine) okunur.
  const [code, setCode] = useState<string>('');
  const pid = p ? p.id : null;
  const linked = !!(p && p.user_id);
  useEffect(() => {
    let alive = true;
    setCode('');
    if (pid && !linked) residentCode(pid).then((x: string) => { if (alive) setCode(x || ''); });
    return () => { alive = false; };
  }, [pid, linked]);

  // Ayrılış ve borç devri (Aşama 5a): borç varsa "eski sakinde kalsın" ya da "yeni sakine geçsin" seçilmeden kaydedilmez (varsayılan yok).
  const [leave, setLeave] = useState<any>(null);
  const [choice, setChoice] = useState<'' | 'eski' | 'yeni'>('');
  // Ticari çıkış (Aşama 5c + 5d): birimde sözleşme ya da depozito varsa "sözleşme bitti mi, sürüyor mu" sorulur (varsayılan yok);
  // bittiyse teslim ve depozito sonucu da girilir ve sözleşme birimin geçmişine yazılır; sürüyorsa yalnız kişi kaldırılır.
  const [mo, setMo] = useState<MoveOutInfo | null>(null);
  const [ends, setEnds] = useState<'' | 'bitti' | 'suruyor'>('');
  const startLeave = async () => {
    setErr(null);
    try {
      const pv = await leavePreview(p.id);
      if (pv && pv.lease) { setLeave(pv); setChoice(''); setEnds(''); setMo(moveOutStart(pv.lease)); return; }
      if (pv && pv.debts && pv.debts.length) { setLeave(pv); setChoice(''); setMo(null); return; }
      if (!(await host.ask({ title: t('{name} kaldırılsın mı?', { name: p.name || '—' }), body: inviteState(p) === 'linked' ? t('Hesabının bu kayıtla bağı kopar.') : t('Davet kodu geçersiz olur.'), ok: t('Kaldır'), danger: true }))) return;
      if (pv) await leaveResident(p.id, null); else await deleteResident(p.id);
      reload(); close();
    } catch (e) { setErr(humanError(e)); }
  };
  const finishLeave = async () => {
    setBusy(true); setErr(null);
    try {
      if (leave && leave.lease && mo && ends === 'bitti') await moveOutTenant(p.id, choice || null, moveOutPayload(leave.lease, mo));
      else await leaveResident(p.id, choice);
      reload(); close();
    } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  // Malik değişimi (Aşama 5b): yeni malikin bilgisi ve (borç varsa) borç seçimi; kaydedilince yeni malikin davet ekranı açılır.
  const [sale, setSale] = useState(false);
  const [nf, setNf] = useState({ name: '', phone: '', email: '' });
  const startSale = async () => {
    setErr(null);
    try { const pv = await leavePreview(p.id); setLeave(pv || { debts: [], total: 0 }); setChoice(''); setMo(null); setNf({ name: '', phone: '', email: '' }); setSale(true); }
    catch (e) { setErr(humanError(e)); }
  };
  const finishSale = async () => {
    if (!okMail(nf.email)) { setErr(t('E-posta adresini kontrol et.')); return; }
    setBusy(true); setErr(null);
    try { const row = await changeOwner(p.id, choice, nf); setLeave(null); setSale(false); setMailed(null); setP(row); reload(); }
    catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  const debts = leave && leave.debts ? leave.debts : [];

  const submit = async () => {
    if (!okMail(f.email)) { setErr(t('E-posta adresini kontrol et.')); return; }
    setErr(null); setBusy(true);
    const pre = Platform.OS === 'web' && f.phone.trim() && typeof window !== 'undefined' ? window.open('', '_blank') : null;
    try {
      const row = await saveResident(oid, { ...f, unit_id: unit.id });
      const m = await sendSiteInvite(row);
      setMailed(row.email ? m : null);
      setP({ ...row, invited_at: new Date().toISOString() });
      if (row.phone) openWa(await inviteWa(row, org, label, commercial), pre);
      else if (pre) pre.close();
      reload();
    } catch (e) { if (pre) pre.close(); setErr(humanError(e)); }
    setBusy(false);
  };

  if (!p) return (
    <Stack>
      <Title>{commercial ? t('Kiracı ekle') : t('Kişi ekle')}</Title>
      <Muted>{label}</Muted>
      {commercial ? null : (
        <Row gap={6}>
          <Pill label={t('Malik')} on={f.role === 'malik'} onPress={() => setF({ ...f, role: 'malik' })} />
          <Pill label={t('Kiracı')} on={f.role === 'kiraci'} onPress={() => setF({ ...f, role: 'kiraci' })} />
        </Row>
      )}
      <Field label={commercial ? t('Kiracı firma ya da ad soyad') : t('Ad soyad')} value={f.name} onChangeText={(v) => setF({ ...f, name: v })} maxLength={120} autoComplete="name" />
      <Field label={t('Telefon')} value={f.phone} onChangeText={(v) => setF({ ...f, phone: v })} keyboardType="phone-pad" maxLength={30} placeholder="05xx xxx xx xx" hint={t('Davet WhatsApp ile bu numaraya hazırlanır.')} />
      <Field label={t('E-posta (isteğe bağlı)')} value={f.email} onChangeText={(v) => setF({ ...f, email: v })} keyboardType="email-address" autoCapitalize="none" maxLength={200} hint={t('Girersen davet e-postası da gider.')} />
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      <Button block title={t('Davet gönder')} loading={busy} disabled={!f.name.trim()} onPress={submit} />
      <Button block kind="quiet" title={t('Vazgeç')} onPress={close} />
    </Stack>
  );

  const st = inviteState(p);
  const text = inviteText(org, label, code, commercial);
  const link = inviteLink(code);
  return (
    <Stack>
      <Title>{st === 'linked' ? p.name : t('Davet hazır')}</Title>
      <Muted>{[label, p.role === 'malik' ? t('Malik') : t('Kiracı'), p.phone, p.email].filter(Boolean).join(' · ')}</Muted>
      {st === 'linked' ? <Note>{t('Hesabı bağlı; aidat, duyuru ve taleplerini anahtar’dan izliyor.')}</Note> : (
        <>
          {mailed === true ? <Note ok>{t('Davet e-postası {email} adresine gönderildi.', { email: p.email })}</Note>
            : mailed === 'throttled' ? <Note warn>{t('Bu davet az önce gönderildi; birkaç dakika sonra yeniden dene.')}</Note>
            : mailed === false ? <Note warn>{t('Davet e-postası şu an gönderilemedi. WhatsApp ya da bağlantıyla gönderebilirsin.')}</Note>
            : !p.email ? <Muted>{t('E-posta girilmedi; daveti WhatsApp ya da bağlantıyla gönder.')}</Muted> : null}
          <View style={{ backgroundColor: c.surface, borderRadius: radius.md, borderWidth: 1, borderColor: c.line, padding: 16, alignItems: 'center', gap: 4 }}>
            <Text v="small" muted>{t('Davet kodu')}</Text>
            <Text v="h2" selectable style={{ letterSpacing: 4 }}>{code || '…'}</Text>
          </View>
          <PressScale onPress={() => { openWa(waLink(p.phone, text)); if (!p.invited_at) markInvited(p.id).then(reload); }} accessibilityRole="button" scaleTo={0.98}
            style={{ minHeight: 44, borderRadius: radius.pill, backgroundColor: WA_GREEN, alignItems: 'center', justifyContent: 'center' }}>
            <Text v="small" color="#fff" style={{ fontFamily: fonts.bodyXBold, fontSize: 15 }}>{t('WhatsApp ile gönder')}</Text>
          </PressScale>
          {/* Dar ekranda alt alta: düğme yazısı ikinci satıra geçmez. */}
          <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 10 }}>
            <Button kind="ghost" title={t('Bağlantıyı kopyala')} style={{ flexGrow: 1, flexBasis: 200 }} onPress={async () => {
              try { await Clipboard.setStringAsync(link); host.notify({ title: t('Kopyalandı'), body: t('Davet bağlantısı panoya alındı.'), icon: 'doc' }); } catch {}
            }} />
            {p.email ? <Button kind="ghost" title={t('E-postayı tekrar gönder')} style={{ flexGrow: 1, flexBasis: 200 }} onPress={async () => { setMailed(await sendSiteInvite(p)); reload(); }} /> : null}
          </View>
          <View style={{ backgroundColor: c.surface2, borderRadius: radius.md, padding: 12 }}><Text v="small" muted selectable>{text}</Text></View>
        </>
      )}
      {manage && !leave ? (
        <Row gap={8} wrap>
          {p.role === 'malik' && !commercial ? <Button kind="ghost" title={t('Malik değişti (satış)')} onPress={startSale} /> : null}
          <Button kind="quiet" title={t('Kişiyi kaldır')} onPress={startLeave} />
        </Row>
      ) : null}
      {manage && leave ? (
        <View style={{ gap: 10, borderWidth: 1, borderColor: c.line, borderRadius: radius.md, padding: 14 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{sale ? t('Malik değişimi') : leave.lease ? t('Kiracı çıkışı') : t('Ayrılış ve borç')}</Text>
          {!sale && leave.lease ? (
            <>
              <Text v="small">{t('Sözleşme bitti mi?')}</Text>
              <Row gap={6} wrap>
                <Pill label={t('Sözleşme bitti, kiracı çıkıyor')} on={ends === 'bitti'} onPress={() => setEnds('bitti')} />
                <Pill label={t('Sözleşme sürüyor, yalnız kişiyi kaldır')} on={ends === 'suruyor'} onPress={() => setEnds('suruyor')} />
              </Row>
              {Number(leave.lease.others) > 0 && !ends ? <Muted>{t('Bu birimde başka kiracı kaydı da var. Sözleşme onlarla sürüyorsa "Sözleşme sürüyor"u seç.')}</Muted> : null}
              {ends === 'suruyor' ? <Muted>{t('Birimdeki sözleşme ve depozito olduğu gibi kalır.')}</Muted> : null}
              {ends === 'bitti' && mo ? <MoveOutFields lease={leave.lease} f={mo} set={setMo} /> : null}
            </>
          ) : null}
          {sale ? (
            <>
              <Muted>{t('{name} malikliği sona erer ve arşivi açılır; siteye bağlı mülkünün bağlantısı kalkar. Dairedeki kiracı etkilenmez. Yeni malik eski ayları görmez.', { name: p.name || '—' })}</Muted>
              <Field label={t('Yeni malikin adı soyadı')} value={nf.name} onChangeText={(v) => setNf({ ...nf, name: v })} maxLength={120} autoComplete="name" />
              <Field label={t('Telefon')} value={nf.phone} onChangeText={(v) => setNf({ ...nf, phone: v })} keyboardType="phone-pad" maxLength={30} placeholder="05xx xxx xx xx" />
              <Field label={t('E-posta (isteğe bağlı)')} value={nf.email} onChangeText={(v) => setNf({ ...nf, email: v })} keyboardType="email-address" autoCapitalize="none" maxLength={200} />
            </>
          ) : null}
          {debts.length ? (
            <>
              <Note warn>{t('{name} için ödenmemiş {n} tahakkuk var, toplam {total}.', { name: p.name || '—', n: debts.length, total: tl(leave.total) })}</Note>
              {debts.slice(0, 12).map((d: any) => <Muted key={d.id}>{monthYear(d.month)} · {kindLabel(d.kind, d.title)} · {tl(d.due)}</Muted>)}
              <Text v="small">{t('Bu borç ne olsun?')}</Text>
              <Row gap={6} wrap>
                <Pill label={t('Eski sakinde kalsın')} on={choice === 'eski'} onPress={() => setChoice('eski')} />
                <Pill label={t('Yeni sakine geçsin')} on={choice === 'yeni'} onPress={() => setChoice('yeni')} />
              </Row>
              {choice === 'eski' ? <Muted>{t('Borç ayrılan kişinin döneminde kalır; arşivinde görür. Yönetim ve malik görmeye devam eder, yeni sakin görmez.')}</Muted> : null}
              {choice === 'yeni' ? <Muted>{t('Borç dairede kalır; daireye gelen yeni sakin de görür ve ödeyebilir.')}</Muted> : null}
            </>
          ) : null}
          <Row gap={8} wrap>
            {sale
              ? <Button title={t('Malik değişimini kaydet')} disabled={!nf.name.trim() || (debts.length > 0 && !choice)} loading={busy} onPress={finishSale} />
              : <Button title={t('Ayrılışı kaydet')} disabled={(debts.length > 0 && !choice) || (!!leave.lease && (!ends || (ends === 'bitti' && !(mo && mo.handover_on))))} loading={busy} onPress={finishLeave} />}
            <Button kind="quiet" title={t('Vazgeç')} onPress={() => { setLeave(null); setSale(false); setMo(null); setEnds(''); }} />
          </Row>
        </View>
      ) : null}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      <Button block kind="ghost" title={t('Tamam')} onPress={close} />
    </Stack>
  );
}

/** Toplu davet (alt sayfa "site-toplu-davet"): henüz davet edilmemiş herkes. E-postası olanlara davet e-postası tek seferde
    gider; yalnız telefonu olanlar için WhatsApp toplu gönderime izin vermediğinden "Sıradaki kişi" akışı: her dokunuşta bir
    sonraki kişinin hazır mesajı açılır ve kişi "davet gönderildi" olarak işaretlenir. */
export function SiteBulkInviteSheet({ org, commercial, people, reload, close }:
  { org: string; commercial: boolean; people: any[]; reload: () => void; close: () => void }) {
  const c = useColors();
  const withMail = people.filter((p) => p.email);
  const phoneOnly = people.filter((p) => !p.email && p.phone);
  const missing = people.filter((p) => !p.email && !p.phone);
  const [mailState, setMailState] = useState<'idle' | 'busy' | 'done'>('idle');
  const [mailed, setMailed] = useState({ ok: 0, fail: 0, n: 0 });
  const [next, setNext] = useState(0);

  const sendMails = async () => {
    setMailState('busy');
    let ok = 0, fail = 0, n = 0;
    for (const p of withMail) {
      const sent = await sendSiteInvite(p);
      // E-posta gitmese de kişide telefon varsa WhatsApp akışına düşer; burada yalnız sonucu sayarız (az önce gönderilmiş olan "gönderilemedi" sayılır).
      if (sent === true) ok++; else fail++;
      setMailed({ ok, fail, n: ++n });
    }
    setMailState('done');
    reload();
  };
  const waNext = async () => {
    const p = phoneOnly[next];
    if (!p) return;
    openWa(await inviteWa(p, org, p.unitLabel, commercial));
    await markInvited(p.id);
    setNext(next + 1);
    if (next + 1 >= phoneOnly.length) reload();
  };
  const cur = phoneOnly[next];
  return (
    <Stack>
      <Title>{t('Toplu davet')}</Title>
      <Muted>{t('{n} kişi henüz davet edilmedi.', { n: people.length })}</Muted>

      <View style={{ gap: 8, backgroundColor: c.surface, borderRadius: radius.md, borderWidth: 1, borderColor: c.line, padding: 14 }}>
        <Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{t('E-postası olan {n} kişi', { n: withMail.length })}</Text>
        <Muted>{t('Davet e-postası hepsine tek seferde gider; kayıt bağlantısı ve davet kodu içerir.')}</Muted>
        {mailState === 'idle' ? <Button title={t('{n} e-posta gönder', { n: withMail.length })} disabled={!withMail.length} onPress={sendMails} style={{ alignSelf: 'flex-start' }} />
          : <Text v="small" color={mailed.fail ? c.badInk : c.okInk}>{mailState === 'busy' ? t('Gönderiliyor… {n}/{m}', { n: mailed.n, m: withMail.length })
            : mailed.fail ? t('{a} e-posta gönderildi, {b} gönderilemedi. Gönderilemeyenleri kişinin satırından WhatsApp ile davet edebilirsin.', { a: mailed.ok, b: mailed.fail })
            : t('{a} e-posta gönderildi.', { a: mailed.ok })}</Text>}
      </View>

      <View style={{ gap: 8, backgroundColor: c.surface, borderRadius: radius.md, borderWidth: 1, borderColor: c.line, padding: 14 }}>
        <Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{t('Yalnız telefonu olan {n} kişi', { n: phoneOnly.length })}</Text>
        <Muted>{t('WhatsApp toplu gönderime izin vermez: her dokunuşta sıradaki kişinin hazır mesajı açılır, sen gönderirsin.')}</Muted>
        {cur ? (
          <>
            <Muted>{t('Sıradaki ({n}/{m})', { n: next + 1, m: phoneOnly.length })}: {cur.name || '—'} · {cur.unitLabel} · {cur.phone}</Muted>
            <PressScale onPress={waNext} accessibilityRole="button" accessibilityLabel={t('{name} kişisine WhatsApp ile gönder', { name: cur.name || '—' })} scaleTo={0.98}
              style={{ minHeight: 48, borderRadius: radius.pill, backgroundColor: WA_GREEN, alignItems: 'center', justifyContent: 'center', paddingHorizontal: 18, alignSelf: 'flex-start' }}>
              <Text v="small" color="#fff" style={{ fontFamily: fonts.bodyXBold }}>{t('WhatsApp ile gönder: {name}', { name: cur.name || '—' })}</Text>
            </PressScale>
          </>
        ) : <Text v="small" color={c.okInk}>{phoneOnly.length ? t('Hepsine gönderildi.') : t('Bu grupta kimse yok.')}</Text>}
      </View>

      {missing.length ? (
        <Note warn>{t('{n} kişinin telefonu da e-postası da yok: {list}. Bu kişileri telefon ya da e-postasıyla yeniden eklersen davet edebilirsin.', { n: missing.length, list: missing.slice(0, 6).map((p) => (p.name || '—') + ' (' + p.unitLabel + ')').join(', ') + (missing.length > 6 ? '…' : '') })}</Note>
      ) : null}
      <Button block kind="ghost" title={t('Tamam')} onPress={() => { reload(); close(); }} />
    </Stack>
  );
}
