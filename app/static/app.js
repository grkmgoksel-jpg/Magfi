// Uygulama geneli küçük davranışlar (bootstrap.bundle'dan sonra yüklenir).
(function () {
  // İşlem sonucu kutucuklarını göster.
  document.querySelectorAll('.app-toast').forEach(function (el) { bootstrap.Toast.getOrCreateInstance(el).show(); });

  // Form gönderilince düğmeyi "İşleniyor…" yap: çift tıklama engellenir, kullanıcı beklediğini görür.
  // htmx formları ve data-no-busy işaretliler hariç. Düğmeyi bir sonraki adımda kilitliyoruz ki
  // name/value taşıyan düğmenin değeri form verisine girmiş olsun.
  document.addEventListener('submit', function (e) {
    const form = e.target;
    if (e.defaultPrevented || form.hasAttribute('data-no-busy') || form.hasAttribute('hx-post') || form.hasAttribute('hx-get')) return;
    const btn = e.submitter || form.querySelector('button[type=submit], button:not([type])');
    if (!btn) return;
    setTimeout(function () {
      btn.dataset.label = btn.innerHTML;
      btn.disabled = true;
      btn.innerHTML = '<span class="spinner-border spinner-border-sm me-1" aria-hidden="true"></span> ' + busyText();
    }, 0);
  });
  // Geri tuşuyla dönülünce (sayfa önbellekten gelir) düğmeler eski haline dönsün.
  window.addEventListener('pageshow', function () {
    document.querySelectorAll('button[data-label]').forEach(function (b) { b.disabled = false; b.innerHTML = b.dataset.label; delete b.dataset.label; });
  });

  // htmx istekleri sürerken hedef alanı soluklaştır.
  document.addEventListener('htmx:beforeRequest', function (e) { e.detail.target && e.detail.target.classList.add('is-loading'); });
  document.addEventListener('htmx:afterRequest', function (e) { e.detail.target && e.detail.target.classList.remove('is-loading'); });

  // Tema düğmesi: seçim tarayıcıda saklanır.
  document.querySelectorAll('[data-theme-toggle]').forEach(function (b) {
    b.addEventListener('click', function () {
      const next = document.documentElement.getAttribute('data-bs-theme') === 'dark' ? 'light' : 'dark';
      document.documentElement.setAttribute('data-bs-theme', next);
      localStorage.setItem('magfi-theme', next);
    });
  });
})();

// "İşleniyor…" metni sayfanın diline çevrilmiş olarak base.html'deki <template id="t-busy"> içinden gelir.
function busyText() {
  var t = document.getElementById('t-busy');
  return t ? t.innerHTML : 'İşleniyor…';
}

// Tablo içi arama: <input data-filter="#tablo"> yazıldıkça satırların data-filter-text değerine göre süzer.
document.addEventListener('input', function (e) {
  var el = e.target;
  if (!el.matches || !el.matches('input[data-filter]')) return;
  var table = document.querySelector(el.getAttribute('data-filter'));
  if (!table) return;
  var q = el.value.trim().toLocaleLowerCase(), shown = 0;
  table.querySelectorAll('tbody tr[data-filter-text]').forEach(function (tr) {
    var hit = !q || tr.getAttribute('data-filter-text').toLocaleLowerCase().indexOf(q) !== -1;
    tr.classList.toggle('d-none', !hit);
    if (hit) shown++;
  });
  var empty = table.querySelector('.filter-empty');
  if (empty) empty.classList.toggle('d-none', shown > 0);
});

// Yazdır düğmeleri (satır içi betik yerine)
document.addEventListener('click', function (e) {
  if (e.target.closest('[data-print]')) window.print();
});

// Uzun menüde açık sayfanın bağlantısı görünür olsun (menü her sayfada baştan başlar)
(function () {
  const nav = document.querySelector('.sidebar nav'), on = nav && nav.querySelector('a.active');
  if (on) nav.scrollTop = Math.max(0, on.offsetTop - nav.offsetTop - nav.clientHeight / 2);
})();

// Telefonda sığmayan tablo kart görünümüne döner: her hücrenin başında sütun adı yazar (style.css .is-stacked).
// Sığan tablo olduğu gibi kalır; ekran döndürülünce, htmx içeriği ya da kapalı bölüm açılınca yeniden ölçülür.
(function () {
  const phone = matchMedia('(max-width: 575.98px)');
  function fit() {
    document.querySelectorAll('.content table.table').forEach(t => {
      t.classList.remove('is-stacked');
      const heads = [...t.querySelectorAll('thead tr:last-child th')];
      if (!phone.matches || !heads.length || !t.offsetParent) return;
      const box = t.parentElement, cs = getComputedStyle(box);
      if (t.offsetWidth <= box.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight) + 1) return;
      const names = heads.flatMap(h => Array(h.colSpan).fill(h.colSpan > 1 ? '' : h.textContent.trim()));
      const busy = [];   // sütun başına, üstteki birleşik hücrenin (rowspan) daha kaç satır kapladığı
      t.querySelectorAll('tbody tr, tfoot tr').forEach(r => {
        let i = 0;
        const skip = () => { while (busy[i] > 0) busy[i++]--; };
        for (const c of r.cells) {
          skip();
          if (c.colSpan === 1 && names[i]) c.dataset.label = names[i]; else delete c.dataset.label;
          for (let n = c.colSpan; n > 0; n--) busy[i++] = c.rowSpan - 1;
        }
        skip();
      });
      t.classList.add('is-stacked');
    });
  }
  let wait;
  const later = () => { clearTimeout(wait); wait = setTimeout(fit, 80); };
  fit();
  addEventListener('resize', later);
  ['htmx:afterSettle', 'shown.bs.collapse', 'shown.bs.tab', 'shown.bs.modal', 'toggle'].forEach(e => document.addEventListener(e, later, true));
})();

// Kopyala düğmesi: data-copy ile gösterilen öğenin metnini panoya yazar.
document.addEventListener('click', function (e) {
  var b = e.target.closest('[data-copy]');
  if (!b || !navigator.clipboard) return;
  navigator.clipboard.writeText(document.querySelector(b.dataset.copy).textContent.trim()).then(function () {
    var i = b.querySelector('i'); i.className = 'bi bi-check2';
    setTimeout(function () { i.className = 'bi bi-clipboard'; }, 1500);
  });
});
