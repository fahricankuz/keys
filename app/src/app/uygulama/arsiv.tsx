import { useLocalSearchParams } from 'expo-router';
import { t } from '../../domain/i18n';
import { Page } from '../../app-ui/screens';
import { ArchiveScreen } from '../../app-ui/tenancy';

/** Eski kiracılıklarım ve tek bir dönemin salt okunur arşivi (?t=kiracılık, ?s=site dönemi). */
export default function Arsiv() {
  const { t: tid, s: sid } = useLocalSearchParams<{ t?: string; s?: string }>();
  return (
    <Page title={tid || sid ? t('Arşiv') : t('Eski kiracılıklarım')} back={tid || sid ? '/uygulama/arsiv' : '/uygulama'}>
      <ArchiveScreen tid={tid ? String(tid) : undefined} sid={sid ? String(sid) : undefined} />
    </Page>
  );
}
