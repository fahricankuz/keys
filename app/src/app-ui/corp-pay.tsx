/* "Ödeme bekliyor" (kurumsal ödeme, müşteri tarafı): kurum yöneticisine açılmış bekleyen istek için açılır pencere.
   - Uygulama her açılışta (oturumda bir kez) ve bildirime dokununca (/uygulama?odeme=…, hangi ekrana yönlenirse yönlensin) açılır.
   - Alıcı, IBAN, tutar ve açıklama kodu tek dokunuşla kopyalanır (TransferInfo). Dekont isteğe bağlıdır: açıklama kodu yeterlidir.
   - "Daha sonra" deyince kapanır; ana sekmelerin üstünde "Ödeme bekliyor · ₺… · Göster" şeridi kalır. İstek yalnız anahtar ödemeyi
     onaylayınca (panelde "Ödeme alındı" ya da ekstre eşleşmesi) kalkar.
   Sunucu (my_corp_payments) yalnız kuruma bağlı istekleri döndürür: bireysel mülk sahibi ve kiracı bunu hiç görmez (Apple 3.1.3(c);
   mağaza içi satın alma akışlarına dokunulmaz). */
import { useEffect, useState } from 'react';
import { Linking, Modal, Pressable, ScrollView, View } from 'react-native';
import { useGlobalSearchParams } from 'expo-router';
import { myCorpPayments, onPayOpen, askPayOpen, uploadCorpReceipt } from '../domain/corp-pay';
import { LIVE } from '../domain/config';
import { useAuth } from '../auth/auth';
import { t, locale } from '../domain/i18n';
import { tl } from '../domain/util';
import { Button, PressScale, Text } from '../ui/kit';
import { Wordmark } from '../ui/Wordmark';
import { fonts, radius, useColors } from '../ui/theme';
import { pickDocument } from './media';
import TransferInfo from './TransferInfo';

const day = (v: any) => (v ? new Date(v + 'T12:00:00').toLocaleDateString(locale(), { day: 'numeric', month: 'long', year: 'numeric' }) : '');
const month = (v: any) => (v ? new Date(String(v).slice(0, 10) + 'T12:00:00').toLocaleDateString(locale(), { month: 'long', year: 'numeric' }) : '');
const lateOf = (p: any) => !!p.due_on && p.due_on < new Date().toISOString().slice(0, 10);

// Oturum başına: liste paylaşılır (pencere ve şerit aynı isteği kullanır), pencere her istek için bir kez kendiliğinden açılır.
let cache: any[] | null = null, cacheFor = '', pending: Promise<any[]> | null = null;
const autoShown = new Set<string>();
const subs = new Set<(l: any[]) => void>();
function refresh() {
  pending = myCorpPayments().then((l: any[]) => { cache = l; pending = null; subs.forEach((f) => f(l)); return l; });
  return pending;
}

function usePays() {
  const { user } = useAuth();
  const uid = user?.id || '';
  const [list, setList] = useState<any[]>(cacheFor === uid && cache ? cache : []);
  useEffect(() => {
    if (!LIVE || !uid) return;
    subs.add(setList);
    if (cacheFor !== uid) { cache = null; pending = null; cacheFor = uid; autoShown.clear(); }
    if (cache) setList(cache); else if (!pending) refresh();
    return () => { subs.delete(setList); };
  }, [uid]);
  return list;
}

function PayBody({ p, close }: { p: any; close: () => void }) {
  const c = useColors();
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [sent, setSent] = useState(!!p.receipt);
  const late = lateOf(p);
  const upload = async () => {
    setErr(null);
    const f = await pickDocument();
    if (!f) return;
    setBusy(true);
    try { await uploadCorpReceipt(p.id, f); setSent(true); refresh(); } catch (e: any) { setErr(e?.message || t('Dosya yüklenemedi')); }
    setBusy(false);
  };
  return (
    <View style={{ padding: 20, gap: 12 }}>
      <View style={{ alignSelf: 'flex-start', backgroundColor: late ? c.badBg : c.butter, borderRadius: 999, paddingHorizontal: 10, paddingVertical: 3 }}>
        <Text v="small" color={late ? c.badInk : c.warnInk} style={{ fontFamily: fonts.bodyBold, fontSize: 12 }}>{late ? t('Ödeme gecikti') : t('Ödeme bekliyor')}</Text>
      </View>
      <View style={{ gap: 2 }}>
        <Text v="h2">{tl(p.amount)}</Text>
        <Text v="small" muted>{[p.org, p.period ? month(p.period) : '', p.due_on ? t('son ödeme {d}', { d: day(p.due_on) }) : ''].filter(Boolean).join(' · ')}</Text>
      </View>
      {p.method === 'pos' && p.pay_url ? <Button block title={t('Kartla öde')} onPress={() => Linking.openURL(p.pay_url).catch(() => {})} /> : null}
      {p.iban ? <TransferInfo iban={p.iban} holder={p.holder || ''} amount={Number(p.amount)} code={p.code} /> : null}
      {sent
        ? <Text v="small" color={c.okInk}>{t('Dekont alındı; ödeme onaylanınca paketiniz tanımlanır.')}</Text>
        : <>
          <Text v="small" muted>{t('Açıklamaya kodu yazdıysanız dekont gerekmez; ödemeniz kendiliğinden tanınır.')}</Text>
          <Button kind="ghost" title={t('Dekont yükle (isteğe bağlı)')} loading={busy} onPress={upload} style={{ alignSelf: 'flex-start' }} />
        </>}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      <Button block kind="quiet" title={t('Daha sonra')} onPress={close} />
    </View>
  );
}

/** Açılır pencere: AppShell'de her ekranda bağlıdır (bildirim hangi ekrana götürürse götürsün). */
export function CorpPayModal() {
  const c = useColors();
  const list = usePays();
  const { odeme } = useGlobalSearchParams<{ odeme?: string }>();
  const [open, setOpen] = useState<string | null>(null);
  // Bildirimden gelen istek (yönlendirme sorgu parametresini düşürse de index.tsx askPayOpen ile bildirir) ve açılışta bir kez.
  useEffect(() => onPayOpen((id: string) => { setOpen(id || '*'); refresh(); }), []);
  useEffect(() => { if (odeme) askPayOpen(String(odeme)); }, [odeme]);
  useEffect(() => {
    const first = list.find((p) => !autoShown.has(p.id));
    if (first && !open) { list.forEach((p) => autoShown.add(p.id)); setOpen(first.id); }
  }, [list.map((p) => p.id).join()]);
  const p = open ? list.find((x) => x.id === open) || (open === '*' || !list.some((x) => x.id === open) ? list[0] : null) : null;
  if (!p) return null;
  const close = () => setOpen(null);
  return (
    <Modal visible transparent animationType="fade" onRequestClose={close} statusBarTranslucent>
      <View style={{ flex: 1, backgroundColor: 'rgba(20,19,17,0.55)', alignItems: 'center', justifyContent: 'center', padding: 16 }}>
        <Pressable accessibilityLabel={t('Kapat')} onPress={close} style={{ position: 'absolute', top: 0, bottom: 0, left: 0, right: 0 }} />
        <View accessibilityRole="alert" accessibilityLabel={t('Ödeme bekliyor')} style={{ width: '100%', maxWidth: 420, maxHeight: '92%', backgroundColor: c.surface, borderRadius: 28, overflow: 'hidden' }}>
          <View style={{ backgroundColor: '#1D1A19', paddingHorizontal: 20, paddingVertical: 14, flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' }}>
            <Wordmark size={22} variant="cream" />
            <PressScale onPress={close} accessibilityRole="button" accessibilityLabel={t('Kapat')} scaleTo={0.9} style={{ padding: 4 }}>
              <Text v="body" color="#FAF5F0" style={{ fontSize: 18 }}>✕</Text>
            </PressScale>
          </View>
          <ScrollView><PayBody key={p.id} p={p} close={close} /></ScrollView>
        </View>
      </View>
    </Modal>
  );
}

/** Ana sekmelerin üstünde ince şerit: dokununca pencere açılır. */
export function CorpPayBanner() {
  const c = useColors();
  const list = usePays();
  if (!list.length) return null;
  return (
    <View style={{ paddingHorizontal: 14, paddingTop: 10, gap: 8 }}>
      {list.map((p) => {
        const late = lateOf(p);
        return (
          <PressScale key={p.id} onPress={() => askPayOpen(p.id)} accessibilityRole="button" accessibilityLabel={t('Ödeme bilgilerini göster')} scaleTo={0.98}
            style={{ flexDirection: 'row', alignItems: 'center', gap: 10, borderRadius: radius.lg, padding: 12, backgroundColor: late ? c.badBg : c.warnBg }}>
            <Text v="small" color={late ? c.badInk : c.warnInk} style={{ flex: 1, fontFamily: fonts.bodyBold }} numberOfLines={2}>
              {(late ? t('Ödeme gecikti') : t('Ödeme bekliyor')) + ' · ' + tl(p.amount) + (p.receipt ? ' · ' + t('dekont alındı, onay bekleniyor') : '')}
            </Text>
            <Text v="small" color={late ? c.badInk : c.warnInk} style={{ fontFamily: fonts.bodyXBold }}>{t('Göster')}</Text>
          </PressScale>
        );
      })}
    </View>
  );
}
