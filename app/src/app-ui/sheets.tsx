/* Alt sayfalar (sheet). Her biri tek bir form ya da görünüm; kayıt işlemleri services.js'te. */
import { ReactNode, useEffect, useState } from 'react';
import { Image, Linking, Platform, Pressable, Share, Text as RNText, TextInput, View } from 'react-native';
import * as Clipboard from 'expo-clipboard';
import { myOrgs } from '../domain/org';
import { mySiteUnits, loadSiteAdmin, siteSearch } from '../domain/site';
import { PORTFOLIO_SECTORS, residentTitle, currentPortfolioOrg, sectionPath } from './site';
import { useRouter } from 'expo-router';
import {
  S, ui, setTheme, CATS, COST_OPTS, STEPS, EXPENSE_CATS, DEDUCTION_PRESETS, PROP_TYPES, DEPOSIT_KINDS, TENANT_KINDS, REQ_SUGGEST, isCommercial, docCatsFor
} from '../domain/state';
import { P, period, statusOf, remaining, ST, reminders, rentAt, expectedAt, moveOutSummary, search, otherPerson, payMap, statusFor, dueOf, aidatByTenant, METHOD } from '../domain/logic';
import { t, LANGS, getLang } from '../domain/i18n';
import { CONFIG, LIVE } from '../domain/config';
import { inviteLink, mediaSrc, sendInviteMail, humanError } from '../domain/backend';
import { formatIban, validIban } from '../domain/iban';
import TransferInfo from './TransferInfo';
import { act, submit } from '../domain/services';
import { access, trialDaysLeft, planLabel, unitsText, unitLimit, hasFeature, maxUnits, ownedCount, roomFor } from '../domain/billing';
import { useBillingPaused, useSmsOn } from '../domain/app-config';
import { finishTenancy } from './tenancy';
import { can, isTeam, memberRole, roleLabel } from '../domain/team';
import { TeamInviteSheet, TeamShareSheet, TeamMemberSheet } from './team';
import { toApp } from '../domain/nav';
import { tl, fmtFull, monthYear, parse, iso, t0, ago, okDueDay } from '../domain/util';
import { DueDayField } from './due-day';
import { Button, Chip, Field, PressScale, Text } from '../ui/kit';
import PasswordRules from '../auth/PasswordRules';
import { pwReady } from '../domain/sifre';
import { fonts, radius, useColors } from '../ui/theme';
import { Card, H2, Icon, IconBtn, Items, KV, Label, LI, List, Muted, Note, Row, Seg, Stack, Thumbs, Empty, FileLink, DownloadLink, ReviewChip } from './blocks';
import { Actions, Area, Choice, DateField, FileField, MoneyField, NumField, Text2, Title, Toggle, useVals } from './forms';
import { FormDocCard } from './belge-form';
import { useAuth } from '../auth/auth';
import { stopajLine, useGo } from './sections';
import { pickJson } from './media';
import { useStore } from './hooks';
import { useSheet } from './overlays';
import { PayButton } from '../ui/motion';
import { host } from '../domain/host';
import { MailPreviewSheet, MailReportSettings } from './report-mail';
import { JoinBanner } from './JoinCode';
import { residentRoleLabel, siteResidentOnly } from '../domain/site';
import { StorePurchaseSheet } from './store-purchase';
import { storeAvailable, storeReady, restoreStore, manageStore } from '../domain/iap';
import { pushPermission, enableDevicePush } from '../domain/native-push';
import { notifyKind } from '../domain/notify-kind';
import { NotifyIcon } from './notify-icon';

const NATIVE = Platform.OS === 'ios' || Platform.OS === 'android';
import { DevicePush } from './device-push';
import { PlanCard } from '../site/PlanCard';
import { AddressFields } from './address';
import { emptyAddress } from '../domain/address';
import { loadRates, rateFor } from '../domain/cpi';
import { EnterpriseForm } from '../site/EnterpriseForm';
import { plans as sitePlans } from '../site/content';
import { LegalDetailSheet, LegalSheet, legalAllowed } from './legal';
import { BlockedList, ReportSheet } from './moderation';
import { SiteBulkInviteSheet, SitePersonSheet } from './site-people';
import { RoleAddSheet, RoleAddTile } from './role-add';
import { LEGAL_PRICE } from '../domain/legal';

const propOf = (pid?: string) => (pid && (S as any).props[pid] ? P(pid) : P((S as any).myHome));
const reqOf = (p: any, id: string) => p.requests.find((r: any) => r.id === id);

/* ---------------- genel ---------------- */

function SearchSheet({ close }: { close: () => void }) {
  const go = useGo();
  const c = useColors();
  const [q, setQ] = useState('');
  // Site/portföy yöneticisi bağlamında kurumun kendi verisi (daire, talep, duyuru) taranır; mülk verisi değil.
  const org: any = currentPortfolioOrg();
  const [siteData, setSiteData] = useState<any>(null);
  useEffect(() => { if (org) loadSiteAdmin(org.id).then(setSiteData).catch(() => {}); }, [org?.id]);
  const results = org ? siteSearch(siteData, q, sectionPath) : search(q);
  return (
    <Stack>
      <Title>{t('Ara')}</Title>
      <Field label={org ? t('Daire, kişi, talep ya da duyuru ara') : t('Talep, belge, mesaj ya da mülk ara')} value={q} onChangeText={setQ} autoFocus />
      {q.trim().length < 2 ? <Empty>{org ? t('En az iki harf yaz. Daireler, sakinler, talepler ve duyurular taranır.') : t('En az iki harf yaz. Talep başlıkları, belge adları, mesajlar ve mülk bilgileri taranır.')}</Empty>
        : results.length ? <Items data={results as any[]} render={(r: any, last, i) => <LI key={r.go + r.title + i} last={last} onPress={() => { close(); go(r.go); }} title={r.title} sub={r.sub} right={<Icon name={r.icon} size={18} color={c.accent} />} />} />
        : <Empty>{t('Sonuç yok.')}</Empty>}
    </Stack>
  );
}

function InboxSheet({ close }: { close: () => void }) {
  useStore();
  const go = useGo();
  useEffect(() => { S.inbox.forEach((n: any) => { n.read = true; }); }, []);
  const rem = reminders();
  return (
    <Stack>
      <Row between><Title>{t('Bildirimler')}</Title>{S.inbox.length ? <Button kind="ghost" title={t('Geçmişi temizle')} onPress={() => act('clearInbox')} /> : null}</Row>
      <H2>{t('Hatırlatmalar')}</H2>
      {rem.length ? <Items data={rem as any[]} render={(r: any, last) => <LI key={r.t + r.b} last={last} onPress={() => { close(); go(r.go); }} title={r.t} sub={r.b} right={<Chip tone={r.w > 1 ? 'bad' : 'warn'} label={t('Git')} />} />} /> : <Muted>{t('Şu an hatırlatma yok.')}</Muted>}
      <H2>{t('Son olaylar')}</H2>
      {S.inbox.length ? <Items data={S.inbox.slice().reverse()} render={(n: any, last, i) => <LI key={i} last={last} left={<NotifyIcon kind={n.kind || notifyKind({ title: n.title, url: n.go })} />} title={n.title} sub={n.body} right={<Muted>{ago(n.at)}</Muted>} />} /> : <Muted>{t('Henüz olay yok.')}</Muted>}
    </Stack>
  );
}

function subSummary() {
  const a: any = access();
  if (a.subscribed) return planLabel(a.plan || a.productId) + ' · ' + t('Aktif');
  if (a.inTrial) return t('Deneme · {n} gün kaldı', { n: trialDaysLeft(a) });
  return t('Deneme süresi bitti');
}

function NumSetting({ label, k, min, max }: { label: string; k: string; min: number; max: number }) {
  const [v, setV] = useState(String((S as any).settings[k]));
  return (
    <Row between>
      <Text v="small" style={{ flex: 1 }}>{label}</Text>
      <View style={{ width: 84 }}>
        <Field label="" accessibilityLabel={label} value={v} keyboardType="numeric" onChangeText={(x) => { const n = x.replace(/\D/g, ''); setV(n); }}
          onBlur={() => { const n = Math.min(max, Math.max(min, Number(v) || min)); setV(String(n)); act('setSetting', { k, v: n }); }} />
      </View>
    </Row>
  );
}

/** Açık / kapalı ayar; kayıtlı değer yoksa açık sayılır. */
function OnOff({ label, k, defaultOn = true }: { label: string; k: string; defaultOn?: boolean }) {
  const cur = (S as any).settings[k];
  const on = cur === undefined ? defaultOn : cur !== false;
  return <Toggle label={label} on={on} onChange={(b) => act('setSetting', { k, v: b, bool: true })} />;
}

/** Ayarlar > Hesap: ad, telefon, e-posta ve şifre değişikliği. */
function ProfileForm() {
  const { user, saveProfile, changeEmail, changePassword } = useAuth();
  const c = useColors();
  const [name, setName] = useState(user?.name || '');
  const [phone, setPhone] = useState(user?.phone || '');
  const [email, setEmail] = useState('');
  const [cur, setCur] = useState('');
  const [next, setNext] = useState('');
  const [next2, setNext2] = useState('');
  const [busy, setBusy] = useState('');
  const [msg, setMsg] = useState<Record<string, { ok: boolean; text: string }>>({});
  const run = async (k: string, fn: () => Promise<string | null>, ok: string, after?: () => void) => {
    setBusy(k);
    const e = await fn();
    setBusy('');
    if (e && e !== 'CONFIRM') { setMsg({ ...msg, [k]: { ok: false, text: e } }); return; }
    setMsg({ ...msg, [k]: { ok: true, text: e === 'CONFIRM' ? t('Onay bağlantısını yeni adresine gönderdik. Bağlantıya tıklayınca e-postan değişir.') : ok } });
    after?.();
  };
  const Out = ({ k }: { k: string }) => msg[k] ? <Text v="small" color={msg[k].ok ? c.okInk : c.badInk} accessibilityLiveRegion="polite">{msg[k].text}</Text> : null;
  return (
    <Stack>
      <Card gap={14}>
        <H2>{t('Profil')}</H2>
        <Field label={t('Ad soyad')} value={name} onChangeText={setName} autoComplete="name" />
        <Field label={t('Telefon')} value={phone} onChangeText={setPhone} keyboardType="phone-pad" autoComplete="tel" placeholder="05xx xxx xx xx" />
        <Out k="profil" />
        <Button title={t('Kaydet')} loading={busy === 'profil'}
          onPress={() => run('profil', () => saveProfile({ name, phone }), t('Profilin güncellendi.'))} />
      </Card>
      <Card gap={14}>
        <H2>{t('E-posta adresi')}</H2>
        <Muted>{t('Şu anki adresin')}: {user?.email}</Muted>
        <Field label={t('Yeni e-posta')} value={email} onChangeText={setEmail} keyboardType="email-address" autoCapitalize="none" autoComplete="email" />
        <Out k="eposta" />
        <Button kind="ghost" title={t('E-postayı değiştir')} loading={busy === 'eposta'} disabled={!email.trim()}
          onPress={() => run('eposta', () => changeEmail(email), t('E-posta adresin güncellendi.'), () => setEmail(''))} />
      </Card>
      <Card gap={14}>
        <H2>{t('Şifre')}</H2>
        <Field label={t('Mevcut şifre')} value={cur} onChangeText={setCur} secureTextEntry autoComplete="current-password" />
        <Field label={t('Yeni şifre')} value={next} onChangeText={setNext} secureTextEntry autoComplete="new-password" />
        <Field label={t('Şifre (tekrar)')} value={next2} onChangeText={setNext2} secureTextEntry autoComplete="new-password" />
        <PasswordRules pw={next} pw2={next2} />
        <Out k="sifre" />
        <Button kind="ghost" title={t('Şifreyi değiştir')} loading={busy === 'sifre'} disabled={!cur || !pwReady(next, next2)}
          onPress={() => run('sifre', () => changePassword(cur, next), t('Şifren değişti.'), () => { setCur(''); setNext(''); setNext2(''); })} />
      </Card>
    </Stack>
  );
}

/** Yenilenen etkin bir App Store / Google Play aboneliği varsa mağazanın adı, yoksa null (hesap silme uyarısı için). */
function storeSubscription(): string | null {
  const a: any = access();
  if (!a.subscribed || a.willRenew === false) return null;
  return a.store === 'app_store' ? 'App Store' : a.store === 'play_store' ? 'Google Play' : null;
}

/** Hesap silme onayı ve silme. auth.tsx → deleteAccount() hata metni (başarıda null) döner ve başarısızlıkta oturumu açık tutar:
    hata gösterilir, ekrandan çıkılmaz. */
async function confirmAndDeleteAccount(deleteAccount: () => Promise<string | null>, router: any, close: () => void) {
  if (!await host.ask({ title: t('Hesabın silinsin mi?'), body: t('Hesabın ve tüm verilerin kalıcı olarak silinir. Önce verini Yardım sekmesinden indirebilirsin.'), ok: t('Hesabı sil'), danger: true })) return;
  let e: string | null = null;
  try { e = await deleteAccount(); } catch (x) { e = humanError(x); }
  if (e) { host.notify({ title: t('Hesap silinemedi'), body: e, icon: 'bell' }); return; }
  close(); router.replace('/');
}

/** Etkin mağaza aboneliği varken hesap silme: önce aboneliğin mağazadan iptal edilmesi gerektiğini söyler (Apple 5.1.1). */
function DeleteAccountSheet({ close }: { close: () => void }) {
  const { deleteAccount } = useAuth();
  const router = useRouter();
  const store = storeSubscription() || (Platform.OS === 'ios' ? 'App Store' : 'Google Play');
  const canManage = NATIVE && storeAvailable();
  return (
    <Stack>
      <Title>{t('Hesabın silinsin mi?')}</Title>
      <Note warn>{t('Aktif bir {store} aboneliğin var. Hesabı silmek aboneliği iptal etmez; iptal etmezsen ücret alınmaya devam eder. Önce aboneliği {store} ayarlarından iptal et, sonra hesabını sil.', { store })}</Note>
      {canManage ? <Button block title={t('Aboneliği yönet')} onPress={() => { manageStore().catch(() => {}); }} /> : null}
      <Button kind="ghost" block title={t('Aboneliği iptal ettim, hesabı sil')} onPress={() => confirmAndDeleteAccount(deleteAccount, router, close)} />
      <Button kind="quiet" block title={t('Vazgeç')} onPress={close} />
    </Stack>
  );
}

/** Ayarlar → Bildirimler (telefon): bu cihazda anlık bildirimi açma. İzin yalnızca "Aç"a basınca sorulur; reddedilmişse ayarlara yönlendirir. */
function NativePushRow() {
  const [st, setSt] = useState<string>('off');
  const [busy, setBusy] = useState(false);
  useEffect(() => { if (NATIVE) pushPermission().then(setSt).catch(() => setSt('off')); }, []);
  if (!NATIVE || st === 'off') return null;
  const hint = st === 'on' ? t('Bu cihaza anlık bildirim geliyor.')
    : st === 'denied' ? t('Bildirim izni telefon ayarlarında kapalı. Ayarlardan anahtar için bildirimlere izin ver.')
    : t('Kira, talep ve duyurular bu cihaza anında gelsin.');
  return (
    <View testID="native-push" style={{ gap: 6, paddingVertical: 6 }}>
      <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 12 }}>
        <Text v="small" style={{ flex: 1, fontFamily: fonts.bodyBold }}>{t('Bu cihazda anlık bildirim')}</Text>
        {st === 'ask' ? <Button title={t('Aç')} loading={busy} onPress={async () => { setBusy(true); setSt(await enableDevicePush()); setBusy(false); }} /> : null}
        {st === 'denied' ? <Button kind="ghost" title={t('Ayarları aç')} onPress={() => { Linking.openSettings().catch(() => {}); }} /> : null}
      </View>
      <Muted>{hint}</Muted>
    </View>
  );
}

/** Bildirim izninden önce kısa açıklama (ikinci oturumdan itibaren, bkz. uygulama/_layout.tsx → PushPrimer). Sistem penceresi yalnızca "Bildirimleri aç" ile çıkar. */
function PushPrimeSheet({ close }: { close: () => void }) {
  const [busy, setBusy] = useState(false);
  return (
    <Stack>
      <Title>{t('Bildirimler açılsın mı?')}</Title>
      <Muted>{t('Kira günü, ödeme, talep ve mesajlar telefonuna anında gelsin. Sonraki adımda telefonun bildirim izni soracak. İstediğin zaman Ayarlar → Bildirimler’den kapatabilirsin.')}</Muted>
      <Button block title={t('Bildirimleri aç')} loading={busy} onPress={async () => { setBusy(true); await enableDevicePush(); setBusy(false); close(); }} />
      <Button kind="quiet" block title={t('Şimdi değil')} onPress={close} />
    </Stack>
  );
}

/** Ayarlar: dört sekme, her sekmede yalnız gerekli seçenekler. Gün eşikleri "Hatırlatma zamanları" altında gizli.
    Hem yan menüdeki Ayarlar sayfasında (`page`) hem de eski bağlantılar için sayfa olarak açılır. */
export function SettingsBody({ close, page }: { close: () => void; page?: boolean }) {
  useStore();
  const { open } = useSheet();
  const { user, signOut, deleteAccount } = useAuth();
  const router = useRouter();
  const c = useColors();
  const [tab, setTab] = useState<'hesap' | 'bildirim' | 'gorunum' | 'yardim'>('hesap');
  const [timing, setTiming] = useState(false);
  const owner = ui.role === 'landlord' && !isTeam();
  const roleText = isTeam()
    ? t('Ekip üyesi') + (S.order.length && new Set(S.order.map((id: string) => memberRole(id))).size === 1 ? ' · ' + roleLabel(memberRole(S.order[0])) : '')
    : ui.role === 'landlord' ? t('Mülk sahibi') : siteResidentOnly() ? residentRoleLabel() : t('Kiracı');
  // Bildirim grupları: kira (mülkü olan ya da bir mülke kiracı olarak bağlı), site aidatı (sakin), site yönetimi (yönetici).
  // Kira grubu: mülkü olan, bir mülke bağlı ya da ekipte olan kişi; hiç mülkü ve kurumu olmayan yeni mülk sahibi de (mülk ekleyecek).
  // Kurum yöneticisi mülk sahibi hesabıyla açılır; kiralık mülkü yoksa kira bildirimleri ona anlamsız.
  const rentUser = S.order.length > 0 || !!(S as any).myHome || isTeam() || (ui.role === 'landlord' && !myOrgs().length);
  const manages = myOrgs().filter((o: any) => PORTFOLIO_SECTORS.includes(o.sector));
  const mgr = (perm: string) => manages.some((o: any) => o.master || (o.perms || []).includes(perm));
  const siteOrg = manages.some((o: any) => o.sector === 'site');
  // SMS satırı: kişinin alabileceği hatırlatmalar.
  const sms = useSmsOn();
  const smsLabel = rentUser && mySiteUnits().length ? t('SMS (kira, aidat, sözleşme ve sigorta hatırlatmaları)')
    : rentUser ? t('SMS (kira, sözleşme ve sigorta hatırlatmaları)')
    : mySiteUnits().length ? t('SMS (aidat hatırlatmaları)') : t('SMS');
  const link = (title: string, url: string) => <LI key={title} title={title} onPress={() => Linking.openURL(url).catch(() => {})} right={<Muted>›</Muted>} />;
  return (
    <Stack>
      {page ? null : <Title>{t('Ayarlar')}</Title>}
      <Seg scroll value={tab} onChange={(v: any) => setTab(v)} options={[['hesap', t('Hesap')], ['bildirim', t('Bildirimler')], ['gorunum', t('Görünüm')], ['yardim', t('Yardım')]]} />

      {tab === 'hesap' ? (
        <Stack>
          <Card gap={4}>
            <Text v="body" style={{ fontFamily: fonts.bodyXBold }}>{user?.name || user?.email || ''}</Text>
            <Muted>{user?.email}{user?.email ? ' · ' : ''}{roleText}</Muted>
          </Card>
          {owner ? (
            <PressScale onPress={() => open('abonelik')} accessibilityRole="button" scaleTo={0.99} style={{ padding: 16, borderRadius: radius.lg, backgroundColor: c.tile, gap: 2 }}>
              <Label>{t('Paketin')}</Label>
              <Row between><Text v="body" style={{ fontFamily: fonts.bodyBold }}>{subSummary()}</Text><Muted>›</Muted></Row>
            </PressScale>
          ) : null}
          {mySiteUnits().length ? (
            <PressScale onPress={() => { if (!page) close(); router.push('/uygulama/sitem' as any); }} accessibilityRole="link" scaleTo={0.99} style={{ padding: 16, borderRadius: radius.lg, backgroundColor: c.tile, gap: 2 }}>
              <Label>{residentTitle(mySiteUnits())}</Label>
              <Row between><Text v="body" style={{ fontFamily: fonts.bodyBold }}>{t('Aidat, duyurular ve yönetime talep')}</Text><Muted>›</Muted></Row>
            </PressScale>
          ) : null}
          {myOrgs().some((o: any) => PORTFOLIO_SECTORS.includes(o.sector)) ? (
            <PressScale onPress={() => { if (!page) close(); router.push('/uygulama/site' as any); }} accessibilityRole="link" scaleTo={0.99} style={{ padding: 16, borderRadius: radius.lg, backgroundColor: c.tile, gap: 2 }}>
              <Label>{myOrgs().some((o: any) => o.sector === 'site') ? t('Site yönetimi') : t('Portföy yönetimi')}</Label>
              <Row between><Text v="body" style={{ fontFamily: fonts.bodyBold }}>{t('Birimler, aidat, giderler, duyurular')}</Text><Muted>›</Muted></Row>
            </PressScale>
          ) : null}
          {myOrgs().length ? (
            <PressScale onPress={() => { if (!page) close(); router.push('/uygulama/kurum' as any); }} accessibilityRole="link" scaleTo={0.99} style={{ padding: 16, borderRadius: radius.lg, backgroundColor: c.tile, gap: 2 }}>
              <Label>{t('Kurum')}</Label>
              <Row between><Text v="body" style={{ fontFamily: fonts.bodyBold }}>{myOrgs().map((o: any) => o.name).join(', ')}</Text><Muted>›</Muted></Row>
            </PressScale>
          ) : null}
          {siteResidentOnly() ? <OtherHomeCode /> : null}
          {LIVE && !isTeam() ? <RoleAddTile /> : null}
          <ProfileForm />
          {LIVE ? <BlockedList /> : null}
          <Button kind="ghost" block title={t('Çıkış yap')} onPress={async () => { close(); await signOut(); router.replace('/'); }} />
          <Button kind="quiet" block title={t('Hesabı sil')} onPress={() => {
            // Etkin bir mağaza aboneliği varsa önce uyarı: hesabı silmek mağaza aboneliğini iptal etmez.
            if (storeSubscription()) open('hesap-sil');
            else confirmAndDeleteAccount(deleteAccount, router, close);
          }} />
        </Stack>
      ) : null}

      {tab === 'bildirim' ? (
        <Stack>
          <Muted>{t('Hangi durumlarda haber almak istediğini seç.')}</Muted>
          {rentUser ? (
            <>
              <Label>{t('Kira')}</Label>
              <Card gap={4}>
                <OnOff label={t('Kira günü yaklaşırken')} k="remindRent" />
                <OnOff label={t('Kira gecikince')} k="lateNotice" />
                <OnOff label={t('Talep güncellemeleri')} k="reqUpdates" />
                <OnOff label={t('Sözleşme yenileme')} k="remindRenew" />
                {ui.role === 'landlord' ? <OnOff label={t('DASK ve sigorta bitişi')} k="remindIns" /> : null}
                <OnOff label={t('Tahliye tarihi')} k="remindEvict" />
              </Card>
            </>
          ) : null}
          {mySiteUnits().length ? (
            <>
              <Label>{t('Site aidatı')}</Label>
              <Card gap={4}>
                <OnOff label={t('Site aidatı hatırlatmaları')} k="remindAidat" />
                {/* Malik, aidatını kiracının ödediği dairede gecikme ve ödendi bildirimi alır (sunucu: site_malik_late, site_malik_paid). */}
                {mySiteUnits().some((u: any) => u.role === 'malik' && u.payer_effective === 'kiraci') ? <OnOff label={t('Kiracım aidatı geciktirince')} k="malikAidat" /> : null}
                {/* En az 2 dairesi olan malike ayın 1'inde özet e-postası (sunucu: site_malik_summary). */}
                {mySiteUnits().filter((u: any) => u.role === 'malik').length >= 2 ? <OnOff label={t('Aylık aidat özeti (e-posta)')} k="malikOzet" /> : null}
              </Card>
            </>
          ) : null}
          {manages.length ? (
            <>
              <Label>{siteOrg ? t('Site yönetimi') : t('Portföy yönetimi')}</Label>
              <Card gap={4}>
                {mgr('payments.approve') ? <OnOff label={t('Dekont geldiğinde')} k="siteReceipt" /> : null}
                {mgr('requests.manage') ? <OnOff label={t('Yeni talep açıldığında')} k="siteRequest" /> : null}
                {mgr('charges.manage') || mgr('payments.approve')
                  ? <OnOff label={siteOrg ? t('Aidatı geciken daireler (haftalık özet)') : t('Kirası geciken birimler (haftalık özet)')} k="siteLate" /> : null}
                {mgr('reports.view') ? <OnOff label={t('Yönetim raporu (aylık ve yıllık e-posta)')} k="siteReport" /> : null}
              </Card>
            </>
          ) : null}
          <Label>{t('Nereden haber alayım?')}</Label>
          <Card gap={4}>
            <OnOff label={t('Telefon ve tarayıcı bildirimi')} k="push" />
            <DevicePush />
            <NativePushRow />
            <OnOff label={t('E-posta')} k="email" />
            {/* anahtar duyuruları (yönetici paneli › Duyurular); e-postadaki "Duyuru e-postalarını alma" bağlantısı da bunu kapatır. */}
            <OnOff label={t('Duyuru e-postaları')} k="duyuruMail" />
            {/* SMS yalnız sunucuda açıldıysa görünür (app_config.sms_enabled; Netgsm bağlanınca açılır, docs/sms.md). */}
            {!sms ? null : hasFeature('sms')
              ? <OnOff label={smsLabel} k="sms" />
              : (
                <PressScale onPress={() => { if (NATIVE) open('magaza-satin-al', { plan: 'bes' }); else { host.closeSheet(); host.go('/satin-al?plan=bes'); } }} accessibilityRole="link" accessibilityLabel={t('SMS hatırlatmaları Profesyonel paketinde. Profesyonel’e geç.')} scaleTo={0.99}
                  style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 12, paddingVertical: 6 }}>
                  <Text v="small" muted style={{ flex: 1, fontFamily: fonts.bodyBold }}>{smsLabel}</Text>
                  <Chip tone="accent" label={t('Profesyonel’e özel')} />
                </PressScale>
              )}
          </Card>
          {sms && !user?.phone ? <Muted>{t('SMS için Hesap sekmesinden telefon numaranı ekle.')}</Muted> : null}
          {owner && rentUser ? (
            <>
              <Label>{t('Rapor e-postası')}</Label>
              <Card gap={4}><MailReportSettings /></Card>
            </>
          ) : null}
          <PressScale onPress={() => setTiming(!timing)} accessibilityRole="button" aria-expanded={timing}>
            <Text v="small" color={c.accentText} style={{ fontFamily: fonts.bodyBold }}>{timing ? t('Hatırlatma zamanlarını gizle') : t('Hatırlatma zamanlarını değiştir')}</Text>
          </PressScale>
          {timing ? (
            <Card gap={8}>
              <NumSetting label={t('Kira günü (gün önce)')} k="rentDays" min={0} max={15} />
              <NumSetting label={t('Sözleşme yenileme (gün önce)')} k="renewDays" min={7} max={120} />
              {ui.role === 'landlord' ? <NumSetting label={t('DASK ve sigorta (gün önce)')} k="insDays" min={7} max={90} /> : null}
              <NumSetting label={t('Tahliye tarihi (gün önce)')} k="evictDays" min={7} max={180} />
            </Card>
          ) : null}
        </Stack>
      ) : null}

      {tab === 'gorunum' ? (
        <Stack>
          <H2>{t('Tema')}</H2>
          <Seg value={S.theme === 'dark' ? 'dark' : 'light'} onChange={(v) => act('theme', { v })} options={[['light', t('Açık')], ['dark', t('Koyu')]]} />
          <H2>{t('Dil')}</H2>
          <Seg value={getLang()} onChange={(v) => act('lang', { v })} options={LANGS as any} />
        </Stack>
      ) : null}

      {tab === 'yardim' ? (
        <Stack>
          <List>
              {legalAllowed() ? <LI title={t('Hukuki süreç desteği')} sub={t('Gecikme, artış, tahliye, depozito · {price}', { price: tl(LEGAL_PRICE()) })} onPress={() => open('hukuki', {})} right={<Muted>›</Muted>} /> : null}
              {link(t('Destek merkezi ve sık sorulanlar'), CONFIG.legal.support)}
              <LI title={t('Bize yaz')} sub={CONFIG.supportEmail} onPress={() => open('destek-talebi', { kind: 'genel' })} right={<Muted>›</Muted>} />
              {link(t('Kullanım ve abonelik koşulları'), CONFIG.legal.terms)}
              {link(t('Gizlilik ve KVKK aydınlatma metni'), CONFIG.legal.privacy)}
            <LI last title={t('Hesap silme bilgisi')} onPress={() => Linking.openURL(CONFIG.legal.deletion).catch(() => {})} right={<Muted>›</Muted>} />
          </List>
          <H2>{t('Bizi takip et')}</H2>
          <List>
            {CONFIG.social.map((s, i) => <LI key={s.key} last={i === CONFIG.social.length - 1} title={s.name} onPress={() => Linking.openURL(s.url).catch(() => {})} right={<Muted>›</Muted>} />)}
          </List>
          <H2>{t('Verilerin')}</H2>
          {ui.role === 'landlord' ? <Button kind="ghost" block title={t('Ödeme ve giderleri Excel olarak indir')} onPress={() => act('exportXlsx')} /> : null}
          <Button kind="ghost" block title={t('Tüm verimi indir (JSON)')} onPress={() => act('exportData')} />
          {LIVE ? <Button kind="ghost" block title={t('Eski kiracılıklarım ve arşiv')} onPress={() => { host.closeSheet(); host.go('/uygulama/arsiv'); }} /> : null}
          {LIVE ? null : (
            <>
              <Button kind="ghost" block title={t('Yedekten geri yükle')} onPress={async () => { const text = await pickJson(); if (text) act('importData', { text }); }} />
              <Button kind="quiet" block title={t('Örnek veriyi sıfırla')} onPress={() => act('reset')} />
              <Muted>{t('Bu sürümde veriler yalnızca bu cihazda saklanır.')}</Muted>
            </>
          )}
        </Stack>
      ) : null}
    </Stack>
  );
}

function MapSheet({ close }: { close: () => void }) {
  const go = useGo();
  const items: [string, string, string][] = ui.role === 'tenant'
    ? [[t('Panel'), '/kiraci', 'home'], [t('Ödemeler'), '/kiraci/odemeler', 'card'], [t('Talepler'), '/kiraci/talepler', 'wrench'], [t('Mesajlar'), '/kiraci/mesajlar', 'chat'], [t('Belgeler'), '/kiraci/belgeler', 'doc'], [t('Giriş tutanağı'), '/kiraci/belgeler/tutanak', 'key'], [t('Çıkış ve depozito'), '/kiraci/belgeler/cikis', 'key'], [t('Takvim'), '/kiraci/takvim', 'calendar']]
    : [[t('Portföy'), '/mulk-sahibi', 'grid'], ...(S.order as string[]).map((id) => [(S as any).props[id].name, '/mulk-sahibi/mulk/' + id, 'home'] as [string, string, string]), [t('Tüm talepler'), '/mulk-sahibi/talepler', 'wrench'], [t('Mesajlar'), '/mulk-sahibi/mesajlar', 'chat'], [t('Takvim'), '/mulk-sahibi/takvim', 'calendar'], [t('Rapor'), '/mulk-sahibi/rapor', 'chart']];
  return (
    <Stack>
      <Title>{t('Ekran haritası')}</Title>
      <Items data={items} render={([label, path, icon], last) => <LI key={path} last={last} onPress={() => { close(); go(path); }} title={label} right={<Icon name={icon} size={18} />} />} />
    </Stack>
  );
}

function TextSheet() {
  const c = useColors();
  const txt = ui.text || { title: t('Metin'), body: '' };
  return (
    <Stack>
      <Title>{txt.title}</Title>
      <View style={{ backgroundColor: c.surface, borderRadius: radius.md, borderWidth: 1, borderColor: c.line, padding: 14 }}><Text v="small" selectable style={{ lineHeight: 21 }}>{txt.body}</Text></View>
      <Row>
        <Button title={t('Kopyala')} style={{ flex: 1 }} onPress={async () => { try { await Clipboard.setStringAsync(txt.body); host.notify({ title: t('Kopyalandı'), body: t('Metin panoya alındı.'), icon: 'doc' }); } catch {} }} />
        <Button kind="ghost" title={t('İndir')} style={{ flex: 1 }} onPress={() => act('downloadText')} />
      </Row>
    </Stack>
  );
}

/* ---------------- talepler ---------------- */

function NewReqSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const { v, set } = useVals({ cat: 'Arıza', title: '', desc: '', urgency: 'Normal' });
  const [files, setFiles] = useState<any[]>([]);
  const [err, setErr] = useState('');
  const sugg: string[] = (REQ_SUGGEST as any)[p.type] || (REQ_SUGGEST as any)['Konut'];
  return (
    <Stack>
      <Title>{t('Yeni talep')}</Title>
      <Choice label={t('Tür')} options={CATS} v={v} set={set} k="cat" render={t} />
      <Text2 label={t('Başlık')} v={v} set={set} k="title" maxLength={80} placeholder={t('Ör. Mutfak musluğu damlatıyor')} error={err} />
      <Row wrap gap={6}>{sugg.map((x) => <PressScale key={x} onPress={() => set('title', t(x))}><Chip label={t(x)} /></PressScale>)}</Row>
      <Area label={t('Açıklama')} v={v} set={set} k="desc" placeholder={t('Ne zamandır sürüyor, nerede, nasıl?')} />
      <Choice label={t('Aciliyet')} options={['Normal', 'Acil']} v={v} set={set} k="urgency" render={t} />
      <FileField label={t('Fotoğraf')} kind="photos" files={files} setFiles={setFiles} max={4} camera />
      <Actions onCancel={close} submitLabel={t('Talebi gönder')} onSubmit={async () => { if (!v.title.trim()) { setErr(t('Başlık gerekli.')); return; } await submit('newReq', { ...v, pid: p.id, files }); }} />
    </Stack>
  );
}

function QuotesSection({ p, r }: { p: any; r: any }) {
  const { open } = useSheet();
  const quotes = r.quotes || [];
  const tenant = ui.role === 'tenant';
  const landlord = ui.role === 'landlord' && can(p.id, 'request');
  const mayAdd = landlord || tenant;                // teklifi ve faturayı iki taraf da ekler; usta seçimi mülk sahibinindir
  if (!quotes.length && !mayAdd && !r.invoice) return null;
  const byLabel = (q: any) => (q.by === 'tenant' ? t('Kiracı ekledi') : t('Mülk sahibi ekledi'));
  return (
    <Card gap={8}>
      <Row between><H2>{t('Usta ve teklifler')}</H2>{mayAdd && r.status < 3 ? <Button kind="ghost" title={t('Teklif')} icon={<Icon name="plus" size={15} />} onPress={() => open('teklif', { pid: p.id, id: r.id })} /> : null}</Row>
      {quotes.length ? quotes.slice().sort((a: any, b: any) => a.amount - b.amount).map((q: any) => (
        <Row key={q.id} between style={{ paddingVertical: 4 }}>
          <View style={{ flex: 1 }}><Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{q.vendor}</Text><Muted>{tl(q.amount)}{q.note ? ' · ' + q.note : ''}</Muted><Muted>{byLabel(q)}</Muted></View>
          <Row gap={6}>
            {q.chosen ? <Chip tone="ok" label={t('Seçildi')} /> : landlord && r.status < 3 ? <Button kind="ghost" title={t('Seç')} onPress={() => act('chooseQuote', { pid: p.id, id: r.id, q: q.id })} /> : null}
            {q.phone ? <IconBtn name="phone" size={16} label={t('{name} ara|telefon', { name: q.vendor })} onPress={() => Linking.openURL('tel:' + q.phone).catch(() => {})} /> : null}
            {!q.chosen && (landlord || (tenant && q.by === 'tenant')) ? <IconBtn name="x" size={16} label={q.vendor} onPress={() => act('removeQuote', { pid: p.id, id: r.id, q: q.id })} /> : null}
          </Row>
        </Row>
      )) : <Muted>{t('Henüz teklif yok. Ustalardan aldığın fiyatları ekleyip karşılaştırabilirsin.')}</Muted>}
      {tenant && quotes.length && !quotes.some((q: any) => q.chosen) ? <Muted>{t('Teklifi mülk sahibi seçer.')}</Muted> : null}
      {r.invoice
        ? <Stack gap={8}><Note>{t('Fatura:')} {tl(r.invoice.amount)} · {r.invoice.name} · {fmtFull(parse(r.invoice.date))}{r.invoice.expenseId ? ' ' + t('· gider defterine işlendi') : ''}</Note><FileLink path={r.invoice.path} label={t('Faturayı aç')} /><ReviewChip kind="invoice" pid={p.id} id={r.id} /></Stack>
        : mayAdd ? <Button kind="ghost" title={t('Fatura ekle')} onPress={() => open('fatura', { pid: p.id, id: r.id })} /> : null}
    </Card>
  );
}

function ReqSheet({ pid, id, close }: { pid?: string; id: string; close: () => void }) {
  useStore();
  const p = propOf(pid);
  const r = reqOf(p, id);
  const go = useGo();
  if (!r) return <Stack><Title>{t('Talep bulunamadı')}</Title></Stack>;
  const landlord = ui.role === 'landlord';
  const ctrl: ReactNode[] = [];
  if (landlord && !can(p.id, 'request')) {
    // Muhasebeci gibi yalnız okuyan ekip üyeleri talebi değiştiremez.
  } else if (landlord) {
    if (r.cat === 'Ek talep' && !r.decision)
      ctrl.push(<Row key="d"><Button title={t('Onayla')} style={{ flex: 1 }} onPress={() => act('decide', { pid: p.id, id: r.id, v: 'Onaylandı' })} /><Button kind="ghost" title={t('Reddet')} style={{ flex: 1 }} onPress={() => act('decide', { pid: p.id, id: r.id, v: 'Reddedildi' })} /></Row>);
    else if (r.status < 3)
      ctrl.push(<Button key="a" block title={t('Durumu ilerlet:') + ' ' + t(STEPS[r.status + 1])} onPress={() => act('advance', { pid: p.id, id: r.id })} />);
    if (r.status > 0 && r.cat !== 'Ek talep') ctrl.push(<Button key="rw" kind="ghost" block title={t('Bir adım geri al')} onPress={() => act('rewind', { pid: p.id, id: r.id })} />);
    ctrl.push(<View key="cost" style={{ gap: 8 }}><Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Masrafı kim karşılıyor?')}</Text>
      <Row wrap gap={8}>{COST_OPTS.map((o: string) => { const on = r.cost === o; return <PressScale key={o} onPress={() => act('setCost', { pid: p.id, id: r.id, v: o })} scaleTo={0.96} style={{ paddingHorizontal: 14, minHeight: 38, borderRadius: radius.pill, justifyContent: 'center', borderWidth: 1, borderColor: on ? '#A8492A' : '#E4E1DA', backgroundColor: on ? '#A8492A' : 'transparent' }}><Text v="small" color={on ? '#fff' : undefined} style={{ fontFamily: fonts.bodyXBold }}>{t(o)}</Text></PressScale>; })}</Row></View>);
  } else {
    if (r.cost !== 'Belirlenmedi' && !r.costOk && r.cat !== 'Ek talep') {
      ctrl.push(<Note key="cn">{t('Mülk sahibi masrafın')} {t(r.cost)} {t('tarafından karşılanmasını önerdi.')}</Note>);
      ctrl.push(<Button key="ok" block title={t('Masraf paylaşımını onayla')} onPress={() => act('okCost', { pid: p.id, id: r.id })} />);
    }
    if (r.status < 3) ctrl.push(<Button key="cl" kind="ghost" block title={t('Talebi kapat (çözüldü)')} onPress={() => act('closeReq', { pid: p.id, id: r.id })} />);
  }
  return (
    <Stack>
      <Label accent>{t(r.cat)} · {t(r.urgency)} · {fmtFull(parse(r.date))}</Label>
      <Title>{r.title}</Title>
      <Muted>{r.desc || t('Açıklama yok.')}</Muted>
      <Thumbs srcs={r.shots || []} />
      {r.cat !== 'Ek talep'
        ? <Stack gap={4}><Row gap={6} wrap>{STEPS.map((s: string, i: number) => <Chip key={s} tone={i < r.status ? 'ok' : i === r.status ? 'accent' : 'neutral'} label={t(s)} />)}</Row></Stack>
        : r.decision ? <Chip tone={r.decision === 'Onaylandı' ? 'ok' : 'bad'} label={t(r.decision)} /> : <Chip tone="warn" label={t('Mülk sahibinin kararı bekleniyor')} />}
      <KV k={t('Masraf')} v={t(r.cost) + (r.costOk ? ' ' + t('· onaylı') : r.cost !== 'Belirlenmedi' ? ' ' + t('· onay bekliyor') : '')} />
      {ctrl}
      <QuotesSection p={p} r={r} />
      {(r.log || []).length ? <Stack gap={8}><H2>{t('Geçmiş')}</H2><Items data={(r.log || []).slice().reverse()} render={(e: any, last, i) => <LI key={i} last={last} title={e.text} sub={ago(e.at)} />} /></Stack> : null}
      {can(p.id, 'message') ? <Button block title={landlord ? t('Kiracıyla iletişime geç') : t('Mülk sahibiyle iletişime geç')} onPress={() => { close(); act('askAbout', { pid: p.id, id: r.id }); }} /> : null}
    </Stack>
  );
}

function QuoteSheet({ pid, id, close }: { pid?: string; id: string; close: () => void }) {
  const p = propOf(pid); const r = reqOf(p, id);
  const { v, set } = useVals({ vendor: '', amount: '', phone: '', note: '' });
  if (!r) return null;
  return (
    <Stack>
      <Title>{t('Teklif ekle')}</Title><Muted>{r.title}</Muted>
      <Text2 label={t('Usta ya da firma')} v={v} set={set} k="vendor" maxLength={60} />
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('Tutar (₺)')} v={v} set={set} k="amount" /></View><View style={{ flex: 1 }}><Text2 label={t('Telefon')} v={v} set={set} k="phone" keyboardType="phone-pad" /></View></Row>
      <Text2 label={t('Not')} v={v} set={set} k="note" maxLength={120} placeholder={t('Ör. parça dahil, 2 gün')} />
      <Actions onCancel={close} submitLabel={t('Ekle')} onSubmit={() => submit('quote', { ...v, pid: p.id, id: r.id })} />
    </Stack>
  );
}

function InvoiceSheet({ pid, id, close }: { pid?: string; id: string; close: () => void }) {
  const p = propOf(pid); const r = reqOf(p, id);
  const q = r && (r.quotes || []).find((x: any) => x.chosen);
  const mayExpense = !!r && can(p.id, 'expense');
  const { v, set } = useVals({ amount: q ? String(q.amount) : '', date: iso(t0()), toExpense: mayExpense && (r.cost === 'Mülk sahibi' || r.cost === 'Paylaşımlı') });
  const [files, setFiles] = useState<any[]>([]);
  if (!r) return null;
  return (
    <Stack>
      <Title>{t('Fatura ekle')}</Title><Muted>{r.title}{q ? ' · ' + q.vendor : ''}</Muted>
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('Tutar (₺)')} v={v} set={set} k="amount" /></View><View style={{ flex: 1 }}><DateField label={t('Tarih')} v={v} set={set} k="date" /></View></Row>
      <FileField label={t('Fatura dosyası')} files={files} setFiles={setFiles} />
      {mayExpense ? (
        <>
          <Toggle label={t('Gider defterine ekle') + (r.cost === 'Paylaşımlı' ? ' ' + t('(yarısı)') : '')} on={!!v.toExpense} onChange={(b) => set('toExpense', b)} />
          <Muted>{t('Masraf:')} {t(r.cost)}{t('. Masraf kiracıdaysa gider defterine eklenmez.')}</Muted>
        </>
      ) : <Muted>{t('Gider defterine mülk sahibi ya da emlakçı ekler.')}</Muted>}
      <Actions onCancel={close} submitLabel={t('Kaydet')} onSubmit={() => submit('invoice', { ...v, pid: p.id, id: r.id, files })} />
    </Stack>
  );
}

/* ---------------- ödeme ---------------- */

/** Kiracı: kiranın Havale / EFT bilgileri (mülk sahibinin girdiği IBAN ve alıcı adı, kalan tutar, mülkün açıklama kodu). */
function TransferSheet({ pid, k, close }: { pid?: string; k: string; close: () => void }) {
  useStore();
  const { open } = useSheet();
  const p = propOf(pid);
  if (!p?.bankIban) return <Stack><Title>{t('Havale / EFT bilgileri')}</Title><Muted>{t('Mülk sahibin henüz IBAN eklemedi.')}</Muted></Stack>;
  return (
    <Stack>
      <Title>{t('Havale / EFT bilgileri')}</Title>
      <Muted>{t('{m} kirası için aşağıdaki bilgileri banka uygulamana kopyala.', { m: monthYear(k) })}</Muted>
      <TransferInfo iban={p.bankIban} holder={p.bankHolder || p.landlord?.name || ''} amount={remaining(p, k)} code={p.payCode} />
      <Button block title={t('Ödedim, dekont yükle')} onPress={() => { close(); open('odeme', { pid: p.id, key: k }); }} />
    </Stack>
  );
}

function ReceiptSheet({ pid, k, kind, close }: { pid?: string; k: string; kind?: string; close: () => void }) {
  useStore();
  const { open } = useSheet();
  const p = propOf(pid);
  const aidat = kind === 'aidat';
  const rc = payMap(p, kind)[k] || {};
  const st = statusFor(p, kind, k);
  const due = dueOf(p, kind, k);
  return (
    <Stack>
      <Title>{monthYear(k)} {aidat ? t('aidat dekontu') : t('dekontu')}</Title>
      <ReviewChip kind="payment" pid={p.id} id={aidat ? 'aidat:' + k : k} />
      {rc.photo && /\.pdf$/i.test(rc.photo) ? <FileLink path={rc.photo} label={rc.receipt || t('Dekontu aç')} /> : rc.photo ? <Stack gap={6}><Thumbs size={190} srcs={[rc.photo]} /><DownloadLink path={rc.photo} label={rc.receipt || t('dekont')} /></Stack> : <Card><Muted>{rc.receipt || (rc.method ? t('Dekontsuz kayıt') + ' · ' + t((METHOD as any)[rc.method] || rc.method) : t('Dekont yok'))}</Muted></Card>}
      <KV k={t('Tutar')} v={tl(rc.amount != null ? rc.amount : due)} />
      <KV k={t('Beklenen')} v={tl(due)} />
      {p.stopaj && !aidat ? <Muted>{stopajLine(p, k)}</Muted> : null}
      <KV k={t('Ödeme tarihi')} v={rc.date ? fmtFull(parse(rc.date)) : '—'} />
      <KV k={t('Durum')} v={((ST as any)[st] || (ST as any).pending)[0]} />
      {rc.note ? <KV k={t('Not')} v={rc.note} /> : null}
      {rc.rejectReason ? <Note warn>{t('Red gerekçesi:')} {rc.rejectReason}</Note> : null}
      {ui.role === 'landlord' && can(p.id, 'decide') && (st === 'review' || st === 'partial')
        ? <Row><Button title={t('Onayla')} style={{ flex: 1 }} onPress={() => act('approvePay', { pid: p.id, key: k, kind })} /><Button kind="ghost" title={t('Reddet')} style={{ flex: 1 }} onPress={() => open('red', { pid: p.id, key: k, kind })} /></Row> : null}
      {ui.role === 'tenant' && (st === 'rejected' || st === 'late' || st === 'pending' || st === 'partial') && (!aidat || aidatByTenant(p))
        ? <Button block title={t('Dekont yükle')} onPress={() => open('odeme', { pid: p.id, key: k, kind })} /> : null}
    </Stack>
  );
}

function PayFormSheet({ pid, k, kind, close }: { pid?: string; k?: string; kind?: string; close: () => void }) {
  const p = propOf(pid);
  const aidat = kind === 'aidat';
  // Aidatı mülk sahibi ödüyorsa kendi kaydını girer; dekont isteğe bağlıdır.
  const own = aidat && ui.role === 'landlord';
  const key = k || (period(p) as any).key;
  const rec = payMap(p, kind)[key] || {};
  const paid = rec.status === 'partial' ? Number(rec.amount) || 0 : 0;
  const due = dueOf(p, kind, key);
  const { v, set } = useVals({ amount: String(Math.max(0, due - paid)), date: iso(t0()), note: '' });
  const [files, setFiles] = useState<any[]>([]);
  const [err, setErr] = useState('');
  return (
    <Stack>
      <Title>{monthYear(key)} {aidat ? t('aidatı') : t('ödemesi')}</Title>
      <KV k={aidat ? t('Bu ayın aidatı') : p.stopaj ? t('Hesaba yatacak tutar') : t('Bu ayın kirası')} v={tl(due)} />
      {p.stopaj && !aidat ? <Muted>{stopajLine(p, key)}</Muted> : null}
      {paid ? <KV k={t('Şimdiye kadar ödenen')} v={tl(paid)} /> : null}
      <NumField label={t('Ödenen tutar (₺)')} v={v} set={set} k="amount" />
      <DateField label={t('Ödeme tarihi')} v={v} set={set} k="date" max={iso(t0())} />
      <FileField label={own ? t('Dekont (isteğe bağlı)') : t('Dekont (görsel ya da PDF)')} files={files} setFiles={setFiles} camera />
      <Text2 label={t('Not (isteğe bağlı)')} v={v} set={set} k="note" maxLength={120} placeholder={t('Ör. havale açıklaması')} />
      <Muted>{aidat ? t('Tutar aidatın altındaysa ödeme kısmi olarak işaretlenir ve kalan bakiye takip edilir.') : t('Tutar kiranın altındaysa ödeme kısmi olarak işaretlenir ve kalan bakiye takip edilir.')}</Muted>
      {err ? <Text v="small" color="#A8231F">{err}</Text> : null}
      <Row>
        <Button kind="ghost" title={t('Vazgeç')} onPress={close} style={{ flex: 1 }} />
        <PayButton title={own ? t('Kaydet') : t('Gönder')} doneTitle={own ? t('Kaydedildi') : t('Gönderildi')} style={{ flex: 1 }} onPress={async () => {
          if (!files.length && !own) { setErr(t('Dekont dosyası seç.')); return false; }
          const ok = await submit('pay', { ...v, pid: p.id, key, kind, files, keepOpen: true });
          if (ok) setTimeout(close, 900);
          return ok;
        }} />
      </Row>
    </Stack>
  );
}

function RejectSheet({ pid, k, kind, close }: { pid?: string; k: string; kind?: string; close: () => void }) {
  const p = propOf(pid);
  const { v, set } = useVals({ reason: 'Tutar eksik', note: '' });
  return (
    <Stack>
      <Title>{t('Dekontu reddet')}</Title>
      <Muted>{t('Kiracıya gerekçe iletilir; ödeme yeniden yüklenebilir.')}</Muted>
      <Choice label={t('Gerekçe')} options={['Tutar eksik', 'Dekont okunmuyor', 'Farklı hesaba yatmış', 'Tarih uyuşmuyor', 'Diğer']} v={v} set={set} k="reason" render={t} />
      <Text2 label={t('Açıklama (isteğe bağlı)')} v={v} set={set} k="note" maxLength={120} />
      <Actions onCancel={close} danger submitLabel={t('Reddet')} onSubmit={() => submit('reject', { ...v, pid: p.id, key: k, kind })} />
    </Stack>
  );
}

function RenewalSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const [cpi, setCpi] = useState(ui.renewal.cpi == null ? '' : String(ui.renewal.cpi));
  const [amount, setAmount] = useState(ui.renewal.amount == null ? '' : String(ui.renewal.amount));
  const [auto, setAuto] = useState<{ month: string; rate: number } | null>(null);
  // Oran tablosunda yenileme ayı için TÜİK verisi varsa alan kendiliğinden dolar (elle değiştirilebilir).
  useEffect(() => {
    let live = true;
    loadRates().then((r) => {
      const hit = live ? rateFor(r, parse(p.contractEnd)) : null;
      if (!hit) return;
      setAuto(hit);
      if (ui.renewal.cpi == null) { setCpi(String(hit.rate)); ui.renewal.cpi = hit.rate; }
    });
    return () => { live = false; };
  }, [p.id]);
  const has = cpi !== '' && isFinite(Number(cpi));
  const max = has ? Math.round(p.rent * (1 + Number(cpi) / 100)) : 0;
  const over = has && Number(amount) > max;
  return (
    <Stack>
      <Title>{t('Kira artışı hesaplama')}</Title>
      <KV k={t('Mevcut kira')} v={tl(p.rent)} /><KV k={t('Sözleşme bitişi')} v={fmtFull(parse(p.contractEnd))} />
      <Field label={t('Son 12 aylık TÜFE ortalaması (%)')} value={cpi} keyboardType="decimal-pad" placeholder={t('TÜİK’in açıkladığı oran')}
        onChangeText={(x) => { const n = x.replace(',', '.').replace(/[^0-9.]/g, ''); setCpi(n); ui.renewal.cpi = n === '' ? null : Number(n); if (n !== '' && !amount) { const m = Math.round(p.rent * (1 + Number(n) / 100)); setAmount(String(m)); ui.renewal.amount = m; } }} />
      {auto ? <Muted>{t('TÜİK {m} verisi: %{r}. Sözleşmede daha düşük bir oran yazıyorsa onu gir.', { m: monthYear(auto.month), r: String(auto.rate).replace('.', ',') })}</Muted> : null}
      <Note>{!has ? t('Oranı girince yasal üst sınır burada görünür.') : over ? t('Önerdiğin tutar yasal üst sınırı (') + tl(max) + t(') aşıyor; teklif sınırla gönderilir.') : `${t('Yasal üst sınır:')} ${tl(max)} (+${tl(max - p.rent)})`}</Note>
      {ui.role === 'landlord' && can(p.id, 'shared') ? (
        <>
          <MoneyField label={t('Önereceğin kira')} value={amount} decimals={0} onChange={(n) => { setAmount(n); ui.renewal.amount = n === '' ? null : Number(n); }} />
          <Button block title={t('Teklifi kiracıya gönder')} disabled={!has} onPress={() => act('sendRenewal', { pid: p.id })} />
          <FormDocCard kind="artis" limit={has ? { rate: Number(cpi), rent: max } : undefined} hint={t('Oran ve yeni kira yukarıdaki hesaptan öneri olarak geldi; kontrol et, gerekirse değiştir.')}
            initial={{ property: [p.name, p.addr].filter(Boolean).join(' · '), landlord: p.landlord?.name || '', tenant: (p.tenants || []).filter((x: any) => !x.pending).map((x: any) => x.name).filter(Boolean).join(', '),
              rent: p.rent ? String(p.rent) : '', rate: has ? cpi : '', newRent: amount || (has ? String(max) : ''), effective: p.contractEnd || '', date: iso(t0()) }} />
        </>
      ) : null}
      <Muted>{t('Oranı TÜİK’in resmi açıklamasından kontrol et. Taraflar daha düşük bir artışta anlaşabilir.')}</Muted>
    </Stack>
  );
}

/* ---------------- mülk ---------------- */

function LesseeFields({ v, set, p }: { v: any; set: (k: string, x: any) => void; p?: any }) {
  const company = v.tenantKind === TENANT_KINDS[1];
  return (
    <Stack>
      <Choice label={t('Kiracı türü')} options={TENANT_KINDS} v={v} set={set} k="tenantKind" render={t} />
      {company ? (
        <Stack>
          <Text2 label={t('Unvan')} v={v} set={set} k="coName" maxLength={120} placeholder={t('Ör. Örnek Ticaret Ltd. Şti.')} />
          <Row align="flex-start"><View style={{ flex: 1 }}><Text2 label={t('Vergi no')} v={v} set={set} k="coTaxNo" maxLength={11} keyboardType="numeric" /></View><View style={{ flex: 1 }}><Text2 label={t('Vergi dairesi')} v={v} set={set} k="coTaxOffice" maxLength={60} /></View></Row>
          <Toggle label={t('Kiracı kira stopajı keser (%20)')} on={!!v.stopaj} onChange={(b) => set('stopaj', b)} />
          <Muted>{t('Şirket ya da esnaf kiracı, kiranın %20’sini keserek vergi dairesine öder; sana net tutar yatar. Kira alanına sözleşmedeki brüt tutarı yaz.')}</Muted>
        </Stack>
      ) : null}
    </Stack>
  );
}

function AddPropSheet({ close }: { close: () => void }) {
  const [areaErr, setAreaErr] = useState('');
  const [dueErr, setDueErr] = useState('');
  const { v, set } = useVals({ type: ui.newPropType || 'Konut', name: '', address: emptyAddress(), area: '', rent: '', due: '1', phone: '', tenantKind: TENANT_KINDS[0], coName: '', coTaxNo: '', coTaxOffice: '', stopaj: true });
  const [err, setErr] = useState('');
  const ph: any = { Konut: t('Ör. Kadıköy 3+1'), Ofis: t('Ör. Levent ofis'), Mağaza: t('Ör. Bağdat Cd. mağaza'), Depo: t('Ör. Hadımköy depo') };
  return (
    <Stack>
      <Title>{t('Mülk ekle')}</Title>
      <Seg scroll value={v.type} onChange={(x) => set('type', x)} options={PROP_TYPES.map((tp: string) => [tp, t(tp)] as [string, string])} />
      <Text2 label={t('Mülk adı')} v={v} set={set} k="name" maxLength={60} placeholder={ph[v.type]} error={err} />
      <H2>{t('Adres')}</H2>
      <AddressFields value={v.address} onChange={(a) => set('address', a)} />
      <H2>{t('Kira')}</H2>
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('Alan (m², zorunlu)')} v={v} set={set} k="area" /></View><View style={{ flex: 1 }}><NumField label={t('Aylık kira (₺)')} v={v} set={set} k="rent" /></View></Row>
      <DueDayField label={t('Ödeme günü')} value={String(v.due ?? '')} onChange={(x) => set('due', x)} error={dueErr} />
      {v.type !== 'Konut' ? <LesseeFields v={v} set={set} /> : null}
      <Text2 label={t('Kiracının telefonu')} v={v} set={set} k="phone" keyboardType="phone-pad" placeholder="05__ ___ __ __" />
      <Muted>{t('Kaydettiğinde kiracıya WhatsApp ile davet linki hazırlanır; katıldığında mülk iki taraflı panele dönüşür.')}</Muted>
      {areaErr ? <Text v="small" color="#A8231F">{areaErr}</Text> : null}
      <Actions onCancel={close} submitLabel={t('Kaydet ve davet et')} onSubmit={async () => { if (!v.name.trim()) { setErr(t('Mülk adı gerekli.')); return; } if (!(Number(String(v.area).replace(',', '.')) > 0)) { setAreaErr(t('Alanı (m²) yaz.')); return; } if (!okDueDay(v.due)) { setDueErr(t('Ödeme günü 1 ile 31 arasında olmalı (31: ayın son günü).')); return; } setDueErr(''); await submit('addProp', v); }} />
    </Stack>
  );
}

function EditPropSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const [areaErr, setAreaErr] = useState('');
  const [dueErr, setDueErr] = useState('');
  const { v, set } = useVals({
    name: p.name, address: p.address || { ...emptyAddress(), note: p.addr || '' }, type: p.type, area: p.area ? String(p.area) : '', rent: String(p.rent), due: String(p.dueDay),
    tenantKind: p.company ? TENANT_KINDS[1] : TENANT_KINDS[0], coName: p.company?.name || '', coTaxNo: p.company?.taxNo || '', coTaxOffice: p.company?.taxOffice || '', stopaj: !p.company || p.stopaj,
    aidat: String(p.aidat), aidatPayer: p.aidatPayer, depositKind: p.depositKind || 'Nakit', deposit: String(p.deposit), depositNote: p.depositNote || '',
    value: p.value ? String(p.value) : '', contractEnd: p.contractEnd, dask: p.dask || '',
    bankIban: p.bankIban ? formatIban(p.bankIban) : '', bankHolder: p.bankHolder || ''
  });
  return (
    <Stack>
      <Title>{t('Mülk bilgileri')}</Title>
      <Text2 label={t('Mülk adı')} v={v} set={set} k="name" maxLength={60} />
      <AddressFields value={v.address} onChange={(a) => set('address', a)} />
      <Choice label={t('Mülk tipi')} options={PROP_TYPES} v={v} set={set} k="type" render={t} />
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('Alan (m², zorunlu)')} v={v} set={set} k="area" /></View><View style={{ flex: 1 }}><NumField label={p.stopaj ? t('Aylık brüt kira (₺)') : t('Aylık kira (₺)')} v={v} set={set} k="rent" /></View></Row>
      <DueDayField label={t('Ödeme günü')} value={String(v.due ?? '')} onChange={(x) => set('due', x)} error={dueErr} />
      <LesseeFields v={v} set={set} p={p} />
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('Aidat (₺)')} v={v} set={set} k="aidat" /></View></Row>
      <Choice label={t('Aidatı ödeyen')} options={['Kiracı', 'Mülk sahibi']} v={v} set={set} k="aidatPayer" render={t} />
      <Choice label={t('Depozito türü')} options={DEPOSIT_KINDS} v={v} set={set} k="depositKind" render={t} />
      <NumField label={t('Depozito (₺)')} v={v} set={set} k="deposit" />
      <Text2 label={t('Depozito notu')} v={v} set={set} k="depositNote" maxLength={120} placeholder={t('Ör. banka, mektup tutarı ve vadesi')} />
      <Text2 label={t('Kiranın yatacağı IBAN')} v={v} set={set} k="bankIban" maxLength={34} placeholder="TR00 0000 0000 0000 0000 0000 00"
        hint={t('Kiracın "Havale / EFT bilgileri" ekranında IBAN’ı, alıcı adını ve açıklama kodunu kopyalayabilir.')} />
      <Text2 label={t('Alıcı adı (hesap sahibi)')} v={v} set={set} k="bankHolder" maxLength={120} placeholder={p.landlord?.name || ''} />
      <NumField label={t('Tahmini değer (₺)')} v={v} set={set} k="value" hint={t('İsteğe bağlı')} />
      <Muted>{t('Kira tutarını değiştirirsen bugünden geçerli yeni bir dönem olarak kira geçmişine eklenir. Değer, net getiri oranı için kullanılır.')}</Muted>
      <DateField label={t('Sözleşme bitişi')} v={v} set={set} k="contractEnd" />
      <DateField label={isCommercial(p) ? t('DASK bitişi (varsa)') : t('DASK bitişi')} v={v} set={set} k="dask" />
      {isCommercial(p) ? <Muted>{t('DASK yalnızca konutta zorunludur. İşyeri sigortasını Belgeler’e bitiş tarihiyle yüklersen hatırlatma kurulur.')}</Muted> : null}
      {areaErr ? <Text v="small" color="#A8231F">{areaErr}</Text> : null}
      <Actions onCancel={close} submitLabel={t('Kaydet')} onSubmit={() => { if (!(Number(String(v.area).replace(',', '.')) > 0)) { setAreaErr(t('Alanı (m²) yaz.')); return; } if (!okDueDay(v.due)) { setDueErr(t('Ödeme günü 1 ile 31 arasında olmalı (31: ayın son günü).')); return; } setDueErr(''); if (String(v.bankIban || '').trim() && !validIban(v.bankIban)) { setAreaErr(t('IBAN geçersiz. TR ile başlayan 26 karakteri kontrol et.')); return; } submit('editProp', { ...v, pid: p.id }); }} />
      {S.order.length > 1 ? <Button kind="quiet" block title={t('Bu mülkü kaldır')} onPress={() => act('removeProp', { pid: p.id })} /> : null}
    </Stack>
  );
}

function AddTenantSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const { v, set } = useVals({ name: '', email: '', phone: '' });
  return (
    <Stack>
      <Title>{t('Kiracı ekle')}</Title>
      <Muted>{p.name} {t('için yeni bir kiracı hesabı. Aynı mülkün kiracıları ödemeleri, talepleri ve yazışmaları birlikte görür.')}</Muted>
      <Text2 label={t('Ad soyad')} v={v} set={set} k="name" maxLength={60} />
      <Text2 label={t('E-posta')} v={v} set={set} k="email" keyboardType="email-address" autoCapitalize="none" />
      <Text2 label={t('Telefon')} v={v} set={set} k="phone" keyboardType="phone-pad" placeholder="05__ ___ __ __" />
      <Actions onCancel={close} submitLabel={t('Ekle ve davet et')} onSubmit={() => submit('addTenant', { ...v, pid: p.id })} />
    </Stack>
  );
}

function PhotoSheet({ src }: { src?: string }) {
  const c = useColors();
  useStore();
  if (!src) return null;
  return (
    <Stack>
      <Image source={{ uri: mediaSrc(src) }} accessibilityLabel={t('Fotoğraf')} resizeMode="contain" style={{ width: '100%', aspectRatio: 1, borderRadius: radius.md, backgroundColor: c.surface2 }} />
    </Stack>
  );
}

function InviteSheet({ pid, code }: { pid?: string; code?: string }) {
  const p = propOf(pid);
  const c = useColors();
  if (!code) return null;
  const link = LIVE ? inviteLink(code) : CONFIG.publicUrl + 'katil?kod=' + code;
  const invitedEmail = ((p.tenants || []).find((x: any) => x.code === code) || {}).email || '';
  const text = t('Merhaba,') + ' ' + p.name + ' ' + t('için anahtar’da ortak panelimize katılır mısın? Davet kodun:') + ' ' + code + ' — ' + link;
  return (
    <Stack>
      <Title>{t('Kiracını davet et')}</Title>
      <Muted>{t('Kiracın bu bağlantıyla kayıt olunca ya da kodu girince')} {p.name} {t('paneline bağlanır. Kod 30 gün geçerlidir.')}</Muted>
      <View style={{ backgroundColor: c.surface, borderRadius: radius.md, borderWidth: 1, borderColor: c.line, padding: 16, alignItems: 'center' }}><Text v="h2" selectable style={{ letterSpacing: 4 }}>{code}</Text></View>
      <Row>
        <Button title={t('Kopyala')} icon={<Icon name="doc" size={16} color="#fff" />} style={{ flex: 1 }} onPress={async () => { try { await Clipboard.setStringAsync(link); host.notify({ title: t('Kopyalandı'), body: t('Davet bağlantısı panoya alındı.'), icon: 'doc' }); } catch {} }} />
        <Button kind="ghost" title={t('WhatsApp')} style={{ flex: 1 }} onPress={() => Linking.openURL('https://wa.me/?text=' + encodeURIComponent(text))} />
      </Row>
      {LIVE && invitedEmail ? (
        <Button kind="ghost" block title={t('Davet e-postasını yeniden gönder')} onPress={async () => {
          const r = await sendInviteMail(code);
          host.notify({ title: r === 'sent' ? t('Davet e-postası gönderildi') : r === 'throttled' ? t('Az önce gönderildi') : t('Davet e-postası gönderilemedi'), body: r === 'throttled' ? t('Birkaç dakika sonra yeniden deneyebilirsin.') : invitedEmail, icon: 'mail' });
        }} />
      ) : null}
      <Button kind="ghost" block title={t('E-posta ile gönder')} onPress={() => Linking.openURL('mailto:?subject=' + encodeURIComponent(t('anahtar daveti')) + '&body=' + encodeURIComponent(text))} />
      {!LIVE && <Note>{t('Demo modunda davet gerçek değildir; kod yalnızca akışı göstermek içindir.')}</Note>}
    </Stack>
  );
}

/* ---------------- belge, gider, çıkış ---------------- */

function UploadSheet({ pid, cat, close }: { pid?: string; cat?: string; close: () => void }) {
  const p = propOf(pid);
  const { v, set } = useVals({ cat: cat || 'Kira sözleşmesi', until: '', note: '' });
  const [files, setFiles] = useState<any[]>([]);
  const [err, setErr] = useState('');
  const other = v.cat === 'Diğer';
  return (
    <Stack>
      <Title>{t('Belge yükle')}</Title>
      <Choice label={t('Kategori')} options={docCatsFor(p)} v={v} set={set} k="cat" render={t} />
      {other ? <Text2 label={t('Açıklama')} v={v} set={set} k="note" maxLength={120} placeholder={t('Ör. kombi garanti belgesi')} hint={t('“Diğer” için kısa bir açıklama yaz.')} /> : null}
      <FileField label={t('Dosya')} files={files} setFiles={setFiles} />
      <DateField label={t('Bitiş veya tahliye tarihi (varsa)')} v={v} set={set} k="until" />
      <Muted>{t('Tarih girersen, yaklaştığında iki tarafa da hatırlatma gider. Tahliye taahhütnamesi ve sigorta poliçeleri için önerilir.')}</Muted>
      {err ? <Text v="small" color="#A8231F">{err}</Text> : null}
      <Actions onCancel={close} submitLabel={t('Yükle')} onSubmit={async () => {
        if (!files.length) { setErr(t('Dosya seç.')); return; }
        if (other && String(v.note || '').trim().length < 3) { setErr(t('“Diğer” için en az 3 karakterlik bir açıklama yaz.')); return; }
        await submit('upload', { ...v, note: other ? v.note : '', pid: p.id, files });
      }} />
    </Stack>
  );
}

function ExpenseSheet({ pid, id, close }: { pid?: string; id?: string; close: () => void }) {
  const p = propOf(pid);
  const e = id ? (p.expenses || []).find((x: any) => x.id === id) : null;
  const { v, set } = useVals({ cat: e ? e.cat : EXPENSE_CATS[0], amount: e ? String(e.amount) : '', date: e ? e.date : iso(t0()), note: e ? e.note || '' : '' });
  return (
    <Stack>
      <Title>{e ? t('Gideri düzenle') : t('Gider ekle')}</Title>
      <Choice label={t('Kategori')} options={EXPENSE_CATS} v={v} set={set} k="cat" render={t} />
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('Tutar (₺)')} v={v} set={set} k="amount" /></View><View style={{ flex: 1 }}><DateField label={t('Tarih')} v={v} set={set} k="date" /></View></Row>
      <Text2 label={t('Açıklama')} v={v} set={set} k="note" maxLength={120} />
      <Actions onCancel={close} submitLabel={t('Kaydet')} onSubmit={() => { if (!v.date) return; submit('expense', { ...v, pid: p.id, id: e ? e.id : undefined }); }} />
      {e ? <Button kind="quiet" block title={t('Gideri sil')} onPress={() => act('removeExpense', { pid: p.id, id: e.id })} /> : null}
    </Stack>
  );
}

function StartMoveOutSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const { v, set } = useVals({ date: iso(t0()) });
  return (
    <Stack>
      <Title>{t('Çıkış sürecini başlat')}</Title>
      <Muted>{t('Giriş tutanağındaki')} {p.inspect.rooms.length} {t('alan karşılaştırma için kopyalanır. Kiracı ve mülk sahibi alanları birlikte değerlendirir, kesintiler iki tarafın onayından sonra kesinleşir.')}</Muted>
      <DateField label={t('Çıkış tarihi')} v={v} set={set} k="date" />
      <Actions onCancel={close} submitLabel={t('Başlat')} onSubmit={() => submit('startMoveOut', { ...v, pid: p.id })} />
    </Stack>
  );
}

/** Kiracının yanındaki ✕: kiracıyı doğrudan silmez; çıkış sürecini başlatma (önerilen) ya da hemen bitirme seçeneği sunar.
    Ortak kiracılardan biri ya da bekleyen davetse yalnız o kişi çıkarılır (dönem açık kalır). */
function EndTenantSheet({ pid, id, close }: { pid?: string; id?: string; close: () => void }) {
  const p = propOf(pid);
  const { open } = useSheet();
  const tn = (p.tenants || []).find((x: any) => x.id === id);
  if (!tn) return <Stack><Muted>{t('Kiracı bulunamadı.')}</Muted></Stack>;
  const active = (p.tenants || []).filter((x: any) => !x.pending);
  const only = tn.pending || active.length > 1;
  return (
    <Stack>
      <Title>{tn.pending ? t('Davet iptal edilsin mi?') : t('{name} için ne yapalım?', { name: tn.name })}</Title>
      {only ? <>
        <Muted>{tn.pending ? t('Davet kodu geçersiz olur.') : t('Mülkte başka kiracı da var; kiracılık dönemi açık kalır, yalnız bu kişi ayrılır.')}</Muted>
        <Button block title={tn.pending ? t('Daveti iptal et') : t('Yalnız bu kiracıyı çıkar')} onPress={() => { close(); act('removeTenant', { pid: p.id, id: tn.id }); }} />
      </> : <>
        <Muted>{t('Kiracı ayrılıyorsa önce çıkış sürecini başlat: odalar karşılaştırılır, kesintiler onaylanır, depozito iade edilir, sonunda kiracılık biter. Depozito ve tutanak yoksa hemen bitirebilirsin.')}</Muted>
        {p.moveOut ? null : <Button block title={t('Çıkış sürecini başlat (önerilen)')} onPress={() => { close(); open('cikis-baslat', { pid: p.id }); }} />}
        <Button block kind={p.moveOut ? 'primary' : 'ghost'} title={t('Kiracılığı hemen bitir')} onPress={async () => { close(); await finishTenancy(p); }} />
      </>}
      <Button kind="quiet" block title={t('Vazgeç')} onPress={close} />
    </Stack>
  );
}

function DeductionSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const { v, set } = useVals({ label: '', amount: '', note: '' });
  return (
    <Stack>
      <Title>{t('Kesinti ekle')}</Title>
      <Text2 label={t('Kalem')} v={v} set={set} k="label" maxLength={60} placeholder={t('Ör. Boya')} />
      <Row wrap gap={6}>{DEDUCTION_PRESETS.map((x: string) => <PressScale key={x} onPress={() => set('label', t(x))}><Chip label={t(x)} /></PressScale>)}</Row>
      <NumField label={t('Tutar (₺)')} v={v} set={set} k="amount" />
      <Text2 label={t('Gerekçe')} v={v} set={set} k="note" maxLength={140} placeholder={t('Hangi odada, girişe göre ne değişti?')} />
      <Muted>{t('Kesinti eklemek iki tarafın onayını sıfırlar. Olağan kullanımdan kaynaklı yıpranma için kesinti yapılamaz.')}</Muted>
      <Actions onCancel={close} submitLabel={t('Ekle')} onSubmit={() => submit('deduction', { ...v, pid: p.id })} />
    </Stack>
  );
}

function RefundSheet({ pid, close }: { pid?: string; close: () => void }) {
  const p = propOf(pid);
  const sm: any = moveOutSummary(p);
  const { v, set } = useVals({ amount: String(sm.refund), date: iso(t0()) });
  return (
    <Stack>
      <Title>{t('Depozito iadesi')}</Title>
      <KV k={t('Hesaplanan iade')} v={tl(sm.refund)} />
      <Row align="flex-start"><View style={{ flex: 1 }}><NumField label={t('İade edilen (₺)')} v={v} set={set} k="amount" /></View><View style={{ flex: 1 }}><DateField label={t('Tarih')} v={v} set={set} k="date" /></View></Row>
      <Actions onCancel={close} submitLabel={t('Kaydet')} onSubmit={() => submit('refund', { ...v, pid: p.id })} />
    </Stack>
  );
}

/** Yalnız site sakini: kiraladığı bir ev için mülk sahibinden aldığı kodu buradan girer (ana ekranlarda sorulmaz). */
function OtherHomeCode() {
  const c = useColors();
  const [open, setOpen] = useState(false);
  return (
    <View style={{ gap: 10 }}>
      <PressScale onPress={() => setOpen(!open)} accessibilityRole="button" accessibilityState={{ expanded: open }} scaleTo={0.99} style={{ padding: 16, borderRadius: radius.lg, backgroundColor: c.tile, gap: 2 }}>
        <Label>{t('Başka bir mülk')}</Label>
        <Row between><Text v="body" style={{ fontFamily: fonts.bodyBold, flex: 1 }}>{t('Kiraladığın bir ev için davet kodun var mı?')}</Text><Muted>{open ? '⌄' : '›'}</Muted></Row>
      </PressScale>
      {open ? <JoinBanner /> : null}
    </View>
  );
}

/* ---------------- abonelik ---------------- */

/** Kurumsal için iletişim formu açılır; Başlangıç ve Profesyonel satın alma sayfasına (paket, dönem ve mülk adedi seçimi) gider. */
function pickTier(id: string, units: number | null, open: (n: string, p?: any) => void, yearly = false) {
  if (id === 'kurumsal') open('kurumsal-basvuru');
  // Telefon uygulaması: mağaza içi satın alma (web ödeme sayfasına yönlendirme mağaza kuralına aykırı).
  else if (NATIVE) open('magaza-satin-al', { plan: id, yearly, units: units || 1 });
  else {
    host.closeSheet();
    host.go('/satin-al?plan=' + id + '&donem=' + (yearly ? 'yillik' : 'aylik') + (units ? '&adet=' + Math.min(units, maxUnits()) : ''));
  }
}

/** Fiyatsız paket tanıtımı (telefonda mağaza kullanılamıyorken): ad, mülk aralığı ve maddeler; satın alma düğmesi yok. */
function PlanInfo({ p, mine }: { p: any; mine: boolean }) {
  const c = useColors();
  return (
    <Card gap={8}>
      <Row between align="flex-start">
        <View style={{ flex: 1, gap: 2 }}>
          <Text v="label" color={c.muted}>{p.units}</Text>
          <Text v="h3">{p.name}</Text>
        </View>
        {mine ? <Chip tone="ok" label={t('Paketin')} /> : null}
      </Row>
      {p.points.map((x: string) => (
        <Row key={x} gap={8} align="flex-start"><Icon name="check" size={16} color={c.okInk} /><Muted style={{ flex: 1 }}>{x}</Muted></Row>
      ))}
    </Card>
  );
}

/** Paketler: ana sayfadaki fiyat kartlarının aynısı; aylık / yıllık seçimi, mevcut paket işaretli. */
function SubscriptionSheet() {
  useStore();
  const { open } = useSheet();
  const c = useColors();
  const paused = useBillingPaused();
  const [yearly, setYearly] = useState(false);
  // Telefon: mağaza gerçekten satış yapabiliyor mu (anahtar var, ürünler tanımlı, ağ açık)? Yapamıyorsa fiyat ve satın alma düğmeleri gizlenir.
  const hasStore = NATIVE && storeAvailable();
  const [store, setStore] = useState<'wait' | 'ok' | 'fail'>(hasStore ? 'wait' : 'ok');
  useEffect(() => {
    if (!hasStore) return;
    let on = true;
    storeReady().then((ok: boolean) => { if (on) setStore(ok ? 'ok' : 'fail'); }).catch(() => { if (on) setStore('fail'); });
    return () => { on = false; };
  }, [hasStore]);
  const storeDown = NATIVE && (!hasStore || store === 'fail');
  const a: any = access();
  const limit = unitLimit(a);
  const mine = a.subscribed ? a.plan : undefined;
  const list = sitePlans(yearly);
  const days = trialDaysLeft(a);
  const total = a.trialDays || 30;
  const status = a.subscribed
    ? { title: t('{plan} paketi', { plan: planLabel(a.plan || a.productId) }), body: unitsText(limit) + (a.expiresAt ? ' · ' + (a.willRenew === false ? t('{date} tarihine kadar geçerli, yenilenmeyecek.', { date: fmtFull(new Date(a.expiresAt)) }) : t('{date} tarihinde yenilenir', { date: fmtFull(new Date(a.expiresAt)) })) : ''), chip: <Chip tone="ok" label={t('Aktif')} />, pct: null as number | null }
    : a.inTrial
      ? { title: t('Ücretsiz deneme · {n} gün kaldı', { n: days }), body: t('Denemede {units} mülke kadar ekleyebilirsin. Deneme bitince kayıtların silinmez; abone olana kadar salt okunur olur.', { units: limit ?? CONFIG.billing.trialUnits ?? 5 }), chip: <Chip tone="warn" label={t('Deneme')} />, pct: Math.max(0, Math.min(100, (days / total) * 100)) }
      : { title: t('Deneme süren bitti'), body: t('Kayıtların duruyor; okuyabilir ve mesajlaşabilirsin. Değiştirmek için abone ol.'), chip: <Chip tone="bad" label={t('Salt okunur')} />, pct: 0 };
  const cta = (id: string) => mine === id
    ? { title: t('Mevcut paketin'), onPress: () => {}, disabled: true }
    : id === 'kurumsal' ? { title: t('Bize ulaşın'), onPress: () => pickTier(id, null, open) }
    : { title: t('Paketi seç'), onPress: () => pickTier(id, Math.max(1, ownedCount()), open, yearly) };
  // Mülkleri kurum sözleşmesinde olan hesap: paket kurumdan gelir; mağazadan ayrıca paket alınmaz (çift ödeme olmasın).
  if (a.org) return (
    <Stack>
      <Title>{t('Kurumsal · {org}', { org: a.orgName || '' })}</Title>
      <Muted>{[a.units != null ? t('{n} / {m} mülk kullanıldı', { n: a.orgUsed ?? 0, m: a.units }) : t('Sınırsız mülk'), a.orgUntil ? t('Sözleşme bitişi {d}', { d: fmtFull(new Date(a.orgUntil)) }) : ''].filter(Boolean).join(' · ')}</Muted>
      <Note>{t('Paketin kurumunun sözleşmesiyle yönetilir. Mülk adedini artırmak ya da sözleşmeyi uzatmak için anahtar ekibine yaz: info@anahtar.io')}</Note>
    </Stack>
  );
  return (
    <Stack gap={16}>
      <View style={{ gap: 4 }}>
        <Text v="label" color={c.accentText}>{t('Paketler')}</Text>
        <RNText style={{ fontFamily: fonts.siteBold, fontSize: 32, lineHeight: 35, letterSpacing: -1, color: c.ink }}>{t('Portföyüne göre seç')}</RNText>
      </View>
      <View style={{ backgroundColor: c.deepA, borderRadius: 22, padding: 18, gap: 8 }}>
        <Row between align="flex-start">
          <Text v="body" color={c.heroInk} style={{ flex: 1, fontFamily: fonts.bodyXBold }}>{status.title}</Text>
          {status.chip}
        </Row>
        {status.pct != null ? <View style={{ height: 6, borderRadius: 3, backgroundColor: 'rgba(250,245,240,0.14)', overflow: 'hidden' }}><View style={{ width: status.pct + '%' as any, height: 6, backgroundColor: c.lemon }} /></View> : null}
        <Text v="small" color={c.heroMuted}>{status.body}</Text>
      </View>
      {storeDown || (paused && !hasStore) ? (
        <Row gap={10} align="flex-start" style={{ paddingHorizontal: 4 }}>
          <Icon name="bell" size={16} color={c.muted} />
          <Muted style={{ flex: 1 }}>{paused && !hasStore ? t('Ödeme sistemimizi güncelliyoruz. Paket satın alma kısa süre içinde açılacak; fiyatlar kesinleşince burada görünür.')
            : !hasStore ? t('Mağaza içi satın alma bu cihazda henüz açık değil.')
            : t('Mağazaya şu an ulaşılamıyor ya da paketler henüz tanımlı değil. Biraz sonra yeniden dene.')}</Muted>
        </Row>
      ) : null}
      <View accessibilityRole="tablist" style={{ alignSelf: 'center', flexDirection: 'row', backgroundColor: c.surface, borderRadius: radius.pill, padding: 4, borderWidth: 1, borderColor: c.line }}>
        {([[false, t('Aylık')], [true, t('Yıllık · 2 ay ücretsiz')]] as const).map(([k, label]) => {
          const on = yearly === k;
          return (
            <PressScale key={String(k)} onPress={() => setYearly(k)} accessibilityRole="tab" accessibilityState={{ selected: on }} scaleTo={0.97}
              style={{ paddingHorizontal: 18, minHeight: 40, borderRadius: radius.pill, justifyContent: 'center', backgroundColor: on ? c.ink : 'transparent' }}>
              <RNText style={{ fontFamily: fonts.bodyBold, fontSize: 14, color: on ? c.bg : c.ink }}>{label}</RNText>
            </PressScale>
          );
        })}
      </View>
      {list.map((p) => (storeDown && p.id !== 'kurumsal'
        // Mağaza kullanılamıyorsa fiyat ve satın alma düğmesi gösterilmez; paket yalnızca tanıtılır.
        ? <PlanInfo key={p.id} p={p} mine={mine === p.id} />
        : <PlanCard key={p.id} p={p} compact cta={cta(p.id)}
          badge={mine === p.id ? <Chip tone="ok" label={t('Paketin')} /> : undefined} />
      ))}
      <Row gap={8} align="flex-start" style={{ paddingHorizontal: 4 }}>
        <Icon name="check" size={16} color={c.okInk} />
        <Muted style={{ flex: 1 }}>{t('Kiracıların ve ekip üyelerin her zaman ücretsiz. Ücretsiz deneme, hesabını açtığın günden 30 gün sürer.')}</Muted>
      </Row>
      {hasStore ? (
        <Row wrap gap={8} style={{ justifyContent: 'center' }}>
          <Button kind="ghost" title={t('Satın alımları geri yükle')} onPress={async () => {
            try {
              const ok = await restoreStore();
              host.notify({ title: ok ? t('Aboneliğin geri yüklendi.') : t('Etkin abonelik bulunamadı'), body: ok ? '' : t('Bu mağaza hesabında etkin abonelik bulunamadı.'), icon: 'key' });
            } catch (e) { host.notify({ title: t('Geri yüklenemedi'), body: humanError(e), icon: 'bell' }); }
          }} />
          {['app_store', 'play_store'].includes(String(a.store)) ? <Button kind="quiet" title={t('Aboneliği yönet')} onPress={() => { manageStore().catch(() => {}); }} /> : null}
        </Row>
      ) : null}
      <Row gap={16} style={{ justifyContent: 'center' }}>
        <PressScale onPress={() => Linking.openURL(CONFIG.legal.terms)} accessibilityRole="link"><Text v="small" color={c.muted} style={{ textDecorationLine: 'underline' }}>{t('Kullanım koşulları')}</Text></PressScale>
        <PressScale onPress={() => Linking.openURL(CONFIG.legal.privacy)} accessibilityRole="link"><Text v="small" color={c.muted} style={{ textDecorationLine: 'underline' }}>{t('Gizlilik politikası')}</Text></PressScale>
      </Row>
      {LIVE ? null : (
        <Card gap={8}><Label>{t('Demo: durumu dene')}</Label>
          <Row wrap gap={6}>{[['trial', t('Deneme'), ''], ['expired', t('Süresi bitti'), ''], ['subscribed', planLabel('tek'), 'tek'], ['subscribed', planLabel('bes'), 'bes'], ['subscribed', planLabel('kurumsal'), 'kurumsal']].map(([v, l, pl]) =>
            <Button key={v + pl} kind="ghost" title={l} onPress={() => act('demoBilling', { v: v === 'trial' ? null : v, plan: pl })} />)}</Row>
        </Card>
      )}
    </Stack>
  );
}

/** Kurumsal başvuru (uygulama içinden): sitedeki formun aynısı, ad ve e-posta hesaptan dolu gelir. */
function EnterpriseSheet({ close }: { close: () => void }) {
  const { user } = useAuth();
  return (
    <Stack>
      <Title>{t('Kurumsal paket')}</Title>
      <Muted>{t('Portföyünü kısaca anlat; sana uygun fiyatı ve kurulum planını iki iş günü içinde iletelim.')}</Muted>
      <EnterpriseForm onDone={close} email={user?.email || ''} name={user?.name || ''} />
    </Stack>
  );
}

/** Mülk sınırına gelince: satın alınan adet doluysa adedi artırma, 9'u aşıyorsa Kurumsal önerisi. */
function UpgradeSheet({ need, suggest }: { need?: number; suggest?: string }) {
  const { open } = useSheet();
  const a: any = access();
  const limit = unitLimit(a);
  const plan = a.subscribed && (a.plan === 'tek' || a.plan === 'bes') ? a.plan : 'tek';
  const corp = suggest === 'kurumsal';
  return (
    <Stack>
      <Title>{corp ? t('10 ve üstü mülk için Kurumsal') : t('Mülk adedini artır')}</Title>
      <Note warn>
        {a.inTrial ? t('Deneme süresinde en fazla {n} mülk ekleyebilirsin.', { n: limit }) : t('{plan} paketin en fazla {n} mülk içeriyor.', { plan: planLabel(a.plan), n: limit })}{' '}
        {corp ? t('Başlangıç ve Profesyonel en fazla {n} mülk içindir; daha fazlası için Kurumsal paketle iletişime geç.', { n: maxUnits() }) : t('Mülk sayını artırarak devam edebilirsin; fiyat mülk başınadır.')}
      </Note>
      {corp
        ? <Button block title={t('Kurumsal için bize ulaş')} onPress={() => open('kurumsal-basvuru')} />
        : <Button block title={t('Mülk adedini {n} yap', { n: need ?? (limit ?? 0) + 1 })} onPress={() => pickTier(plan, need ?? (limit ?? 0) + 1, open)} />}
    </Stack>
  );
}

/** "Bize ulaş": kurumsal paket, toplu içe aktarma desteği ya da genel soru. */
function SupportSheet({ kind = 'genel', units, message, close }: { kind?: string; units?: number; message?: string; close: () => void }) {
  const { v, set } = useVals({ kind, units: units ? String(units) : '', phone: '', message: message || '' });
  const title = kind === 'kurumsal' ? t('Kurumsal paket talebi') : kind === 'import' ? t('Toplu içe aktarma desteği') : t('Bize yaz');
  return (
    <Stack>
      <Title>{title}</Title>
      <Muted>{message ? t('Ekibimize yaz; e-postana dönüş yaparız.') : kind === 'import'
        ? t('Tek seferde {n} mülkten fazlasını aktarmak için ekibimiz sana yardım eder.', { n: CONFIG.billing.importMax })
        : t('Portföyünü anlat; sana uygun paketi ve fiyatı iletelim.')}</Muted>
      {message ? null : <NumField label={t('Mülk sayısı')} v={v} set={set} k="units" />}
      <Text2 label={t('Telefon (isteğe bağlı)')} v={v} set={set} k="phone" keyboardType="phone-pad" maxLength={20} />
      <Area label={t('Mesaj')} v={v} set={set} k="message" />
      <Actions onCancel={close} submitLabel={t('Talebi gönder')} onSubmit={() => submit('support', v)} />
    </Stack>
  );
}

/** Mülk ekleme: paket sınırı doluysa yükseltme sayfası açılır. */
function AddPropGate({ close }: { close: () => void }) {
  const room = roomFor(1);
  return room.ok ? <AddPropSheet close={close} /> : <UpgradeSheet need={room.have + 1} suggest={room.suggest} />;
}

/* ---------------- yönlendirici ---------------- */

export function renderSheet(name: string, p: any, close: () => void): ReactNode {
  switch (name) {
    case 'arama': return <SearchSheet close={close} />;
    case 'rol-ekle': return <RoleAddSheet close={close} />;
    case 'bildirim': return <InboxSheet close={close} />;
    case 'ayarlar': return <SettingsBody close={close} />;
    case 'harita': return <MapSheet close={close} />;
    case 'metin': return <TextSheet />;
    case 'yeni-talep': return <NewReqSheet pid={p.pid} close={close} />;
    case 'talep': return <ReqSheet pid={p.pid} id={p.id} close={close} />;
    case 'teklif': return <QuoteSheet pid={p.pid} id={p.id} close={close} />;
    case 'fatura': return <InvoiceSheet pid={p.pid} id={p.id} close={close} />;
    case 'dekont': return <ReceiptSheet pid={p.pid} k={p.key} kind={p.kind} close={close} />;
    case 'odeme': return <PayFormSheet pid={p.pid} k={p.key} kind={p.kind} close={close} />;
    case 'havale': return <TransferSheet pid={p.pid} k={p.key} close={close} />;
    case 'red': return <RejectSheet pid={p.pid} k={p.key} kind={p.kind} close={close} />;
    case 'yenileme': return <RenewalSheet pid={p.pid} close={close} />;
    case 'ev-ekle': return <AddPropGate close={close} />;
    case 'ev-duzenle': return <EditPropSheet pid={p.pid} close={close} />;
    case 'kiraci-ekle': return <AddTenantSheet pid={p.pid} close={close} />;
    case 'foto': return <PhotoSheet src={p.src} />;
    case 'davet-paylas': return <InviteSheet pid={p.pid} code={p.code} />;
    case 'belge': return <UploadSheet pid={p.pid} cat={p.cat} close={close} />;
    case 'gider': return <ExpenseSheet pid={p.pid} id={p.id} close={close} />;
    case 'cikis-baslat': return <StartMoveOutSheet pid={p.pid} close={close} />;
    case 'kiraci-cikar': return <EndTenantSheet pid={p.pid} id={p.id} close={close} />;
    case 'kesinti': return <DeductionSheet pid={p.pid} close={close} />;
    case 'iade': return <RefundSheet pid={p.pid} close={close} />;
    case 'abonelik': return <SubscriptionSheet />;
    case 'rapor-eposta': return <MailPreviewSheet />;
    case 'kurumsal-basvuru': return <EnterpriseSheet close={close} />;
    case 'magaza-satin-al': return <StorePurchaseSheet plan={p.plan} yearly={p.yearly} units={p.units} close={close} />;
    case 'paket': return <UpgradeSheet need={p.need} suggest={p.suggest} />;
    case 'hesap-sil': return <DeleteAccountSheet close={close} />;
    case 'bildirim-izni': return <PushPrimeSheet close={close} />;
    case 'destek-talebi': return <SupportSheet kind={p.kind} units={p.units} message={p.message} close={close} />;
    case 'sikayet': return <ReportSheet pid={p.pid} kind={p.kind} ref={p.ref} user={p.user} name={p.name} snapshot={p.snapshot} close={close} />;
    case 'hukuki': return <LegalSheet pid={p.pid} topic={p.topic} close={close} />;
    case 'hukuki-talep': return <LegalDetailSheet id={p.id} close={close} />;
    case 'ekip-davet': return <TeamInviteSheet close={close} />;
    case 'ekip-paylas': return <TeamShareSheet code={p.code} role={p.role} phone={p.phone} />;
    case 'site-toplu-davet': return <SiteBulkInviteSheet org={p.org} commercial={p.commercial} people={p.people} reload={p.reload} close={close} />;
    case 'site-kisi': return <SitePersonSheet oid={p.oid} org={p.org} unit={p.unit} commercial={p.commercial} person={p.person} manage={p.manage} reload={p.reload} close={close} />;
    case 'ekip-uye': return <TeamMemberSheet member={p.member} close={close} />;
    default: return null;
  }
}
