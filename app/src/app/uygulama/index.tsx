import { useEffect } from 'react';
import { Redirect, useLocalSearchParams } from 'expo-router';
import { askPayOpen } from '../../domain/corp-pay';
import { ui } from '../../domain/state';
import { Portfolio, TenantPanel } from '../../app-ui/screens';
import { useStore } from '../../app-ui/hooks';
import { currentPortfolioOrg, ResidentSiteScreen } from '../../app-ui/site';
import { siteResidentOnly } from '../../domain/site';

/** Panel. Site, AVM, depo ya da GYO yöneticisi doğrudan kurumunun paneline gider; kendi mülkleri ya da evi
    "Mülklerim" / "Evim" menüsünden (?mulk=1) açılır. */
export default function Home() {
  useStore();
  const { mulk, odeme } = useLocalSearchParams<{ mulk?: string; odeme?: string }>();
  // Ödeme isteği bildirimi (/uygulama?odeme=…): kurum paneline yönlendirme parametreyi düşürse de "Ödeme bekliyor" penceresi açılır.
  useEffect(() => { if (odeme) askPayOpen(String(odeme)); }, [odeme]);
  if (currentPortfolioOrg() && !mulk) return <Redirect href="/uygulama/site" />;
  if (siteResidentOnly()) return <ResidentSiteScreen part="home" />;
  return ui.role === 'tenant' ? <TenantPanel /> : <Portfolio />;
}
