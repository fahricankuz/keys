/* Takvimden tarih seçimi (yerel modül yok; OTA ile gider). Web (masaüstü ve telefon tarayıcısı) ve uygulama AYNI takvimi kullanır:
   alana dokununca ay takvimi açılır; önceki / sonraki ay ve yıl, "Bugün" ve (isteğe bağlı alanda) "Temizle". Eskiden webde tarayıcının
   kendi tarih seçicisi (<input type=date>) vardı: her tarayıcıda farklı görünüyor, uygulamadakiyle uyuşmuyordu.
   Klavye: Tab ile günlere gidilir, Enter/Boşluk seçer, Esc kapatır (Modal'ın geri düğmesi). Değer her zaman "YYYY-AA-GG" ya da boş. */
import { useEffect, useState } from 'react';
import { Modal, Pressable, View } from 'react-native';
import { t, locale } from '../domain/i18n';
import { Button, PressScale, Text } from '../ui/kit';
import { fonts, radius, useColors } from '../ui/theme';
import { Icon } from './blocks';
import { holdNestedModal } from './modal-guard';

const pad = (n: number) => String(n).padStart(2, '0');
const isoOf = (y: number, m: number, d: number) => `${y}-${pad(m + 1)}-${pad(d)}`;
const valid = (s?: string | null) => !!s && /^\d{4}-\d{2}-\d{2}$/.test(s);
const todayIso = () => { const d = new Date(); return isoOf(d.getFullYear(), d.getMonth(), d.getDate()); };

/** "YYYY-AA-GG" → ekranda gösterilen tarih (Türkçede 5 Ocak 2027). */
export function showDate(s?: string | null) {
  if (!valid(s)) return '';
  const [y, m, d] = String(s).split('-').map(Number);
  return new Date(y, m - 1, d, 12).toLocaleDateString(locale(), { day: 'numeric', month: 'long', year: 'numeric' });
}

function Calendar({ value, min, max, onPick }: { value?: string; min?: string; max?: string; onPick: (iso: string) => void }) {
  const c = useColors();
  const start = valid(value) ? value! : valid(max) && todayIso() > max! ? max! : todayIso();
  const [ym, setYm] = useState<[number, number]>([Number(start.slice(0, 4)), Number(start.slice(5, 7)) - 1]);
  const [y, m] = ym;
  const first = new Date(y, m, 1, 12);
  const lead = (first.getDay() + 6) % 7;                  // Pazartesi ilk gün
  const days = new Date(y, m + 1, 0, 12).getDate();
  const cells: (number | null)[] = [...Array(lead).fill(null), ...Array.from({ length: days }, (_, i) => i + 1)];
  while (cells.length % 7) cells.push(null);
  const shift = (dm: number) => { const d = new Date(y, m + dm, 1, 12); setYm([d.getFullYear(), d.getMonth()]); };
  const weekdays = Array.from({ length: 7 }, (_, i) => new Date(2024, 0, 1 + i, 12).toLocaleDateString(locale(), { weekday: 'short' }));
  const title = first.toLocaleDateString(locale(), { month: 'long', year: 'numeric' });
  const nav = (label: string, onPress: () => void, txt: string) => (
    <PressScale onPress={onPress} accessibilityRole="button" accessibilityLabel={label} scaleTo={0.9}
      style={{ minWidth: 40, height: 40, borderRadius: 20, alignItems: 'center', justifyContent: 'center', backgroundColor: c.surface2 }}>
      <Text v="body" style={{ fontFamily: fonts.bodyXBold }}>{txt}</Text>
    </PressScale>
  );
  return (
    <View style={{ gap: 10 }}>
      <View style={{ flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 6 }}>
        {nav(t('Önceki yıl'), () => shift(-12), '«')}
        {nav(t('Önceki ay'), () => shift(-1), '‹')}
        <Text v="body" style={{ flex: 1, textAlign: 'center', fontFamily: fonts.bodyXBold, textTransform: 'capitalize' }} accessibilityRole="header">{title}</Text>
        {nav(t('Sonraki ay'), () => shift(1), '›')}
        {nav(t('Sonraki yıl'), () => shift(12), '»')}
      </View>
      <View style={{ flexDirection: 'row' }}>
        {weekdays.map((w) => <Text key={w} v="small" muted style={{ flex: 1, textAlign: 'center' }}>{w}</Text>)}
      </View>
      <View style={{ flexDirection: 'row', flexWrap: 'wrap' }}>
        {cells.map((d, i) => {
          if (!d) return <View key={'b' + i} style={{ width: `${100 / 7}%`, height: 44 }} />;
          const iso = isoOf(y, m, d);
          const off = (valid(min) && iso < min!) || (valid(max) && iso > max!);
          const on = iso === value, today = iso === todayIso();
          return (
            <Pressable key={iso} disabled={off} onPress={() => onPick(iso)} accessibilityRole="button" accessibilityLabel={showDate(iso)}
              accessibilityState={{ selected: on, disabled: off }} style={{ width: `${100 / 7}%`, height: 44, alignItems: 'center', justifyContent: 'center' }}>
              <View style={{ width: 40, height: 40, borderRadius: 20, alignItems: 'center', justifyContent: 'center',
                backgroundColor: on ? c.accent : 'transparent', borderWidth: today && !on ? 1 : 0, borderColor: c.accent }}>
                <Text v="body" color={on ? c.accentInk : off ? c.line : c.ink} style={{ fontFamily: on ? fonts.bodyXBold : fonts.body }}>{d}</Text>
              </View>
            </Pressable>
          );
        })}
      </View>
    </View>
  );
}

/** Tarih alanı: etiket, seçili tarih ve dokununca takvim. value / onChange "YYYY-AA-GG" (boş: ""). */
export function DateInput({ label, value, onChange, min, max, optional, hint }: {
  label: string; value?: string | null; onChange: (iso: string) => void; min?: string; max?: string; optional?: boolean; hint?: string;
}) {
  const c = useColors();
  const [open, setOpen] = useState(false);
  const v = valid(value) ? String(value) : '';
  // Takvim açıkken Esc yalnız takvimi kapatır (altındaki alt sayfa açık kalır).
  // react-native-web iç pencerenin Esc'ini dinlemiyor (alttaki sayfa dinliyor); bu yüzden Esc'i takvim kendisi dinler. Dinleyici, alt sayfanınkinden
  // sonra eklenir; sayı alt sayfa dinleyicisi çalışırken hâlâ sıfırdan büyüktür (modal-guard.ts), böylece yalnız takvim kapanır.
  useEffect(() => {
    if (!open) return undefined;
    const release = holdNestedModal();
    const onKey = (e: any) => { if (e.key === 'Escape') setOpen(false); };
    if (typeof document !== 'undefined') document.addEventListener('keyup', onKey);
    return () => { if (typeof document !== 'undefined') document.removeEventListener('keyup', onKey); release(); };
  }, [open]);
  const pick = (iso: string) => { onChange(iso); setOpen(false); };
  return (
    <View style={{ gap: 8 }}>
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{label}</Text>
      <PressScale onPress={() => setOpen(true)} accessibilityRole="button" accessibilityLabel={label + ': ' + (v ? showDate(v) : t('Tarih seç'))} scaleTo={0.99}
        style={{ minHeight: 50, borderRadius: radius.md, paddingHorizontal: 16, flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between',
          backgroundColor: c.surface, borderWidth: 1.5, borderColor: c.line }}>
        <Text v="body" color={v ? c.ink : c.muted}>{v ? showDate(v) : t('Tarih seç')}</Text>
        <Icon name="calendar" size={20} color={c.muted} />
      </PressScale>
      {hint ? <Text v="small" muted>{hint}</Text> : null}
      <Modal visible={open} transparent animationType="fade" onRequestClose={() => setOpen(false)} statusBarTranslucent>
        <View style={{ flex: 1, backgroundColor: 'rgba(20,19,17,0.55)', alignItems: 'center', justifyContent: 'center', padding: 16 }}>
          <Pressable accessibilityLabel={t('Kapat')} onPress={() => setOpen(false)} style={{ position: 'absolute', top: 0, bottom: 0, left: 0, right: 0 }} />
          <View accessibilityViewIsModal style={{ width: '100%', maxWidth: 380, backgroundColor: c.surface, borderRadius: 24, padding: 16, gap: 12 }}>
            <Text v="small" muted>{label}</Text>
            <Calendar value={v} min={min} max={max} onPick={pick} />
            <View style={{ flexDirection: 'row', gap: 8, flexWrap: 'wrap' }}>
              {(!valid(min) || todayIso() >= min!) && (!valid(max) || todayIso() <= max!) ? <Button kind="ghost" title={t('Bugün')} onPress={() => pick(todayIso())} /> : null}
              {optional && v ? <Button kind="ghost" title={t('Temizle')} onPress={() => pick('')} /> : null}
              <View style={{ flex: 1 }} />
              <Button kind="quiet" title={t('Vazgeç')} onPress={() => setOpen(false)} />
            </View>
          </View>
        </View>
      </Modal>
    </View>
  );
}
