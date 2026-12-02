/* Genel kurul ve görüş yoklaması (site yönetimi). Sunucu: migration genel_kurul_yoklama
   (site_meetings, site_meeting_replies, site_polls, site_votes; site_meeting_reply, site_poll_vote, site_poll_results).
   Yoklama bağlayıcı değildir: Kat Mülkiyeti Kanunu'na göre kararlar genel kurulda alınır ve karar defterine yazılır. */

import { t } from './i18n.js';
import { client } from './backend.js';
import { outputPdf } from './pdf-out.js';
import { isCommercial, mySiteUnits } from './site.js';

function must(res){
  if (res.error) throw res.error;
  return res.data;
}
const db = async () => client();
const rows = (p) => p.then((r) => (r.error ? [] : r.data || []));

export const ANSWERS = () => ({ katilacak: t('Katılacağım'), katilmayacak: t('Katılmayacağım'), vekalet: t('Vekâlet verdim') });
export const isOpenPoll = (p, now = new Date()) => new Date(p.ends_at) > now;

/** Kurumun toplantıları, yoklamaları, yanıtlar, oylar ve yoklama sonuçları. */
export async function loadMeetings(oid){
  const c = await db();
  const [meetings, replies, polls, votes] = await Promise.all([
    rows(c.from('site_meetings').select('*').eq('org_id', oid)),
    rows(c.from('site_meeting_replies').select('*').eq('org_id', oid)),
    rows(c.from('site_polls').select('*').eq('org_id', oid)),
    rows(c.from('site_votes').select('*').eq('org_id', oid))
  ]);
  const results = Object.fromEntries(await Promise.all(polls.map(async (p) => [p.id, await pollResults(p.id).catch(() => null)])));
  return {
    meetings: meetings.sort((a, b) => String(b.held_at).localeCompare(String(a.held_at))),
    polls: polls.sort((a, b) => String(b.created_at).localeCompare(String(a.created_at))),
    replies, votes, results
  };
}

/** Sakinin sitelerindeki toplantılar ve yoklamalar (kendi dairelerinin yanıt ve oylarıyla). */
export async function loadMyMeetings(){
  const ids = [...new Set(mySiteUnits().filter((u) => !isCommercial(u.sector)).map((u) => u.org_id))];
  if (!ids.length) return { meetings: [], polls: [], replies: [], votes: [], results: {} };
  const c = await db();
  const [meetings, replies, polls, votes] = await Promise.all([
    rows(c.from('site_meetings').select('*').in('org_id', ids)),
    rows(c.from('site_meeting_replies').select('*').in('org_id', ids)),
    rows(c.from('site_polls').select('*').in('org_id', ids)),
    rows(c.from('site_votes').select('*').in('org_id', ids))
  ]);
  const results = Object.fromEntries(await Promise.all(polls.map(async (p) => [p.id, await pollResults(p.id).catch(() => null)])));
  return {
    meetings: meetings.filter((m) => m.status !== 'iptal').sort((a, b) => String(b.held_at).localeCompare(String(a.held_at))),
    polls: polls.sort((a, b) => String(b.created_at).localeCompare(String(a.created_at))),
    replies, votes, results
  };
}

export async function saveMeeting(oid, m){
  if (m.second_at && new Date(m.second_at) <= new Date(m.held_at)) throw new Error(t('İkinci toplantı, ilk toplantıdan sonra olmalı.'));
  const row = {
    org_id: oid, title: String(m.title || '').trim() || t('Olağan genel kurul'), kind: m.kind === 'olaganustu' ? 'olaganustu' : 'olagan',
    held_at: new Date(m.held_at).toISOString(), second_at: m.second_at ? new Date(m.second_at).toISOString() : null,
    place: String(m.place || '').trim(), agenda: (m.agenda || []).map((x) => String(x).trim()).filter(Boolean)
  };
  if (m.id) return must(await (await db()).from('site_meetings').update(row).eq('id', m.id));
  return must(await (await db()).from('site_meetings').insert(row));
}
export async function finishMeeting(id, minutes){ must(await (await db()).from('site_meetings').update({ status: 'yapildi', minutes: String(minutes || '') }).eq('id', id)); }
export async function cancelMeeting(id){ must(await (await db()).from('site_meetings').update({ status: 'iptal' }).eq('id', id)); }
export async function replyMeeting(mid, unit, answer, proxy = ''){ must(await (await db()).rpc('site_meeting_reply', { mid, unit, answer, proxy })); }

export async function createPoll(oid, p){
  const options = (p.options || []).map((x) => String(x).trim()).filter(Boolean);
  must(await (await db()).from('site_polls').insert({
    org_id: oid, meeting_id: p.meeting_id || null, question: String(p.question || '').trim(), options,
    weighted: !!p.weighted, voters: p.voters === 'herkes' ? 'herkes' : 'malik', ends_at: new Date(p.ends_at).toISOString()
  }));
}
export async function closePoll(id){ must(await (await db()).from('site_polls').update({ ends_at: new Date().toISOString() }).eq('id', id)); }
export async function deletePoll(id){ must(await (await db()).from('site_polls').delete().eq('id', id)); }
export async function vote(pid, unit, choice){ must(await (await db()).rpc('site_poll_vote', { pid, unit, choice })); }
export async function pollResults(pid){ return must(await (await db()).rpc('site_poll_results', { pid })); }

/** Sonuç satırları: oran daire sayısına ya da (ağırlıklıysa) arsa payına göre, katılanlar içinde. */
export function pollRows(poll, r){
  if (!r) return [];
  const w = !!poll.weighted && Number(r.voted_share) > 0;
  const base = w ? Number(r.voted_share) : Number(r.voted);
  return (r.options || []).map((o, i) => {
    const v = w ? Number(o.share) : Number(o.count);
    return { i, label: o.label, count: Number(o.count), share: Number(o.share), pct: base ? Math.round((v / base) * 1000) / 10 : 0 };
  });
}

/* ---- Toplantı paketi (yazdırılır ya da PDF olarak kaydedilir) ---- */

/** Toplantı paketi: çağrı ve gündem, hazirun cetveli, vekâletname örneği, gelir-gider özeti, işletme projesi (PDF).
    Masaüstünde yeni sekmede PDF açılır; telefonda PDF dosyası olarak kaydedilir / paylaşılır (pdf-out.js). */
export function openMeetingPack(args){
  const name = 'toplanti-paketi-' + String(args.m && args.m.id || 'belge').slice(0, 8) + '.pdf';
  return outputPdf(name, t('Toplantı paketi'), async () => (await import('./meeting-pdf.js')).buildMeetingPackPdf(args));
}
