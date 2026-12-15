/* Yönetici paneli → CRM. Pano: telefonda aşama çipleriyle liste, webde aşama sütunları ve yanda kişi paneli. Kişi: İletişim (hazır WhatsApp /
   e-posta metni, kitleye bağlı video ve sunum otomatik eklenir), Bilgiler, Notlar. Şablonlar: kitle başına metin ve dosya yönetimi.
   Hatırlatmalar sunucuda (crm_reminders) yöneticilere gider; kişiye otomatik mesaj gitmez. */
import { useCallback, useEffect, useMemo, useState } from 'react';
import { DateInput } from './datepick';
import { Linking, ScrollView, View } from 'react-native';
import { t } from '../domain/i18n';
import { humanError } from '../domain/backend';
import { host } from '../domain/host';
import { OPEN_STAGES, SOURCES, STAGES, addLeadNote, deleteLead, followUp, loadLeads, pipeline, potential, saveLead, setStage, stageLabel } from '../domain/crm';
import { loadTemplates } from '../domain/crm-sablon';
import { planLabel } from '../domain/plans';
import { SECTORS } from '../domain/org';
import { fmtFull, parse } from '../domain/util';
import { useMoney } from './admin-money';
import { Button, Chip, Field, PressScale, Text } from '../ui/kit';
import { Loader } from '../ui/Loader';
import { fonts, useBreakpoint, useColors } from '../ui/theme';
import { Card, Empty, Icon, Label, Muted, Row, Seg, Stack } from './blocks';
import { ContactTab } from './admin-crm-iletisim';
import { Templates } from './admin-crm-sablon';
import { Inbox, LeadChat, useWaMessages, useWaTemplates } from './admin-crm-mesaj';
import { unreadCount } from '../domain/wa-inbox';

const day = (v?: string) => (v ? fmtFull(parse(String(v).slice(0, 10))) : '');
const blank = (o: any = {}) => ({ name: '', phone: '', email: '', company: '', sector: '', plan: 'bes', units: '1', yearly: false, monthly_value: '', stage: 'yeni', source: 'diger', next_at: '', lost_reason: '', note: '', ...o });
const tag = (fu: string | null) => (fu === 'due' ? t('Takip günü') : fu === 'idle' ? t('30+ gün sessiz') : '');
const sub = (l: any) => [l.company, planLabel(l.plan) + (l.plan !== 'kurumsal' ? ' · ' + t('{n} mülk', { n: l.units }) : '')].filter(Boolean).join(' · ');

/** Kişi panelindeki WhatsApp sekmesinde okunmamış gelen mesaj sayısı. */
const waBadge = (wa: any, lead: any) => { const n = wa.data && lead.id ? unreadCount(wa.data.messages.filter((m: any) => m.lead_id === lead.id)) : 0; return n ? ' · ' + n : ''; };

function Avatar({ name, size = 40 }: { name: string; size?: number }) {
  const c = useColors();
  return (
    <View style={{ width: size, height: size, borderRadius: size / 2, alignItems: 'center', justifyContent: 'center', backgroundColor: c.accentSoft }}>
      <Text v="small" color={c.accentText} style={{ fontFamily: fonts.bodyXBold }}>{(String(name).trim()[0] || '?').toLocaleUpperCase('tr')}</Text>
    </View>
  );
}

/** Liste satırı (telefon): kişi, kurum ve paket, etiket, tutar; tek dokunuşla iletişim. */
function LeadRow({ l, onOpen, onContact }: { l: any; onOpen: () => void; onContact: () => void }) {
  const { money: tl } = useMoney();
  const c = useColors();
  const p = potential(l);
  const fu = followUp(l);
  return (
    <View style={{ backgroundColor: c.surface, borderRadius: 20, borderWidth: 1, borderColor: c.line, padding: 14, gap: 12 }}>
      <PressScale onPress={onOpen} accessibilityRole="button" accessibilityLabel={t('{name} kişisini aç', { name: l.name })} style={{ flexDirection: 'row', alignItems: 'center', gap: 12 }}>
        <Avatar name={l.name} />
        <View style={{ flex: 1, minWidth: 0, gap: 2 }}>
          <Text v="small" numberOfLines={1} style={{ fontFamily: fonts.bodyXBold }}>{l.name}</Text>
          <Muted>{sub(l)}</Muted>
        </View>
        <View style={{ alignItems: 'flex-end', gap: 4 }}>
          <Text v="small" style={{ fontFamily: fonts.bodyBold, fontVariant: ['tabular-nums'] }}>{p ? tl(p.monthly) : '-'}</Text>
          <Muted>{p ? t('/ ay') : t('Tutar girilmedi')}</Muted>
        </View>
      </PressScale>
      <Row between>
        <View style={{ flexDirection: 'row', gap: 6, flexWrap: 'wrap', flex: 1 }}>
          <Chip label={stageLabel(l.stage)} />
          {fu ? <Chip tone={fu === 'due' ? 'bad' : 'warn'} label={tag(fu)} /> : null}
        </View>
        <Button title={t('İletişime geç')} onPress={onContact} style={{ minHeight: 40, paddingHorizontal: 16 }} />
      </Row>
    </View>
  );
}

/** Pano kartı (web): sade; ayrıntı ve iletişim yan panelde. */
function BoardCard({ l, active, onOpen, onContact, onMove }: { l: any; active: boolean; onOpen: () => void; onContact: () => void; onMove: (dir: -1 | 1) => void }) {
  const { money: tl } = useMoney();
  const c = useColors();
  const p = potential(l);
  const fu = followUp(l);
  const i = OPEN_STAGES.indexOf(l.stage);
  return (
    <View style={{ backgroundColor: c.surface, borderRadius: 16, borderWidth: active ? 2 : 1, borderColor: active ? c.ink : c.line, padding: 12, gap: 8 }}>
      <PressScale onPress={onOpen} accessibilityRole="button" accessibilityLabel={t('{name} kişisini aç', { name: l.name })} style={{ gap: 2 }}>
        <Text v="small" numberOfLines={1} style={{ fontFamily: fonts.bodyXBold }}>{l.name}</Text>
        <Muted>{sub(l)}</Muted>
      </PressScale>
      <Row between wrap gap={6}>
        <Text v="small" style={{ fontFamily: fonts.bodyBold, fontVariant: ['tabular-nums'] }}>{p ? tl(p.monthly) + ' ' + t('/ ay') : t('Tutar girilmedi')}</Text>
        {fu ? <Chip tone={fu === 'due' ? 'bad' : 'warn'} label={tag(fu)} /> : null}
      </Row>
      <Row gap={6} wrap>
        <Button kind="ghost" title={t('İletişime geç')} onPress={onContact} style={{ minHeight: 32, paddingHorizontal: 12 }} />
        {i >= 0 ? <Button kind="quiet" title={i < OPEN_STAGES.length - 1 ? stageLabel(OPEN_STAGES[i + 1]) + ' ›' : t('Kazanıldı') + ' ›'} onPress={() => onMove(1)} style={{ minHeight: 32, paddingHorizontal: 10 }} /> : null}
        {i > 0 ? <Button kind="quiet" title="‹" onPress={() => onMove(-1)} style={{ minHeight: 32, paddingHorizontal: 10 }} /> : null}
      </Row>
    </View>
  );
}

function Info({ init, onSaved, onDeleted }: { init: any; onSaved: (saved: any) => void; onDeleted: () => void }) {
  const { money: tl } = useMoney();
  const c = useColors();
  const [f, setF] = useState<any>({ ...init, units: String(init.units ?? 1), monthly_value: init.monthly_value == null ? '' : String(init.monthly_value), next_at: init.next_at || '' });
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const set = (k: string, v: any) => setF({ ...f, [k]: v });
  const p = potential({ ...f, units: Number(f.units) || 1, monthly_value: Number(String(f.monthly_value).replace(',', '.')) || null });
  const save = async () => {
    if (f.next_at && !/^\d{4}-\d{2}-\d{2}$/.test(f.next_at)) { setErr(t('Tarihleri YYYY-AA-GG biçiminde yaz.')); return; }
    setBusy(true); setErr(null);
    try { onSaved(await saveLead(f)); } catch (e) { setErr(humanError(e)); }
    setBusy(false);
  };
  return (
    <View style={{ gap: 12 }}>
      <Row gap={10} wrap>
        <View style={{ flexGrow: 1, flexBasis: 200 }}><Field label={t('Ad soyad')} value={f.name} onChangeText={(v) => set('name', v)} maxLength={120} /></View>
        <View style={{ flexGrow: 1, flexBasis: 160 }}><Field label={t('Telefon')} value={f.phone} onChangeText={(v) => set('phone', v)} keyboardType="phone-pad" maxLength={40} /></View>
        <View style={{ flexGrow: 1, flexBasis: 200 }}><Field label={t('E-posta')} value={f.email} onChangeText={(v) => set('email', v)} keyboardType="email-address" autoCapitalize="none" maxLength={200} /></View>
        <View style={{ flexGrow: 1, flexBasis: 200 }}><Field label={t('Kurum')} value={f.company} onChangeText={(v) => set('company', v)} maxLength={160} /></View>
      </Row>
      <View style={{ gap: 4 }}><Label>{t('Sektör')}</Label>
        <Seg scroll value={f.sector} onChange={(v) => set('sector', v)} options={[['bireysel', t('Bireysel')], ...SECTORS().map((s: any) => [s.key, s.label] as [string, string])]} /></View>
      <View style={{ gap: 4 }}><Label>{t('Düşündüğü paket')}</Label>
        <Seg value={f.plan} onChange={(v) => set('plan', v)} options={[['tek', planLabel('tek')], ['bes', planLabel('bes')], ['kurumsal', planLabel('kurumsal')]]} /></View>
      <Row gap={10} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 130 }}><Field label={t('Mülk / birim adedi')} value={f.units} onChangeText={(v) => set('units', v.replace(/\D/g, '').slice(0, 7))} keyboardType="number-pad" /></View>
        {f.plan === 'kurumsal'
          ? <View style={{ flexGrow: 1, flexBasis: 160 }}><Field label={t('Aylık tutar (₺, teklif)')} value={f.monthly_value} onChangeText={(v) => set('monthly_value', v.replace(/[^\d.,]/g, ''))} keyboardType="decimal-pad" /></View>
          : <View style={{ gap: 4 }}><Label>{t('Dönem')}</Label><Seg value={f.yearly ? 'y' : 'm'} onChange={(v) => set('yearly', v === 'y')} options={[['m', t('Aylık')], ['y', t('Yıllık')]]} /></View>}
        <View style={{ flexGrow: 1, flexBasis: 160 }}><DateInput label={t('Sonraki takip')} value={f.next_at} onChange={(v) => set('next_at', v)} optional /></View>
      </Row>
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{p ? t('Potansiyel: {m} / ay · {y} / yıl', { m: tl(p.monthly), y: tl(p.yearly) }) : t('Potansiyel: Kurumsal için aylık tutarı gir.')}</Text>
      <View style={{ gap: 4 }}><Label>{t('Aşama')}</Label>
        <Seg scroll value={f.stage} onChange={(v) => set('stage', v)} options={STAGES().map((s) => [s.key, s.label] as [string, string])} /></View>
      {f.stage === 'kaybedildi' ? <Field label={t('Kaybedilme nedeni')} value={f.lost_reason} onChangeText={(v) => set('lost_reason', v)} maxLength={300} /> : null}
      <View style={{ gap: 4 }}><Label>{t('Kaynak')}</Label><Seg scroll value={f.source} onChange={(v) => set('source', v)} options={SOURCES() as [string, string][]} /></View>
      {'wa_consent_at' in init ? (
        <View style={{ gap: 4 }}><Label>{t('WhatsApp izni')}</Label>
          <Seg value={f.wa_consent_at ? 'var' : 'yok'} onChange={(v) => setF({ ...f, wa_consent_at: v === 'var' ? (f.wa_consent_at || new Date().toISOString()) : null, wa_stop_at: v === 'var' ? null : f.wa_stop_at })} options={[['yok', t('İzin yok')], ['var', t('İzin var')]]} />
          <Muted>{f.wa_stop_at ? t('Kişi WhatsApp’tan vazgeçti (DUR). Yeniden izin verdiyse “İzin var”ı seç.') : t('Toplu WhatsApp şablonu yalnız izin işaretli kişilere gider. Ticari ileti izni (İYS ya da yazılı onay) kaydı sende olmalı.')}</Muted></View>
      ) : null}
      <Field label={t('Not')} value={f.note} onChangeText={(v) => set('note', v)} multiline maxLength={2000} />
      <Row wrap>
        <Button title={t('Kaydet')} loading={busy} disabled={!f.name.trim()} onPress={save} />
        {f.id ? <Button kind="quiet" title={t('Sil')} onPress={async () => {
          if (await host.ask({ title: t('“{x}” silinsin mi?', { x: f.name }), body: t('Kişi ve not geçmişi silinir.'), ok: t('Sil'), danger: true })) { try { await deleteLead(f.id); onDeleted(); } catch (e) { setErr(humanError(e)); } }
        }} /> : null}
      </Row>
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
    </View>
  );
}

function Notes({ lead, notes, onDone }: { lead: any; notes: any[]; onDone: () => void }) {
  const c = useColors();
  const [note, setNote] = useState('');
  const [err, setErr] = useState<string | null>(null);
  const add = async () => { try { await addLeadNote(lead.id, note); setNote(''); onDone(); } catch (e) { setErr(humanError(e)); } };
  return (
    <View style={{ gap: 10 }}>
      <Row gap={8} wrap align="flex-end">
        <View style={{ flexGrow: 1, flexBasis: 220 }}><Field label={t('Görüşme notu')} value={note} onChangeText={setNote} maxLength={2000} placeholder={t('Ör. aradım, demo istedi')} /></View>
        <Button kind="dark" title={t('Notu ekle')} disabled={!note.trim()} onPress={add} style={{ minHeight: 52 }} />
      </Row>
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
      {notes.length ? notes.map((n) => <Muted key={n.id}>{day(n.created_at)}: {n.note}</Muted>) : <Muted>{t('Henüz görüşme notu yok.')}</Muted>}
    </View>
  );
}

/** Kişi paneli: İletişim, Bilgiler, Notlar. Yeni kişide yalnız Bilgiler; kaydedince İletişim açılır. */
function LeadPanel({ lead, notes, data, wa, templates, tab, setTab, onDone, onSaved, onClose }: { lead: any; notes: any[]; data: any; wa: any; templates: any; tab: string; setTab: (t: string) => void; onDone: () => void; onSaved: (l: any) => void; onClose: () => void }) {
  const c = useColors();
  const isNew = !lead.id;
  const fu = followUp(lead);
  return (
    <Card gap={14} style={{ borderRadius: 24 }}>
      <Row between>
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 12, flex: 1, minWidth: 0 }}>
          {!isNew ? <Avatar name={lead.name} size={44} /> : null}
          <View style={{ flex: 1, minWidth: 0, gap: 2 }}>
            <Text v="h3" numberOfLines={1}>{isNew ? t('Yeni potansiyel abone') : lead.name}</Text>
            {!isNew ? <Muted>{sub(lead)}</Muted> : null}
          </View>
        </View>
        <Button kind="quiet" title={t('Kapat')} onPress={onClose} />
      </Row>
      {!isNew ? (
        <Row gap={6} wrap>
          <Chip label={stageLabel(lead.stage)} />
          {fu ? <Chip tone={fu === 'due' ? 'bad' : 'warn'} label={tag(fu)} /> : null}
          {lead.phone ? <Button kind="quiet" title={t('Ara')} onPress={() => Linking.openURL('tel:' + String(lead.phone).replace(/\s/g, '')).catch(() => {})} icon={<Icon name="phone" size={14} />} style={{ minHeight: 28, paddingHorizontal: 10 }} /> : null}
        </Row>
      ) : null}
      {!isNew ? <Seg value={tab} onChange={setTab} options={[['iletisim', t('İletişim')], ['wa', 'WhatsApp' + waBadge(wa, lead)], ['bilgi', t('Bilgiler')], ['not', t('Notlar') + (notes.length ? ' · ' + notes.length : '')]]} /> : null}
      {isNew || tab === 'bilgi' ? <Info key={lead.id || 'yeni'} init={lead} onSaved={onSaved} onDeleted={onClose} /> : null}
      {!isNew && tab === 'iletisim' ? <ContactTab key={lead.id} lead={lead} data={data} onDone={onDone} /> : null}
      {!isNew && tab === 'wa' ? <LeadChat lead={lead} wa={wa} templates={templates} /> : null}
      {!isNew && tab === 'not' ? <Notes lead={lead} notes={notes} onDone={onDone} /> : null}
    </Card>
  );
}

/** Üç özet değer tek şeritte: pipeline, açık kişi, takip bekleyen (telefonda da tek satır). */
function StatStrip({ items }: { items: { label: string; value: string; sub?: string }[] }) {
  const c = useColors();
  const { phone } = useBreakpoint();
  return (
    <View style={{ flexDirection: 'row', backgroundColor: c.surface, borderRadius: 20, borderWidth: 1, borderColor: c.line, paddingVertical: 12 }}>
      {items.map((x, i) => (
        <View key={x.label} style={{ flex: 1, minWidth: 0, paddingHorizontal: 14, gap: 2, borderLeftWidth: i ? 1 : 0, borderLeftColor: c.line }}>
          <Muted>{x.label}</Muted>
          <Text v={phone ? 'body' : 'h3'} numberOfLines={1} style={{ fontFamily: fonts.bodyXBold, fontVariant: ['tabular-nums'] }}>{x.value}</Text>
          {x.sub && !phone ? <Muted>{x.sub}</Muted> : null}
        </View>
      ))}
    </View>
  );
}

/** CRM sayfası. seed: Talepler'den aktarılan kişi (Bilgiler formu dolu açılır). */
export function Crm({ seed, clearSeed }: { seed?: any; clearSeed?: () => void }) {
  const { money: tl } = useMoney();
  const c = useColors();
  const { desktop } = useBreakpoint();
  const [d, setD] = useState<any>(null);
  const [tpl, setTpl] = useState<any>({ templates: {}, assets: [], unavailable: true });
  const [err, setErr] = useState<string | null>(null);
  const [view, setView] = useState<'pano' | 'mesaj' | 'sablon'>('pano');
  const [open, setOpen] = useState<any>(seed ? blank(seed) : null);
  const [tab, setTab] = useState(seed ? 'bilgi' : 'iletisim');
  const [q, setQ] = useState('');
  const [f, setF] = useState('all');
  const load = useCallback(() => loadLeads().then((x) => { setD(x); setErr(null); }).catch((e) => setErr(humanError(e))), []);
  const loadTpl = useCallback(() => loadTemplates().then(setTpl).catch(() => setTpl({ templates: {}, assets: [], unavailable: true })), []);
  const wa = useWaMessages(view === 'mesaj' || tab === 'wa' ? 8000 : 30000);
  const waTpl = useWaTemplates(tab === 'wa' && !!open);
  useEffect(() => { load(); loadTpl(); }, [load, loadTpl]);
  useEffect(() => { if (seed) { setOpen(blank(seed)); setTab('bilgi'); clearSeed?.(); } }, [seed]);
  const leads = useMemo(() => (d ? d.leads : []), [d]);
  if (err) return <Text v="small" color={c.badInk}>{err}</Text>;
  if (!d) return <View style={{ alignItems: 'center', paddingVertical: 30 }}><Loader size={64} /></View>;
  const pl = pipeline(leads);
  const due = leads.filter((l: any) => followUp(l)).length;
  const openCount = OPEN_STAGES.reduce((a, k) => a + pl.by[k].count, 0);
  const norm = (v: any) => String(v || '').toLocaleLowerCase('tr');
  const match = (l: any) => (f === 'all' || (f === 'follow' ? !!followUp(l) : l.stage === f))
    && (!q.trim() || [l.name, l.company, l.email, l.phone].some((v) => norm(v).includes(norm(q.trim()))));
  const shown = leads.filter(match);
  const cur = open && open.id ? (leads.find((l: any) => l.id === open.id) || open) : open;
  const edit = (l: any, to = 'iletisim') => { setOpen(l); setTab(to); };
  const move = async (l: any, dir: -1 | 1) => {
    const i = OPEN_STAGES.indexOf(l.stage);
    const next = dir > 0 ? (OPEN_STAGES[i + 1] || 'kazanildi') : OPEN_STAGES[Math.max(0, i - 1)];
    try { await setStage(l.id, next); load(); } catch (e) { setErr(humanError(e)); }
  };
  const panel = cur ? (
    <LeadPanel key={cur.id || 'yeni'} lead={cur} data={tpl} wa={wa} templates={waTpl} tab={tab} setTab={setTab} notes={d.notes.filter((n: any) => n.lead_id === cur.id)}
      onDone={load} onSaved={(s) => { load(); if (!cur.id && s && s.id) edit(s, 'iletisim'); }} onClose={() => { setOpen(null); load(); }} />
  ) : null;

  const head = (
    <Row between wrap>
      <Seg value={view} onChange={(v) => setView(v as any)} options={[['pano', t('Pano')], ['mesaj', t('Gelen kutusu') + (wa.data && unreadCount(wa.data.messages) ? ' · ' + unreadCount(wa.data.messages) : '')], ['sablon', t('Şablonlar')]]} />
      {view === 'pano' && !cur ? <Button title={t('Kişi ekle')} onPress={() => edit(blank(), 'bilgi')} icon={<Icon name="plus" size={16} color={c.accentInk} />} /> : null}
    </Row>
  );
  if (view === 'mesaj') return <Stack gap={14}>{head}<Inbox leads={leads} wa={wa} /></Stack>;
  if (view === 'sablon') return <Stack gap={14}>{head}<Templates data={tpl} reload={loadTpl} /></Stack>;

  const stats = (
    <StatStrip items={[
      { label: t('Pipeline (aylık)'), value: tl(pl.openMonthly), sub: t('Yıllık {v}', { v: tl(pl.openYearly) }) },
      { label: t('Açık kişi'), value: String(openCount), sub: t('{n} kazanıldı · {m} kaybedildi', { n: pl.by.kazanildi.count, m: pl.by.kaybedildi.count }) },
      { label: t('Takip bekleyen'), value: String(due), sub: pl.winRate == null ? t('Takip günü gelen ya da 30 günden uzun süredir aranmayan') : t('Kazanma oranı %{n}', { n: Math.round(pl.winRate * 100) }) }
    ]} />
  );
  const foot = <Muted>{t('Hatırlatma: takip günü gelince ve 30, 60, 90 gün aranmayınca yöneticilere bildirim gider. Kişiye otomatik mesaj gitmez; WhatsApp ve e-postayı sen gönderirsin.')}</Muted>;

  if (!desktop) {
    if (cur) return <Stack gap={12}><Button kind="quiet" title={'‹ ' + t('Kişiler')} onPress={() => { setOpen(null); load(); }} style={{ alignSelf: 'flex-start' }} />{panel}</Stack>;
    const chips: [string, string][] = [['all', t('Hepsi') + ' · ' + leads.length], ['follow', t('Takip bekleyen') + ' · ' + due], ...STAGES().map((s) => [s.key, s.label + ' · ' + pl.by[s.key].count] as [string, string])];
    return (
      <Stack gap={12}>
        {head}
        {stats}
        <Seg scroll value={f} onChange={setF} options={chips} />
        <Field label={t('Ara')} value={q} onChangeText={setQ} placeholder={t('Ad, kurum, telefon')} />
        {shown.length ? shown.map((l: any) => <LeadRow key={l.id} l={l} onOpen={() => edit(l, 'bilgi')} onContact={() => edit(l, 'iletisim')} />)
          : leads.length ? <Empty>{t('Bu filtrede kimse yok.')}</Empty>
          : <Card gap={8}><Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('Henüz kişi yok')}</Text><Muted>{t('İlk potansiyel aboneyi ekle; ona göre hazır mesaj ve dosyalar gelir.')}</Muted><Button kind="ghost" title={t('İlk kişiyi ekle')} onPress={() => edit(blank(), 'bilgi')} style={{ alignSelf: 'flex-start' }} /></Card>}
        {foot}
      </Stack>
    );
  }

  return (
    <Stack gap={14}>
      {head}
      {stats}
      <Row gap={8} wrap>
        <Seg value={f === 'follow' ? 'follow' : 'all'} onChange={setF} options={[['all', t('Hepsi')], ['follow', t('Takip bekleyen') + (due ? ' · ' + due : '')]]} />
        <View style={{ flexGrow: 1, flexBasis: 220, maxWidth: 320, minWidth: 0 }}><Field label={t('Ara')} value={q} onChangeText={setQ} placeholder={t('Ad, kurum, telefon')} /></View>
      </Row>
      <View style={{ flexDirection: 'row', gap: 14, alignItems: 'flex-start' }}>
        <ScrollView horizontal showsHorizontalScrollIndicator contentContainerStyle={{ gap: 12, paddingBottom: 8 }} style={{ flex: 1, minWidth: 0 }}>
          {STAGES().map((s) => {
            const items = shown.filter((l: any) => l.stage === s.key);
            return (
              <View key={s.key} style={{ width: cur ? 232 : 260, gap: 8, backgroundColor: c.tile, borderRadius: 20, padding: 10, minHeight: 140 }}>
                <View style={{ gap: 2, paddingHorizontal: 4 }}>
                  <Row between><Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{s.label}</Text><Muted>{items.length}</Muted></Row>
                  <Muted>{tl(pl.by[s.key].monthly)} {t('/ ay')}</Muted>
                </View>
                {items.length ? items.map((l: any) => (
                  <BoardCard key={l.id} l={l} active={!!cur && cur.id === l.id} onOpen={() => edit(l, 'bilgi')} onContact={() => edit(l, 'iletisim')} onMove={(dir) => move(l, dir)} />
                )) : s.key === STAGES()[0].key && !cur && !leads.length
                  ? <Button kind="ghost" title={t('İlk kişiyi ekle')} onPress={() => edit(blank(), 'bilgi')} style={{ alignSelf: 'stretch' }} />
                  : <Muted>{t('Bu aşamada kimse yok.')}</Muted>}
              </View>
            );
          })}
        </ScrollView>
        {panel ? <View style={{ width: 400, flexShrink: 0 }}>{panel}</View> : null}
      </View>
      {foot}
    </Stack>
  );
}

/** Talepler'den CRM'e aktarma: talebin bilgileriyle form. */
export function leadFromRequest(r: any) {
  return { name: r.name || r.email || '', phone: r.phone || '', email: r.email || '', company: r.company || '', plan: r.kind === 'kurumsal' ? 'kurumsal' : 'bes',
    units: String(r.units || 1), source: r.source === 'web' ? 'web' : 'diger', note: r.message || '', request_id: r.id };
}
