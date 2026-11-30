/* Ücretsiz araç: depozito iade hesaplayıcı (Aşama 3). Uygulamadaki çıkış süreciyle aynı kural (domain/deposit.js):
   kira adedi yöntemi (girişte kaç kira verildiyse çıkışta güncel kiranın o katı) ya da sözleşmede "aynen iade" maddesi varsa alınan
   tutar; banka faizi eklenir, kesintiler düşülür; 3 aylık kira sınırı (TBK 342) uyarısı. Bilgilendirme amaçlıdır. */
import { useState } from 'react';
import { Text as RNText, TextInput, View } from 'react-native';
import { useRouter } from 'expo-router';
import { t, getLang } from '../domain/i18n';
import { depositRefund } from '../domain/deposit';
import { Button, Container, PressScale, Text } from '../ui/kit';
import { fonts, radius, shadows, useBreakpoint, useColors } from '../ui/theme';
import { Icon, Seg } from '../app-ui/blocks';
import { Reveal } from '../ui/Reveal';
import SitePage from '../site/SitePage';
import { Display } from '../site/Landing';
import { BrandBand, Headline } from '../site/SegmentParts';

const en = () => getLang() === 'en';
const SEP = () => (en() ? { group: ',', loc: 'en-US' } : { group: '.', loc: 'tr-TR' });
const num = (s: string) => { const v = s.split(SEP().group).join('').trim(); return v === '' ? NaN : Number(v); };
const fmtAmount = (raw: string) => raw.replace(/\D/g, '').replace(/^0+(?=\d)/, '').replace(/\B(?=(\d{3})+(?!\d))/g, SEP().group);
const tl = (n: number) => '₺' + Math.round(n).toLocaleString(SEP().loc);
/** Alanlar boşken sonuç kutusu örnek değerlerle dolu görünür. */
const EX = { deposit: 60000, rentStart: 30000, rentNow: 45000 };

const FAQ: [string, string][] = [
  ['Depozito en fazla ne kadar olabilir?', 'Konut ve çatılı işyeri kiralarında depozito (güvence) en fazla 3 aylık kira bedeli kadar olabilir (TBK 342). Aşan kısım için anlaşma geçersizdir ve kiracı fazlasının iadesini isteyebilir.'],
  ['Depozito güncel kira üzerinden mi iade edilir?', 'Yargıtay 6. Hukuk Dairesi’nin 2014/2287 E., 2014/4118 K. sayılı kararında, girişte depozitonun kiraya oranı bulunup sözleşmenin sona erdiği tarihteki kiraya uygulanması gerektiği kabul edildi. Uygulamada "kaç kira verildiyse çıkışta güncel kiranın o katı" olarak bilinir.'],
  ['Hangi durumda alınan tutar aynen iade edilir?', 'Sözleşmede depozitonun aynen iade edileceği ya da verilen depozitodan fazlasının istenemeyeceği açıkça yazıyorsa güncelleme yapılmaz (Yargıtay 3. HD, 2021/5500 E., 2021/10204 K.).'],
  ['Depozito bankaya yatırılmak zorunda mı?', 'TBK 342’ye göre para olarak verilen depozito, kiraya verenin onayı olmadan çekilemeyecek şekilde kiracı adına vadeli bir tasarruf hesabına yatırılır. Bu durumda faiziyle birlikte iade edilir.'],
  ['Hangi kesintiler yapılabilir?', 'Ödenmemiş kira ve aidat ile olağan kullanımı aşan hasarlar için kesinti yapılabilir. Olağan kullanımdan kaynaklanan yıpranma (eskiyen boya, normal aşınma) için kesinti yapılamaz. Kesintiler giriş tutanağıyla karşılaştırılarak belgelenmelidir.']
];

function Input({ label, value, onChange, placeholder, hint }: { label: string; value: string; onChange: (v: string) => void; placeholder?: string; hint?: string }) {
  const c = useColors();
  const [focus, setFocus] = useState(false);
  return (
    <View style={{ gap: 8, flexGrow: 1, flexBasis: 180 }}>
      <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{label}</Text>
      <TextInput value={value} onChangeText={onChange} placeholder={placeholder} placeholderTextColor={c.muted} inputMode="numeric" keyboardType="number-pad"
        accessibilityLabel={label} onFocus={() => setFocus(true)} onBlur={() => setFocus(false)}
        style={[{ minHeight: 56, borderRadius: radius.md, paddingHorizontal: 18, backgroundColor: c.bg, color: c.ink, borderWidth: 1.5, borderColor: focus ? c.accent : c.line,
          fontFamily: fonts.bodyBold, fontSize: 19 }, { outlineStyle: 'none' } as any]} />
      {hint ? <Text v="small" muted style={{ fontSize: 13 }}>{hint}</Text> : null}
    </View>
  );
}

export default function DepozitoHesaplama() {
  const c = useColors();
  const router = useRouter();
  const { phone, desktop } = useBreakpoint();
  const [deposit, setDeposit] = useState('');
  const [rentStart, setRentStart] = useState('');
  const [rentNow, setRentNow] = useState('');
  const [interest, setInterest] = useState('');
  const [cuts, setCuts] = useState('');
  const [method, setMethod] = useState<'oran' | 'aynen'>('oran');
  const [open, setOpen] = useState<number | null>(0);
  const sample = isNaN(num(deposit)) || isNaN(num(rentStart));
  const d = isNaN(num(deposit)) ? EX.deposit : num(deposit);
  const rs = isNaN(num(rentStart)) ? EX.rentStart : num(rentStart);
  const rn = isNaN(num(rentNow)) ? (sample ? EX.rentNow : rs) : num(rentNow);
  const r = depositRefund({ deposit: d, rentStart: rs, rentNow: rn, method, interest: num(interest) || 0, deductions: num(cuts) || 0 });
  const months = r.months != null ? String(r.months).replace('.', en() ? '.' : ',') : '—';

  return (
    <SitePage>
      <Container style={{ paddingTop: phone ? 32 : 80, flexDirection: desktop ? 'row' : 'column', gap: phone ? 28 : 56, alignItems: desktop ? 'center' : 'stretch' }}>
        <Reveal style={{ flex: desktop ? 1 : undefined, gap: phone ? 12 : 18 }}>
          <Text v="label" color={c.accentText} style={{ fontSize: 13, letterSpacing: 0.4 }}>{t('Ücretsiz araç')}</Text>
          <Headline parts={[t('Depozito iade'), t('hesaplama'), t('kira adedine göre')]} size={phone ? 34 : 60} />
          <Text v="body" muted style={{ fontSize: phone ? 16 : 20, lineHeight: phone ? 24 : 30, maxWidth: 560 }}>
            {t('Çıkışta iade edilecek depozitoyu hesapla: girişte kaç kira verildiyse çıkışta güncel kiranın o katı. Banka faizi ve kesintiler dahil.')}
          </Text>
          <View style={{ gap: 8, marginTop: 4 }}>
            {[t('Kira adedi ya da aynen iade'), t('3 aylık kira sınırını kontrol eder'), t('Kesinti ve faizi hesaba katar')].map((x) => (
              <View key={x} style={{ flexDirection: 'row', gap: 10, alignItems: 'center' }}>
                <View style={{ width: 24, height: 24, borderRadius: 12, backgroundColor: c.okBg, alignItems: 'center', justifyContent: 'center' }}><Icon name="check" size={14} color={c.okInk} /></View>
                <Text v="body" style={{ fontSize: 16 }}>{x}</Text>
              </View>
            ))}
          </View>
        </Reveal>

        <Reveal delay={100} style={{ flex: desktop ? 1 : undefined }}>
          <View accessibilityRole="form" aria-label={t('Depozito iade hesaplayıcı')}
            style={{ backgroundColor: c.surface, borderRadius: phone ? 26 : 34, borderWidth: 1, borderColor: c.line, padding: phone ? 20 : 30, gap: 16, boxShadow: shadows.lift } as any}>
            <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 12 }}>
              <Input label={t('Verilen depozito (₺)')} value={deposit} placeholder={fmtAmount(String(EX.deposit))} onChange={(v) => setDeposit(fmtAmount(v))} />
              <Input label={t('Girişteki aylık kira (₺)')} value={rentStart} placeholder={fmtAmount(String(EX.rentStart))} onChange={(v) => setRentStart(fmtAmount(v))} />
            </View>
            <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 12 }}>
              <Input label={t('Çıkıştaki aylık kira (₺)')} value={rentNow} placeholder={fmtAmount(String(EX.rentNow))} onChange={(v) => setRentNow(fmtAmount(v))} />
            </View>
            <View style={{ gap: 8 }}>
              <Text v="small" style={{ fontFamily: fonts.bodyBold }}>{t('İade yöntemi')}</Text>
              <Seg value={method} onChange={(v) => setMethod(v as any)} options={[['oran', t('Kira adedi (güncel kira)')], ['aynen', t('Alınan tutar (aynen)')]]} />
              <Text v="small" muted style={{ fontSize: 13 }}>{method === 'oran' ? t('Varsayılan: Yargıtay uygulaması.') : t('Sözleşmede "aynen iade" maddesi varsa.')}</Text>
            </View>
            <View style={{ flexDirection: 'row', flexWrap: 'wrap', gap: 12 }}>
              <Input label={t('Banka faizi (₺)')} value={interest} placeholder={t('isteğe bağlı')} onChange={(v) => setInterest(fmtAmount(v))} />
              <Input label={t('Kesintiler (₺)')} value={cuts} placeholder={t('isteğe bağlı')} onChange={(v) => setCuts(fmtAmount(v))} />
            </View>
            <View accessibilityLiveRegion="polite" style={{ backgroundColor: c.lemon, borderRadius: 22, padding: phone ? 18 : 22, gap: 4 }}>
              <Text v="small" color="#1D1A19" style={{ fontFamily: fonts.bodyBold }}>{t('İade edilecek depozito')}</Text>
              <RNText style={{ fontFamily: fonts.siteBold, fontSize: phone ? 38 : 50, lineHeight: phone ? 42 : 54, letterSpacing: -1.5, color: '#1D1A19' }}>{tl(r.refund)}</RNText>
              <Text v="small" color="#3B2A00">{r.method === 'oran' ? t('{m} kira × {k} = {b}', { m: months, k: tl(rn), b: tl(r.base) }) : t('Alınan tutar: {b}', { b: tl(r.base) })}
                {r.interest ? ' · ' + t('faiz +{x}', { x: tl(r.interest) }) : ''}{r.deducted ? ' · ' + t('kesinti −{x}', { x: tl(r.deducted) }) : ''}</Text>
              {r.extra ? <Text v="small" color="#3B2A00">{t('Kesintiler depozitoyu {x} aşıyor; bu tutar kiracıdan ayrıca istenebilir.', { x: tl(r.extra) })}</Text> : null}
              {r.overCap ? <Text v="small" color="#8A1C1C" style={{ fontFamily: fonts.bodyBold }}>{t('Depozito 3 aylık kirayı ({c}) aşıyor; kanuna göre en fazla 3 aylık kira alınabilir.', { c: tl(r.capAmount || 0) })}</Text> : null}
              {sample ? <Text v="small" color="#3B2A00" style={{ opacity: 0.8 }}>{t('Örnek hesap: kendi tutarlarını girince güncellenir.')}</Text> : null}
            </View>
          </View>
        </Reveal>
      </Container>

      <Container style={{ paddingTop: phone ? 56 : 120, maxWidth: 820, gap: 14 }}>
        <Display level={2} size={phone ? 24 : 40}>{t('Depozito iadesi nasıl hesaplanır?')}</Display>
        <Text v="body" style={{ fontSize: phone ? 16 : 18, lineHeight: phone ? 25 : 29 }}>{t('Türkiye’de depozito çoğunlukla "kira adedi" olarak verilir: örneğin 2 kira. Yargıtay uygulamasına göre çıkışta, girişteki oran sözleşmenin bittiği tarihteki kiraya uygulanır; yani kiracı güncel kiranın aynı katını geri alır.')}</Text>
        <View style={{ backgroundColor: c.surface, borderRadius: 20, borderWidth: 1, borderColor: c.line, borderLeftWidth: 4, borderLeftColor: c.accent, padding: 18 }}>
          <Text v="body" style={{ fontFamily: fonts.bodyXBold, fontSize: phone ? 16 : 19 }}>{t('İade = (Depozito ÷ Girişteki kira) × Çıkıştaki kira + Banka faizi − Kesintiler')}</Text>
        </View>
        <Text v="body" style={{ fontSize: phone ? 16 : 18, lineHeight: phone ? 25 : 29 }}>{t('Örnek: 30.000 ₺ kirayla girişte 60.000 ₺ (2 kira) verildi. Çıkışta kira 45.000 ₺ ise iade 2 × 45.000 = 90.000 ₺ olur. Sözleşmede "aynen iade" maddesi varsa 60.000 ₺ iade edilir.')}</Text>
      </Container>

      <Container style={{ paddingTop: phone ? 40 : 80, maxWidth: 820, gap: 10 }}>
        <Display level={2} size={phone ? 24 : 40}>{t('Sık sorulanlar')}</Display>
        {FAQ.map(([q, a], i) => (
          <PressScale key={q} onPress={() => setOpen(open === i ? null : i)} accessibilityRole="button" aria-expanded={open === i} scaleTo={0.99}
            style={{ backgroundColor: c.surface, borderRadius: 20, borderWidth: 1, borderColor: open === i ? c.accent : c.line, padding: 18, gap: 8 }}>
            <View style={{ flexDirection: 'row', alignItems: 'center', gap: 12 }}>
              <Text v="body" style={{ flex: 1, fontFamily: fonts.bodyXBold }}>{t(q)}</Text>
              <View style={{ width: 28, height: 28, borderRadius: 14, backgroundColor: c.accentSoft, alignItems: 'center', justifyContent: 'center', transform: [{ rotate: open === i ? '45deg' : '0deg' }] }}><Icon name="plus" size={15} color={c.accent} /></View>
            </View>
            {open === i ? <Text v="body" muted style={{ lineHeight: 24 }}>{t(a)}</Text> : null}
          </PressScale>
        ))}
        <Text v="small" muted style={{ marginTop: 10 }}>{t('Hesaplama bilgilendirme amaçlıdır; kesin durum için kira sözleşmene ve bir hukukçuya danış.')}</Text>
      </Container>

      <Container style={{ paddingTop: phone ? 48 : 112, paddingBottom: phone ? 56 : 112 }}>
        <BrandBand title={t('Çıkışta depozito tartışması yaşama.')} body={t('anahtar giriş ve çıkış tutanağını karşılaştırır, kesintileri iki tarafa onaylatır ve depozito iadesini kira adedine göre hesaplar.')}
          action={<Button kind="onDark" title={t('1 ay ücretsiz dene')} onPress={() => router.push('/kayit/mulk-sahibi' as any)} />} />
      </Container>
    </SitePage>
  );
}
