// Kuruluş yapılandırılmış verisi (schema.org Organization): ana sayfa (harden-html.mjs), blog (blog/build.mjs) ve şirket sayfaları aynı kaydı kullanır.
/** Şirket kimliği: Devredin'in yayımlanmış yasal metinleriyle aynı değerler (gizlilik, kosullar, hesap-silme sayfalarıyla tutarlı olmalı). */
export const COMPANY = {
  legalName: 'DEVREDİN BİLGİ TEKNOLOJİLERİ YAZILIM VE TİCARET ANONİM ŞİRKETİ',
  mersis: '0295131795100001', registry: '1072030', taxOffice: 'Beyoğlu Vergi Dairesi', taxNo: '2951317951',
  address: 'Şehit Muhtar Mah. Mis Sk. No:24 İç Kapı No:28 Kat:5 Beyoğlu/İstanbul 34435',
  street: 'Şehit Muhtar Mah. Mis Sk. No:24 İç Kapı No:28 Kat:5', district: 'Beyoğlu', city: 'İstanbul', postalCode: '34435',
  kep: 'devredin@hs01.kep.tr', phone: '+90 544 957 44 74', email: 'info@anahtar.io'
};
const tel = COMPANY.phone.replace(/\s/g, '');
export const ORG = { '@type': 'Organization', '@id': 'https://anahtar.io/#org', name: 'anahtar', alternateName: 'anahtar.io', legalName: COMPANY.legalName,
  url: 'https://anahtar.io/', logo: { '@type': 'ImageObject', url: 'https://anahtar.io/icon-512.png' },
  email: COMPANY.email, telephone: tel,
  address: { '@type': 'PostalAddress', streetAddress: COMPANY.street, addressLocality: COMPANY.district, addressRegion: COMPANY.city, postalCode: COMPANY.postalCode, addressCountry: 'TR' },
  sameAs: ['https://www.instagram.com/anahtar_io/', 'https://www.tiktok.com/@anahtar.io', 'https://www.facebook.com/people/Anahtario/61595793942054/', 'https://x.com/anahtar_io'],
  contactPoint: { '@type': 'ContactPoint', contactType: 'customer support', email: COMPANY.email, telephone: tel, availableLanguage: ['tr', 'en'] } };
