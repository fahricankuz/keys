/* CRM → kişi → İletişim: kişinin kitlesine (sektör) göre hazır mesaj; videolar ve sunumlar otomatik eklenir.
   "WhatsApp Business'ta aç" mesajı dolu açar, "E-posta" panel içi yazma penceresini (MailComposer) hazır metinle açar.
   Mesaj göndermeden önce düzenlenebilir; kendiliğinden toplu gönderim yoktur. */
import { useEffect, useMemo, useState } from 'react';
import { Linking, View } from 'react-native';
import * as Clipboard from 'expo-clipboard';
import { t } from '../domain/i18n';
import { addLeadNote } from '../domain/crm';
import { SEGMENTS, fillTemplate, segmentOf, templateFor } from '../domain/crm-sablon';
import { waLink, waNumber } from '../domain/wa';
import { Button, Field, Text } from '../ui/kit';
import { fonts, useColors } from '../ui/theme';
import { Icon, Label, Muted, Row, Seg } from './blocks';
import { MailComposer } from './admin-mail';
import { AssetList } from './admin-crm-sablon';

export function ContactTab({ lead, data, onDone }: { lead: any; data: any; onDone: () => void }) {
  const c = useColors();
  const [seg, setSeg] = useState(segmentOf(lead));
  const assets = useMemo(() => data.assets.filter((a: any) => a.segment === seg), [data.assets, seg]);
  const filled = useMemo(() => fillTemplate(templateFor(data.templates, seg), lead, assets), [data.templates, seg, lead.name, lead.company, lead.plan, assets]);
  const [wa, setWa] = useState(filled.wa);
  const [mail, setMail] = useState(false);
  const [info, setInfo] = useState<string | null>(null);
  useEffect(() => { setWa(filled.wa); setMail(false); }, [filled.wa, filled.subject, filled.body]);
  const note = async (text: string) => { try { await addLeadNote(lead.id, text); onDone(); } catch { /* not eklenemedi: mesaj yine de gitti */ } };
  const hasWa = !!waNumber(lead.phone);
  const openWa = async () => {
    try { await Linking.openURL(waLink(lead.phone, wa)); setInfo(t('WhatsApp açıldı. Mesajı gönderince kişinin son teması güncellenir.')); await note(t('WhatsApp şablonu açıldı')); } catch { setInfo(t('WhatsApp açılamadı.')); }
  };
  const copy = async () => { try { await Clipboard.setStringAsync(wa); setInfo(t('Metin kopyalandı.')); } catch { /* yok say */ } };
  return (
    <View style={{ gap: 14 }}>
      <View style={{ gap: 6 }}>
        <Label>{t('Şablon')}</Label>
        <Seg scroll value={seg} onChange={setSeg} options={SEGMENTS().map((s) => [s.key, s.label] as [string, string])} />
      </View>
      <Field label={t('Mesaj')} value={wa} onChangeText={setWa} multiline maxLength={2000} numberOfLines={8} />
      <View style={{ gap: 8 }}>
        <Label>{t('Mesaja eklenen dosyalar')}</Label>
        {assets.length ? <AssetList assets={assets} /> : <Muted>{data.unavailable ? t('Dosya ekleme güncelleme sonrası açılır.') : t('Bu kitle için dosya yok. Şablonlar sekmesinden video veya sunum ekleyebilirsin.')}</Muted>}
      </View>
      <Row gap={8} wrap>
        <Button title={t('WhatsApp Business’ta aç')} disabled={!hasWa} onPress={openWa} icon={<Icon name="chat" size={16} color={c.accentInk} />} />
        <Button kind="dark" title={t('E-posta')} disabled={!lead.email} onPress={() => setMail(!mail)} icon={<Icon name="mail" size={16} color={c.bg} />} />
        <Button kind="ghost" title={t('Metni kopyala')} onPress={copy} icon={<Icon name="copy" size={16} />} />
      </Row>
      {!hasWa || !lead.email ? <Muted>{[!hasWa ? t('WhatsApp için geçerli bir telefon gerekir.') : '', !lead.email ? t('E-posta için adres gerekir.') : ''].filter(Boolean).join(' ')}</Muted> : null}
      {mail ? <MailComposer key={seg + filled.subject} target={{ to: lead.email, name: lead.name, subject: filled.subject, body: filled.body }}
        onSent={() => note(t('E-posta gönderildi'))} onClose={() => setMail(false)} /> : null}
      {info ? <Text v="small" color={c.okInk} style={{ fontFamily: fonts.bodyBold }}>{info}</Text> : null}
    </View>
  );
}
