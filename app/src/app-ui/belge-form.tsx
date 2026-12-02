/* Doldurulan belge formu (kira artış bildirimi, genel kurul çağrı mektubu, karar defteri sayfası). Web ve telefonda görünür; belge PDF olur.
   Alanlar domain/belge-form.js'te tanımlıdır; belge, kullanıcı sorumluluk onayını işaretlemeden açılmaz. */
import { Fragment, useState } from 'react';
import { View } from 'react-native';
import { t } from '../domain/i18n';
import { FORM_KINDS, formDef, missingFields, suggestNewRent, rateFromRent, consentText } from '../domain/belge-form';
import { outputPdf } from '../domain/pdf-out';
import { buildFormDocPdf } from '../domain/belge-form-pdf';
import { tl } from '../domain/util';
import { Button, Field, Text } from '../ui/kit';
import { fonts } from '../ui/theme';
import { Card, Muted, Note, Stack } from './blocks';
import { Choice, DateField, MoneyField, Toggle, useVals } from './forms';

/** limit (yalnız kira artışı): yasal üst sınır, { rate: TÜFE %, rent: en çok yeni kira }. Aşılırsa uyarı çıkar; belge engellenmez (sorumluluk kullanıcıda). */
export function FormDocCard({ kind, initial = {}, hint, limit }: { kind: string; initial?: Record<string, any>; hint?: string; limit?: { rate: number; rent: number } }) {
  const { v, setV } = useVals({ ...initial });
  const [open, setOpen] = useState(false);
  const [ok, setOk] = useState(false);
  const [busy, setBusy] = useState(false);
  const def = FORM_KINDS.includes(kind) ? formDef(kind) : null;
  if (!def) return null;
  // Form açılırken en güncel başlangıç değerleri alınır (ör. kullanıcı TÜFE oranını düğmeden sonra girmiş olabilir).
  if (!open) return <Button kind="ghost" title={def.button} onPress={() => { setV({ ...initial }); setOpen(true); }} style={{ alignSelf: 'flex-start' }} />;

  const miss = missingFields(kind, v);
  // Kira artışı: oran ile yeni kira birbirine bağlıdır. Oranı ya da yeni kirayı gir, öbürü hesaplanır (yasal sınırın altı serbesttir).
  const setK = (k: string, x: any) => {
    setV((s: any) => {
      const n = { ...s, [k]: x };
      if (kind === 'artis') {
        if (k === 'rate' || k === 'rent') { const sug = suggestNewRent(n.rent, n.rate); if (sug != null) n.newRent = String(sug); }
        if (k === 'newRent') { const r = rateFromRent(n.rent, n.newRent); n.rate = r == null ? '' : String(r); }
      }
      return n;
    });
  };
  const rateN = Number(String(v.rate ?? '').replace(',', '.')), rentN = Number(v.newRent);
  const over = kind === 'artis' && !!limit && ((String(v.rate ?? '') !== '' && rateN > limit.rate + 0.005) || (String(v.newRent ?? '') !== '' && rentN > limit.rent));
  const lim = limit ? { rate: String(limit.rate).replace('.', ','), rent: tl(limit.rent) } : null;
  const limitNote = kind === 'artis' && lim
    ? (over
      ? <Note warn>{t('Girdiğin artış yasal üst sınırı aşıyor (TÜFE %{rate}, en çok {rent}). Belgeyi hazırlayabilirsin ama bu tutardan sen sorumlusun.', lim)}</Note>
      : <Muted>{t('Yasal üst sınır: TÜFE %{rate}, en çok {rent}. Daha düşük bir oran ya da yeni kira girebilirsin.', lim)}</Muted>)
    : null;
  const field = (f: any) => {
    const common = { key: f.k, label: f.label + (f.req ? ' *' : '') };
    if (f.type === 'date') return <DateField {...common} v={v} set={setK} k={f.k} />;
    if (f.type === 'money') return <MoneyField {...common} value={v[f.k] ?? ''} decimals={0} hint={f.hint} onChange={(n) => setK(f.k, n)} />;
    if (f.type === 'choice') return <Choice {...common} options={f.options()} v={v} set={setK} k={f.k} />;
    if (f.type === 'area') return <Field {...common} value={String(v[f.k] ?? '')} multiline numberOfLines={4} maxLength={1500} onChangeText={(x) => setK(f.k, x)} />;
    if (f.type === 'percent') return <Field {...common} value={String(v[f.k] ?? '')} keyboardType="decimal-pad" onChangeText={(x) => setK(f.k, x.replace(',', '.').replace(/[^0-9.]/g, ''))} />;
    if (f.type === 'number') return <Field {...common} value={String(v[f.k] ?? '')} keyboardType="numeric" onChangeText={(x) => setK(f.k, x.replace(/[^0-9]/g, ''))} />;
    return <Field {...common} value={String(v[f.k] ?? '')} maxLength={160} onChangeText={(x) => setK(f.k, x)} />;
  };
  // PDF: masaüstünde yeni sekmede açılır, telefonda dosya olarak kaydedilir / paylaşılır; hazırlanamazsa açık hata gösterilir (pdf-out.js).
  const go = async () => {
    setBusy(true);
    try { await outputPdf(kind + '-' + new Date().toISOString().slice(0, 10) + '.pdf', def.title, () => buildFormDocPdf(kind, v, new Date())); } finally { setBusy(false); }
  };
  return (
    <Card gap={10}>
      <Text v="h3" style={{ fontFamily: fonts.bodyBold }}>{def.title}</Text>
      {hint ? <Muted>{hint}</Muted> : null}
      <Stack>{def.fields.map((f: any) => <Fragment key={f.k}>{field(f)}{f.k === 'newRent' ? limitNote : null}</Fragment>)}</Stack>
      <Note warn>{t('Belgeyi bilgilerini sen girersin; belgenin içeriğinden ve yasal şartlara uygunluğundan sen sorumlusun. anahtar hukuki danışmanlık vermez.')}</Note>
      <Toggle label={consentText()} on={ok} onChange={setOk} />
      <View style={{ flexDirection: 'row', gap: 8, flexWrap: 'wrap' }}>
        <Button title={t('PDF hazırla')} disabled={!ok || miss.length > 0} loading={busy} onPress={go} />
        <Button kind="quiet" title={t('Kapat')} onPress={() => setOpen(false)} />
      </View>
      {miss.length ? <Muted>{t('Yıldızlı alanları doldur.')}</Muted> : null}
    </Card>
  );
}
