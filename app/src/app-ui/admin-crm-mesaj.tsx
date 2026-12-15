/* CRM → Gelen kutusu: WhatsApp (Meta Cloud API) gelen kutusu. Soldaki liste konuşmaları, sağdaki sohbet gelen ve giden mesajları gösterir;
   serbest metin yalnız kişi son 24 saatte yazdıysa gider, diğer durumda onaylı şablon seçilir. "Toplu şablon" yalnız izin işaretli kişilere gider.
   Gelen yanıt "Nota ekle" ile kişinin görüşme notuna (geri bildirim) kaydedilir. Kendiliğinden gönderim yoktur: her mesajı yönetici basar.
   Mesajlar ekran açıkken kısa aralıkla yenilenir; yeni gelen için sunucu ayrıca yöneticilere bildirim yazar (wa_ingest). */
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ScrollView, View } from 'react-native';
import { t } from '../domain/i18n';
import { humanError } from '../domain/backend';
import { host } from '../domain/host';
import { addLeadNote } from '../domain/crm';
import { waNumber } from '../domain/wa';
import { BULK_SKIP, VAR_SOURCES, deleteThread, eligible, fillBody, loadWaMessages, markRead, sendBulk, sendText, sendTemplate, suggestParams, threadsOf, waTemplates, windowOpen } from '../domain/wa-inbox';
import { Button, Chip, Field, PressScale, Text } from '../ui/kit';
import { fonts, useBreakpoint, useColors } from '../ui/theme';
import { Card, Empty, Label, Muted, Row, Seg, Stack } from './blocks';

/** Mesajları yükler ve ms aralıkla yeniler; tablo henüz yoksa unavailable. */
export function useWaMessages(ms: number) {
  const [d, setD] = useState<{ messages: any[]; unavailable: boolean } | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const reload = useCallback(() => loadWaMessages().then((x) => { setD(x); setErr(null); }).catch((e) => setErr(humanError(e))), []);
  useEffect(() => { reload(); const id = setInterval(reload, ms); return () => clearInterval(id); }, [reload, ms]);
  return { data: d, err, reload };
}

const clock = (v: string) => { const d = new Date(v); return isNaN(d.getTime()) ? '' : d.toLocaleDateString('tr-TR', { day: '2-digit', month: '2-digit' }) + ' ' + d.toLocaleTimeString('tr-TR', { hour: '2-digit', minute: '2-digit' }); };
const STATUS = () => ({ queued: t('Sırada'), sent: t('Gönderildi'), delivered: t('İletildi'), read: t('Okundu'), failed: t('Gönderilemedi'), received: '' } as Record<string, string>);

function Bubble({ m, lead, onNote }: { m: any; lead: any; onNote: (m: any) => void }) {
  const c = useColors();
  const mine = m.direction === 'out';
  const st = STATUS()[m.status] || '';
  return (
    <View style={{ alignItems: mine ? 'flex-end' : 'flex-start' }}>
      <View style={{ maxWidth: '86%', borderRadius: 16, padding: 10, gap: 4, backgroundColor: mine ? c.accentSoft : c.surface, borderWidth: mine ? 0 : 1, borderColor: c.line }}>
        {m.kind === 'template' ? <Muted>{t('Şablon')}: {m.template}</Muted> : null}
        <Text v="small" selectable>{m.body}</Text>
        <Muted>{clock(m.created_at)}{mine && st ? ' · ' + st : ''}{m.status === 'failed' && m.error ? ' · ' + t(m.error) : ''}</Muted>
      </View>
      {!mine && lead ? <Button kind="quiet" title={t('Nota ekle')} onPress={() => onNote(m)} style={{ minHeight: 28, paddingHorizontal: 8 }} /> : null}
    </View>
  );
}

/** Şablonla gönderim: şablon seç, değişkenleri kontrol et (kişiden önerilir), gönder. */
function TemplateSend({ lead, waId, templates, onSent }: { lead: any; waId: string; templates: any[]; onSent: () => void }) {
  const c = useColors();
  const [i, setI] = useState(0);
  const tpl = templates[i];
  const [params, setParams] = useState<string[]>([]);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null);
  useEffect(() => { setParams(tpl ? suggestParams(tpl.vars, lead) : []); setMsg(null); }, [tpl && tpl.name, lead && lead.id]);
  if (!tpl) return <Muted>{t('Onaylı şablon yok. Meta’da şablon onaylanınca burada görünür.')}</Muted>;
  const ready = params.length >= tpl.vars && params.slice(0, tpl.vars).every((p) => p.trim());
  const go = async () => {
    setBusy(true); setMsg(null);
    const r = await sendTemplate(waId, lead && lead.id, tpl, params.map((p) => p.trim()));
    setBusy(false);
    if (r.ok) { setMsg({ ok: true, text: t('Şablon gönderildi.') }); onSent(); } else setMsg({ ok: false, text: t(r.reason || 'İşlem başarısız oldu. Biraz sonra yeniden dene.') });
  };
  return (
    <View style={{ gap: 8 }}>
      {templates.length > 1 ? <Seg scroll value={String(i)} onChange={(v) => setI(Number(v))} options={templates.map((x, k) => [String(k), x.name] as [string, string])} /> : null}
      {Array.from({ length: tpl.vars }, (_, k) => <Field key={tpl.name + k} label={t('Değişken {n}', { n: k + 1 })} value={params[k] || ''} onChangeText={(v) => setParams(params.map((p, j) => (j === k ? v : p)))} maxLength={200} />)}
      <View style={{ backgroundColor: c.tile, borderRadius: 12, padding: 10 }}><Text v="small">{fillBody(tpl.body, params)}</Text></View>
      <Row gap={8} wrap>
        <Button title={t('Şablonu gönder')} loading={busy} disabled={!ready} onPress={go} />
        <Muted>{tpl.category === 'MARKETING' ? t('Pazarlama şablonu: kişinin izni olmalı.') : ''}</Muted>
      </Row>
      {msg ? <Text v="small" color={msg.ok ? c.okInk : c.badInk}>{msg.text}</Text> : null}
    </View>
  );
}

/** Tek konuşma: mesajlar, yazma kutusu (24 saat içindeyse) ve şablon gönderimi. */
export function Chat({ waId, lead, msgs, templates, reload, onClose, compact }: { waId: string; lead: any; msgs: any[]; templates: { list: any[]; error: string | null }; reload: () => void; onClose?: () => void; compact?: boolean }) {
  const c = useColors();
  const [text, setText] = useState('');
  const [mode, setMode] = useState<'metin' | 'sablon'>('metin');
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [info, setInfo] = useState<string | null>(null);
  const open = windowOpen(msgs);
  const unread = msgs.filter((m) => m.direction === 'in' && !m.read_at).length;
  const scroll = useRef<any>(null);
  useEffect(() => { if (unread) markRead(waId).then(reload).catch(() => {}); }, [waId, unread]);
  useEffect(() => { setMode(open ? 'metin' : 'sablon'); }, [waId, open]);
  useEffect(() => { setTimeout(() => scroll.current?.scrollToEnd({ animated: false }), 30); }, [waId, msgs.length]);
  const send = async () => {
    setBusy(true); setErr(null); setInfo(null);
    const r = await sendText(waId, lead && lead.id, text.trim());
    setBusy(false);
    if (r.ok) { setText(''); reload(); } else setErr(t(r.reason || 'İşlem başarısız oldu. Biraz sonra yeniden dene.'));
  };
  const note = async (m: any) => { try { await addLeadNote(lead.id, 'WhatsApp: ' + m.body); setInfo(t('Nota eklendi.')); } catch (e) { setErr(humanError(e)); } };
  const del = async () => {
    if (await host.ask({ title: t('Konuşma silinsin mi?'), body: t('Bu numaradaki tüm WhatsApp mesajları silinir.'), ok: t('Sil'), danger: true })) { try { await deleteThread(waId); onClose?.(); reload(); } catch (e) { setErr(humanError(e)); } }
  };
  return (
    <Card gap={10} style={{ borderRadius: 24 }}>
      {!compact ? (
        <Row between>
          <View style={{ flex: 1, minWidth: 0 }}>
            <Text v="h3" numberOfLines={1}>{(lead && lead.name) || '+' + waId}</Text>
            <Muted>{'+' + waId}{lead && lead.wa_stop_at ? ' · ' + t('Vazgeçti (DUR)') : ''}</Muted>
          </View>
          <Row gap={6}>
            <Button kind="quiet" title={t('Sil')} onPress={del} />
            {onClose ? <Button kind="quiet" title={t('Kapat')} onPress={onClose} /> : null}
          </Row>
        </Row>
      ) : null}
      <ScrollView ref={scroll} style={{ maxHeight: compact ? 320 : 420 }} contentContainerStyle={{ gap: 8, paddingVertical: 4 }}>
        {msgs.length ? msgs.map((m) => <Bubble key={m.id} m={m} lead={lead} onNote={note} />) : <Muted>{t('Henüz mesaj yok.')}</Muted>}
      </ScrollView>
      {info ? <Text v="small" color={c.okInk} style={{ fontFamily: fonts.bodyBold }}>{info}</Text> : null}
      <Seg value={mode} onChange={(v) => setMode(v as any)} options={[['metin', t('Mesaj yaz')], ['sablon', t('Şablon')]]} />
      {mode === 'metin' ? (
        open ? (
          <View style={{ gap: 8 }}>
            <Field label={t('Yanıt')} value={text} onChangeText={setText} multiline numberOfLines={3} maxLength={2000} />
            <Button title={t('Gönder')} loading={busy} disabled={!text.trim()} onPress={send} style={{ alignSelf: 'flex-start' }} />
          </View>
        ) : <Muted>{t('Kişi son 24 saatte yazmadı: serbest metin gönderilemez. Şablon sekmesinden onaylı şablon gönder.')}</Muted>
      ) : templates.error ? <Muted>{t(templates.error)}</Muted> : <TemplateSend lead={lead} waId={waId} templates={templates.list} onSent={reload} />}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
    </Card>
  );
}

/** Şablon listesini bir kez yükler (Meta'dan; yapılandırma yoksa hata metni). */
export function useWaTemplates(enabled: boolean) {
  const [s, setS] = useState<{ list: any[]; error: string | null; loaded: boolean }>({ list: [], error: null, loaded: false });
  useEffect(() => {
    if (!enabled || s.loaded) return;
    waTemplates().then((r: any) => setS({ list: r.ok ? r.templates || [] : [], error: r.ok ? null : r.reason || 'İşlem başarısız oldu. Biraz sonra yeniden dene.', loaded: true }));
  }, [enabled]);
  return s;
}

/** Konuşma + gönderim, kişi panelindeki WhatsApp sekmesi için (numara kişinin telefonundan). */
export function LeadChat({ lead, wa, templates }: { lead: any; wa: { data: any; err: string | null; reload: () => void }; templates: any }) {
  const c = useColors();
  const waId = useMemo(() => waNumber(lead.phone), [lead.phone]);
  if (!waId) return <Muted>{t('WhatsApp için geçerli bir telefon gerekir.')}</Muted>;
  if (wa.err) return <Text v="small" color={c.badInk}>{wa.err}</Text>;
  if (!wa.data) return <Muted>{t('Yükleniyor…')}</Muted>;
  if (wa.data.unavailable) return <Muted>{t('WhatsApp mesajları güncelleme sonrası açılır.')}</Muted>;
  const msgs = wa.data.messages.filter((m: any) => m.wa_id === waId);
  return <Chat compact waId={waId} lead={lead} msgs={msgs} templates={templates} reload={wa.reload} />;
}

/** Toplu şablon: izinli kişilere seçili onaylı şablon. Her gönderim öncesi sayı ve şablon onaylanır. */
function Bulk({ leads, templates, onDone, onClose }: { leads: any[]; templates: { list: any[]; error: string | null }; onDone: () => void; onClose: () => void }) {
  const c = useColors();
  const ok = useMemo(() => leads.filter(eligible), [leads]);
  const [i, setI] = useState(0);
  const tpl = templates.list[i];
  const [map, setMap] = useState<string[]>(['ad', 'kurum', 'paket']);
  const [sel, setSel] = useState<Record<string, boolean>>({});
  const [busy, setBusy] = useState(false);
  const [res, setRes] = useState<any>(null);
  const [err, setErr] = useState<string | null>(null);
  const ids = ok.filter((l) => sel[l.id]).map((l) => l.id);
  const noConsent = leads.filter((l) => !eligible(l) && l.stage !== 'kazanildi' && l.stage !== 'kaybedildi').length;
  const go = async () => {
    if (!tpl || !ids.length) return;
    if (!(await host.ask({ title: t('{n} kişiye “{x}” şablonu gönderilsin mi?', { n: ids.length, x: tpl.name }), body: t('Mesajlar hemen gider; geri alınamaz. Yalnız ticari ileti izni olan kişileri seçtiğinden emin ol.'), ok: t('Gönder') }))) return;
    setBusy(true); setErr(null); setRes(null);
    const r = await sendBulk(tpl, ids, map.slice(0, Math.max(tpl.vars, 0)));
    setBusy(false);
    if (r.ok) { setRes(r); setSel({}); onDone(); } else setErr(t(r.reason || 'İşlem başarısız oldu. Biraz sonra yeniden dene.'));
  };
  const skipLabel: Record<string, string> = BULK_SKIP();
  return (
    <Card gap={12} style={{ borderRadius: 24 }}>
      <Row between><Text v="h3">{t('Toplu şablon')}</Text><Button kind="quiet" title={t('Kapat')} onPress={onClose} /></Row>
      {templates.error ? <Muted>{t(templates.error)}</Muted> : !templates.list.length ? <Muted>{t('Onaylı şablon yok. Meta’da şablon onaylanınca burada görünür.')}</Muted> : (
        <>
          <View style={{ gap: 4 }}><Label>{t('Şablon')}</Label><Seg scroll value={String(i)} onChange={(v) => setI(Number(v))} options={templates.list.map((x, k) => [String(k), x.name] as [string, string])} /></View>
          {Array.from({ length: tpl.vars }, (_, k) => (
            <View key={tpl.name + k} style={{ gap: 4 }}><Label>{t('Değişken {n}', { n: k + 1 })}</Label>
              <Seg value={map[k] || 'ad'} onChange={(v) => setMap(Array.from({ length: tpl.vars }, (_, j) => (j === k ? v : map[j] || 'ad')))} options={VAR_SOURCES() as [string, string][]} /></View>
          ))}
          <View style={{ backgroundColor: c.tile, borderRadius: 12, padding: 10 }}><Text v="small">{fillBody(tpl.body, Array.from({ length: tpl.vars }, (_, k) => (map[k] === 'kurum' ? t('Kurum adı') : map[k] === 'paket' ? t('Paket') : t('Ad'))))}</Text></View>
          <Row between wrap>
            <Label>{t('Alıcılar')} · {ids.length}/{ok.length}</Label>
            <Row gap={6}>
              <Button kind="quiet" title={t('Hepsini seç')} onPress={() => setSel(Object.fromEntries(ok.map((l) => [l.id, true])))} />
              <Button kind="quiet" title={t('Temizle')} onPress={() => setSel({})} />
            </Row>
          </Row>
          {ok.length ? (
            <ScrollView style={{ maxHeight: 240 }} contentContainerStyle={{ gap: 6 }}>
              {ok.map((l) => (
                <PressScale key={l.id} onPress={() => setSel({ ...sel, [l.id]: !sel[l.id] })} accessibilityRole="button" accessibilityLabel={t('{name} alıcısını seç', { name: l.name })}
                  style={{ flexDirection: 'row', alignItems: 'center', gap: 10, padding: 8, borderRadius: 12, borderWidth: 1, borderColor: sel[l.id] ? c.ink : c.line, backgroundColor: c.surface }}>
                  <Chip label={sel[l.id] ? t('Seçili') : t('Seç')} tone={sel[l.id] ? 'ok' : undefined} />
                  <Text v="small" numberOfLines={1} style={{ flex: 1 }}>{l.name}{l.company ? ' · ' + l.company : ''}</Text>
                </PressScale>
              ))}
            </ScrollView>
          ) : <Muted>{t('İzni işaretli kişi yok. Kişi → Bilgiler → WhatsApp izni.')}</Muted>}
          {noConsent ? <Muted>{t('{n} açık kişi için WhatsApp izni işaretli değil ya da numara yok; onlara toplu gönderilmez.', { n: noConsent })}</Muted> : null}
          <Button title={t('Gönder')} loading={busy} disabled={!ids.length} onPress={go} style={{ alignSelf: 'flex-start' }} />
        </>
      )}
      {res ? <Text v="small" color={c.okInk} style={{ fontFamily: fonts.bodyBold }}>{t('{n} kişiye gönderildi.', { n: res.sent })}{res.failed ? ' ' + t('{n} gönderilemedi.', { n: res.failed }) : ''}{res.skipped.length ? ' ' + t('Atlanan: {list}', { list: res.skipped.map((s: any) => (leads.find((l) => l.id === s.id)?.name || '') + ' (' + (skipLabel[s.reason] || s.reason) + ')').join(', ') }) : ''}</Text> : null}
      {err ? <Text v="small" color={c.badInk}>{err}</Text> : null}
    </Card>
  );
}

/** Mesajlar sekmesi: konuşma listesi + sohbet (telefonda ikisi sırayla). */
export function Inbox({ leads, wa }: { leads: any[]; wa: { data: any; err: string | null; reload: () => void } }) {
  const c = useColors();
  const { desktop } = useBreakpoint();
  const [sel, setSel] = useState<string | null>(null);
  const [bulk, setBulk] = useState(false);
  const [q, setQ] = useState('');
  const templates = useWaTemplates(true);
  const threads = useMemo(() => (wa.data ? threadsOf(wa.data.messages, leads) : []), [wa.data, leads]);
  if (wa.err) return <Text v="small" color={c.badInk}>{wa.err}</Text>;
  if (!wa.data) return <Muted>{t('Yükleniyor…')}</Muted>;
  if (wa.data.unavailable) return <Card><Muted>{t('WhatsApp mesajları güncelleme sonrası açılır.')}</Muted></Card>;
  const norm = (v: any) => String(v || '').toLocaleLowerCase('tr');
  const shown = threads.filter((x) => !q.trim() || norm(x.name + ' ' + x.waId).includes(norm(q.trim())));
  const cur = threads.find((x) => x.waId === sel) || null;
  const list = (
    <View style={{ gap: 8, flex: desktop ? undefined : 1 }}>
      <Field label={t('Ara')} value={q} onChangeText={setQ} placeholder={t('Ad ya da numara')} />
      {shown.length ? shown.map((x) => (
        <PressScale key={x.waId} onPress={() => { setSel(x.waId); setBulk(false); }} accessibilityRole="button" accessibilityLabel={t('{name} konuşmasını aç', { name: x.name })}
          style={{ gap: 2, padding: 12, borderRadius: 16, borderWidth: sel === x.waId ? 2 : 1, borderColor: sel === x.waId ? c.ink : c.line, backgroundColor: c.surface }}>
          <Row between>
            <Text v="small" numberOfLines={1} style={{ fontFamily: fonts.bodyXBold, flex: 1 }}>{x.name}</Text>
            {x.unread ? <Chip tone="bad" label={String(x.unread)} /> : null}
          </Row>
          <Muted>{(x.last.direction === 'out' ? t('Sen') + ': ' : '') + String(x.last.body).slice(0, 80)}</Muted>
          <Muted>{clock(x.last.created_at)}</Muted>
        </PressScale>
      )) : <Empty>{threads.length ? t('Bu aramada konuşma yok.') : t('Henüz WhatsApp mesajı yok. Kişi panelinden şablon gönderince ya da biri sana yazınca burada görünür.')}</Empty>}
    </View>
  );
  const pane = bulk
    ? <Bulk leads={leads} templates={templates} onDone={wa.reload} onClose={() => setBulk(false)} />
    : cur ? <Chat key={cur.waId} waId={cur.waId} lead={cur.lead} msgs={cur.msgs} templates={templates} reload={wa.reload} onClose={() => setSel(null)} /> : null;
  return (
    <Stack gap={12}>
      <Row between wrap>
        <Muted>{t('Gelen mesajlar kendiliğinden düşer; her yanıtı sen gönderirsin.')}</Muted>
        {!(!desktop && (cur || bulk)) ? <Button kind="ghost" title={t('Toplu şablon')} onPress={() => { setBulk(true); setSel(null); }} /> : null}
      </Row>
      {desktop ? (
        <View style={{ flexDirection: 'row', gap: 14, alignItems: 'flex-start' }}>
          <View style={{ width: 320, flexShrink: 0 }}>{list}</View>
          <View style={{ flex: 1, minWidth: 0 }}>{pane || <Empty>{t('Bir konuşma seç.')}</Empty>}</View>
        </View>
      ) : pane ? <Stack gap={10}><Button kind="quiet" title={'‹ ' + t('Konuşmalar')} onPress={() => { setSel(null); setBulk(false); }} style={{ alignSelf: 'flex-start' }} />{pane}</Stack> : list}
    </Stack>
  );
}
