/* CRM → Şablonlar: kitleye (genel, bireysel, sektör) göre hazır WhatsApp / e-posta metni ve ona bağlı video, sunum dosyaları.
   Yüklenen dosya o kitleden biriyle iletişime geçilirken mesaja otomatik eklenir; istenince silinip yenisi yüklenir. */
import { useEffect, useState } from 'react';
import { View } from 'react-native';
import { t } from '../domain/i18n';
import { humanError } from '../domain/backend';
import { host } from '../domain/host';
import { MAX_ASSETS, SEGMENTS, VARIABLES, addAsset, deleteAsset, resetTemplate, saveTemplate, templateFor } from '../domain/crm-sablon';
import { Button, Chip, Field, Text } from '../ui/kit';
import { fonts, useColors } from '../ui/theme';
import { Card, Icon, Label, Muted, Row, Seg, Stack } from './blocks';
import { pickAsset } from './media';

const mb = (n: number) => (n >= 1048576 ? (n / 1048576).toFixed(1).replace('.', ',') + ' MB' : Math.max(1, Math.round(n / 1024)) + ' KB');

/** Kitleye bağlı dosyalar: tür, ad, boyut, silme. */
export function AssetList({ assets, onDelete }: { assets: any[]; onDelete?: (a: any) => void }) {
  const c = useColors();
  return (
    <View style={{ gap: 8 }}>
      {assets.map((a) => (
        <View key={a.id} style={{ flexDirection: 'row', alignItems: 'center', gap: 12, padding: 12, borderRadius: 16, backgroundColor: c.tile }}>
          <View style={{ width: 40, height: 40, borderRadius: 12, alignItems: 'center', justifyContent: 'center', backgroundColor: a.kind === 'video' ? c.ink : c.accentSoft }}>
            <Icon name={a.kind === 'video' ? 'send' : 'doc'} size={18} color={a.kind === 'video' ? c.bg : c.accentText} />
          </View>
          <View style={{ flex: 1, minWidth: 0 }}>
            <Text v="small" numberOfLines={1} style={{ fontFamily: fonts.bodyBold }}>{a.title}</Text>
            <Muted>{(a.kind === 'video' ? t('Video') : t('Sunum')) + (a.size_bytes ? ' · ' + mb(a.size_bytes) : '')}</Muted>
          </View>
          {onDelete ? <Button kind="quiet" title={t('Sil')} onPress={() => onDelete(a)} style={{ minHeight: 34, paddingHorizontal: 12 }} /> : null}
        </View>
      ))}
    </View>
  );
}

export function Templates({ data, reload }: { data: any; reload: () => void }) {
  const c = useColors();
  const [seg, setSeg] = useState('genel');
  const [d, setD] = useState<any>(templateFor(data.templates, 'genel'));
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const stored = JSON.stringify(templateFor(data.templates, seg));
  useEffect(() => { setD(JSON.parse(stored)); }, [stored]);
  useEffect(() => { setMsg(null); setErr(null); }, [seg]);
  const assets = data.assets.filter((a: any) => a.segment === seg);
  const off = !!data.unavailable;
  const run = async (fn: () => Promise<any>, ok?: string) => {
    setBusy(true); setErr(null); setMsg(null);
    try { await fn(); if (ok) setMsg(ok); reload(); } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  const upload = async () => {
    const f = await pickAsset();
    if (f) await run(() => addAsset(seg, f, undefined, assets.length), t('Dosya eklendi.'));
  };
  const del = async (a: any) => {
    if (await host.ask({ title: t('“{x}” silinsin mi?', { x: a.title }), body: t('Bu dosya sonraki mesajlara eklenmez. Daha önce gönderilen bağlantı çalışmaz.'), ok: t('Sil'), danger: true })) await run(() => deleteAsset(a), t('Dosya silindi.'));
  };
  const same = JSON.stringify({ wa_text: d.wa_text, mail_subject: d.mail_subject, mail_body: d.mail_body }) === stored;
  return (
    <Stack gap={14}>
      {off ? <Card gap={4} style={{ backgroundColor: c.warnBg, borderColor: c.warnBg }}><Text v="small" color={c.warnInk} style={{ fontFamily: fonts.bodyBold }}>{t('Şablon kaydı henüz açılmadı')}</Text>
        <Text v="small" color={c.warnInk}>{t('Hazır metinler kullanılır. Metin değiştirme ve dosya ekleme, güncelleme yayına alınınca açılır.')}</Text></Card> : null}
      <View style={{ gap: 6 }}>
        <Label>{t('Kime gidecek')}</Label>
        <Seg scroll value={seg} onChange={setSeg} options={SEGMENTS().map((s) => [s.key, s.label] as [string, string])} />
      </View>
      <Row gap={14} wrap align="flex-start">
        <Card gap={12} style={{ flexGrow: 1, flexBasis: 360, minWidth: 0 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{t('Metin')}</Text>
          <Field label={t('WhatsApp mesajı')} value={d.wa_text} onChangeText={(v) => setD({ ...d, wa_text: v })} multiline maxLength={2000} numberOfLines={6} />
          <Field label={t('E-posta konusu')} value={d.mail_subject} onChangeText={(v) => setD({ ...d, mail_subject: v })} maxLength={200} />
          <Field label={t('E-posta metni')} value={d.mail_body} onChangeText={(v) => setD({ ...d, mail_body: v })} multiline maxLength={6000} numberOfLines={9} />
          <View style={{ gap: 6 }}>
            <Muted>{t('Metinde şu yer tutucular kişinin bilgisiyle dolar:')}</Muted>
            <Row gap={6} wrap>{VARIABLES.map((v) => <Chip key={v} label={v} />)}</Row>
            <Muted>{t('{video} ve {sunum} bu kitleye yüklediğin dosyaların bağlantısına dönüşür. Metinde yazmasan da bağlantılar sona eklenir.')}</Muted>
          </View>
          <Row gap={8} wrap>
            <Button title={t('Kaydet')} loading={busy} disabled={off || same} onPress={() => run(() => saveTemplate(seg, d), t('Metin kaydedildi.'))} />
            <Button kind="ghost" title={t('Önerilen metne dön')} disabled={off || busy || !data.templates[seg]} onPress={() => run(() => resetTemplate(seg), t('Önerilen metin geri yüklendi.'))} />
          </Row>
        </Card>
        <Card gap={12} style={{ flexGrow: 1, flexBasis: 300, minWidth: 0 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{t('Video ve sunumlar')}</Text>
          <Muted>{t('Bu kitleden biriyle iletişime geçerken mesaja otomatik eklenir. İstediğin zaman silip yenisini yükleyebilirsin.')}</Muted>
          {assets.length ? <AssetList assets={assets} onDelete={del} /> : <Muted>{t('Henüz dosya yok.')}</Muted>}
          <Button kind="dark" title={t('Video veya PDF yükle')} icon={<Icon name="plus" size={16} color={c.bg} />} disabled={off || busy || assets.length >= MAX_ASSETS} onPress={upload} style={{ alignSelf: 'flex-start' }} />
          <Muted>{t('En çok {n} dosya, her biri en fazla 40 MB. Video (mp4, mov), PDF ve sunum (ppt, pptx).', { n: MAX_ASSETS })}</Muted>
        </Card>
      </Row>
      {msg ? <Text v="small" color={c.okInk}>{msg}</Text> : null}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
    </Stack>
  );
}
