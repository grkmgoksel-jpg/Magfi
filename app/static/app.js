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
