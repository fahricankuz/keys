/* Çerez tercihi ve Google Ads reklam ölçümü (yalnız web sitesinin tanıtım ve kayıt sayfaları; harden-html.mjs bu betiği yalnız o sayfalara ekler).
   Kural: ziyaretçi "Kabul et" demeden Google'a hiçbir istek gitmez, Google betiği yüklenmez. "Reddet" ya da tarayıcının Global Privacy Control sinyali
   varsa hiç yüklenmez ve soru sorulmaz. Tercih bu cihazda (yerel depolama, "anahtar_cerez") saklanır; gizlilik sayfasındaki "Çerez tercihlerini değiştir" bağlantısıyla değişir.
   Kayıt tamamlanınca uygulama window.anahtarCerez.donusum() çağırır (app/src/domain/ads.js); yalnız onay varsa Google Ads dönüşümü gönderilir.
   Mobil uygulamada bu betik yoktur: uygulama reklam ya da takip çerezi / SDK kullanmaz. */
(function () {
  var KEY = 'anahtar_cerez';
  var TAG = 'GTM-WJ2H39XD';                                   // Google etiketi (Google Ads hesabından gelen)
  var AW = 'AW-18586124217';                                  // Google Ads dönüşüm kimliği
  var CONV = 'AW-18586124217/2eb_CNXi9sMdELn_xp5F';           // "anahtar Kayit" dönüşümü
  var SRC_KEY = 'anahtar_kaynak';                             // reklam kaynağı (utm_source, utm_medium, utm_campaign), yalnız bu sekmede, onayla
  var loaded = false;

  function get() { try { return localStorage.getItem(KEY); } catch (e) { return null; } }
  function set(v) { try { localStorage.setItem(KEY, v); } catch (e) { /* yoksay */ } }
  function gpc() { return !!(navigator && navigator.globalPrivacyControl); }

  function yukle() {
    if (loaded) return;
    loaded = true;
    window.dataLayer = window.dataLayer || [];
    window.gtag = window.gtag || function () { window.dataLayer.push(arguments); };
    window.gtag('js', new Date());
    window.gtag('config', TAG);
    window.gtag('config', AW);
    var s = document.createElement('script');
    s.async = true;
    s.src = 'https://www.googletagmanager.com/gtag/js?id=' + TAG;
    document.head.appendChild(s);
  }

  /** Onay varsa adres satırındaki utm_source, utm_medium, utm_campaign değerlerini bu sekmenin oturum depolamasına yazar (ilk gelen kalır).
      Kişisel bilgi içermez: yalnız harf, rakam, "_", "-" ve "." içeren en çok 64 karakterlik değerler kabul edilir. Sekme kapanınca silinir. */
  function kaynakKaydet() {
    if (gpc() || get() !== 'kabul') return;
    try {
      if (sessionStorage.getItem(SRC_KEY)) return;
      var q = new URLSearchParams(location.search), o = {}, bulundu = false;
      ['utm_source', 'utm_medium', 'utm_campaign'].forEach(function (k) {
        var v = q.get(k);
        if (v && /^[A-Za-z0-9_.-]{1,64}$/.test(v)) { o[k] = v; bulundu = true; }
      });
      if (bulundu) sessionStorage.setItem(SRC_KEY, JSON.stringify(o));
    } catch (e) { /* yoksay */ }
  }

  /** Daha önce kabul edilmiş Google çerezlerini siler (reddedilince). */
  function temizle() {
    var host = location.hostname, parts = host.split('.'), domains = ['', host, '.' + host];
    if (parts.length > 2) domains.push('.' + parts.slice(-2).join('.'));
    else domains.push('.' + host);
    document.cookie.split(';').forEach(function (c) {
      var n = c.split('=')[0].trim();
      if (!/^(_ga|_gcl_|_gac_|_gid|_gat)/.test(n)) return;
      domains.forEach(function (d) { document.cookie = n + '=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/' + (d ? '; domain=' + d : ''); });
    });
  }

  function kapat() {
    var b = document.getElementById('anahtar-cerez');
    if (b && b.parentNode) b.parentNode.removeChild(b);
  }

  function sec(v) {
    var onceki = get();
    set(v);
    kapat();
    if (v === 'kabul') { yukle(); kaynakKaydet(); }
    else if (onceki === 'kabul') { try { sessionStorage.removeItem(SRC_KEY); } catch (e) { /* yoksay */ } temizle(); location.reload(); }     // yüklenmiş Google betiği bu sayfadan çıkarılamaz: sayfa yeniden açılır
  }

  function dugme(yazi, dolu, fn) {
    var b = document.createElement('button');
    b.type = 'button';
    b.textContent = yazi;
    b.style.cssText = 'flex:1 1 auto;white-space:nowrap;min-height:44px;border-radius:999px;padding:0 20px;font:700 15px/1 Inter,system-ui,sans-serif;cursor:pointer;border:2px solid #1D1A19;'
      + (dolu ? 'background:#C8302E;border-color:#C8302E;color:#FAF5F0' : 'background:transparent;color:#1D1A19');
    b.addEventListener('click', fn);
    return b;
  }

  function goster() {
    if (document.getElementById('anahtar-cerez')) return;
    var k = document.createElement('div');
    k.id = 'anahtar-cerez';
    k.setAttribute('role', 'dialog');
    k.setAttribute('aria-label', 'Çerez tercihi');
    k.style.cssText = 'position:fixed;left:12px;right:12px;bottom:12px;z-index:2147483000;max-width:560px;margin:0 auto;background:#FAF5F0;color:#1D1A19;'
      + 'border:1px solid #E8DDD5;border-radius:20px;padding:18px;box-shadow:0 8px 30px rgba(29,26,25,.25);font:400 14px/1.5 Inter,system-ui,sans-serif';
    var p = document.createElement('p');
    p.style.cssText = 'margin:0 0 14px';
    var h = document.createElement('strong');
    h.style.cssText = 'display:block;margin:0 0 6px;font-size:16px';
    h.textContent = 'Gizliliğinize değer veriyoruz';
    p.appendChild(h);
    p.appendChild(document.createTextNode('Tarama deneyiminizi geliştirmek, kişiselleştirilmiş reklamlar ya da içerikler sunmak ve trafiğimizi analiz etmek için çerezleri kullanıyoruz. “Tümünü Kabul Et”e tıklayarak, çerez kullanımımıza izin vermiş olursunuz. '));
    var a = document.createElement('a');
    a.href = '/gizlilik/#cerezler';
    a.textContent = 'Ayrıntılar';
    a.style.cssText = 'color:#C2360F;text-decoration:underline';
    p.appendChild(a);
    var r = document.createElement('div');
    r.style.cssText = 'display:flex;gap:10px;flex-wrap:wrap';
    r.appendChild(dugme('Reddet', false, function () { sec('red'); }));
    r.appendChild(dugme('Tümünü Kabul Et', true, function () { sec('kabul'); }));
    k.appendChild(p);
    k.appendChild(r);
    document.body.appendChild(k);
  }

  function baslat() {
    var t = get();
    if (gpc()) { if (t === 'kabul') { set('red'); temizle(); } return; }      // Global Privacy Control: soru sorulmaz, yüklenmez
    if (t === 'kabul') { yukle(); kaynakKaydet(); }
    else if (t !== 'red') goster();
  }

  window.anahtarCerez = {
    /** Tercih bandını yeniden açar (gizlilik sayfasındaki bağlantı). */
    ac: function () { goster(); },
    durum: function () { return gpc() ? 'red' : (get() || 'sorulmadi'); },
    /** Kayıt formu için reklam kaynağı: onay yoksa ya da kayıt yoksa boş nesne. */
    kaynak: function () {
      if (gpc() || get() !== 'kabul') return {};
      try { return JSON.parse(sessionStorage.getItem(SRC_KEY) || '{}') || {}; } catch (e) { return {}; }
    },
    /** Kayıt tamamlandı: yalnız onay varsa Google Ads dönüşümü gönderilir. */
    donusum: function () {
      if (gpc() || get() !== 'kabul') return false;
      yukle();
      window.gtag('event', 'conversion', { send_to: CONV, value: 1.0, currency: 'TRY' });
      return true;
    }
  };

  document.addEventListener('click', function (e) {
    var el = e.target && e.target.closest ? e.target.closest('[data-cerez-ac]') : null;
    if (el) { e.preventDefault(); goster(); }
  });
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', baslat);
  else baslat();
})();
