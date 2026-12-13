// Hakkımızda (public/hakkimizda/index.html) ve İletişim (public/iletisim/index.html). build.mjs ortak üst çubuk ve alt bilgiyle üretir.
// Metin yalnız yayımlanmış bilgilere dayanır: şirket kimliği (org.mjs → COMPANY), kullanım koşulları ve destek merkezi.
import { COMPANY, ORG } from '../org.mjs';
import { CONFIG } from '../../src/domain/config.js';

const SEGMENT_NAMES = { 'mulk-sahibi': 'Mülk sahibi', kiraci: 'Kiracı', 'emlak-ofisi': 'Emlak ofisi', 'site-yonetimi': 'Site yönetimi', avm: 'AVM', gyo: 'GYO', 'depo-lojistik': 'Depo ve lojistik', 'family-office': 'Aile ofisi' };
const tel = COMPANY.phone.replace(/\s/g, '');

const companyCard = () => `<div class="card"><b>${COMPANY.legalName}</b><br>
anahtar: Kira Yönetimi uygulamasının ve anahtar.io’nun işletmecisi, yayıncısı ve kişisel verilerin veri sorumlusudur.<br>
MERSİS: ${COMPANY.mersis} · Ticaret sicil no: ${COMPANY.registry} · ${COMPANY.taxOffice}, ${COMPANY.taxNo}<br>
Adres: ${COMPANY.address}<br>
KEP: ${COMPANY.kep} · Telefon: <a href="tel:${tel}">${COMPANY.phone}</a> · E-posta: <a href="mailto:${COMPANY.email}">${COMPANY.email}</a></div>`;

export function aboutPage({ head, bar, foot, segments }) {
  const jsonld = [{ '@context': 'https://schema.org', '@type': 'AboutPage', name: 'anahtar hakkında', url: 'https://anahtar.io/hakkimizda/', inLanguage: 'tr-TR', about: ORG, mainEntity: { '@id': ORG['@id'] } }];
  return `${head({ title: 'Hakkımızda | anahtar', description: 'anahtar, kira ve site yönetimi uygulamasıdır. Mülk sahibi, kiracı ve yönetici aynı kayda kendi taraflarından bakar. Uygulamayı geliştiren şirket ve iletişim bilgileri.', path: '/hakkimizda/', jsonld })}
<body>
${bar('')}
<main class="wrap">
<section class="hero band">
<span class="label">Hakkımızda</span>
<h1>Kira işinin anahtarı.</h1>
<p class="lead">anahtar, kira ve site yönetimi uygulamasıdır: kira, aidat, depozito, arıza ve belge takibi tek yerde. Mülk sahibi, kiracı ve yönetici aynı kayda kendi taraflarından bakar.</p>
</section>

<section><h2>Ne yapıyoruz?</h2>
<ul>
<li>Sözleşme, ödeme, dekont, depozito, talep, tutanak ve belgeleri taraflar arasında ortak bir kayıtta tutuyoruz; hatırlatmaları kendiliğinden gönderiyoruz.</li>
<li>anahtar bir ödeme kuruluşu değildir: kira ya da aidat tahsil etmez, para transferine aracılık etmez ve kira sözleşmesinin tarafı değildir.</li>
<li>Kiracı ve ekip hesapları ücretsizdir. Mülk sahipleri 30 gün ücretsiz dener; ayrıntılar <a href="/kosullar/">Kullanım koşulları</a>’nda.</li>
<li>Türkçe ve İngilizce; web, iPhone ve Android’de aynı hesapla.</li>
</ul></section>

<section><h2>Kimler için?</h2>
<div class="chips">${segments.map((s) => `<a href="/cozumler/${s}/">${SEGMENT_NAMES[s]}</a>`).join('')}</div></section>

<section id="sirket"><h2>Şirket</h2>
${companyCard()}
<p><a href="/iletisim/">İletişim</a> · <a href="/destek/">Destek merkezi</a> · <a href="/gizlilik/">Gizlilik ve KVKK</a> · <a href="/kosullar/">Kullanım koşulları</a></p></section>
</main>
${foot()}
</body>
</html>
`;
}

export function contactPage({ head, bar, foot }) {
  const jsonld = [{ '@context': 'https://schema.org', '@type': 'ContactPage', name: 'anahtar iletişim', url: 'https://anahtar.io/iletisim/', inLanguage: 'tr-TR', about: ORG, mainEntity: { '@id': ORG['@id'] } }];
  return `${head({ title: 'İletişim | anahtar', description: 'anahtar ile iletişim: e-posta, telefon, KEP ve adres. Destek, kurumsal teklif ve kişisel veri başvuruları için doğru kanal.', path: '/iletisim/', jsonld })}
<body>
${bar('')}
<main class="wrap">
<section class="hero band">
<span class="label">İletişim</span>
<h1>Bize ulaş</h1>
<p class="lead">Bize yaz; genellikle iki iş günü içinde dönüyoruz. Kullandığın cihazı (iPhone / Android / web) ve hesabının e-posta adresini eklersen daha hızlı yardımcı oluruz.</p>
<div class="row"><a class="btn" href="mailto:${COMPANY.email}">${COMPANY.email}</a><a class="btn ghost" href="tel:${tel}">${COMPANY.phone}</a></div>
</section>

<section><h2>Konuya göre</h2>
<ul>
<li><b>Uygulama ve hesap:</b> önce <a href="/destek/">Destek merkezi</a>’ndeki yanıtlara bak; bulamazsan <a href="mailto:${COMPANY.email}">${COMPANY.email}</a> adresine yaz.</li>
<li><b>Kurumsal paket (${CONFIG.billing.tiers.find((x) => x.minUnits).minUnits} ve üstü mülk, site yönetimi, ticari portföy):</b> <a href="/kurumsal/">Kurumsal</a> sayfasından teklif iste.</li>
<li><b>Kişisel veriler (KVKK başvurusu):</b> başvuru yolları <a href="/gizlilik/">Gizlilik ve KVKK</a> sayfasında.</li>
<li><b>Hesap silme:</b> <a href="/hesap-silme/">Hesap silme</a> sayfasındaki adımlar.</li>
<li><b>Resmî yazışma:</b> KEP ${COMPANY.kep}</li>
</ul></section>

<section id="sirket"><h2>Şirket bilgileri</h2>
${companyCard()}
<p><a href="/hakkimizda/">Hakkımızda</a></p></section>
</main>
${foot()}
</body>
</html>
`;
}
