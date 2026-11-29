/* Kiracı: "Kira geçmişi belgesi" kartı (Belgeler), eski kiracılık arşivindeki "Kira karnesi" kartı ve ikisinin görünümü
   (/belge?kod=… sayfası da bunu kullanır). */
import { useCallback, useEffect, useState } from 'react';
import { Linking, Platform, View } from 'react-native';
import * as Clipboard from 'expo-clipboard';
import { t } from '../domain/i18n';
import { LIVE } from '../domain/config';
import { humanError } from '../domain/backend';
import { certUrl, createCertificate, myCertificates, tenancyKarne } from '../domain/certificate';
import { host } from '../domain/host';
import { tl, monthYear, fmtFull, parse, mkey, addM } from '../domain/util';
import { Button, Text } from '../ui/kit';
import { fonts, radius, useColors } from '../ui/theme';
import { Card, H2, Muted, Row, Seg } from './blocks';

const dayOf = (v?: string) => (v ? fmtFull(parse(String(v).slice(0, 10))) : '—');

/** Karnede depozito sonucu (yalnız kayıtlı gerçekler; hesap yapılmaz). */
export function depositLine(dep: any): string {
  if (!dep || dep.status === 'yok') return t('Depozito alınmamış');
  if (dep.status === 'kayit_yok') return t('{taken} alındı · iade kaydı yok', { taken: tl(dep.taken) });
  if (dep.status === 'kesinti') return t('{taken} alındı · {refunded} iade edildi · {deducted} kesinti', { taken: tl(dep.taken), refunded: tl(dep.refunded), deducted: tl(dep.deducted) });
  return t('{taken} alındı · tamamı iade edildi ({refunded})', { taken: tl(dep.taken), refunded: tl(dep.refunded) });
}

/** Belgenin içeriği (doğrulama sayfasında ve önizlemede). Kira karnesi (type: 'karne') ve kira geçmişi belgesi. */
export function CertificateBody({ d }: { d: any }) {
  const c = useColors();
  const karne = d.type === 'karne';
  const tiles: string[][] = karne
    ? [[t('Ödenen ay'), String(d.months)], [t('Zamanında'), d.on_time_rate == null ? '—' : '%' + d.on_time_rate],
       [t('Ortalama gecikme'), Number(d.avg_delay) > 0 ? t('{n} gün', { n: String(d.avg_delay).replace('.', ',') }) : '—'], [t('Toplam'), tl(d.total)]]
    : [[t('Onaylı ödeme'), String(d.months)], [t('Zamanında'), d.months ? `${d.on_time}/${d.months}` : '—'], [t('Toplam'), tl(d.total)]];
  return (
    <View style={{ gap: 14 }}>
      <View style={{ gap: 4 }}>
        <Text v="small" muted style={{ fontFamily: fonts.bodyBold, letterSpacing: 0.6 }}>{karne ? t('KİRA KARNESİ') : t('KİRA ÖDEME GEÇMİŞİ BELGESİ')}</Text>
        <Text v="h2">{d.tenant}</Text>
        <Muted>{[d.property, d.addr].filter(Boolean).join(' · ')}</Muted>
        <Muted>{t('Mülk sahibi')}: {d.landlord} · {karne ? t('Kiralama dönemi') + ': ' + dayOf(d.started_on) + ' – ' + dayOf(d.ended_on) : t('Dönem') + ': ' + monthYear(d.from) + ' – ' + monthYear(d.to)}</Muted>
      </View>
      {karne ? <Muted>{t('Depozito')}: {depositLine(d.deposit)}</Muted> : null}
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 10 }}>
        {tiles.map(([a, b]) => (
          <View key={a} style={{ flexGrow: 1, flexBasis: 120, backgroundColor: c.tile, borderRadius: radius.md, padding: 12 }}>
            <Muted>{a}</Muted><Text v="h3">{b}</Text>
          </View>
        ))}
      </View>
      <View style={{ borderWidth: 1, borderColor: c.line, borderRadius: radius.md, overflow: 'hidden' }}>
        <View style={{ flexDirection: 'row', backgroundColor: c.tile, paddingHorizontal: 12, paddingVertical: 8 }}>
          {[t('Ay'), t('Tutar'), t('Ödeme tarihi'), t('Durum')].map((h, i) => <Text key={h} v="small" muted style={{ flex: i === 0 ? 1.3 : 1, fontFamily: fonts.bodyBold }}>{h}</Text>)}
        </View>
        {(d.rows || []).length ? d.rows.map((r: any) => (
          <View key={r.month} style={{ flexDirection: 'row', paddingHorizontal: 12, paddingVertical: 8, borderTopWidth: 1, borderColor: c.line }}>
            <Text v="small" style={{ flex: 1.3 }}>{monthYear(r.month)}</Text>
            <Text v="small" style={{ flex: 1 }}>{tl(r.amount)}</Text>
            <Text v="small" style={{ flex: 1 }}>{dayOf(r.paid_on)}</Text>
            <Text v="small" color={r.on_time ? c.okInk : c.ink} style={{ flex: 1 }}>{r.on_time ? t('Zamanında') : karne && r.delay > 0 ? t('{n} gün geç', { n: r.delay }) : t('Geç')}</Text>
          </View>
        )) : <View style={{ padding: 12 }}><Muted>{t('Bu dönemde onaylı kira ödemesi yok.')}</Muted></View>}
      </View>
      <Muted>{karne
        ? t('Karne yalnız onaylı kira ödemelerinden ve kayıtlı depozito bilgisinden oluşur; mülk sahibinin yorumu yer almaz. Düzenlenme: {d}.', { d: dayOf(d.issued_at) })
        : t('Belgede yalnız mülk sahibinin onayladığı kira ödemeleri yer alır. Düzenlenme: {d}.', { d: dayOf(d.issued_at) })}</Muted>
    </View>
  );
}

/** Eski kiracılık arşivinde kira karnesi (yalnız dönemin kiracısı görür; mülk sahibine sunucu null döner, kart çıkmaz). */
export function KarneCard({ tid }: { tid: string }) {
  const c = useColors();
  const [k, setK] = useState<any>(null);
  useEffect(() => { let live = true; tenancyKarne(tid).then((x) => { if (live) setK(x); }).catch(() => {}); return () => { live = false; }; }, [tid]);
  if (!k || !k.code) return null;
  const open = () => Linking.openURL(certUrl(k.code)).catch(() => {});
  const tiles = [[t('Ödenen ay'), String(k.months)], [t('Zamanında'), k.on_time_rate == null ? '—' : '%' + k.on_time_rate],
    [t('Ortalama gecikme'), Number(k.avg_delay) > 0 ? t('{n} gün', { n: String(k.avg_delay).replace('.', ',') }) : '—']];
  return (
    <Card gap={10}>
      <H2>{t('Kira karnesi')}</H2>
      <Muted>{t('Kiralama dönemindeki ödemelerinin özeti. Karne sana aittir: yalnız sen görürsün, istersen bağlantısını paylaşırsın. Mülk sahibinin yorumu yer almaz.')}</Muted>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 10 }}>
        {tiles.map(([a, b]) => (
          <View key={a} style={{ flexGrow: 1, flexBasis: 100, backgroundColor: c.tile, borderRadius: radius.md, padding: 12 }}>
            <Muted>{a}</Muted><Text v="h3">{b}</Text>
          </View>
        ))}
      </View>
      <Muted>{t('Depozito')}: {depositLine(k.deposit)}</Muted>
      <Muted>{t('Doğrulama kodu')}: {k.code}</Muted>
      <Row wrap>
        <Button title={Platform.OS === 'web' ? t('Karneyi aç (PDF olarak kaydet)') : t('Karneyi aç')} onPress={open} />
        <Button kind="ghost" title={t('Bağlantıyı kopyala')} onPress={async () => {
          try { await Clipboard.setStringAsync(certUrl(k.code)); host.notify({ title: t('Kopyalandı'), body: t('Karne bağlantısı panoya alındı.'), icon: 'doc' }); } catch {}
        }} />
      </Row>
    </Card>
  );
}

/** Kiracının Belgeler ekranındaki kart: dönem seç, belge oluştur, aç / paylaş; önceki belgeler. */
export function CertificateCard({ p }: { p: any }) {
  const c = useColors();
  const [range, setRange] = useState('12');
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [made, setMade] = useState<any>(null);
  const [old, setOld] = useState<any[]>([]);
  const load = useCallback(() => { myCertificates(p.id).then(setOld).catch(() => {}); }, [p.id]);
  useEffect(() => { if (LIVE) load(); }, [load]);
  if (!LIVE) return null;
  const now = mkey(new Date());
  const from = range === '12' ? mkey(addM(new Date(), -11)) : range === 'yil' ? now.slice(0, 4) + '-01' : String(p.startDate || '2000-01-01').slice(0, 7);
  const create = async () => {
    setBusy(true); setErr(null);
    try { const r = await createCertificate(p.id, from, now); setMade(r); load(); } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  const open = (code: string) => Linking.openURL(certUrl(code)).catch(() => {});
  return (
    <Card gap={10}>
      <H2>{t('Kira geçmişi belgesi')}</H2>
      <Muted>{t('Yeni ev, kredi ya da kefalet başvurusu için: onaylı kira ödemelerini gösteren, kodla doğrulanabilen belge.')}</Muted>
      <Seg value={range} onChange={setRange} options={[['12', t('Son 12 ay')], ['yil', t('Bu yıl')], ['hepsi', t('Sözleşme başından')]]} />
      <Button title={t('Belge oluştur')} loading={busy} onPress={create} style={{ alignSelf: 'flex-start' }} />
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      {made ? (
        <View style={{ gap: 8, backgroundColor: c.okBg, borderRadius: radius.md, padding: 12 }}>
          <Text v="small" color={c.okInk} style={{ fontFamily: fonts.bodyXBold }}>{t('Belge hazır · doğrulama kodu {code}', { code: made.code })}</Text>
          <Text v="small" color={c.okInk}>{t('{n} onaylı ödeme, {k} tanesi zamanında.', { n: made.data.months, k: made.data.on_time })}</Text>
          <Row wrap>
            <Button title={Platform.OS === 'web' ? t('Belgeyi aç (PDF olarak kaydet)') : t('Belgeyi aç')} onPress={() => open(made.code)} />
            <Button kind="ghost" title={t('Bağlantıyı kopyala')} onPress={async () => {
              try { await Clipboard.setStringAsync(certUrl(made.code)); host.notify({ title: t('Kopyalandı'), body: t('Belge bağlantısı panoya alındı.'), icon: 'doc' }); } catch {}
            }} />
          </Row>
        </View>
      ) : null}
      {old.length ? (
        <View style={{ gap: 4 }}>
          <Muted>{t('Önceki belgeler')}</Muted>
          {old.slice(0, 5).map((x) => (
            <Row key={x.code} between>
              <Text v="small">{monthYear(x.from_month)} – {monthYear(x.to_month)} · {x.code}</Text>
              <Button kind="quiet" title={t('Aç')} onPress={() => open(x.code)} />
            </Row>
          ))}
        </View>
      ) : null}
    </Card>
  );
}
