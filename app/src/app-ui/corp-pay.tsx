/* "Ödeme bekliyor" kartı (kurumsal ödeme, müşteri tarafı): kurum yöneticisinin ana ekranlarının üstünde, kendisine açılmış bekleyen
   istek için. Havale bilgileri tek dokunuşla kopyalanır (TransferInfo), dekont yüklenir; Sanal POS bağlantısı varsa "Kartla öde".
   Sunucu (my_corp_payments) yalnız kuruma bağlı istekleri döndürür: bireysel mülk sahibi ve kiracı bu kartı hiç görmez
   (Apple 3.1.3(c); mağaza içi satın alma akışlarına dokunulmaz). */
import { useEffect, useState } from 'react';
import { Linking, View } from 'react-native';
import { myCorpPayments, uploadCorpReceipt } from '../domain/corp-pay';
import { LIVE } from '../domain/config';
import { useAuth } from '../auth/auth';
import { t, locale } from '../domain/i18n';
import { tl } from '../domain/util';
import { Button, Text } from '../ui/kit';
import { fonts, radius, useColors } from '../ui/theme';
import { pickDocument } from './media';
import TransferInfo from './TransferInfo';

const day = (v: any) => (v ? new Date(v).toLocaleDateString(locale(), { day: 'numeric', month: 'long', year: 'numeric' }) : '');
const month = (v: any) => (v ? new Date(v + 'T12:00:00').toLocaleDateString(locale(), { month: 'long', year: 'numeric' }) : '');

function PayCard({ p, reload }: { p: any; reload: () => void }) {
  const c = useColors();
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [sent, setSent] = useState(!!p.receipt);
  const late = p.due_on && p.due_on < new Date().toISOString().slice(0, 10);
  const upload = async () => {
    setErr(null);
    const f = await pickDocument();
    if (!f) return;
    setBusy(true);
    try { await uploadCorpReceipt(p.id, f); setSent(true); reload(); } catch (e: any) { setErr(e?.message || t('Dosya yüklenemedi')); }
    setBusy(false);
  };
  return (
    <View accessibilityRole="summary" style={{ borderRadius: radius.lg, padding: 14, gap: 10, backgroundColor: c.surface, borderWidth: 1, borderColor: late ? c.badInk : c.line }}>
      <View style={{ gap: 2 }}>
        <Text v="small" color={late ? c.badInk : c.warnInk} style={{ fontFamily: fonts.bodyBold }}>{late ? t('Ödeme gecikti') : t('Ödeme bekliyor')}</Text>
        <Text v="h3">{tl(p.amount)}</Text>
        <Text v="small" muted>{[p.org, p.period ? month(p.period) : '', p.due_on ? t('son ödeme {d}', { d: day(p.due_on) }) : ''].filter(Boolean).join(' · ')}</Text>
      </View>
      {p.method === 'pos' && p.pay_url ? <Button title={t('Kartla öde')} onPress={() => Linking.openURL(p.pay_url).catch(() => {})} /> : null}
      {p.iban ? <TransferInfo iban={p.iban} holder={p.holder || ''} amount={Number(p.amount)} code={p.code} /> : null}
      {sent
        ? <Text v="small" color={c.okInk}>{t('Dekont alındı; ödeme onaylanınca paketiniz tanımlanır.')}</Text>
        : <Button kind="ghost" title={t('Dekont yükle')} loading={busy} onPress={upload} style={{ alignSelf: 'flex-start' }} />}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
    </View>
  );
}

/** Bekleyen kurum ödeme istekleri (yoksa hiçbir şey çizmez). */
export function CorpPayDue() {
  const { user } = useAuth();
  const uid = user?.id || '';
  const [list, setList] = useState<any[]>([]);
  const load = () => { if (LIVE && uid) myCorpPayments().then(setList); };
  useEffect(() => { load(); }, [uid]);
  if (!list.length) return null;
  return (
    <View style={{ paddingHorizontal: 14, paddingTop: 10, gap: 8 }}>
      {list.map((p) => <PayCard key={p.id} p={p} reload={load} />)}
    </View>
  );
}
