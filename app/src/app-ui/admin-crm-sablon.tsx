/* CRM → Şablonlar: kitleye (genel, bireysel, sektör) göre hazır WhatsApp / e-posta metni.
   Metindeki {sayfa}, o kitleye uygun anahtar.io sayfasının bağlantısına dönüşür (video ve ayrıntılar orada izlenir). */
import { useEffect, useState } from 'react';
import { View } from 'react-native';
import { t } from '../domain/i18n';
import { humanError } from '../domain/backend';
import { SEGMENTS, VARIABLES, pageFor, resetTemplate, saveTemplate, templateFor } from '../domain/crm-sablon';
import { Button, Chip, Field, Text } from '../ui/kit';
import { fonts, useColors } from '../ui/theme';
import { Card, Label, Muted, Row, Seg, Stack } from './blocks';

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
  const page = pageFor(seg);
  const off = !!data.unavailable;
  const run = async (fn: () => Promise<any>, ok?: string) => {
    setBusy(true); setErr(null); setMsg(null);
    try { await fn(); if (ok) setMsg(ok); reload(); } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  const same = JSON.stringify({ wa_text: d.wa_text, mail_subject: d.mail_subject, mail_body: d.mail_body }) === stored;
  return (
    <Stack gap={14}>
      {off ? <Card gap={4} style={{ backgroundColor: c.warnBg, borderColor: c.warnBg }}><Text v="small" color={c.warnInk} style={{ fontFamily: fonts.bodyBold }}>{t('Şablon kaydı henüz açılmadı')}</Text>
        <Text v="small" color={c.warnInk}>{t('Hazır metinler kullanılır. Metin değiştirme, güncelleme yayına alınınca açılır.')}</Text></Card> : null}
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
            <Muted>{t('{sayfa}, bu kitleye uygun anahtar.io sayfasının bağlantısına dönüşür.')}</Muted>
          </View>
          <Row gap={8} wrap>
            <Button title={t('Kaydet')} loading={busy} disabled={off || same} onPress={() => run(() => saveTemplate(seg, d), t('Metin kaydedildi.'))} />
            <Button kind="ghost" title={t('Önerilen metne dön')} disabled={off || busy || !data.templates[seg]} onPress={() => run(() => resetTemplate(seg), t('Önerilen metin geri yüklendi.'))} />
          </Row>
        </Card>
        <Card gap={12} style={{ flexGrow: 1, flexBasis: 300, minWidth: 0 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{t('Mesajdaki sayfa')}</Text>
          <Muted>{t('Bu kitleden biriyle iletişime geçerken {sayfa} yerine bu bağlantı girer. WhatsApp ve e-postada önizlemede anahtar.io görünür.')}</Muted>
          <View style={{ padding: 12, borderRadius: 16, backgroundColor: c.tile }}>
            <Text v="small" selectable style={{ fontFamily: fonts.bodyBold }}>{page.url}</Text>
          </View>
          <Muted>{page.video ? t('Sayfada tanıtım videosu izlenir.') : t('Bu sayfada henüz video yok; hazır metin yalnız sayfaya yönlendirir.')}</Muted>
        </Card>
      </Row>
      {msg ? <Text v="small" color={c.okInk}>{msg}</Text> : null}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
    </Stack>
  );
}
