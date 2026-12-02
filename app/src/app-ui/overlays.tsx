/* Bildirim şeridi, onay penceresi ve alt sayfa (sheet) kabuğu.
   host.* kancalarını bağlar; alan mantığı ekranı bilmeden bunları çağırır. */
import { nestedModalOpen } from './modal-guard';
import { createContext, ReactNode, useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import { Animated as RNAnimated, Easing, Keyboard, Linking, Modal, Platform, Pressable, ScrollView, Share, View, useWindowDimensions } from 'react-native';
import { useRouter } from 'expo-router';
import Animated, { FadeInUp, FadeOut } from 'react-native-reanimated';
import { t } from '../domain/i18n';
import { fallbackAsk, host } from '../domain/host';
import { Button, PressScale, Text } from '../ui/kit';
import { fonts, radius, shadows, useColors } from '../ui/theme';
import { useInsets } from '../ui/safe-area';
import { Icon } from './blocks';
import { CelebrateBurst } from '../ui/motion';

type Toast = { id: number; title: string; body: string; icon?: string; actions?: { label: string; run: () => void }[] };
type Confirm = { title: string; body?: string; ok?: string; danger?: boolean; alone?: boolean; resolve: (v: boolean) => void };
type SheetState = { name: string; params: any } | null;

const Ctx = createContext<{ sheet: SheetState; open: (n: string, p?: any) => void; close: () => void }>(null as any);
export const useSheet = () => useContext(Ctx);

/** Dosya türüne göre iOS tür kimliği (UTI); Android yalnız MIME kullanır. */
const UTI: Record<string, string> = {
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet': 'org.openxmlformats.spreadsheetml.sheet',
  'text/csv': 'public.comma-separated-values-text',
  'application/json': 'public.json',
  'text/plain': 'public.plain-text',
  'application/pdf': 'com.adobe.pdf'
};

/** Telefon: baytları önbellek klasörüne yazar ve paylaşım penceresini açar (Dosyalara kaydet, Excel, e-posta…). Dönen: açıldı mı. */
async function shareNativeFile(name: string, data: Uint8Array, type: string): Promise<boolean> {
  try {
    const [{ File, Paths }, Sharing] = await Promise.all([import('expo-file-system'), import('expo-sharing')]);
    if (!(await Sharing.isAvailableAsync())) throw new Error('paylaşım yok');
    const mime = String(type || 'application/octet-stream').split(';')[0].trim();
    const safe = name.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').slice(0, 120) || 'dosya';
    const file = new File(Paths.cache, safe);
    file.create({ overwrite: true });
    await file.write(data);
    await Sharing.shareAsync(file.uri, { mimeType: mime, UTI: UTI[mime], dialogTitle: name });
    return true;
  } catch (e) {
    console.warn('Dosya paylaşılamadı', e);
    host.notify({ title: t('Dosya hazırlanamadı'), body: t('Dosya oluşturulamadı ya da paylaşılamadı. Biraz sonra yeniden dene.'), icon: 'bell' });
    return false;
  }
}

const MIME_BY_EXT: Record<string, string> = { pdf: 'application/pdf', jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp', gif: 'image/gif', mp4: 'video/mp4', mov: 'video/quicktime', m4v: 'video/x-m4v', webm: 'video/webm', xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', csv: 'text/csv', txt: 'text/plain', zip: 'application/zip' };

/** Telefon: adresteki dosyayı önbelleğe indirir ve paylaşım penceresini açar (Dosyalara kaydet, WhatsApp, e-posta…). Dönen: açıldı mı (false: tarayıcıda açılır). */
async function downloadNativeUrl(url: string, name: string): Promise<boolean> {
  if (Platform.OS === 'web') return false;
  try {
    const [{ File, Paths }, Sharing] = await Promise.all([import('expo-file-system'), import('expo-sharing')]);
    if (!(await Sharing.isAvailableAsync())) return false;
    const safe = name.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').slice(0, 120) || 'dosya';
    const dest = new File(Paths.cache, safe);
    if (dest.exists) dest.delete();
    let file = dest;
    try { file = await File.downloadFileAsync(url, dest); }
    catch (e) {
      // Doğrudan indirme olmadı: baytlar alınıp dosyaya yazılır (yine tarayıcı açılmaz, Supabase adresi kullanıcıya görünmez).
      const res = await fetch(url);
      if (!res.ok) throw new Error('indirme ' + res.status);
      if (dest.exists) dest.delete();
      dest.create({ overwrite: true });
      await dest.write(new Uint8Array(await res.arrayBuffer()));
      file = dest;
    }
    const mime = MIME_BY_EXT[(safe.split('.').pop() || '').toLowerCase()] || 'application/octet-stream';
    await Sharing.shareAsync(file.uri, { mimeType: mime, UTI: UTI[mime], dialogTitle: safe });
    return true;
  } catch (e) {
    console.warn('Dosya indirilemedi', e);
    return false;
  }
}

export function OverlayProvider({ children, renderSheet }: { children: ReactNode; renderSheet: (name: string, params: any, close: () => void) => ReactNode }) {
  const c = useColors();
  const router = useRouter();
  const { width, height } = useWindowDimensions();
  const [toasts, setToasts] = useState<Toast[]>([]);
  const [confirm, setConfirm] = useState<Confirm | null>(null);
  const [sheet, setSheet] = useState<SheetState>(null);
  // Açılış/kapanış animasyonu: sayfa içeriği kapanış bitene kadar `shown`da kalır; sayfa değişince (açıkken başka sayfaya geçiş) yeniden oynamaz.
  const [shown, setShown] = useState<SheetState>(null);
  const slide = useRef(new RNAnimated.Value(0)).current;
  const [kb, setKb] = useState(0);   // iPhone klavye yüksekliği
  useEffect(() => {
    if (sheet) {
      if (!shown) { slide.setValue(0); setShown(sheet); } else if (shown !== sheet) setShown(sheet);
      return undefined;
    }
    if (!shown) return undefined;
    const run = RNAnimated.timing(slide, { toValue: 0, duration: 220, easing: Easing.in(Easing.cubic), useNativeDriver: true });
    run.start(({ finished }) => { if (finished) setShown(null); });
    return () => run.stop();
  }, [sheet, shown, slide]);
  useEffect(() => {
    if (!sheet || !shown) return undefined;
    const run = RNAnimated.timing(slide, { toValue: 1, duration: 460, easing: Easing.out(Easing.cubic), useNativeDriver: true });
    run.start();
    return () => run.stop();
  }, [!!sheet && !!shown, slide]);   // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    if (Platform.OS !== 'ios') return undefined;
    const show = Keyboard.addListener('keyboardWillShow', (e) => setKb(e.endCoordinates?.height || 0));
    const hide = Keyboard.addListener('keyboardWillHide', () => setKb(0));
    return () => { show.remove(); hide.remove(); };
  }, []);
  const [cel, setCel] = useState<{ id: number; title: string } | null>(null);
  const seq = useRef(0);

  const dismiss = useCallback((id: number) => setToasts((l) => l.filter((x) => x.id !== id)), []);
  const open = useCallback((name: string, params: any = {}) => setSheet({ name, params }), []);
  const close = useCallback(() => setSheet(null), []);

  useEffect(() => {
    host.notify = (n: any) => {
      const id = ++seq.current;
      setToasts((l) => [...l.slice(-2), { id, ...n }]);
      setTimeout(() => dismiss(id), n.actions ? 12000 : 6000);
    };
    host.ask = (o: any) => new Promise<boolean>((resolve) => setConfirm({ ...o, resolve }));
    host.go = (path: string) => router.push(path as any);
    host.openSheet = (name: string, params: any) => open(name, params);
    host.closeSheet = close;
    host.celebrate = (o: any) => {
      const id = ++seq.current;
      setCel({ id, title: o?.title || '' });
      setTimeout(() => setCel((x) => (x && x.id === id ? null : x)), 2300);
    };
    host.haptic = () => { import('expo-haptics').then((H) => H.impactAsync(H.ImpactFeedbackStyle.Light)).catch(() => {}); };
    host.openUrl = (u: string) => { Linking.openURL(u).catch(() => {}); };
    host.saveUrl = (url: string, name: string) => downloadNativeUrl(url, name);
    host.saveFile = async (name: string, text: string | Uint8Array, type: string) => {
      if (Platform.OS === 'web') {
        const blob = new Blob([text as BlobPart], { type });
        const a = document.createElement('a');
        a.href = URL.createObjectURL(blob); a.download = name;
        document.body.appendChild(a); a.click(); a.remove();
        setTimeout(() => URL.revokeObjectURL(a.href), 2000);
        return true;
      }
      // Telefon: metin paylaşım penceresiyle mesaj olarak, ikili dosya (Excel .xlsx) gerçek dosya olarak paylaşılır.
      if (typeof text === 'string') { try { await Share.share({ message: text, title: name }); } catch {} return true; }
      return shareNativeFile(name, text, type);
    };
    // Panelden çıkınca (ör. yönetici paneline geçiş) kapanmış pencereye sorulmasın: yanıt hiç gelmez, düğme ölü kalır.
    return () => { host.ask = fallbackAsk; };
  }, [router, open, close, dismiss]);

  const value = useMemo(() => ({ sheet, open, close }), [sheet, open, close]);
  const wide = width >= 720;

  return (
    <Ctx.Provider value={value}>
      {children}

      <Modal visible={!!shown} transparent animationType="none" onRequestClose={() => { if (!nestedModalOpen()) close(); }} statusBarTranslucent>
        {/* Alt sayfa aşağıdan yavaşça yükselir, kapanırken aşağı iner (iPhone'da Modal içinde Reanimated giriş animasyonu oynamıyor, sayfa bir anda beliriyordu).
            iPhone: klavye açılınca sayfa klavyenin üstüne çıkar; yükseklik klavye olaylarından okunur (autoFocus, KeyboardAvoidingView'dan önce davranıp sayfayı klavyenin altında bırakıyordu). */}
        <View style={{ flex: 1, paddingBottom: kb }}>
        <RNAnimated.View style={{ flex: 1, opacity: slide, backgroundColor: 'rgba(20,19,17,0.5)', justifyContent: wide ? 'center' : 'flex-end', alignItems: 'center' }}>
          <Pressable accessibilityLabel={t('Kapat')} onPress={close} style={{ position: 'absolute', top: 0, bottom: 0, left: 0, right: 0 }} />
        </RNAnimated.View>
        <View pointerEvents="box-none" style={{ position: 'absolute', top: 0, bottom: kb, left: 0, right: 0, justifyContent: wide ? 'center' : 'flex-end', alignItems: 'center' }}>
          {shown && (
            <RNAnimated.View
              style={{ width: '100%', maxWidth: 560, maxHeight: '92%', backgroundColor: c.bg, borderTopLeftRadius: 28, borderTopRightRadius: 28, borderBottomLeftRadius: wide ? 28 : 0, borderBottomRightRadius: wide ? 28 : 0, overflow: 'hidden',
                opacity: wide ? slide : 1, transform: [{ translateY: slide.interpolate({ inputRange: [0, 1], outputRange: [wide ? 40 : height, 0] }) }] }}>
              {/* Kapat: sol üstte (kullanıcı tercihi); aşağıda bağımsız bir düğme aramak gerekmez. */}
              <View style={{ height: 58, alignItems: 'center', paddingTop: 10 }}>
                <View style={{ width: 40, height: 4, borderRadius: 2, backgroundColor: c.line }} />
                {/* Konum dış kapta verilir: PressScale konum stillerini iç katmana atar ve düğme ortada kalırdı. Düğme: ✕ ve "Kapat" yazısı (en az 44 px yüksek). */}
                <View style={{ position: 'absolute', top: 10, left: 14, height: 44, justifyContent: 'center' }}>
                  <PressScale onPress={close} accessibilityRole="button" accessibilityLabel={t('Kapat')} scaleTo={0.94}
                    style={{ flexDirection: 'row', alignItems: 'center', gap: 8, height: 40, paddingLeft: 12, paddingRight: 16, borderRadius: 20, backgroundColor: c.surface2 }}>
                    <Text v="small" color={c.ink} style={{ fontFamily: fonts.bodyXBold, fontSize: 14, lineHeight: 16 }}>✕</Text>
                    <Text v="small" color={c.ink} style={{ fontFamily: fonts.bodyBold }}>{t('Kapat')}</Text>
                  </PressScale>
                </View>
              </View>
              <ScrollView keyboardShouldPersistTaps="handled" contentContainerStyle={{ padding: 20, paddingTop: 4, paddingBottom: 36, gap: 14 }}>
                {renderSheet(shown.name, shown.params, close)}
              </ScrollView>
            </RNAnimated.View>
          )}
        </View>
        <ToastLayer toasts={toasts} dismiss={dismiss} inModal />
        {cel && <CelebrateBurst key={cel.id} title={cel.title} />}
        <ConfirmLayer confirm={confirm} done={(v) => { confirm?.resolve(v); setConfirm(null); }} />
        </View>
      </Modal>

      {!shown && <ToastLayer toasts={toasts} dismiss={dismiss} />}
      {!shown && cel && <CelebrateBurst key={cel.id} title={cel.title} />}
      {!shown && <ConfirmLayer confirm={confirm} done={(v) => { confirm?.resolve(v); setConfirm(null); }} />}
    </Ctx.Provider>
  );
}

function ToastLayer({ toasts, dismiss, inModal }: { toasts: Toast[]; dismiss: (id: number) => void; inModal?: boolean }) {
  const c = useColors();
  const insets = useInsets();      // bildirim durum çubuğunun / Dynamic Island'ın altından başlar
  if (!toasts.length) return null;
  return (
    <View pointerEvents="box-none" style={{ position: 'absolute', top: 12 + insets.top, left: 12, right: 12, alignItems: 'center', gap: 8, zIndex: 100 }}>
      {toasts.map((n) => (
        <Animated.View key={n.id} entering={FadeInUp.springify().damping(20)} exiting={FadeOut} accessibilityRole="alert"
          style={{ width: '100%', maxWidth: 460, flexDirection: 'row', gap: 12, backgroundColor: c.surface, borderRadius: radius.lg, padding: 14, borderWidth: 1, borderColor: c.line, boxShadow: shadows.lift }}>
          <View style={{ width: 38, height: 38, borderRadius: 12, backgroundColor: c.accent, alignItems: 'center', justifyContent: 'center' }}>
            <Icon name={n.icon || 'bell'} size={19} color={c.accentInk} />
          </View>
          <View style={{ flex: 1, gap: 2 }}>
            <Text v="small" style={{ fontFamily: fonts.bodyXBold }}>{n.title}</Text>
            <Text v="small" muted>{n.body}</Text>
            {n.actions && (
              <View style={{ flexDirection: 'row', gap: 8, marginTop: 8, flexWrap: 'wrap' }}>
                {n.actions.map((a, i) => <Button key={i} kind={i === 0 ? 'primary' : 'ghost'} title={a.label} onPress={() => { a.run(); dismiss(n.id); }} style={{ minHeight: 38 }} />)}
              </View>
            )}
          </View>
          <Pressable onPress={() => dismiss(n.id)} accessibilityLabel={t('Bildirimi kapat')} hitSlop={10}><Icon name="x" size={18} /></Pressable>
        </Animated.View>
      ))}
    </View>
  );
}

function ConfirmLayer({ confirm, done }: { confirm: Confirm | null; done: (v: boolean) => void }) {
  const c = useColors();
  if (!confirm) return null;
  return (
    <Modal visible transparent animationType="fade" onRequestClose={() => done(false)}>
      <View style={{ flex: 1, backgroundColor: 'rgba(20,19,17,0.55)', alignItems: 'center', justifyContent: 'center', padding: 20 }}>
        <View accessibilityRole="alert" style={{ width: '100%', maxWidth: 400, backgroundColor: c.bg, borderRadius: radius.xl, padding: 24, gap: 10 }}>
          <Text v="h2">{confirm.title}</Text>
          {confirm.body ? <Text v="body" muted>{confirm.body}</Text> : null}
          <View style={{ flexDirection: 'row', gap: 10, marginTop: 10 }}>
            {confirm.alone ? null : <Button kind="ghost" title={t('Vazgeç')} onPress={() => done(false)} style={{ flex: 1 }} />}
            <Pressable onPress={() => done(true)} accessibilityRole="button" style={{ flex: 1, minHeight: 52, borderRadius: radius.pill, backgroundColor: confirm.danger ? c.badInk : c.accent, alignItems: 'center', justifyContent: 'center' }}>
              <Text v="small" color={confirm.danger ? '#fff' : c.accentInk} style={{ fontFamily: fonts.bodyXBold, fontSize: 15 }}>{confirm.ok || t('Tamam')}</Text>
            </Pressable>
          </View>
        </View>
      </View>
    </Modal>
  );
}
