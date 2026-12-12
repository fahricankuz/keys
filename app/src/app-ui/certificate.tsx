/* Anahtar Kullanıcı Özeti: kiracının onaylı kira ödemelerinin basit özeti. Belgeler'de dönem seçip oluşturulur, eski kiracılık arşivinde
   dönemin özeti, ticari kiracıda Mağazam'da. Bağlantı sayfası (/belge?kod=…) yalnız özeti gösterir; resmi belge değildir, doğrulama yapılmaz. */
import { useCallback, useEffect, useState } from 'react';
import { Linking, Platform, View } from 'react-native';
import * as Clipboard from 'expo-clipboard';
import { t } from '../domain/i18n';
import { LIVE } from '../domain/config';
import { humanError } from '../domain/backend';
import { certUrl, createCertificate, myCertificates, tenancyKarne } from '../domain/certificate';
import { host } from '../domain/host';
import { unitLabel } from '../domain/site';
import { tl, monthYear, fmtFull, parse, mkey, addM, iso } from '../domain/util';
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

/** Sabit uyarı: özet resmi belge değildir; doğrulama yapılmaz. org: ticari kiracı (yönetimin onayladığı kayıtlar). */
export const summaryNote = (org = false) => (org
  ? t('Bu özet, yönetimin onayladığı ödeme kayıtlarından otomatik hazırlanır; bilgi amaçlıdır, resmi belge değildir ve anahtar tarafından doğrulanmaz.')
  : t('Bu özet, mülk sahibinin onayladığı ödeme kayıtlarından otomatik hazırlanır; bilgi amaçlıdır, resmi belge değildir ve anahtar tarafından doğrulanmaz.'));

/** Anahtar Kullanıcı Özeti (bağlantı sayfasında, arşivde ve Mağazam'da): kiracının onaylı kira ödemeleri. Puan ve yorum yok.
    d.type 'karne': kapanmış kiracılık dönemi (depozito sonucu da yazılır). d.org: ticari birim (kurum adı mülk sahibinin yerine). */
export function CertificateBody({ d }: { d: any }) {
  const c = useColors();
  const karne = d.type === 'karne';
  const tiles: string[][] = [[t('Onaylı ödeme'), String(d.months)], [t('Zamanında'), d.months ? `${d.on_time}/${d.months}` : '—'], [t('Toplam'), tl(d.total)]];
  return (
    <View style={{ gap: 14 }}>
      <View style={{ gap: 4 }}>
        <Text v="small" muted style={{ fontFamily: fonts.bodyBold }}>{t('Anahtar Kullanıcı Özeti')}</Text>
        <Text v="h2">{d.tenant || d.property}</Text>
        <Muted>{[d.tenant ? d.property : null, d.addr].filter(Boolean).join(' · ')}</Muted>
        <Muted>{(d.org ? t('Yönetim') + ': ' + d.org : t('Mülk sahibi') + ': ' + d.landlord) + ' · '
          + (karne ? t('Kiralama dönemi') + ': ' + dayOf(d.started_on) + ' – ' + dayOf(d.ended_on) : t('Dönem') + ': ' + monthYear(d.from) + ' – ' + monthYear(d.to))}</Muted>
      </View>
      {karne ? <Muted>{t('Depozito')}: {depositLine(d.deposit)}</Muted> : null}
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 10 }}>
        {tiles.map(([a, b]) => (
          <View key={a} style={{ flexGrow: 1, flexBasis: 100, backgroundColor: c.tile, borderRadius: radius.md, padding: 12 }}>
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
            <Text v="small" color={r.on_time ? c.okInk : c.ink} style={{ flex: 1 }}>{r.on_time ? t('Zamanında') : r.delay > 0 ? t('{n} gün geç', { n: r.delay }) : t('Geç')}</Text>
          </View>
        )) : <View style={{ padding: 12 }}><Muted>{t('Bu dönemde onaylı kira ödemesi yok.')}</Muted></View>}
      </View>
      <Muted>{summaryNote(!!d.org)} {t('Hazırlanma: {d}.', { d: dayOf(d.issued_at) })}</Muted>
    </View>
  );
}

/** Ticari kiracının (Mağazam) özeti: kendi biriminin ödenmiş kira kayıtlarından, sunucuya yeni kayıt yazmadan. */
export function siteSummary(u: any, charges: any[], today = new Date()) {
  const rows = charges.filter((x) => x.unit_id === u.unit_id && x.kind === 'kira' && x.status === 'paid')
    .sort((a, b) => String(a.month).localeCompare(String(b.month)))
    .map((x) => {
      const delay = x.paid_on && x.due_on ? Math.round((parse(String(x.paid_on).slice(0, 10)).getTime() - parse(String(x.due_on).slice(0, 10)).getTime()) / 86400000) : 0;
      return { month: x.month, amount: Number(x.amount) || 0, paid_on: x.paid_on, on_time: delay <= 0, delay: Math.max(0, delay) };
    });
  return { type: 'ozet', org: u.org, property: unitLabel(u), months: rows.length, on_time: rows.filter((r) => r.on_time).length,
    total: rows.reduce((a, r) => a + r.amount, 0), from: rows[0]?.month, to: rows[rows.length - 1]?.month, rows, issued_at: iso(today) };
}

export function SiteSummaryCard({ u, charges }: { u: any; charges: any[] }) {
  const [open, setOpen] = useState(false);
  const d = siteSummary(u, charges);
  if (!d.months) return null;
  return (
    <View style={{ gap: 10 }}>
      <Row between wrap>
        <Muted>{t('Anahtar Kullanıcı Özeti: {n} onaylı kira ödemesi.', { n: d.months })}</Muted>
        <Button kind="ghost" title={open ? t('Özeti gizle') : t('Özeti göster')} onPress={() => setOpen(!open)} />
      </Row>
      {open ? <CertificateBody d={d} /> : null}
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
  const tiles = [[t('Onaylı ödeme'), String(k.months)], [t('Zamanında'), k.months ? `${k.on_time}/${k.months}` : '—']];
  return (
    <Card gap={10}>
      <H2>{t('Anahtar Kullanıcı Özeti')}</H2>
      <Muted>{t('Kiralama dönemindeki ödemelerinin özeti. Yalnız sen görürsün; istersen bağlantısını paylaşırsın.')}</Muted>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 10 }}>
        {tiles.map(([a, b]) => (
          <View key={a} style={{ flexGrow: 1, flexBasis: 100, backgroundColor: c.tile, borderRadius: radius.md, padding: 12 }}>
            <Muted>{a}</Muted><Text v="h3">{b}</Text>
          </View>
        ))}
      </View>
      <Muted>{t('Depozito')}: {depositLine(k.deposit)}</Muted>
      <Muted>{summaryNote()}</Muted>
      <Row wrap>
        <Button title={Platform.OS === 'web' ? t('Özeti aç (PDF olarak kaydet)') : t('Özeti aç')} onPress={open} />
        <Button kind="ghost" title={t('Bağlantıyı kopyala')} onPress={async () => {
          try { await Clipboard.setStringAsync(certUrl(k.code)); host.notify({ title: t('Kopyalandı'), body: t('Özet bağlantısı panoya alındı.'), icon: 'doc' }); } catch {}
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
      <H2>{t('Anahtar Kullanıcı Özeti')}</H2>
      <Muted>{t('Onaylı kira ödemelerinin basit özeti; istersen bağlantısını paylaşırsın.')} {summaryNote()}</Muted>
      <Seg value={range} onChange={setRange} options={[['12', t('Son 12 ay')], ['yil', t('Bu yıl')], ['hepsi', t('Sözleşme başından')]]} />
      <Button title={t('Özet oluştur')} loading={busy} onPress={create} style={{ alignSelf: 'flex-start' }} />
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      {made ? (
        <View style={{ gap: 8, backgroundColor: c.okBg, borderRadius: radius.md, padding: 12 }}>
          <Text v="small" color={c.okInk} style={{ fontFamily: fonts.bodyXBold }}>{t('Özet hazır')}</Text>
          <Text v="small" color={c.okInk}>{t('{n} onaylı ödeme, {k} tanesi zamanında.', { n: made.data.months, k: made.data.on_time })}</Text>
          <Row wrap>
            <Button title={Platform.OS === 'web' ? t('Özeti aç (PDF olarak kaydet)') : t('Özeti aç')} onPress={() => open(made.code)} />
            <Button kind="ghost" title={t('Bağlantıyı kopyala')} onPress={async () => {
              try { await Clipboard.setStringAsync(certUrl(made.code)); host.notify({ title: t('Kopyalandı'), body: t('Özet bağlantısı panoya alındı.'), icon: 'doc' }); } catch {}
            }} />
          </Row>
        </View>
      ) : null}
      {old.length ? (
        <View style={{ gap: 4 }}>
          <Muted>{t('Önceki özetler')}</Muted>
          {old.slice(0, 5).map((x) => (
            <Row key={x.code} between>
              <Text v="small">{monthYear(x.from_month)} – {monthYear(x.to_month)}</Text>
              <Button kind="quiet" title={t('Aç')} onPress={() => open(x.code)} />
            </Row>
          ))}
        </View>
      ) : null}
    </Card>
  );
}
