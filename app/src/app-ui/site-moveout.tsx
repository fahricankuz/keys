/* Ticari çıkış ve birim sözleşme geçmişi (Aşama 5c + 5d; AVM, depo, GYO ve kira ya da depozito tutulan her birim).
   * MoveOutFields: kiracı ayrılırken (sözleşme bitti seçilince) teslim tarihi / notu ve depozito sonucu. Nakit depozitoda mülkteki çıkışla aynı hesap (domain/deposit.js:
     kira adedi ya da aynen iade, banka faizi, kesinti, 3 aylık kira uyarısı); teminat mektubu ve blokede serbest bırakma günü.
   * LeaseHistory: birimin önceki sözleşmeleri (yönetim).
   * LeaseSummary: tek sözleşme kaydının özeti (yönetimdeki geçmiş ve eski kiracının arşivi).
   Sunucu: supabase/migrations/*_ticari_cikis.sql (site_tenant_moveout, site_unit_leases, site_period_archive → lease). */
import { useEffect, useState } from 'react';
import { View } from 'react-native';
import { t } from '../domain/i18n';
import { depositRefund } from '../domain/deposit';
import { depositKindLabel, unitLeases } from '../domain/site';
import { fmtFull, iso, parse, tl } from '../domain/util';
import { Field, Text } from '../ui/kit';
import { fonts, radius, useColors } from '../ui/theme';
import { KV, Muted, Note, Row, Seg } from './blocks';
import { DateInput } from './datepick';
import { MoneyField } from './forms';
import { Pill } from './org';

const day = (v?: string | null) => (v ? fmtFull(parse(String(v).slice(0, 10))) : '—');
const money = (n: any, cur?: string) => (!cur || cur === 'TRY' ? tl(n) : (cur === 'USD' ? '$' : '€') + Number(n || 0).toLocaleString('tr-TR', { maximumFractionDigits: 2 }));
const numv = (v: string) => (v === '' ? 0 : Number(String(v).replace(',', '.')) || 0);

export type MoveOutInfo = {
  handover_on: string; handover_note: string; deposit_method: 'oran' | 'aynen'; interest: string; deducted: string; cut_reason: string;
  returned_on: string; released: boolean;
};

/** Çıkış formunun başlangıcı: teslim bugün; nakit depozitoda kira adedi (girişteki kira biliniyorsa); önceden girilmiş iade bilgisi korunur. */
export function moveOutStart(lease: any): MoveOutInfo {
  return { handover_on: iso(new Date()), handover_note: '', deposit_method: Number(lease?.rent_start) > 0 && lease?.deposit_currency === lease?.currency ? 'oran' : 'aynen',
    interest: '', deducted: '', cut_reason: lease?.deposit_cut_reason || '', returned_on: lease?.deposit_returned_on || '', released: !!lease?.deposit_returned_on };
}

/** Depozito sonucu (nakit): domain/deposit.js ile; para birimi kiradan farklıysa ya da girişteki kira bilinmiyorsa aynen iade. */
export function moveOutDeposit(lease: any, f: MoveOutInfo) {
  const sameCur = (lease.deposit_currency || 'TRY') === (lease.currency || 'TRY');
  return depositRefund({ deposit: Number(lease.deposit_amount) || 0, rentStart: sameCur ? Number(lease.rent_start) || 0 : 0, rentNow: sameCur ? Number(lease.rent) || 0 : 0,
    method: sameCur ? f.deposit_method : 'aynen', interest: numv(f.interest), deductions: numv(f.deducted) });
}

/** Sunucuya giden çıkış bilgisi (site_tenant_moveout → info). */
export function moveOutPayload(lease: any, f: MoveOutInfo) {
  const base = { handover_on: f.handover_on || null, handover_note: f.handover_note.trim() };
  if (lease.deposit_amount == null) return base;
  const cut = numv(f.deducted) > 0 ? f.cut_reason.trim() : '';
  if ((lease.deposit_kind || 'nakit') !== 'nakit') {
    return { ...base, deposit_deducted: numv(f.deducted), deposit_cut_reason: cut, deposit_returned_on: f.released ? (f.returned_on || f.handover_on || null) : null };
  }
  const r = moveOutDeposit(lease, f);
  return { ...base, deposit_method: r.method, deposit_interest: r.interest, deposit_deducted: r.deducted, deposit_refund: r.refund,
    deposit_cut_reason: cut, deposit_returned_on: f.returned_on || null };
}

/** Çıkış ekranı: teslim ve depozito. Ayrılış panelinin içinde (site-people.tsx), borç kararının üstünde. */
export function MoveOutFields({ lease, f, set }: { lease: any; f: MoveOutInfo; set: (f: MoveOutInfo) => void }) {
  const c = useColors();
  const cash = lease.deposit_amount != null && (lease.deposit_kind || 'nakit') === 'nakit';
  const letter = lease.deposit_amount != null && !cash;
  const sameCur = (lease.deposit_currency || 'TRY') === (lease.currency || 'TRY');
  const r = cash ? moveOutDeposit(lease, f) : null;
  const cur = lease.deposit_currency || 'TRY';
  return (
    <View style={{ gap: 10 }}>
      <Muted>{t('Sözleşme ve depozito birimin geçmişine yazılır; birimde sözleşme tarihleri ve depozito boşalır, kira yeni kiracı için öneri olarak kalır.')}</Muted>
      <Row gap={10} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 160 }}><DateInput label={t('Teslim tarihi')} value={f.handover_on} onChange={(v) => set({ ...f, handover_on: v })} /></View>
        <View style={{ flexGrow: 2, flexBasis: 220 }}><Field label={t('Teslim notu (isteğe bağlı)')} value={f.handover_note} onChangeText={(v) => set({ ...f, handover_note: v })} maxLength={1000}
          placeholder={t('ör. anahtarlar ve sayaçlar teslim alındı')} /></View>
      </Row>
      {cash && r ? (
        <View style={{ gap: 8, borderWidth: 1, borderColor: c.line, borderRadius: radius.md, padding: 12 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Depozito nasıl iade edilir?')}</Text>
          <KV k={t('Alınan depozito')} v={money(lease.deposit_amount, cur) + (lease.deposit_on ? ' · ' + day(lease.deposit_on) : '')} />
          {sameCur && Number(lease.rent_start) > 0 ? (
            <>
              <Seg value={f.deposit_method} onChange={(v) => set({ ...f, deposit_method: v as any })}
                options={[['oran', t('Kira adedi (güncel kira)')], ['aynen', t('Alınan tutar (aynen)')]]} />
              <Muted>{r.method === 'oran'
                ? t('Girişte depozito kiranın {n} katıydı; çıkışta güncel kiranın {n} katı iade edilir (Yargıtay 6. HD, 2014/2287 E., 2014/4118 K.).', { n: String(r.months).replace('.', ',') })
                : t('Alınan tutar iade edilir. Sözleşmede "aynen iade" ya da "fazlası istenemez" maddesi varsa bu seçilir (Yargıtay 3. HD, 2021/5500 E., 2021/10204 K.).')}</Muted>
            </>
          ) : <Muted>{sameCur ? t('Girişteki kira bilinmediği için alınan tutar esas alınır.') : t('Depozito kiradan farklı para biriminde; alınan tutar esas alınır.')}</Muted>}
          <Row gap={10} wrap align="flex-end">
            <View style={{ flexGrow: 1, flexBasis: 140 }}><MoneyField label={t('Banka faizi (varsa)')} value={f.interest} onChange={(x) => set({ ...f, interest: x })} /></View>
            <View style={{ flexGrow: 1, flexBasis: 140 }}><MoneyField label={t('Kesinti (varsa)')} value={f.deducted} onChange={(x) => set({ ...f, deducted: x })} /></View>
          </Row>
          {numv(f.deducted) > 0 ? <Field label={t('Kesinti nedeni')} value={f.cut_reason} onChangeText={(v) => set({ ...f, cut_reason: v })} maxLength={300} placeholder={t('ör. boya ve temizlik')} /> : null}
          <KV k={t('İade edilecek')} v={<Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{money(r.refund, cur)}</Text>} />
          {r.extra > 0 ? <Note warn>{t('Kesinti depozitoyu {x} aşıyor; bu tutar kiracıdan ayrıca istenir.', { x: money(r.extra, cur) })}</Note> : null}
          {r.overCap ? <Note warn>{t('Depozito 3 aylık kirayı ({cap}) aşıyor. Kanuna göre en fazla 3 aylık kira alınabilir (TBK 342); aşan kısım kiracıya iade edilmelidir.', { cap: money(r.capAmount, cur) })}</Note> : null}
          <DateInput label={t('İade günü')} value={f.returned_on} onChange={(v) => set({ ...f, returned_on: v })} optional hint={t('Henüz iade etmediysen boş bırak.')} />
          <Text v="small" color={c.muted}>{t('Bilgilendirme amaçlıdır; kesin durum için sözleşmene ve bir hukukçuya danış.')}</Text>
        </View>
      ) : null}
      {letter ? (
        <View style={{ gap: 8, borderWidth: 1, borderColor: c.line, borderRadius: radius.md, padding: 12 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{depositKindLabel(lease.deposit_kind)}</Text>
          <KV k={t('Tutar')} v={money(lease.deposit_amount, cur) + (lease.deposit_bank ? ' · ' + lease.deposit_bank : '')} />
          <Row gap={6} wrap>
            <Pill label={lease.deposit_kind === 'teminat' ? t('Mektup iade edildi') : t('Bloke kaldırıldı')} on={f.released} onPress={() => set({ ...f, released: true })} />
            <Pill label={t('Henüz değil')} on={!f.released} onPress={() => set({ ...f, released: false })} />
          </Row>
          {f.released ? <DateInput label={t('İade günü')} value={f.returned_on || f.handover_on} onChange={(v) => set({ ...f, returned_on: v })} /> : null}
          <Row gap={10} wrap align="flex-end">
            <View style={{ flexGrow: 1, flexBasis: 140 }}><MoneyField label={t('Nakde çevrilen / kesilen (varsa)')} value={f.deducted} onChange={(x) => set({ ...f, deducted: x })} /></View>
            {numv(f.deducted) > 0 ? <View style={{ flexGrow: 2, flexBasis: 200 }}><Field label={t('Kesinti nedeni')} value={f.cut_reason} onChangeText={(v) => set({ ...f, cut_reason: v })} maxLength={300} /></View> : null}
          </Row>
        </View>
      ) : null}
    </View>
  );
}

/** Tek sözleşme kaydının özeti. */
export function LeaseSummary({ l }: { l: any }) {
  const cur = l.deposit_currency || 'TRY';
  const cash = l.deposit_amount != null && (l.deposit_kind || 'nakit') === 'nakit';
  return (
    <View style={{ gap: 2 }}>
      {l.rent != null ? <KV k={t('Aylık kira')} v={money(l.rent, l.currency) + (l.vat ? ' · ' + t('KDV hariç') : l.stopaj ? ' · ' + t('Stopaj') : '')} /> : null}
      {l.turnover_rate ? <KV k={t('Ciro kirası')} v={'%' + l.turnover_rate} /> : null}
      {l.lease_start || l.lease_end ? <KV k={t('Sözleşme')} v={day(l.lease_start) + ' – ' + day(l.lease_end)} /> : null}
      {l.handover_on ? <KV k={t('Teslim tarihi')} v={day(l.handover_on)} /> : null}
      {l.handover_note ? <Muted>{l.handover_note}</Muted> : null}
      {l.deposit_amount != null ? <KV k={t('Depozito')} v={money(l.deposit_amount, cur) + ' (' + depositKindLabel(l.deposit_kind) + ')'} /> : null}
      {cash && l.deposit_method ? <KV k={t('İade yöntemi')} v={l.deposit_method === 'oran' ? t('Kira adedi (güncel kira)') : t('Alınan tutar (aynen)')} /> : null}
      {Number(l.deposit_deducted) > 0 ? <KV k={t('Kesinti')} v={money(l.deposit_deducted, cur) + (l.deposit_cut_reason ? ' · ' + l.deposit_cut_reason : '')} /> : null}
      {cash && l.deposit_refund != null ? <KV k={t('İade edilecek')} v={money(l.deposit_refund, cur)} /> : null}
      {l.deposit_amount != null ? <KV k={t('İade günü')} v={l.deposit_returned_on ? day(l.deposit_returned_on) : t('Henüz iade edilmedi')} /> : null}
    </View>
  );
}

/** Birimin önceki sözleşmeleri (yönetim). Kayıt yoksa hiçbir şey göstermez. */
export function LeaseHistory({ unitId }: { unitId: string }) {
  const c = useColors();
  const [list, setList] = useState<any[] | null>(null);
  const [open, setOpen] = useState<string | null>(null);
  useEffect(() => { let alive = true; unitLeases(unitId).then((x) => { if (alive) setList(x); }).catch(() => { if (alive) setList([]); }); return () => { alive = false; }; }, [unitId]);
  if (!list || !list.length) return null;
  return (
    <View style={{ gap: 6 }}>
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Sözleşme geçmişi ({n})', { n: list.length })}</Text>
      {list.map((l) => (
        <View key={l.id} style={{ borderWidth: 1, borderColor: c.line, borderRadius: radius.md, padding: 10, gap: 6 }}>
          <Text v="small" onPress={() => setOpen(open === l.id ? null : l.id)} accessibilityRole="button" accessibilityState={{ expanded: open === l.id }}
            style={{ fontFamily: fonts.bodyBold }}>{(l.tenant || '—') + ' · ' + t('Ayrılış') + ' ' + day(l.handover_on || l.ended_at)} {open === l.id ? '▾' : '›'}</Text>
          {open === l.id ? <LeaseSummary l={l} /> : null}
        </View>
      ))}
    </View>
  );
}
