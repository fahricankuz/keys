/* Ödeme günü alanı: 1–31 yazılır ya da "Ayın son günü" seçilir (31). Gün o ayda yoksa vade ayın son günüdür (domain/util.js dueIn,
   sunucuda public.due_in). Boş bırakılabilen alanda boşken kullanılacak gün (fallback) altta yazar. */
import { View } from 'react-native';
import { t } from '../domain/i18n';
import { LAST_DAY, dueDayText } from '../domain/util';
import { MoneyField } from './forms';
import { Pill } from './org';

/** Alanın altındaki not: 29–31 için kısa ay, boş alan için kullanılacak gün. */
export function dueDayHint(value: any, fallback?: number | null): string | undefined {
  if (value === '' || value == null) return fallback ? t('Boş bırakırsan: {d}', { d: dueDayText(fallback, true) }) : undefined;
  const n = Number(value);
  if (n === LAST_DAY) return t('Her ayın son günü (Şubat’ta 28 ya da 29).');
  if (n >= 29 && n < LAST_DAY) return t('Bu gün olmayan aylarda ayın son günü.');
  return undefined;
}

export function DueDayField({ label, value, onChange, fallback, error, placeholder }: {
  label: string; value: string; onChange: (v: string) => void; fallback?: number | null; error?: string | null; placeholder?: string;
}) {
  const last = Number(value) === LAST_DAY;
  return (
    <View style={{ gap: 8 }}>
      <MoneyField label={label} value={value} decimals={0} placeholder={placeholder} hint={dueDayHint(value, fallback)} error={error}
        onChange={(x) => onChange(x.slice(0, 2))} />
      <View style={{ flexDirection: 'row' }}>
        <Pill label={t('Ayın son günü')} on={last} onPress={() => onChange(last ? '' : String(LAST_DAY))} />
      </View>
    </View>
  );
}
