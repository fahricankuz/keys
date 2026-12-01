/* Kiracılık dönemi (Aşama 2a): çıkış rehberi ve "Kiracılığı bitir", kiracıyı çıkarma seçenekleri, önceki kiracılar ve arşiv ekranı.
   Dönem kapanınca tutanak, çıkış ve depozito döneme taşınır, mülk yeni kiracı için temizlenir; eski kiracı kendi dönemini salt okunur
   görür. Sunucu: supabase/migrations/*_donemi_kapat.sql. */
import { useEffect, useState } from 'react';
import { View } from 'react-native';
import { t } from '../domain/i18n';
import { host } from '../domain/host';
import { humanError, loadAll } from '../domain/backend';
import { moveOutSummary } from '../domain/logic';
import { buildArchiveZip } from '../domain/archive-zip';
import { closeTenancy, myPastSitePeriods, myPastTenancies, propertyTenancies, sitePeriodArchive, tenancyArchive } from '../domain/tenancy';
import { fmtFull, monthYear, parse, tl } from '../domain/util';
import { ui } from '../domain/state';
import { can } from '../domain/team';
import { Button, Chip, Text } from '../ui/kit';
import { fonts, useColors } from '../ui/theme';
import { Card, Empty, FileLink, H2, Items, KV, LI, Muted, Note, Row, Stack } from './blocks';
import { useSheet } from './overlays';
import { useGo } from './sections';
import { KarneCard } from './certificate';
import { LeaseSummary } from './site-moveout';

const day = (v: any) => (v ? fmtFull(parse(String(v).slice(0, 10))) : '—');

/** Kiracılığı bitirir: tek onay, sonra mülk yeniden yüklenir. */
export async function finishTenancy(p: any) {
  const ok = await host.ask({ title: t('Kiracılık bitirilsin mi?'),
    body: t('Dönem kapanır; tutanak, çıkış ve depozito bilgileri arşive taşınır. Kiracı mülkten ayrılır ama kendi dönemini salt okunur görmeye devam eder. Mülk yeni kiracı için hazırlanır.'),
    ok: t('Kiracılığı bitir'), danger: true });
  if (!ok) return false;
  try {
    await closeTenancy(p.id, p.moveOut?.date || null);
    await loadAll({ force: true });
    host.notify({ title: t('Kiracılık bitti'), body: t('{name} artık boş. Önceki kiracılar bölümünden arşive ulaşabilirsin.', { name: p.name }), icon: 'key' });
    return true;
  } catch (e) { host.notify({ title: t('İşlem yapılamadı'), body: humanError(e), icon: 'key' }); return false; }
}

/** Mülk ekranında çıkış rehberi: adımlar ve sıradaki adımın düğmesi. */
export function MoveOutGuide({ p, to }: { p: any; to: string }) {
  const go = useGo();
  const { open } = useSheet();
  const c = useColors();
  const mo = p.moveOut;
  if (!mo) return null;
  const sm: any = moveOutSummary(p);
  const both = mo.tenantOk && mo.landlordOk;
  const owner = ui.role !== 'tenant' && can(p.id, 'decide');
  const refunded = !!mo.refunded || sm.deposit <= 0;
  const steps: [string, boolean][] = [
    [t('Çıkış tarihi belirlendi'), true],
    [t('Kesintiler iki tarafça onaylandı'), both],
    [t('Depozito iade edildi'), both && refunded],
    ...(ui.role === 'tenant' ? [] : [[t('Kiracılık bitirildi'), false] as [string, boolean]])
  ];
  const left = steps.filter((s) => !s[1]).length;
  const next = !both ? <Button block title={t('Odaları ve kesintileri gözden geçir')} onPress={() => go(to)} />
    : !refunded ? (owner ? <Button block title={t('İadeyi yaptım')} onPress={() => open('iade', { pid: p.id })} /> : <Muted>{t('Mülk sahibinin iadeyi yapması bekleniyor.')}</Muted>)
    : owner ? <Button block title={t('Kiracılığı bitir')} onPress={() => finishTenancy(p)} /> : <Muted>{t('Mülk sahibinin kiracılığı bitirmesi bekleniyor.')}</Muted>;
  return (
    <Card gap={10}>
      <Row between>
        <View style={{ flex: 1 }}>
          <H2>{t('Çıkış süreci')}</H2>
          <Muted>{mo.date ? t('Çıkış {d}', { d: fmtFull(parse(mo.date)) }) + ' · ' : ''}{t('Depozito')} {tl(sm.deposit)} {t('· iade')} {tl(sm.refund)}</Muted>
        </View>
        <Chip tone={left ? 'warn' : 'ok'} label={left ? t('{n} adım kaldı', { n: left }) : t('Tamam')} />
      </Row>
      <View style={{ gap: 6 }}>
        {steps.map(([label, done]) => (
          <Row key={label} gap={8}>
            <Text v="small" color={done ? c.okInk : c.muted} style={{ fontFamily: fonts.bodyBold, width: 18 }}>{done ? '✓' : '○'}</Text>
            <Text v="small" color={done ? c.ink : c.muted}>{label}</Text>
          </Row>
        ))}
      </View>
      {next}
      <Button kind="ghost" block title={t('Çıkış ayrıntılarını aç')} onPress={() => go(to)} />
    </Card>
  );
}

/** Mülk sahibi: önceki kiracılar (kapalı dönemler) ve arşive geçiş. */
export function PastTenants({ p }: { p: any }) {
  const go = useGo();
  const [list, setList] = useState<any[] | null>(null);
  useEffect(() => { let on = true; propertyTenancies(p.id).then((l) => { if (on) setList(l); }); return () => { on = false; }; }, [p.id, p.tenants.length]);
  if (!list || !list.length) return null;
  return (
    <Card gap={8}>
      <H2>{t('Önceki kiracılar')}</H2>
      <Items data={list} render={(x: any, last) => (
        <LI key={x.id} last={last} title={(x.tenants || []).join(', ') || t('Kiracı')} sub={day(x.started_on) + ' – ' + day(x.ended_on)}
          right={<Chip tone="neutral" label={x.archive_deleted ? t('Arşiv silindi') : t('Arşiv')} />}
          onPress={x.archive_deleted ? undefined : () => go('/uygulama/arsiv?t=' + x.id)} />
      )} />
    </Card>
  );
}

/** Tek dokunuşla arşivi indir: ZIP (özet, ödeme listesi, mesajlar, bütün dosyalar). Webde iner, telefonda paylaş menüsü açılır. */
function DownloadArchive({ a }: { a: any }) {
  const [busy, setBusy] = useState(false);
  const run = async () => {
    setBusy(true);
    try {
      const z = await buildArchiveZip(a);
      if (await host.saveFile(z.name, z.bytes, 'application/zip') !== false)
        host.notify({ title: t('Arşiv hazır'), body: z.missing ? t('{n} dosya indirilemedi; listesi ZIP içinde.', { n: z.missing }) : t('Özet, ödeme listesi ve bütün dosyalar tek ZIP dosyasında.'), icon: 'doc' });
    } catch (e) { host.notify({ title: t('Arşiv indirilemedi'), body: humanError(e), icon: 'doc' }); }
    setBusy(false);
  };
  return <Button block title={t('Arşivi indir')} loading={busy} onPress={run} />;
}

/** Eski kiracılıklarım (kiracı ve site sakini) ya da tek bir dönemin arşivi. */
export function ArchiveScreen({ tid, sid }: { tid?: string; sid?: string }) {
  if (tid) return <TenancyArchive id={tid} />;
  if (sid) return <SiteArchive id={sid} />;
  return <MyArchives />;
}

function MyArchives() {
  const go = useGo();
  const [a, setA] = useState<any[] | null>(null);
  const [b, setB] = useState<any[] | null>(null);
  useEffect(() => { myPastTenancies().then(setA); myPastSitePeriods().then(setB); }, []);
  if (!a || !b) return <Muted>…</Muted>;
  if (!a.length && !b.length) return <Empty>{t('Eski kiracılığın yok. Bir mülkten ya da siteden ayrıldığında o döneme ait kayıtların burada salt okunur görünür.')}</Empty>;
  return (
    <Stack>
      <Note>{t('Bu kayıtlar ayrıldığın tarihten 1 yıl sonra silinir; öncesinde e-posta ve bildirimle haber veririz. Saklamak istediklerini indir.')}</Note>
      {a.length ? <Card gap={8}><H2>{t('Mülkler')}</H2><Items data={a} render={(x: any, last) => (
        <LI key={x.id} last={last} title={x.property} sub={day(x.started_on) + ' – ' + day(x.ended_on) + (x.delete_at ? ' · ' + t('silinme {d}', { d: day(x.delete_at) }) : '')}
          onPress={() => go('/uygulama/arsiv?t=' + x.id)} />)} /></Card> : null}
      {b.length ? <Card gap={8}><H2>{t('Site, AVM ve depo')}</H2><Items data={b} render={(x: any, last) => (
        <LI key={x.id} last={last} title={x.org + ' · ' + x.unit} sub={(x.role === 'malik' ? t('Malik') : t('Kiracı')) + ' · ' + t('ayrılış {d}', { d: day(x.ended_at) })}
          onPress={() => go('/uygulama/arsiv?s=' + x.id)} />)} /></Card> : null}
    </Stack>
  );
}

function TenancyArchive({ id }: { id: string }) {
  const [a, setA] = useState<any>(null);
  const [err, setErr] = useState<string | null>(null);
  useEffect(() => { tenancyArchive(id).then(setA).catch((e) => setErr(humanError(e))); }, [id]);
  if (err) return <Empty>{err}</Empty>;
  if (!a) return <Muted>…</Muted>;
  const tn = a.tenancy, mo = a.move_out;
  const kind = (k: string) => (k === 'aidat' ? t('aidat') : t('kira'));
  return (
    <Stack>
      <Card gap={4}>
        <H2>{tn.property}</H2>
        <KV k={t('Dönem')} v={day(tn.started_on) + ' – ' + day(tn.ended_on)} />
        {tn.rent_start ? <KV k={t('Girişteki kira')} v={tl(tn.rent_start)} /> : null}
        {tn.deposit ? <KV k={t('Depozito')} v={tl(tn.deposit)} /> : null}
        {mo?.refunded ? <KV k={t('İade')} v={tl(mo.refunded.amount) + ' · ' + day(mo.refunded.date)} /> : null}
        {tn.delete_at ? <Muted>{t('Bu arşiv {d} tarihinde silinir.', { d: day(tn.delete_at) })}</Muted> : null}
        <View style={{ marginTop: 8 }}><DownloadArchive a={a} /></View>
      </Card>
      <KarneCard tid={id} />
      <Card gap={8}>
        <H2>{t('Ödemeler')}</H2>
        {a.payments.length ? <Items data={a.payments} render={(x: any, last) => (
          <LI key={x.month + x.kind} last={last} title={monthYear(x.month) + ' ' + kind(x.kind)} sub={x.paid_on ? t('Ödendi {d}', { d: day(x.paid_on) }) : ''}
            right={<Text v="small" style={{ fontFamily: fonts.bodyBold }}>{tl(x.amount)}</Text>} />)} />
          : <Muted>{t('Kayıt yok.')}</Muted>}
        {a.payments.filter((x: any) => x.receipt_path).map((x: any) => <FileLink key={'r' + x.month + x.kind} path={x.receipt_path} label={t('Dekont') + ' · ' + monthYear(x.month)} />)}
      </Card>
      <Card gap={8}>
        <H2>{t('Belgeler')}</H2>
        {a.documents.length ? a.documents.map((d: any) => <FileLink key={d.id} path={d.path} label={d.cat + ' · ' + d.name} />) : <Muted>{t('Kayıt yok.')}</Muted>}
      </Card>
      {mo ? <Card gap={4}>
        <H2>{t('Çıkış ve depozito')}</H2>
        {(mo.deductions || []).map((d: any) => <KV key={d.id || d.label} k={d.label} v={'− ' + tl(d.amount)} />)}
        {!(mo.deductions || []).length ? <Muted>{t('Kesinti yok.')}</Muted> : null}
      </Card> : null}
      {a.requests.length ? <Card gap={8}><H2>{t('Talepler')}</H2><Items data={a.requests} render={(r: any, last) => <LI key={r.title + r.req_date} last={last} title={r.title} sub={r.cat + ' · ' + day(r.req_date)} />} /></Card> : null}
      {a.messages.length ? <Card gap={6}><H2>{t('Mesajlar ({n})', { n: a.messages.length })}</H2>
        {a.messages.slice(-50).map((m: any, i: number) => <Muted key={i}>{day(m.at)} · {m.from_role === 'system' ? '' : (m.from_role === 'tenant' ? t('Kiracı') : t('Mülk sahibi')) + ': '}{m.body}</Muted>)}
      </Card> : null}
    </Stack>
  );
}

function SiteArchive({ id }: { id: string }) {
  const [a, setA] = useState<any>(null);
  const [err, setErr] = useState<string | null>(null);
  useEffect(() => { sitePeriodArchive(id).then(setA).catch((e) => setErr(humanError(e))); }, [id]);
  if (err) return <Empty>{err}</Empty>;
  if (!a) return <Muted>…</Muted>;
  const s = a.period;
  return (
    <Stack>
      <Card gap={4}>
        <H2>{s.org + ' · ' + s.unit}</H2>
        <KV k={t('Rol')} v={s.role === 'malik' ? t('Malik') : t('Kiracı')} />
        <KV k={t('Ayrılış')} v={day(s.ended_at)} />
        {s.delete_at ? <Muted>{t('Bu arşiv {d} tarihinde silinir.', { d: day(s.delete_at) })}</Muted> : null}
        <View style={{ marginTop: 8 }}><DownloadArchive a={a} /></View>
      </Card>
      <Card gap={8}>
        <H2>{t('Tahakkuklar ve ödemeler')}</H2>
        {a.charges.length ? <Items data={a.charges} render={(x: any, last) => (
          <LI key={x.month + x.kind + x.title} last={last} title={monthYear(x.month) + ' · ' + (x.title || x.kind)} sub={x.paid_on ? t('Ödendi {d}', { d: day(x.paid_on) }) : ''}
            right={<Text v="small" style={{ fontFamily: fonts.bodyBold }}>{tl(x.amount)}</Text>} />)} /> : <Muted>{t('Kayıt yok.')}</Muted>}
        {a.charges.filter((x: any) => x.receipt_path).map((x: any) => <FileLink key={'r' + x.month + x.kind} path={x.receipt_path} label={t('Dekont') + ' · ' + monthYear(x.month)} />)}
      </Card>
      {a.lease ? <Card gap={6}><H2>{t('Sözleşme ve depozito')}</H2><LeaseSummary l={a.lease} /></Card> : null}
      {a.documents.length ? <Card gap={8}><H2>{t('Belgeler')}</H2>{a.documents.map((d: any) => <FileLink key={d.path || d.title} path={d.path} label={d.title} />)}</Card> : null}
    </Stack>
  );
}
